-- Cały kurs bez internetu: wszystkie działy, poziom średni i trudny, testy i powtórki.
--
-- Poprzednia wersja (`20261216090000_offline.sql`) wydawała łatwe etapy zwykłych lekcji i tylko
-- z otwartego działu. W podróży nie ma kto otworzyć następnego, więc paczkę dostaje teraz każda
-- lekcja kursu, na który dziecko jest zapisane. Z siecią zamki działają bez zmian.

-- 1. Treść zadania bez kluczy, w postaci dla ucznia. Wyjęta z `stage_exercises`, bo pulę poziomu
-- średniego i trudnego wydajemy z pominięciem doboru, a wycinanie kluczy ma być w jednym miejscu.
create or replace function app_private.exercise_payload(p_type public.exercise_type, p_payload jsonb)
returns jsonb
language sql volatile security definer set search_path = ''
as $fn$
  select
  case p_type
    when 'match_pairs' then jsonb_build_object(
      'instruction', p_payload -> 'instruction',
      'pairsLeft',  (select jsonb_agg(p ->> 'a' order by random()) from jsonb_array_elements(p_payload -> 'pairs') p),
      'pairsRight', (select jsonb_agg(p ->> 'b' order by random()) from jsonb_array_elements(p_payload -> 'pairs') p)
    )
    when 'listen_match' then jsonb_build_object(
      'instruction', p_payload -> 'instruction',
      'lang', p_payload -> 'lang',
      'audio', (
        select jsonb_agg(jsonb_build_object('text', p ->> 'b', 'audioPath', p -> 'audioPath') order by random())
          from jsonb_array_elements(p_payload -> 'pairs') p
      ),
      'words', (select jsonb_agg(p ->> 'a' order by random()) from jsonb_array_elements(p_payload -> 'pairs') p)
    )
    when 'sentence_order' then jsonb_build_object(
      'prompt', p_payload -> 'prompt',
      'tokens', (select jsonb_agg(t order by random()) from jsonb_array_elements(p_payload -> 'tokens') t)
    )
    -- Lista wyboru w losowej kolejności. `jsonb_agg(... order by random())` układa ją od nowa
    -- przy każdym wydaniu zadania, więc poprawna odpowiedź nie siedzi stale na pierwszym
    -- miejscu. Zadania bez `options` (pisane, ze słuchu) idą dalej bez zmian.
    else case
      when p_payload ? 'options' then
        (p_payload - 'accepted' - 'answer' - 'solution')
          || jsonb_build_object('options', (
               select jsonb_agg(o order by random()) from jsonb_array_elements(p_payload -> 'options') o
             ))
      else p_payload - 'accepted' - 'answer' - 'solution'
    end
  end;
$fn$;

revoke execute on function app_private.exercise_payload(public.exercise_type, jsonb) from anon, authenticated, public;

-- 2. Dobór zadań etapu. Przepisany bez zmian poza wydaniem treści przez funkcję wyżej.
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
    app_private.exercise_payload(s.type, s.payload)
  from staged s
  where s.stage = coalesce(p_stage, 1)
  order by s.nr;
end;
$fn$;

-- 3. Co wolno pobrać: każdą opublikowaną lekcję kursu z zapisem. Ani dział, ani bramka powtórek nie
-- przeszkadza — decyzja z 2026-12-16, opisana w `docs/DECYZJE.md`.
create or replace function public.can_download_lesson(p_lesson uuid, p_user uuid)
returns boolean
language sql stable security definer set search_path = ''
as $fn$
  select coalesce((
    select l.is_published and public.is_enrolled(u.course_id, p_user)
      from public.lessons l
      join public.units u on u.id = l.unit_id
     where l.id = p_lesson
  ), false);
$fn$;

