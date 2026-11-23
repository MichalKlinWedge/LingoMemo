-- Powtórki łagodniej: słówko umiane ma z nich wypadać, a jedna powtórka otwiera lekcje.
--
-- Powód jest policzalny. Symulacja roku nauki na funkcjach z tej bazy (10 nowych słówek dziennie,
-- 85% trafień, jedno podejście do powtórek dziennie) kończyła się kolejką **3560 zaległych
-- słówek** — czyli długiem, którego dziecko nie ma jak spłacić przy dwunastu powtórkach dziennie,
-- a licznik `🔁` rośnie bez końca. Trzy zmiany niżej schodzą z tym do około 2270, a każda działa
-- na inną przyczynę. Czwarta zdejmuje blokadę nauki.
--
-- 1. `desired_retention` 0,90 → 0,85. Algorytm przestaje celować w pamiętanie 90% słówek
--    w każdej chwili (to nastawienie dla kogoś przed egzaminem) i celuje w 85%. Każdy termin
--    mniej więcej się podwaja, a efekt się kumuluje: po trzech trafieniach z rzędu słówko wraca
--    po 173 dniach zamiast po 46.
-- 2. Trafienie przy PIERWSZYM podejściu liczy się jako „łatwe" (4), a nie „dobrze" (3).
-- 3. Słówko z terminem od kwartału wzwyż wypada z powtórek NA STAŁE.
-- 4. Bramkę powtórek zdejmuje samo zrobienie powtórki — bez wymogu zdania testu.
--
-- Czego tu NIE ma, choć liczby na to wskazują: hamulca na dzienny dopływ nowych słówek. Bez niego
-- kolejka dalej rośnie, tylko wolniej — w symulacji z 3560 do 2273 po roku. Dopiero limit nowych
-- słówek (5 dziennie) sprowadzał ją do kilkuset. To osobna decyzja i osobna zmiana.

-- 1. Nastawienie retencji. Jedna wartość w wierszu parametrów — wag FSRS nie ruszamy, więc
-- wzorców z `ts-fsrs` nie trzeba przegenerowywać (test pgTAP bierze retencję z własnych danych).
update public.srs_params set desired_retention = 0.85 where id = 1;

-- 2. Próg wypadania z powtórek. Osobna funkcja, żeby ta liczba stała w jednym miejscu — tak samo
-- jak `review_limit()` czy `review_gate_limit()`.
create or replace function public.srs_graduate_days()
returns integer
language sql
immutable
set search_path = ''
as $fn$ select 90 $fn$;

comment on function public.srs_graduate_days() is
  'Od jakiego terminu słówko wypada z powtórek na stałe. Odpowiednik GRADUATE_DAYS '
  'w packages/core/src/srs.ts.';

revoke execute on function public.srs_graduate_days() from anon, public;
grant execute on function public.srs_graduate_days() to authenticated;

-- 3. Zapis stanu powtórki. Ciało przepisane w całości z `20261115090500_srs.sql` — dochodzi
-- gałąź wypadania z obiegu.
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
  v_today    date;
  v_elapsed  double precision;
  v_next     public.fsrs_state;
  v_interval integer;
  v_due      date;
begin
  select * into v_params from public.srs_params where id = 1;
  -- Data w strefie dziecka: „powtórka na dziś” ma się pojawiać rano, a nie w środku nocy.
  v_today := (now() at time zone coalesce(p_time_zone, 'Europe/Warsaw'))::date;

  select * into v_state from public.srs_state s
    where s.user_id = p_user and s.concept_id = p_concept;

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
    v_due, now(), 1, case when p_grade = 1 then 1 else 0 end, p_grade > 1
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

-- Nadania jak w migracji, która wprowadziła funkcję: wołają ją tylko inne funkcje.
revoke execute on function public.srs_apply(uuid, uuid, uuid, smallint, text) from anon, authenticated, public;

-- 4. Ocena odpowiedzi. Ciało przepisane w całości z `20261118150000_fill_blank_typing.sql` —
-- zmienia się wyłącznie wyliczenie oceny dla harmonogramu.
create or replace function public.submit_attempt(
  p_session uuid,
  p_exercise uuid,
  p_answer jsonb,
  p_response_ms integer default null,
  p_hint_used boolean default false
)
returns jsonb
language plpgsql security definer set search_path = ''
as $fn$
declare
  v_user       uuid := (select auth.uid());
  v_ex         public.exercises%rowtype;
  v_lesson     uuid;
  v_ids        uuid[];
  v_retried    uuid[];
  v_course     uuid;
  v_tz         text;
  v_given      text;
  v_expected   text[];
  v_closest    text;
  v_dist       integer;
  v_correct    boolean := false;
  v_near_miss  boolean := false;
  v_single_tap boolean;
  -- Czy to pierwsze podejście do tego zadania w tej sesji. Liczone PRZED zapisem próby niżej.
  v_first_try  boolean;
  v_grade      smallint;
  v_shown      jsonb;
  v_meaning    text;
  -- Dziecko kliknęło „Pomiń". Zadanie liczy się jak błąd: zero punktów i ocena „powtórz".
  v_skipped    boolean := coalesce((p_answer ->> 'skipped')::boolean, false);
