-- Pełne lekcje bez internetu na telefonie.
--
-- Telefon pobiera paczkę: zadania wszystkich etapów łatwego poziomu razem z kluczami odpowiedzi.
-- Bez sieci ocenia odpowiedzi na miejscu (`packages/core/src/grade.ts`), ale tylko po to, żeby
-- dziecko zobaczyło „Brawo” albo poprawną odpowiedź. Gdy sieć wróci, surowe odpowiedzi idą do
-- `sync_offline_session`, a wynik, punkty i powtórki liczą te same funkcje, co zawsze.
--
-- To świadomy wyjątek od reguły „klucze odpowiedzi nie opuszczają bazy”. Granice wyjątku:
-- wyłącznie `get_offline_pack`, wyłącznie zwykłe lekcje z otwartego działu i wyłącznie kurs,
-- na który dziecko jest zapisane. `get_lesson_exercises` dalej wydaje zadania bez kluczy.
--
-- Uzasadnienie i odrzucone warianty: `docs/DECYZJE.md`, wpis z 2026-12-16.

-- 1. Zegar nauki. Odpowiedź udzielona wczoraj w samolocie ma się zapisać jako wczorajsza, a nie
-- z chwilą wysłania: od daty zależą terminy powtórek, seria dni i wykres tygodnia.
--
-- Ustawienie żyje do końca transakcji i pisze je tylko `sync_offline_session`. Przez API nie da
-- się go podać — PostgREST nie wystawia `set_config`.
create or replace function public.learning_now()
returns timestamptz
language sql
stable
set search_path = ''
as $fn$
  select coalesce(
    nullif(current_setting('lingomemo.learning_now', true), '')::timestamptz,
    now()
  );
$fn$;

comment on function public.learning_now() is
  'Chwila, w której dziecko odpowiadało: przy synchronizacji lekcji bez sieci czas z telefonu '
  '(przycięty przez bazę), poza nią now().';

revoke execute on function public.learning_now() from anon, public;
grant execute on function public.learning_now() to authenticated, service_role;

alter table public.attempts      alter column created_at set default public.learning_now();
alter table public.points_ledger alter column created_at set default public.learning_now();

-- 2. Harmonogram powtórek. Ciało przepisane z `20261123090000_powtorki_lagodniej.sql`; zmienia się
-- tylko to, skąd bierze się „teraz”.
create or replace function public.srs_apply(
  p_user uuid,
  p_concept uuid,
  p_course uuid,
  p_grade smallint,
  p_time_zone text default 'Europe/Warsaw'
)
returns void
language plpgsql
security definer
set search_path = ''
as $fn$
declare
  v_params   public.srs_params%rowtype;
  v_state    public.srs_state%rowtype;
  v_now      timestamptz;
  v_today    date;
  v_elapsed  double precision;
  v_next     public.fsrs_state;
  v_interval integer;
  v_due      date;
begin
  select * into v_params from public.srs_params where id = 1;

  select * into v_state from public.srs_state s
    where s.user_id = p_user and s.concept_id = p_concept;

  -- Odpowiedź z telefonu potrafi przyjść po nowszej odpowiedzi z przeglądarki. Wtedy liczy się
  -- tak, jakby padła razem z tamtą: stan powtórek nigdy nie cofa się w czasie.
  v_now := greatest(public.learning_now(), v_state.last_reviewed_at);
  -- Data w strefie dziecka: „powtórka na dziś” ma się pojawiać rano, a nie w środku nocy.
  v_today := (v_now at time zone coalesce(p_time_zone, 'Europe/Warsaw'))::date;

  if not found then
    v_elapsed := 0;
    v_next := public.fsrs_next_state(v_params.weights, 0, 0, 0, p_grade, v_params.enable_short_term);
  else
    v_elapsed := greatest(
      coalesce(v_today - (v_state.last_reviewed_at at time zone coalesce(p_time_zone, 'Europe/Warsaw'))::date, 0),
      0
    );
    v_next := public.fsrs_next_state(
      v_params.weights, v_state.difficulty, v_state.stability, v_elapsed, p_grade, v_params.enable_short_term
    );
  end if;

  v_interval := public.fsrs_next_interval(v_params.weights, v_next.stability, v_params.desired_retention);

  -- Słówko, któremu wyszedł termin dłuższy niż kwartał, wypada z powtórek NA STAŁE: zamiast
  -- terminu dostaje datę sto lat naprzód, więc nie łapie się już ani do `course_due_words`, ani
  -- do `pick_review_exercises`. Stan FSRS zostaje nietknięty — gdybyśmy kiedyś chcieli te słowa
  -- wrócić do obiegu, wystarczy przeliczyć `due_on` z zapisanej stabilności.
  --
  -- To świadome odejście od FSRS, który zakłada powroty bez końca (patrz `GRADUATE_DAYS`
  -- w `packages/core/src/srs.ts` i wpis w `docs/DECYZJE.md`): przy kilkuset słówkach dziecko
  -- nie ma jak obsłużyć kolejki, w której każde umiane słowo wraca co kilka miesięcy.
  if v_interval >= public.srs_graduate_days() then
    v_due := v_today + 36500;
  else
    v_due := v_today + v_interval;
  end if;

  insert into public.srs_state (
    user_id, concept_id, course_id, stability, difficulty, due_on, last_reviewed_at,
    reps, lapses, last_result
  )
  values (
    p_user, p_concept, p_course, v_next.stability, v_next.difficulty,
    v_due, v_now, 1, case when p_grade = 1 then 1 else 0 end, p_grade > 1
  )
  on conflict (user_id, concept_id) do update set
    stability        = excluded.stability,
    difficulty       = excluded.difficulty,
    due_on           = excluded.due_on,
    last_reviewed_at = excluded.last_reviewed_at,
    reps             = public.srs_state.reps + 1,
    lapses           = public.srs_state.lapses + case when p_grade = 1 then 1 else 0 end,
    last_result      = excluded.last_result;
