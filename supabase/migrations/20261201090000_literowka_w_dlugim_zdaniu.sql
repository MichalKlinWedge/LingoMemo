-- Jedna literówka w długim zdaniu przechodzi od razu, bez prośby o poprawkę.
--
-- Zgłoszone z ekranu: dziecko tłumaczy całe zdanie, myli jedną literę w jednym z sześciu słów
-- i dostaje „Prawie! Zajrzyj w litery i popraw" — a potem musi przepisać całe zdanie bez błędu,
-- bo po prośbie o poprawkę liczy się odpowiedź dokładna. Przy jednym słowie to sekunda roboty
-- i nauka pisowni. Przy zdaniu na pięć wyrazów to szukanie jednej litery w swoim własnym
-- tekście — zadanie na spostrzegawczość, nie na język, i przy każdym kolejnym przepisaniu
-- rośnie szansa, że dziecko zrobi literówkę gdzie indziej.
--
-- Od teraz przy odpowiedzi od dwudziestu znaków (po normalizacji, czyli bez interpunkcji)
-- pomyłka o jeden znak jest po prostu zaliczana: werdykt „prawie" (ocena 2 dla harmonogramu
-- powtórek), punkty przyznane, zadanie zrobione. Prośba o poprawkę zostaje tam, gdzie ma sens:
-- przy krótkich odpowiedziach, przy dwóch literach obok i przy przestawionych wyrazach.
--
-- Stara luka („Sprawdź" drugi raz bez dotykania pola) się tu nie otwiera: przy długiej
-- odpowiedzi prośba o poprawkę wychodzi już tylko przy odległości dwóch znaków albo przy tych
-- samych literach w innej kolejności — a ta sama odpowiedź wysłana jeszcze raz ma tę samą
-- odległość, więc pod tolerancję jednego znaku nie wpada.
--
-- Odrzucone: próg liczony od liczby wyrazów (to samo da się napisać jako jedno długie słowo
-- złożone, a liczba wyrazów nie mówi, ile jest do przepisania); tolerancja proporcjonalna do
-- długości, np. jeden znak na dziesięć (przy zdaniu na pięćdziesiąt znaków przechodziłyby już
-- pięć pomyłek, czyli całe źle napisane słowo); zniesienie prośby o poprawkę w ogóle (przy
-- jednym słowie to jedyne miejsce, gdzie dziecko uczy się pisowni).

-- Od jakiej długości poprawnej odpowiedzi jeden znak obok jest zaliczany bez poprawki.
-- Osobna funkcja, żeby ta liczba stała w jednym miejscu — tak samo jak `review_limit()`
-- czy `srs_graduate_days()`.
create or replace function public.typo_pass_length()
returns integer
language sql
immutable
set search_path = ''
as $fn$ select 20 $fn$;

comment on function public.typo_pass_length() is
  'Od jakiej długości poprawnej odpowiedzi (po normalizacji) pomyłka o jeden znak jest '
  'zaliczana od razu, bez prośby o poprawkę.';

revoke execute on function public.typo_pass_length() from anon, public;
grant execute on function public.typo_pass_length() to authenticated;

-- Ocena odpowiedzi. Ciało przepisane w całości z `20261123090000_powtorki_lagodniej.sql` —
-- zmieniają się wyłącznie dwa warunki w gałęzi zadań z pisaniem.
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
           -- Dolna granica: przy odpowiedzi od `typo_pass_length()` znaków jeden znak obok
           -- nie wraca do poprawki, tylko leci niżej, na tolerancję, i jest zaliczany.
           v_dist between (case when char_length(v_closest) >= public.typo_pass_length() then 2 else 1 end)
                      and (case when char_length(v_closest) >= 7 then 2 else 1 end)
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
      --
      -- Przy długiej odpowiedzi tolerancja działa też po „Prawie!", bo tam prośba o poprawkę
      -- wychodzi wyłącznie przy dwóch znakach obok albo przy przestawionych literach — a jedno
      -- i drugie znaczy odległość co najmniej dwóch znaków, więc ta sama odpowiedź wysłana
      -- drugi raz dalej nie przechodzi.
      if not v_correct and char_length(v_given) > 4 then
        v_near_miss := coalesce(v_dist, 99) <= 1;
        v_correct := v_near_miss and (
          not (v_ex.id = any (v_retried))
          or char_length(coalesce(v_closest, '')) >= public.typo_pass_length()
        );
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