begin
  if v_user is null then
    raise exception 'Trzeba być zalogowanym' using errcode = '42501';
  end if;

  select s.lesson_id, s.exercise_ids, s.retried_exercise_ids
    into v_lesson, v_ids, v_retried
    from public.lesson_sessions s
   where s.id = p_session and s.user_id = v_user and s.finished_at is null;
  if not found then
    raise exception 'Ta lekcja jest już zakończona' using errcode = '42501';
  end if;

  select * into v_ex from public.exercises ex where ex.id = p_exercise and ex.is_active;
  if not found then
    raise exception 'Nie ma takiego zadania' using errcode = '22023';
  end if;
  -- Dla powtórki zadanie pochodzi z innej lekcji tego samego działu — stąd osobna funkcja
  -- zamiast prostego porównania identyfikatorów.
  if not public.exercise_allowed_in_lesson(v_ex.id, v_lesson) then
    raise exception 'Zadanie nie należy do tej lekcji' using errcode = '42501';
  end if;
  -- Migawka etapu. Pusta tylko w powtórce i w sesjach sprzed migracji 094200.
  if array_length(v_ids, 1) is not null and not (v_ex.id = any (v_ids)) then
    raise exception 'To zadanie nie było w tym etapie lekcji' using errcode = '42501';
  end if;

  if v_skipped then
    v_correct := false;
  else
  case v_ex.type
    when 'translate_ab', 'translate_ba', 'inflection', 'listening', 'fill_blank_typing' then
      -- Zadania z wyborem mają w payloadzie `options`; wtedy odpowiedź przychodzi jako `choice`.
      v_given := public.normalize_answer(coalesce(p_answer ->> 'text', p_answer ->> 'choice'));
      select array_agg(public.normalize_answer(x))
        into v_expected
        from jsonb_array_elements_text(v_ex.payload -> 'accepted') x;
      v_correct := v_given = any (v_expected);

      if not v_correct then
        -- Najbliższa z poprawnych odpowiedzi i jej odległość od tego, co dziecko napisało.
        -- Przy równej odległości wygrywa krótsza — zwykle to ona jest słowem głównym.
        select e, extensions.levenshtein(v_given, e)
          into v_closest, v_dist
          from unnest(v_expected) e
         order by extensions.levenshtein(v_given, e), char_length(e)
         limit 1;
      end if;

      -- Prośba o poprawkę. Tylko przy pisaniu (`text`), tylko raz na zadanie w sesji i tylko
      -- przy pomyłce na tyle małej, że dziecko wie, o jakie słowo chodzi.
      if not v_correct
         and (p_answer ? 'text')
         and coalesce(v_given, '') <> ''
         and char_length(coalesce(v_closest, '')) >= 4
         and (
           v_dist between 1 and (case when char_length(v_closest) >= 7 then 2 else 1 end)
           -- Te same litery w innej kolejnosci: przestawione wyrazy w zdaniu albo zamienione
           -- litery w slowie. Levenshtein liczy taka zamiane jako dwie poprawki i przy dluzszym
           -- zdaniu wychodzi odleglosc nie do przyjecia, a dziecko zna odpowiedz - brakuje mu
           -- tylko porzadku.
           or public.same_letters(v_given, v_closest)
         )
         and not (v_ex.id = any (v_retried))
      then
        update public.lesson_sessions
           set retried_exercise_ids = array_append(retried_exercise_ids, v_ex.id)
         where id = p_session;

        -- Wyjście przed zapisem próby: prośba o poprawkę nie jest odpowiedzią. Nie wchodzi
        -- do statystyk, nie rusza powtórek i nie pokazuje poprawnej odpowiedzi — gdyby
        -- pokazywała, nie byłoby czego poprawiać.
        return jsonb_build_object(
          'retry', true,
          'meaning', null,
          'reason', case when public.same_letters(v_given, v_closest) then 'order' else 'typo' end,
          'correct', false,
          'skipped', false,
          'nearMiss', true,
          'grade', 0,
          'points', 0,
          'correctAnswer', null
        );
      end if;

      -- Tolerancja jednej literówki: dziecko uczy się słówka, nie pisania na maszynie.
      -- Ale tylko dopóki zadanie nie wróciło do poprawki. Po „Prawie!" liczy się odpowiedź
      -- dokładna: wcześniej wystarczyło kliknąć „Sprawdź" drugi raz, nie dotykając pola,
      -- i ten sam błąd przechodził jako dobra odpowiedź.
      --
      -- `near_miss` zostaje prawdą także wtedy: to prawda o tej odpowiedzi i stąd wiadomo,
      -- że dziecko było blisko. O zaliczeniu decyduje `v_correct`, nie ona.
      if not v_correct and char_length(v_given) > 4 then
        v_near_miss := coalesce(v_dist, 99) <= 1;
        v_correct := v_near_miss and not (v_ex.id = any (v_retried));
      end if;

    when 'fill_blank_choice' then
      v_correct := public.normalize_answer(p_answer ->> 'choice')
                 = public.normalize_answer(v_ex.payload ->> 'answer');

    when 'image_choice' then
      v_correct := (p_answer ->> 'choice') is not null
               and (p_answer ->> 'choice') = (v_ex.payload ->> 'answer');

    when 'match_pairs', 'listen_match' then
      v_correct := (
        select count(*) = jsonb_array_length(v_ex.payload -> 'pairs')
        from jsonb_array_elements(v_ex.payload -> 'pairs') p
        join jsonb_array_elements(coalesce(p_answer -> 'pairs', '[]'::jsonb)) a
          on public.normalize_answer(a ->> 'a') = public.normalize_answer(p ->> 'a')
         and public.normalize_answer(a ->> 'b') = public.normalize_answer(p ->> 'b')
      );

    when 'sentence_order' then
      v_correct := public.normalize_answer(
                     (select string_agg(t, ' ') from jsonb_array_elements_text(coalesce(p_answer -> 'tokens', '[]'::jsonb)) t)
                   )
                 = public.normalize_answer(
                     (select string_agg(t, ' ') from jsonb_array_elements_text(v_ex.payload -> 'solution') t)
                   );
  end case;
  end if;

  -- Ocena dla harmonogramu powtórek. Musi zgadzać się z gradeFor() w packages/core/src/srs.ts.
  --
  -- „Łatwe" (4) należy się za trafienie PRZY PIERWSZYM podejściu do tego zadania w tej sesji.
  -- W algorytmie „łatwe" znaczy „trywialne" i ocenia to zwykle sam uczący się; dziecko własnej
  -- pamięci nie ocenia, więc bierzemy jedyny obiektywny ślad: że nie potrzebowało ani drugiego
  -- podejścia, ani podpowiedzi. Terminy rosną przez to szybciej, niż FSRS by sam zaproponował,
  -- i o to chodzi — słowo umiane ma wypadać z kolejki, a nie wracać co kilka dni.
  --
  -- Dawniej „łatwe" dostawała szybka odpowiedź na jedno dotknięcie (poniżej czterech sekund);
  -- `v_single_tap` zostało po tamtej regule i nie wpływa już na ocenę. Czas odpadł, bo przy
  -- czterech kafelkach mówił głównie o tym, jak szybko dziecko stuka, a przy pisaniu nic.
  v_single_tap := (v_ex.payload ? 'options') or v_ex.type in ('match_pairs', 'listen_match');
  v_first_try := not exists (
    select 1 from public.attempts a
     where a.session_id = p_session and a.exercise_id = v_ex.id
  );
  v_grade := case
    when not v_correct then 1
    when v_near_miss or p_hint_used then 2
    when v_first_try then 4
    else 3
  end;

  insert into public.attempts (
    session_id, user_id, exercise_id, concept_id, exercise_type,
    is_correct, near_miss, hint_used, raw_answer, response_ms
  )
  values (
    p_session, v_user, v_ex.id, v_ex.concept_id, v_ex.type,
    v_correct, v_near_miss, p_hint_used, p_answer, p_response_ms
  );

  if v_ex.concept_id is not null then
    select c.course_id into v_course from public.concepts c where c.id = v_ex.concept_id;
    select p.time_zone into v_tz from public.profiles p where p.id = v_user;
    if v_course is not null then
      perform public.srs_apply(v_user, v_ex.concept_id, v_course, v_grade, v_tz);
    end if;
  end if;

  if v_correct then
    insert into public.points_ledger (user_id, delta, reason, ref_type, ref_id)
    values (v_user, v_ex.points, 'exercise_correct', 'session:' || p_session::text, v_ex.id)
    on conflict do nothing;  -- powtórzone zadanie w tej samej sesji nie płaci drugi raz
  end if;

  -- Przy błędzie pokazujemy poprawną odpowiedź — dziecko ma się z niej czegoś nauczyć.
  v_shown := case
    when v_correct then null
    when v_ex.type in ('match_pairs', 'listen_match') then
      to_jsonb((
        select string_agg((p ->> 'a') || ' — ' || (p ->> 'b'), ', ')
          from jsonb_array_elements(v_ex.payload -> 'pairs') p
      ))
    else coalesce(
      v_ex.payload -> 'answer',
      v_ex.payload -> 'accepted' -> 0,
      to_jsonb((select string_agg(t, ' ') from jsonb_array_elements_text(v_ex.payload -> 'solution') t))
    )
  end;

  -- Co usłyszane słowo znaczy po polsku. Dziecko umie napisać „sandwich" ze słuchu i nie
  -- wiedzieć, co napisało — a po to to słówko jest w lekcji. Znaczenie wychodzi z bazy dopiero
  -- TERAZ, razem z werdyktem: w payloadzie zadania stałoby na ekranie przed odpowiedzią.
  if v_ex.type = 'listening' and v_ex.concept_id is not null then
    select t.text into v_meaning
      from public.terms t
      join public.concepts c on c.id = t.concept_id
      join public.courses co on co.id = c.course_id
     where t.concept_id = v_ex.concept_id
       and t.lang = co.source_lang
       and t.is_primary;

    -- Odsłuch, w którym odpowiedzią jest właśnie polskie słowo (zadanie ze zrozumieniem), ma
    -- znaczenie za klucz odpowiedzi — takiego nie wydajemy.
    if v_meaning is not null and exists (
      select 1 from jsonb_array_elements_text(v_ex.payload -> 'accepted') a
       where public.normalize_answer(a) = public.normalize_answer(v_meaning)
    ) then
      v_meaning := null;
    end if;
  end if;

  return jsonb_build_object(
    'retry', false,
    'meaning', v_meaning,
    'correct', v_correct,
    'skipped', v_skipped,
    'nearMiss', v_near_miss,
    'grade', v_grade,
    'points', case when v_correct then v_ex.points else 0 end,
    'correctAnswer', v_shown
  );