end;
$fn$;

-- 3. Seria dni. Ciało przepisane z `20261115095000_lesson_levels.sql`; dochodzi dzień starszy od
-- ostatniego. Dotąd zerowałby serię do jedynki.
create or replace function public.bump_streak(p_user uuid, p_today date, p_lesson_done boolean)
returns integer
language plpgsql
security definer
set search_path = ''
as $fn$
declare
  v_prev_day date;
  v_streak   integer;
  v_tz       text;
begin
  select us.last_active_on, us.streak_days into v_prev_day, v_streak
    from public.user_stats us where us.user_id = p_user;

  -- Lekcja zrobiona bez sieci, która dojechała po nowszej. Ostatni dzień nauki zostaje, jaki był,
  -- a seria liczy się od nowa z dni zakończonych sesji — spóźniony dzień mógł właśnie zatkać
  -- dziurę, przez którą seria się zerwała.
  if v_prev_day is not null and p_today < v_prev_day then
    select p.time_zone into v_tz from public.profiles p where p.id = p_user;

    with days as (
      select distinct (s.finished_at at time zone coalesce(v_tz, 'Europe/Warsaw'))::date as d
        from public.lesson_sessions s
       where s.user_id = p_user and s.finished_at is not null
    ),
    numbered as (
      select d, row_number() over (order by d desc) as nr from days where d <= v_prev_day
    )
    select greatest(coalesce(v_streak, 1), count(*)::integer) into v_streak
      from numbered where d = v_prev_day - (nr - 1)::integer;

    update public.user_stats set
      streak_days  = v_streak,
      best_streak  = greatest(best_streak, v_streak),
      lessons_done = lessons_done + case when p_lesson_done then 1 else 0 end,
      updated_at   = now()
    where user_id = p_user;

    return v_streak;
  end if;

  if v_prev_day is null then
    v_streak := 1;
  elsif v_prev_day = p_today then
    v_streak := greatest(coalesce(v_streak, 1), 1);
  elsif v_prev_day = p_today - 1 then
    v_streak := coalesce(v_streak, 0) + 1;
  else
    v_streak := 1;
  end if;

  insert into public.user_stats (user_id, streak_days, best_streak, last_active_on, lessons_done, updated_at)
  values (p_user, v_streak, v_streak, p_today, case when p_lesson_done then 1 else 0 end, now())
  on conflict (user_id) do update set
    streak_days    = v_streak,
    best_streak    = greatest(public.user_stats.best_streak, v_streak),
    last_active_on = p_today,
    lessons_done   = public.user_stats.lessons_done + case when p_lesson_done then 1 else 0 end,
    updated_at     = now();

  return v_streak;
end;
$fn$;

-- Funkcja bierze identyfikator ucznia z argumentu, więc nie jest dla klienta — woła ją wyłącznie
-- `finish_lesson_session`.
revoke execute on function public.bump_streak(uuid, date, boolean) from anon, authenticated, public;

-- 4. Zamknięcie sesji. Ciało przepisane z `20261215090000_gwiazdka_zalicza.sql`; `now()` zamienione
-- na `learning_now()`, poza tym bez zmian.
create or replace function public.finish_lesson_session(p_session uuid)
returns jsonb
language plpgsql security definer set search_path = ''
as $fn$
declare
  v_user         uuid := (select auth.uid());
  v_session      public.lesson_sessions%rowtype;
  v_lesson       public.lessons%rowtype;
  v_stage        integer;
  v_stages       integer;
  v_total        integer;
  v_correct      integer;
  v_score        numeric(4,3);
  v_stars        smallint;
  v_passed       boolean;
  v_xp           integer := 0;
  v_today        date;
  v_tz           text;
  v_streak       integer;
  v_badges       text[];
  v_done_stages  integer;
  v_lesson_score numeric(4,3);
  v_lesson_stars smallint;
  v_lesson_done  boolean;