-- 4. Paczka z pulami poziomów. Migawka trzyma je pod kluczami „poziom-2” i „poziom-3”.
create or replace function public.get_offline_pack(p_lesson uuid)
returns jsonb
language plpgsql security definer set search_path = ''
as $fn$
declare
  v_user   uuid := (select auth.uid());
  v_lesson public.lessons%rowtype;
  v_stages jsonb;
  v_ids    jsonb;
  v_levels jsonb;
  v_pools  jsonb;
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

  -- Poziom średni i trudny: cała pula, a nie wylosowana ósemka. Z siecią baza losuje ją przy każdym
  -- wejściu, więc bez sieci losuje telefon — inaczej drugie podejście byłoby tym samym zestawem.
  select jsonb_agg(jsonb_build_object('level', lv.level, 'exercises', lv.exercises) order by lv.level),
         jsonb_object_agg('poziom-' || lv.level, lv.ids)
    into v_levels, v_pools
    from (
      select ex.level,
             jsonb_agg(
               jsonb_build_object(
                 'id', ex.id,
                 'type', ex.type,
                 'sort_order', ex.sort_order,
                 'concept_id', ex.concept_id,
                 'points', ex.points,
                 'payload', app_private.exercise_payload(ex.type, ex.payload),
                 'key', app_private.offline_key(ex.type, ex.payload, ex.concept_id)
               ) order by ex.sort_order, ex.id
             ) as exercises,
             jsonb_agg(ex.id) as ids
        from public.exercises ex
       where ex.lesson_id = p_lesson and ex.is_active and ex.level > 1 and v_lesson.kind = 'standard'
       group by ex.level
    ) lv;

  insert into public.offline_packs (user_id, lesson_id, stage_exercises)
  values (v_user, p_lesson, v_ids || coalesce(v_pools, '{}'::jsonb))
  returning id into v_pack;

  return jsonb_build_object(
    'packId', v_pack,
    'lessonId', v_lesson.id,
    'title', v_lesson.title,
    'courseSlug', v_course.slug,
    'sourceLang', coalesce(v_course.source_tts, v_course.source_lang),
    'targetLang', coalesce(v_course.target_tts, v_course.target_lang),
    'autoNextSeconds', public.setting_int('auto_next_seconds', 6),
    'stages', v_stages,
    'levels', coalesce(v_levels, '[]'::jsonb),
    'levelRunSize', public.level_run_size()
  );
end;
$fn$;

comment on column public.offline_packs.stage_exercises is
  'Identyfikatory zadań: {"1": […], "2": […]} dla etapów, {"poziom-2": […]} dla pul poziomów.';

-- 5. Wysyłka z poziomem. Nowy argument to nowa sygnatura, więc stara funkcja musi zniknąć —
-- dwie o tej samej nazwie PostgREST uznałby za niejednoznaczne.
drop function public.sync_offline_session(uuid, text, integer, timestamptz, timestamptz, timestamptz, jsonb);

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
  p_answers jsonb,
  p_level smallint default 1
)
returns jsonb
language plpgsql security definer set search_path = ''
as $fn$
declare
  v_user    uuid := (select auth.uid());
  v_level   smallint := coalesce(p_level, 1);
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
    from jsonb_array_elements_text(
           v_pack.stage_exercises -> case when v_level > 1 then 'poziom-' || v_level else p_stage::text end
         ) x;
  if v_ids is null then
    raise exception 'Ta paczka nie ma etapu numer % na poziomie %', p_stage, v_level using errcode = '22023';
  end if;

  -- Czas z telefonu poprawiony o jego przesunięcie i przycięty do okna „od pobrania do teraz”.
  v_shift := now() - coalesce(p_sent_at, now());
  v_last  := least(greatest(p_started_at + v_shift, v_pack.issued_at), now());

  insert into public.lesson_sessions (
    user_id, lesson_id, idempotency_key, started_at, total_exercises, stage_nr, level, exercise_ids
  )
  values (
    v_user, v_pack.lesson_id, p_key, v_last,
    -- Na poziomie średnim i trudnym paczka ma całą pulę, a wejście to kilka zadań z niej.
    case when v_level > 1 then least(cardinality(v_ids), public.level_run_size()) else cardinality(v_ids) end,
    case when v_level > 1 then 1 else p_stage end, v_level, v_ids
  )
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
       where ex.id = v_ex and ex.is_active and public.exercise_allowed_in_lesson(ex.id, v_pack.lesson_id)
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

comment on function public.sync_offline_session(uuid, text, integer, timestamptz, timestamptz, timestamptz, jsonb, smallint) is
  'Przyjmuje odpowiedzi udzielone bez sieci i ocenia je od nowa. Werdykt z telefonu nie jest '
  'przesyłany ani brany pod uwagę.';

revoke execute on function public.sync_offline_session(uuid, text, integer, timestamptz, timestamptz, timestamptz, jsonb, smallint) from anon, public;
grant execute on function public.sync_offline_session(uuid, text, integer, timestamptz, timestamptz, timestamptz, jsonb, smallint) to authenticated;