end;
$fn$;

revoke execute on function public.submit_attempt(uuid, uuid, jsonb, integer, boolean) from anon, public;
grant execute on function public.submit_attempt(uuid, uuid, jsonb, integer, boolean) to authenticated;

-- 5. Bramka powtórek: zdejmuje ją samo zrobienie powtórki, bez wymogu zdania testu.
--
-- Dotąd bramkę otwierał dopiero ZDANY test (80% trafień), a test oblany trzymał ją zatrzaskiem do
-- następnego dnia. Przy długiej kolejce to podwójna kara: dziecko, któremu powtórki idą słabo —
-- czyli dokładnie to, które najbardziej potrzebuje się uczyć dalej — traciło cały dzień nauki.
-- A powtórki i tak zrobiło: każda odpowiedź przesuwa termin słówka niezależnie od wyniku testu.
--
-- Od teraz liczy się sam fakt podejścia: jedna skończona powtórka otwiera lekcje na resztę dnia.
-- Zatrzask po oblanym teście znika razem z tym, bo trzymał się na tym samym `tried_today`.
create or replace function public.review_gate_on(p_course uuid, p_user uuid)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $fn$
declare
  v_due integer;
begin
  if p_course is null or public.review_gate_lesson(p_course) is null then
    return false;
  end if;

  -- Nie ma zaległego słówka z zadaniem — nie ma z czego zrobić testu, więc bramka nie ma prawa
  -- stać.
  v_due := public.course_due_words(p_course, p_user);
  if v_due = 0 then
    return false;
  end if;

  -- Dzisiejsza powtórka zrobiona — kurs otwarty do końca dnia, bez względu na wynik.
  if public.review_gate_tried_today(p_course, p_user) then
    return false;
  end if;

  return v_due >= public.review_gate_limit();
end;
$fn$;

comment on function public.review_gate_on(uuid, uuid) is
  'Czy kurs jest dla tego ucznia zamknięty zaległymi powtórkami. Zdejmuje ją jedna skończona '
  'dziś powtórka — zdana czy nie — albo zejście pod próg zaległych.';

revoke execute on function public.review_gate_on(uuid, uuid) from anon, public;
grant execute on function public.review_gate_on(uuid, uuid) to authenticated;