begin
  if v_user is null then
    raise exception 'Trzeba być zalogowanym' using errcode = '42501';
  end if;

  select * into v_session from public.lesson_sessions s where s.id = p_session and s.user_id = v_user;
  if not found then
    raise exception 'Nie ma takiej sesji' using errcode = '42501';
  end if;
  select * into v_lesson from public.lessons l where l.id = v_session.lesson_id;

  v_stage  := v_session.stage_nr;
  v_stages := case
                when v_session.level > 1 then 1
                else public.lesson_stage_count(v_session.lesson_id, v_user)
              end;

  -- Liczy się KAŻDA odpowiedź, także ta na zadanie powtórzone w tym samym podejściu.
  -- Prośba o poprawienie literówki nie zapisuje próby, więc do mianownika nie wchodzi.
  select count(*), count(*) filter (where at.is_correct)
    into v_total, v_correct
    from public.attempts at
   where at.session_id = p_session and at.exercise_id is not null;

  v_total := greatest(coalesce(v_total, 0), 1);
  v_score := round(coalesce(v_correct, 0)::numeric / v_total, 3);
  -- Progi takie same jak STAR_THRESHOLDS w packages/core/src/scoring.ts.
  v_stars := case when v_score >= 1 then 3 when v_score >= 0.9 then 2 when v_score >= 0.8 then 1 else 0 end;
  -- Zaliczone znaczy „z gwiazdką", bez względu na `pass_threshold` lekcji. Gwiazdka jest jedyną
  -- oceną, jaką dziecko widzi, więc osobny próg — niższy czy wyższy — zawsze kłóci się z ekranem.
  v_passed := v_stars >= 1;

  select p.time_zone into v_tz from public.profiles p where p.id = v_user;
  v_today := (public.learning_now() at time zone coalesce(v_tz, 'Europe/Warsaw'))::date;

  -- --- poziom średni i trudny: krótkie wejście obok lekcji ---
  --
  -- Nie dotyka `lesson_progress` ani `lesson_stage_progress`, więc nie otwiera następnej lekcji
  -- i nie zmienia gwiazdek lekcji. O tym decyduje wyłącznie poziom łatwy.
  if v_session.level > 1 then
    if v_session.finished_at is null then
      if v_passed then
        v_xp := v_lesson.xp_reward;
        insert into public.points_ledger (user_id, delta, reason, ref_type, ref_id)
        values (v_user, v_xp, 'lesson_completed', 'session', p_session)
        on conflict do nothing;
      end if;

      update public.lesson_sessions set
        finished_at     = public.learning_now(),
        total_exercises = v_total,
        correct_count   = coalesce(v_correct, 0),
        score           = v_score,
        xp_awarded      = v_xp
      where id = p_session;

      insert into public.lesson_level_progress (
        user_id, lesson_id, level, status, best_score, last_score, stars,
        attempts_count, completed_at, updated_at
      )
      values (
        v_user, v_session.lesson_id, v_session.level,
        case when v_passed then 'completed' else 'in_progress' end::public.progress_status,
        v_score, v_score, v_stars, 1,
        case when v_passed then public.learning_now() end, public.learning_now()
      )
      on conflict (user_id, lesson_id, level) do update set
        status         = case when v_passed or public.lesson_level_progress.status = 'completed'
                              then 'completed' else 'in_progress' end::public.progress_status,
        best_score     = greatest(public.lesson_level_progress.best_score, v_score),
        last_score     = v_score,
        stars          = greatest(public.lesson_level_progress.stars, v_stars),
        attempts_count = public.lesson_level_progress.attempts_count + 1,
        completed_at   = coalesce(public.lesson_level_progress.completed_at, case when v_passed then public.learning_now() end),
        updated_at     = public.learning_now();

      -- Nauka to nauka: trudniejsze wejście podtrzymuje serię dni, ale nie dolicza lekcji.
      v_streak := public.bump_streak(v_user, v_today, false);
    end if;

    v_badges := public.award_badges(v_user);

    return jsonb_build_object(
      'total', v_total,
      'correct', coalesce(v_correct, 0),
      'score', v_score,
      'stars', v_stars,
      'passed', v_passed,
      'xp', v_xp,
      'streak', v_streak,
      'badges', to_jsonb(v_badges),
      'stage', 1,
      'stages', 1,
      'stagesDone', case when v_passed then 1 else 0 end,
      'level', v_session.level,
      'lessonPassed', v_passed
    );
  end if;

  -- --- poziom łatwy: lekcja właściwa, z etapami ---
  if v_session.finished_at is null then
    -- Udział etapu w nagrodzie za lekcję. Reszta z dzielenia dopisana do ostatniego etapu,
    -- żeby suma zgadzała się co do punktu z `xp_reward`.
    if v_passed then
      v_xp := v_lesson.xp_reward / v_stages
            + case when v_stage = v_stages then v_lesson.xp_reward % v_stages else 0 end;
      insert into public.points_ledger (user_id, delta, reason, ref_type, ref_id)
      values (v_user, v_xp, 'lesson_completed', 'session', p_session)
      on conflict do nothing;
    end if;

    update public.lesson_sessions set
      finished_at     = public.learning_now(),
      total_exercises = v_total,
      correct_count   = coalesce(v_correct, 0),
      score           = v_score,
      xp_awarded      = v_xp
    where id = p_session;

    insert into public.lesson_stage_progress (
      user_id, lesson_id, stage_nr, status, best_score, last_score, stars,
      attempts_count, completed_at, updated_at
    )
    values (
      v_user, v_session.lesson_id, v_stage,
      case when v_passed then 'completed' else 'in_progress' end::public.progress_status,
      v_score, v_score, v_stars, 1,
      case when v_passed then public.learning_now() end, public.learning_now()
    )
    on conflict (user_id, lesson_id, stage_nr) do update set
      status         = case when v_passed or public.lesson_stage_progress.status = 'completed'
                            then 'completed' else 'in_progress' end::public.progress_status,
      best_score     = greatest(public.lesson_stage_progress.best_score, v_score),
      last_score     = v_score,
      stars          = greatest(public.lesson_stage_progress.stars, v_stars),
      attempts_count = public.lesson_stage_progress.attempts_count + 1,
      completed_at   = coalesce(public.lesson_stage_progress.completed_at, case when v_passed then public.learning_now() end),
      updated_at     = public.learning_now();

    -- Stan całej lekcji przeliczany z etapów, nie dopisywany po kawałku.
    select count(*) filter (where sp.status = 'completed'),
           round(coalesce(sum(sp.best_score), 0) / v_stages, 3)
      into v_done_stages, v_lesson_score
      from public.lesson_stage_progress sp
     where sp.user_id = v_user and sp.lesson_id = v_session.lesson_id;

    v_lesson_done  := coalesce(v_done_stages, 0) >= v_stages;
    v_lesson_stars := case when v_lesson_score >= 1 then 3
                           when v_lesson_score >= 0.9 then 2
                           when v_lesson_score >= 0.8 then 1 else 0 end;

    insert into public.lesson_progress (
      user_id, lesson_id, status, best_score, last_score, stars, attempts_count, completed_at, updated_at
    )
    values (
      v_user, v_session.lesson_id,
      case when v_lesson_done then 'completed' else 'in_progress' end::public.progress_status,
      v_lesson_score, v_score, case when v_lesson_done then v_lesson_stars else 0 end, 1,
      case when v_lesson_done then public.learning_now() end, public.learning_now()
    )
    on conflict (user_id, lesson_id) do update set
      status         = case when v_lesson_done or public.lesson_progress.status = 'completed'
                            then 'completed' else 'in_progress' end::public.progress_status,
      best_score     = greatest(public.lesson_progress.best_score, v_lesson_score),
      last_score     = v_score,
      -- Gwiazdki dopiero za całą lekcję: po pierwszym z trzech etapów nie ma czego oceniać.
      stars          = case when v_lesson_done
                            then greatest(public.lesson_progress.stars, v_lesson_stars)
                            else public.lesson_progress.stars end,
      attempts_count = public.lesson_progress.attempts_count + 1,
      completed_at   = coalesce(public.lesson_progress.completed_at, case when v_lesson_done then public.learning_now() end),
      updated_at     = public.learning_now();

    v_streak := public.bump_streak(v_user, v_today, coalesce(v_lesson_done, false));
  else
    select count(*) filter (where sp.status = 'completed')
      into v_done_stages
      from public.lesson_stage_progress sp
     where sp.user_id = v_user and sp.lesson_id = v_session.lesson_id;
    v_lesson_done := coalesce(v_done_stages, 0) >= v_stages;
  end if;

  v_badges := public.award_badges(v_user);

  return jsonb_build_object(
    'total', v_total,
    'correct', coalesce(v_correct, 0),
    'score', v_score,
    'stars', v_stars,
    'passed', v_passed,
    'xp', v_xp,
    'streak', v_streak,
    'badges', to_jsonb(v_badges),
    -- Etap, na którym dziecko właśnie jest, i stan całej lekcji — ekran podsumowania musi
    -- wiedzieć, czy pokazać „Następny etap", czy puchar.
    'stage', v_stage,
    'stages', v_stages,
    'stagesDone', coalesce(v_done_stages, 0),
    'level', 1,
    'lessonPassed', coalesce(v_lesson_done, false)
  );
end;
$fn$;

-- 5. Wydanie zadań etapu, oddzielone od sprawdzania zamków. Zapytanie przepisane bez zmian
-- z `20261128100000_words_first_stage.sql`. Paczka offline potrzebuje dokładnie tych samych zadań
-- w tych samych etapach, ale także dla lekcji, które otworzą się dopiero w podróży — a druga
-- kopia tego zapytania prędzej czy później wycinałaby klucze inaczej niż pierwsza.
create or replace function app_private.stage_exercises(
  p_lesson uuid,
  p_user uuid,
  p_stage integer,
  p_level smallint
)
returns table (
  id         uuid,
  type       public.exercise_type,
  sort_order integer,
  concept_id uuid,
  points     integer,
  payload    jsonb
)
language plpgsql stable security definer set search_path = ''
as $fn$
declare
  v_kind   public.lesson_kind;
  v_limit  integer;
  v_level  smallint := p_level;
  v_stages integer;
begin
  select l.kind,
         case
           when l.kind = 'review' and l.review_scope_unit_id is not null then public.unit_practice_limit()
           when l.kind = 'review' then public.review_limit()
           when l.kind = 'test' then public.test_limit()
           else 1000000
         end
    into v_kind, v_limit
    from public.lessons l
   where l.id = p_lesson;

  -- Etapy ma tylko poziom łatwy: trudniejsze wejście to osiem zadań, czyli jeden kawałek.
  v_stages := case when v_level > 1 then 1 else public.lesson_stage_count(p_lesson, p_user) end;

  return query
  with picked as (
    select ex.id, ex.type, ex.concept_id, ex.points, ex.payload,
           -- Słówka przed zdaniami, ale tylko tam, gdzie poziom łatwy naprawdę jest nauką
           -- nowej lekcji: powtórka i test mają swój dobór i swoją kolejność.
           case
             when v_kind in ('review', 'test') or v_level > 1 then 0
             when public.exercise_is_sentence(ex.type, ex.payload) then 1
             else 0
           end as grp,
           case
             when v_kind = 'review' then r.priority
             when v_kind = 'test' then t.priority
             when v_level > 1 then h.priority
             -- Zamiast kolejności z pliku treści: patrz `20261116100000_shuffle_exercise_order.sql`.
             else public.exercise_order(ex.id)
           end as ord
    from public.exercises ex
    left join public.pick_review_exercises(p_lesson, p_user) r on r.exercise_id = ex.id
    left join public.pick_test_exercises(p_lesson, p_user) t on t.exercise_id = ex.id
    left join public.pick_level_exercises(p_lesson, v_level) h on h.exercise_id = ex.id
    where ex.is_active
      and case
            when v_kind = 'review' then r.exercise_id is not null
            when v_kind = 'test' then t.exercise_id is not null
            when v_level > 1 then h.exercise_id is not null
            else ex.lesson_id = p_lesson
                 and ex.id in (select v.exercise_id
                                 from public.lesson_exercises_at_level(p_lesson, 1::smallint) v)
          end
  ),
  chosen as (
    select p.*, row_number() over (order by p.grp, p.ord, p.id) as nr
    from picked p
  ),
  visible as (
    select c.* from chosen c where c.nr <= v_limit
  ),
  staged as (
    -- `count(*) over ()` liczy dopiero to, co naprawdę trafi do dziecka — przy powtórce
    -- i teście zestaw jest już przycięty do swojego limitu.
    select v.*,
           greatest(
             (((v.nr - 1) * v_stages) / count(*) over () + 1)::integer,
             -- Zdanie nigdy w pierwszym etapie. Przy jednym etapie nie ma dokąd go przesunąć.
             case when v.grp = 1 and v_stages > 1 then 2 else 1 end
           ) as stage
    from visible v
  )
  select
    s.id, s.type, s.nr::integer, s.concept_id, s.points,
    case s.type
      when 'match_pairs' then jsonb_build_object(
        'instruction', s.payload -> 'instruction',
        'pairsLeft',  (select jsonb_agg(p ->> 'a' order by random()) from jsonb_array_elements(s.payload -> 'pairs') p),
        'pairsRight', (select jsonb_agg(p ->> 'b' order by random()) from jsonb_array_elements(s.payload -> 'pairs') p)
      )
      when 'listen_match' then jsonb_build_object(
        'instruction', s.payload -> 'instruction',
        'lang', s.payload -> 'lang',
        'audio', (
          select jsonb_agg(jsonb_build_object('text', p ->> 'b', 'audioPath', p -> 'audioPath') order by random())
            from jsonb_array_elements(s.payload -> 'pairs') p
        ),
        'words', (select jsonb_agg(p ->> 'a' order by random()) from jsonb_array_elements(s.payload -> 'pairs') p)
      )
      when 'sentence_order' then jsonb_build_object(
        'prompt', s.payload -> 'prompt',
        'tokens', (select jsonb_agg(t order by random()) from jsonb_array_elements(s.payload -> 'tokens') t)
      )
      -- Lista wyboru w losowej kolejności. `jsonb_agg(... order by random())` układa ją od nowa
      -- przy każdym wydaniu zadania, więc poprawna odpowiedź nie siedzi stale na pierwszym
      -- miejscu. Zadania bez `options` (pisane, ze słuchu) idą dalej bez zmian.
      else case
        when s.payload ? 'options' then
          (s.payload - 'accepted' - 'answer' - 'solution')
            || jsonb_build_object('options', (
                 select jsonb_agg(o order by random()) from jsonb_array_elements(s.payload -> 'options') o
               ))
        else s.payload - 'accepted' - 'answer' - 'solution'
      end
    end
  from staged s
  where s.stage = coalesce(p_stage, 1)
  order by s.nr;
end;
$fn$;

revoke execute on function app_private.stage_exercises(uuid, uuid, integer, smallint) from anon, authenticated, public;

create or replace function public.get_lesson_exercises(
  p_lesson uuid,
  p_stage integer default 1,
  p_level smallint default 1,
  p_preview boolean default false
)
returns table (
  id         uuid,
  type       public.exercise_type,
  sort_order integer,
  concept_id uuid,
  points     integer,
  payload    jsonb
)
language plpgsql stable security definer set search_path = ''
as $fn$
declare
  v_user    uuid := (select auth.uid());
  v_kind    public.lesson_kind;
  v_stages  integer;
  v_level   smallint := coalesce(p_level, 1);
  v_preview boolean := coalesce(p_preview, false) and public.is_admin();
begin
  if v_user is null then
    raise exception 'Trzeba być zalogowanym' using errcode = '42501';
  end if;
  if v_level < 1 or v_level > 3 then
    raise exception 'Poziom to 1, 2 albo 3' using errcode = '22023';
  end if;

  -- Administrator widzi też lekcję przed publikacją — to jego podgląd roboczy.
  select l.kind into v_kind
    from public.lessons l
   where l.id = p_lesson and (l.is_published or v_preview);
  if not found then
    raise exception 'Nie ma takiej lekcji' using errcode = '22023';
  end if;
  if not v_preview and not public.is_lesson_unlocked(p_lesson, v_user) then
    raise exception 'Ta lekcja jest jeszcze zamknięta' using errcode = '42501';
  end if;

  -- Powtórka i test mają własny dobór zadań i własną trudność — poziomów się do nich
  -- nie stosuje.
  if v_kind in ('review', 'test') then
    v_level := 1;
  end if;

  if v_level > 1 and not public.is_level_unlocked(p_lesson, v_user, v_level) and not v_preview then
    raise exception 'Najpierw przejdź tę lekcję na poziomie łatwym' using errcode = '42501';
  end if;

  -- Etapy ma tylko poziom łatwy: trudniejsze wejście to osiem zadań, czyli jeden kawałek.
  v_stages := case when v_level > 1 then 1 else public.lesson_stage_count(p_lesson, v_user) end;
  if coalesce(p_stage, 1) < 1 or coalesce(p_stage, 1) > v_stages then
    raise exception 'Ta lekcja nie ma etapu numer %', p_stage using errcode = '22023';
  end if;

  return query
  select * from app_private.stage_exercises(p_lesson, v_user, coalesce(p_stage, 1), v_level);
end;
$fn$;

-- 6. Wydane paczki. Wiersz jest zgodą na późniejsze przyjęcie odpowiedzi i zarazem migawką: zestaw
-- zadań zależy od ziarna dnia, więc tydzień później baza ułożyłaby etap inaczej.
create table public.offline_packs (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null references auth.users(id) on delete cascade,
  lesson_id       uuid not null references public.lessons(id) on delete cascade,
  -- Numer etapu -> identyfikatory zadań w kolejności: {"1": ["…"], "2": ["…"]}.
  stage_exercises jsonb not null,
  issued_at       timestamptz not null default now()
);
create index offline_packs_user_lesson_idx on public.offline_packs (user_id, lesson_id);

comment on table public.offline_packs is
  'Lekcje pobrane na telefon. Wiersz upoważnia do przysłania odpowiedzi udzielonych bez sieci '
  'i pamięta, które zadania były w którym etapie.';

alter table public.offline_packs enable row level security;

-- Bez polityk zapisu: wiersz powstaje wyłącznie w `get_offline_pack`.
create policy offline_packs_read on public.offline_packs
  for select to authenticated using (user_id = (select auth.uid()) or public.is_admin());
grant select on public.offline_packs to authenticated;

-- 7. Klucz jednego zadania w postaci gotowej do porównania. Odpowiedzi normalizuje baza, więc
-- telefonowi zostaje znormalizować tylko to, co wpisało dziecko. `shown` i `meaning` to dokładnie
-- to, co `submit_attempt` oddaje jako `correctAnswer` i `meaning`.
create or replace function app_private.offline_key(
  p_type public.exercise_type,
  p_payload jsonb,
  p_concept uuid
)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $fn$
declare
  v_expected jsonb := '[]'::jsonb;
  v_pairs    jsonb := '[]'::jsonb;
  v_shown    text;
  v_meaning  text;
begin
  case
    when p_type in ('match_pairs', 'listen_match') then
      select jsonb_agg(jsonb_build_array(public.normalize_answer(p ->> 'a'), public.normalize_answer(p ->> 'b'))),
             string_agg((p ->> 'a') || ' — ' || (p ->> 'b'), ', ')
        into v_pairs, v_shown
        from jsonb_array_elements(p_payload -> 'pairs') p;
    when p_type = 'image_choice' then
      -- Ścieżka pliku, nie tekst: normalizacja skleiłaby „a_b.png” z „a-b.png”.
      v_expected := jsonb_build_array(p_payload ->> 'answer');
    when p_type = 'fill_blank_choice' then
      v_expected := jsonb_build_array(public.normalize_answer(p_payload ->> 'answer'));
    when p_type = 'sentence_order' then
      v_expected := jsonb_build_array(public.normalize_answer(
        (select string_agg(t, ' ') from jsonb_array_elements_text(p_payload -> 'solution') t)
      ));
    else
      select jsonb_agg(public.normalize_answer(x)) into v_expected
        from jsonb_array_elements_text(p_payload -> 'accepted') x;
  end case;

  v_shown := coalesce(
    v_shown,
    p_payload ->> 'answer',
    p_payload -> 'accepted' ->> 0,
    (select string_agg(t, ' ') from jsonb_array_elements_text(p_payload -> 'solution') t)
  );

  if p_type = 'listening' and p_concept is not null then
    select t.text into v_meaning
      from public.terms t
      join public.concepts c on c.id = t.concept_id
      join public.courses co on co.id = c.course_id
     where t.concept_id = p_concept
       and t.lang = co.source_lang
       and t.is_primary;

    if v_expected ? public.normalize_answer(v_meaning) then
      v_meaning := null;
    end if;
  end if;

  return jsonb_build_object(
    'expected', v_expected, 'pairs', v_pairs, 'shown', v_shown, 'meaning', v_meaning
  );
end;
$fn$;

revoke execute on function app_private.offline_key(public.exercise_type, jsonb, uuid) from anon, authenticated, public;

-- 8. Którą lekcję wolno wziąć w podróż: zwykłą, opublikowaną, z otwartego działu. Zamek SAMEJ
-- lekcji nie przeszkadza — w podróży dziecko skończy pierwszą i chce następną, a kolejności
-- pilnuje wtedy telefon. Bramka powtórek przeszkadza, bo zamyka cały kurs.
create or replace function public.can_download_lesson(p_lesson uuid, p_user uuid)
returns boolean
language sql stable security definer set search_path = ''
as $fn$
  select coalesce((
    select l.kind = 'standard'
       and l.is_published
       and public.is_enrolled(u.course_id, p_user)
       and not public.review_gate_on(u.course_id, p_user)
       and public.is_unit_unlocked(l.unit_id, p_user)
      from public.lessons l
      join public.units u on u.id = l.unit_id
     where l.id = p_lesson
  ), false);
$fn$;

revoke execute on function public.can_download_lesson(uuid, uuid) from anon, authenticated, public;

-- 9. Paczka na telefon.
create or replace function public.get_offline_pack(p_lesson uuid)
returns jsonb
language plpgsql security definer set search_path = ''
as $fn$
declare
  v_user   uuid := (select auth.uid());
  v_lesson public.lessons%rowtype;
  v_stages jsonb;
  v_ids    jsonb;
  v_pack   uuid;
  v_course record;
begin
  if v_user is null then
    raise exception 'Trzeba być zalogowanym' using errcode = '42501';
  end if;
  if not public.can_download_lesson(p_lesson, v_user) then
    raise exception 'Tej lekcji nie można teraz pobrać' using errcode = '42501';
  end if;

  select * into v_lesson from public.lessons l where l.id = p_lesson;
  select c.slug, sl.tts_lang as source_tts, tl.tts_lang as target_tts, c.source_lang, c.target_lang
    into v_course
    from public.units u
    join public.courses c on c.id = u.course_id
    left join public.languages sl on sl.code = c.source_lang
    left join public.languages tl on tl.code = c.target_lang
   where u.id = v_lesson.unit_id;

  -- Zadania czytane raz i z tego samego odczytu zapisana migawka: kolejność kafelków jest losowa,
  -- więc drugi odczyt nie musiałby się z pierwszym zgadzać.
  select jsonb_agg(
           jsonb_build_object('nr', st.nr, 'exercises', st.exercises) order by st.nr
         ),
         jsonb_object_agg(st.nr::text, st.ids)
    into v_stages, v_ids
    from (
      select s.nr,
             jsonb_agg(
               jsonb_build_object(
                 'id', x.id,
                 'type', x.type,
                 'sort_order', x.sort_order,
                 'concept_id', x.concept_id,
                 'points', x.points,
                 'payload', x.payload,
                 'key', app_private.offline_key(ex.type, ex.payload, ex.concept_id)
               ) order by x.sort_order
             ) as exercises,
             jsonb_agg(x.id order by x.sort_order) as ids
        from generate_series(1, public.lesson_stage_count(p_lesson, v_user)) s(nr)
       cross join lateral app_private.stage_exercises(p_lesson, v_user, s.nr, 1::smallint) x
        join public.exercises ex on ex.id = x.id
       group by s.nr
    ) st;

  if v_stages is null then
    raise exception 'Ta lekcja nie ma jeszcze żadnych zadań' using errcode = '22023';
  end if;

  insert into public.offline_packs (user_id, lesson_id, stage_exercises)
  values (v_user, p_lesson, v_ids)
  returning id into v_pack;

  return jsonb_build_object(
    'packId', v_pack,
    'lessonId', v_lesson.id,
    'title', v_lesson.title,
    'courseSlug', v_course.slug,
    'sourceLang', coalesce(v_course.source_tts, v_course.source_lang),
    'targetLang', coalesce(v_course.target_tts, v_course.target_lang),
    'prerequisiteLessonId', v_lesson.prerequisite_lesson_id,
    'autoNextSeconds', public.setting_int('auto_next_seconds', 6),
    'stages', v_stages
  );
end;
$fn$;

comment on function public.get_offline_pack(uuid) is
  'Lekcja do zrobienia bez sieci, RAZEM z kluczami odpowiedzi. Jedyne miejsce, które je wydaje.';

revoke execute on function public.get_offline_pack(uuid) from anon, public;
grant execute on function public.get_offline_pack(uuid) to authenticated;

-- 10. Odpowiedzi z telefonu. Cała sesja w jednej transakcji: zapisuje się albo wszystko, albo nic,
-- a klucz idempotencji sprawia, że powtórzona wysyłka oddaje ten sam wynik.
--
-- Zamków NIE sprawdzamy drugi raz. Upoważnieniem jest wydana paczka: między pobraniem a wysyłką
-- mogła stanąć bramka powtórek albo zmienić się treść wcześniejszej lekcji, a wyrzucenie zrobionej
-- już nauki byłoby gorsze niż przyjęcie jej.
create or replace function public.sync_offline_session(
  p_pack uuid,
  p_key text,
  p_stage integer,
  p_started_at timestamptz,
  -- Pusty, gdy dziecko wyszło w połowie: odpowiedzi się liczą, etap nie. Tak samo jak z siecią.
  p_finished_at timestamptz,
  -- Zegar telefonu w chwili wysyłki. Po różnicy baza poznaje, o ile się spieszy albo spóźnia.
  p_sent_at timestamptz,
  -- [{"exerciseId", "answer", "responseMs", "at", "retry"}] w kolejności udzielania. `retry`
  -- znaczy, że telefon poprosił wtedy o poprawkę zamiast ocenić.
  p_answers jsonb
)
returns jsonb
language plpgsql security definer set search_path = ''
as $fn$
declare
  v_user    uuid := (select auth.uid());
  v_pack    public.offline_packs%rowtype;
  v_ids     uuid[];
  v_session uuid;
  v_done    timestamptz;
  v_shift   interval;
  v_last    timestamptz;
  v_end     timestamptz;
  v_item    jsonb;
  v_ex      uuid;
  v_ms      integer;
  v_result  jsonb;
  v_saved   integer := 0;
  v_summary jsonb;
begin
  if v_user is null then
    raise exception 'Trzeba być zalogowanym' using errcode = '42501';
  end if;
  if coalesce(p_key, '') = '' or p_started_at is null
     or jsonb_typeof(p_answers) is distinct from 'array' or jsonb_array_length(p_answers) > 500 then
    raise exception 'Nieprawidłowe dane lekcji z telefonu' using errcode = '22023';
  end if;

  select * into v_pack from public.offline_packs op where op.id = p_pack and op.user_id = v_user;
  if not found then
    -- Lekcja skasowana po pobraniu zabiera ze sobą paczkę. Telefon ma to wyrzucić, a nie wysyłać
    -- w kółko, więc to odpowiedź, a nie błąd.
    return jsonb_build_object('status', 'dropped', 'summary', null);
  end if;

  select array_agg(x::uuid) into v_ids
    from jsonb_array_elements_text(v_pack.stage_exercises -> p_stage::text) x;
  if v_ids is null then
    raise exception 'Ta paczka nie ma etapu numer %', p_stage using errcode = '22023';
  end if;

  -- Czas z telefonu poprawiony o jego przesunięcie i przycięty do okna „od pobrania do teraz”.
  v_shift := now() - coalesce(p_sent_at, now());
  v_last  := least(greatest(p_started_at + v_shift, v_pack.issued_at), now());

  insert into public.lesson_sessions (
    user_id, lesson_id, idempotency_key, started_at, total_exercises, stage_nr, level, exercise_ids
  )
  values (v_user, v_pack.lesson_id, p_key, v_last, cardinality(v_ids), p_stage, 1, v_ids)
  on conflict (user_id, lesson_id, idempotency_key) do nothing
  returning id into v_session;

  if v_session is null then
    -- Ta sama sesja drugi raz: odpowiedź na pierwszą wysyłkę zgubiła się po drodze.
    select s.id, s.finished_at into v_session, v_done
      from public.lesson_sessions s
     where s.user_id = v_user and s.lesson_id = v_pack.lesson_id and s.idempotency_key = p_key;
    return jsonb_build_object(
      'status', 'saved',
      'summary', case when v_done is not null then public.finish_lesson_session(v_session) end
    );
  end if;

  for v_item in select a.value from jsonb_array_elements(p_answers) with ordinality a(value, nr) order by a.nr loop
    v_ex := (v_item ->> 'exerciseId')::uuid;

    -- Zadanie wyłączone albo skasowane po pobraniu paczki: tej odpowiedzi nie ma już czym ocenić,
    -- ale reszta lekcji ma się zapisać.
    continue when v_ex is null or jsonb_typeof(v_item -> 'answer') is distinct from 'object'
      or not (v_ex = any (v_ids)) or not exists (
      select 1 from public.exercises ex
       where ex.id = v_ex and ex.is_active and ex.lesson_id = v_pack.lesson_id
    );

    v_last := least(greatest(coalesce((v_item ->> 'at')::timestamptz + v_shift, v_last), v_last), now());
    perform set_config('lingomemo.learning_now', v_last::text, true);

    v_ms := least(greatest((v_item ->> 'responseMs')::numeric, 0), 3600000)::integer;
    v_result := public.submit_attempt(v_session, v_ex, v_item -> 'answer', v_ms, false);

    -- Baza prosi o poprawkę, a telefon uznał tę odpowiedź za ostateczną (treść zmieniła się po
    -- pobraniu). Dziecko nie ma już czego poprawić, więc ta sama odpowiedź idzie do oceny.
    if (v_result ->> 'retry')::boolean and not coalesce((v_item ->> 'retry')::boolean, false) then
      v_result := public.submit_attempt(v_session, v_ex, v_item -> 'answer', v_ms, false);
    end if;
    v_saved := v_saved + 1;
  end loop;

  if v_saved = 0 then
    delete from public.lesson_sessions s where s.id = v_session;
    return jsonb_build_object('status', 'dropped', 'summary', null);
  end if;

  if p_finished_at is not null then
    v_end := least(greatest(p_finished_at + v_shift, v_last), now());
    perform set_config('lingomemo.learning_now', v_end::text, true);
    v_summary := public.finish_lesson_session(v_session);
  end if;
  perform set_config('lingomemo.learning_now', '', true);

  return jsonb_build_object('status', 'saved', 'summary', v_summary);
end;
$fn$;

comment on function public.sync_offline_session(uuid, text, integer, timestamptz, timestamptz, timestamptz, jsonb) is
  'Przyjmuje odpowiedzi udzielone bez sieci i ocenia je od nowa. Werdykt z telefonu nie jest '
  'przesyłany ani brany pod uwagę.';

revoke execute on function public.sync_offline_session(uuid, text, integer, timestamptz, timestamptz, timestamptz, jsonb) from anon, public;
grant execute on function public.sync_offline_session(uuid, text, integer, timestamptz, timestamptz, timestamptz, jsonb) to authenticated;

-- Asercja jak w `…_rls.sql`: nowa tabela nie może zostać bez RLS.
do $check$
declare
  r record;
begin
  for r in
    select tablename from pg_tables
    where schemaname = 'public'
      and tablename not in (
        select c.relname from pg_class c
        join pg_namespace n on n.oid = c.relnamespace
        where n.nspname = 'public' and c.relrowsecurity
      )
  loop
    raise exception 'RLS wyłączone na public.%', r.tablename;
  end loop;
end;
$check$;
