-- Pierwszy etap poziomu łatwego: same słówka, zdania dopiero w następnych.
--
-- Zgłoszone z lekcji: dziecko wchodzi w nową lekcję i w pierwszym etapie dostaje zdania
-- z luką oraz układanie zdań z klocków — zanim w ogóle zobaczyło słówka, z których te zdania
-- są zbudowane. W „Angielskim klasa 4" to nie jest wyjątek: na 464 zadania poziomu łatwego
-- 258 (56%) pokazuje całe zdanie, a kolejność w etapie jest pseudolosowa
-- (`exercise_order`, `20261116100000_shuffle_exercise_order.sql`), więc zdania rozkładają się
-- po etapach równo — także po pierwszym.
--
-- Pierwszy etap ma być nauką słówek, a nie użyciem ich w zdaniu. Pięć zmian:
--
--   1. `exercise_is_sentence` nazywa rzecz po imieniu: czy zadanie stawia przed dzieckiem całe
--      zdanie (`fill_blank_choice`, `sentence_order`, `fill_blank_typing`), czy pojedyncze
--      słówko (reszta).
--   2. Poziom łatwy to jedno zadanie na słówko (`lesson_exercises_at_level`), a które —
--      wybierało ziarno dnia. Teraz słówko oddaje swój jeden kafelek zadaniu słówkowemu,
--      a zdaniowemu tylko wtedy, gdy innego nie ma. Zdanie z luką o tym słówku nie przepada:
--      z każdego robi się wersja do wpisania na poziomie trudnym
--      (`build_fill_blank_typing`), a przy podpowiedzi wraca jako wersja z kafelkami.
--   3. Generator zadań łatwych dokłada słówkowe zadanie z listą każdemu pojęciu, które na
--      poziomie łatwym ma tylko zdanie z luką. Dotąd patrzył na JAKIEKOLWIEK zadanie
--      poziomu 1, więc pojęcie wprowadzone wyłącznie zdaniem zostawało bez wejścia
--      słówkowego — i punkt 2. nie miałby czego wybrać.
--   4. Poziom łatwy wydaje najpierw zadania słówkowe, a dopiero potem zdaniowe (te bez
--      słówka — rozsypanki i luki wspólne dla całej lekcji). Wewnątrz każdej z tych dwóch
--      grup kolejność zostaje pseudolosowa, czyli typy nadal się przeplatają i dziecko nie
--      dostaje czternastu tłumaczeń z rzędu.
--   5. Zadanie zdaniowe nie trafia do pierwszego etapu, nawet gdy słówek jest mniej, niż
--      wynosi równy podział; etap pierwszy bywa przez to krótszy od drugiego. A lekcja,
--      która ma i jedno, i drugie, ma co najmniej dwa etapy — inaczej nie byłoby dokąd tych
--      zdań przesunąć (w „Angielskim klasa 4" dotyczy to dwóch lekcji).
--
-- Co z tymi, którzy lekcję już zrobili: nic im się nie cofa. `finish_lesson_session`
-- (`20261117100000_repeat_wrong_exercise.sql`) nigdy nie zmienia `completed` z powrotem na
-- `in_progress`, a ekran kursu i aplikacja na telefon pokazują przy zaliczonej lekcji wszystkie
-- etapy jako zrobione (`stages_done` jest tam przycinane do `stage_count`). Lekcja, która
-- urosła o kilka zadań, zostaje więc zaliczona; poprawiony układ zobaczy ten, kto wejdzie
-- w nią od nowa, i każdy następny uczeń.
--
-- Odrzucone:
--   * przestawienie zadań w plikach treści — kolejność i tak liczy baza, a części zadań
--     poziomu łatwego w plikach w ogóle nie ma (dokładają je generatory wariantów);
--   * zepchnięcie zdań z luką na poziom średni — poziom liczy `default_exercise_level` z typu
--     i payloadu, a zdanie z kafelkami to nadal klikanie, nie pisanie; przy okazji poziom
--     średni zrobiłby się z nich w całości;
--   * osobny podział na etapy dla każdego ucznia (żeby „zaliczone" miało starą kolejność,
--     a nowi nową) — `exercise_stage` musiałoby zaglądać w `auth.uid()`, a podgląd
--     administratora i skrypty dawałyby inny podział niż ten, który widziało dziecko.

-- Przebieg na końcu pliku przechodzi po wszystkich lekcjach w bazie, a w chmurze to tysiące
-- wierszy. Domyślny limit czasu polecenia uciąłby go w połowie.
set local statement_timeout = 0;

-- 1. Czy zadanie pokazuje całe zdanie.

create or replace function public.exercise_is_sentence(t public.exercise_type, p jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $fn$
  -- Payload nie jest tu potrzebny, ale stoi w podpisie jak w `default_exercise_level`: gdyby
  -- kiedyś doszedł typ zdaniowy tylko w części przypadków, zmieni się ciało, a nie wszystkie
  -- wywołania.
  select t in ('fill_blank_choice', 'sentence_order', 'fill_blank_typing');
$fn$;

comment on function public.exercise_is_sentence(public.exercise_type, jsonb) is
  'Czy zadanie stawia przed dzieckiem całe zdanie — a nie pojedyncze słówko.';

-- 2. Generator zadań łatwych. Ciało przepisane w całości
-- z `20261116193000_word_on_every_level.sql`; zmienia się jeden warunek: pojęcie potrzebuje
-- zadania SŁÓWKOWEGO na poziomie łatwym, a nie jakiegokolwiek.

create or replace function public.build_easy_variants(p_lesson uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $fn$
declare
  v_src     text;
  v_tgt     text;
  v_concept record;
  v_prompt  text;
  v_answer  text;
  v_options jsonb;
  v_sort    integer;
  v_added   integer := 0;
begin
  select c.source_lang, c.target_lang into v_src, v_tgt
    from public.lessons l
    join public.units u on u.id = l.unit_id
    join public.courses c on c.id = u.course_id
   where l.id = p_lesson;
  if v_tgt is null then
    return 0;
  end if;

  select coalesce(max(ex.sort_order), 0) into v_sort
    from public.exercises ex where ex.lesson_id = p_lesson;

  for v_concept in
    select li.concept_id as id
      from public.lesson_items li
     where li.lesson_id = p_lesson
       and not exists (
         select 1 from public.exercises e
          where e.lesson_id = p_lesson and e.is_active
            and e.concept_id = li.concept_id and e.level = 1
            and not public.exercise_is_sentence(e.type, e.payload)
       )
     order by li.sort_order
  loop
    select t.text into v_prompt
      from public.terms t
     where t.concept_id = v_concept.id and t.lang = v_src and t.is_primary;
    select t.text into v_answer
      from public.terms t
     where t.concept_id = v_concept.id and t.lang = v_tgt and t.is_primary;
    if v_prompt is null or v_answer is null then
      continue;
    end if;

    -- Tylko słowa główne: synonim obok swojego słowa dałby na liście dwie poprawne odpowiedzi.
    select jsonb_agg(x.text) into v_options
      from (
        select t.text
          from public.lesson_items li
          join public.terms t on t.concept_id = li.concept_id and t.lang = v_tgt and t.is_primary
         where li.lesson_id = p_lesson
           and li.concept_id <> v_concept.id
           and public.normalize_answer(t.text) <> public.normalize_answer(v_answer)
         order by random()
         limit 3
      ) x;
    if coalesce(jsonb_array_length(v_options), 0) = 0 then
      continue;
    end if;

    v_sort := v_sort + 1;

    -- Poziom wpisany wprost, nie z reguły: `default_exercise_level` daje tłumaczeniu z listą
    -- poziom 1 dopiero przy dwóch odpowiedziach do wyboru, a przy słówku z jednym sąsiadem
    -- w lekcji wyjdzie ich właśnie dwie — i to nadal jest zadanie na klikanie.
    insert into public.exercises (lesson_id, type, sort_order, concept_id, payload, points, level)
    values (
      p_lesson, 'translate_ab', v_sort, v_concept.id,
      jsonb_build_object(
        'prompt', v_prompt,
        'accepted', (
          select jsonb_agg(t.text order by t.is_primary desc, t.text)
            from public.terms t where t.concept_id = v_concept.id and t.lang = v_tgt
        ),
        'options', v_options || to_jsonb(v_answer)
      ),
      10, 1
    );
    v_added := v_added + 1;
  end loop;

  return v_added;
end;
$fn$;

-- 3. Jedno zadanie na słówko — ale najpierw słówkowe. Ciało przepisane w całości
-- z `20261116193000_word_on_every_level.sql`; w `order by` dochodzi jeden człon.
--
-- Dotąd o tym, czy słówko wyjdzie jako wybór z listy, czy jako zdanie z luką, decydowało
-- ziarno dnia. Zdania wygrywały więc średnio co drugi raz i siadały w pierwszym etapie —
-- dziecko czytało zdanie zbudowane ze słów, których jeszcze nie widziało. Ziarno dnia zostaje
-- tam, gdzie ma sens: rozstrzyga między zadaniami słówkowymi tego samego słówka (wybór
-- z listy, obrazek, dopasowanka), więc lekcja powtórzona innego dnia nadal wygląda inaczej.

create or replace function public.lesson_exercises_at_level(p_lesson uuid, p_level smallint)
returns table (exercise_id uuid)
language sql stable security definer set search_path = ''
as $fn$
  with all_ex as (
    select ex.id,
           -- Zadanie bez słówka jest grupą samo dla siebie.
           coalesce(ex.concept_id::text, ex.id::text) as grp,
           ex.level,
           public.exercise_is_sentence(ex.type, ex.payload) as zdaniowe
      from public.exercises ex
     where ex.lesson_id = p_lesson and ex.is_active
  ),
  fits as (select * from all_ex where level = p_level),
  rescue as (
    select a.*
      from all_ex a
     where p_level = 1
       and not exists (select 1 from fits f where f.grp = a.grp)
  ),
  kandydaci as (
    select * from fits
    union all
    select * from rescue
  ),
  -- Jedno zadanie na słówko. Przy ratunku decyduje najpierw poziom (bierzemy najłatwiejsze,
  -- jakie słówko ma), potem rodzaj zadania (słówkowe przed zdaniowym), a na końcu ziarno dnia.
  jedno_na_slowko as (
    select distinct on (k.grp) k.id
      from kandydaci k
     where p_level = 1
     order by k.grp, k.level, k.zdaniowe, public.variant_pick(k.id)
  )
  select id from jedno_na_slowko
  -- Poziom łatwy JEST lekcją, więc słówko wchodzi do niej raz. Na średnim i trudnym zestaw
  -- układa `pick_level_exercises` (osiem słówek, po jednym zadaniu na słówko), a ta funkcja
  -- odpowiada tam na inne pytanie: ile zadań tego poziomu lekcja w ogóle ma — z tego bierze
  -- się kwadracik na ekranie kursu.
  union all
  select k.id from kandydaci k where p_level <> 1;
$fn$;

-- 4. Liczba etapów. Lekcja, która na poziomie łatwym ma i słówka, i zdania, dostaje co
-- najmniej dwa etapy: przy jednym nie byłoby dokąd przesunąć zdań, a cały sens tej zmiany
-- jest w tym, żeby pierwsze wejście było o słówkach. Zdania zostają tu tylko te bez słówka
-- (rozsypanki i luki wspólne dla lekcji) — przypisane do słówka przegrywają już w punkcie 3.

create or replace function public.lesson_needs_word_stage(p_lesson uuid)
returns boolean
language sql stable security definer set search_path = ''
as $fn$
  with zestaw as (
    select ex.type, ex.payload
      from public.exercises ex
     where ex.id in (select v.exercise_id
                       from public.lesson_exercises_at_level(p_lesson, 1::smallint) v)
  )
  select exists (select 1 from public.lessons l where l.id = p_lesson and l.kind = 'standard')
     and exists (select 1 from zestaw z where public.exercise_is_sentence(z.type, z.payload))
     -- Słówek musi starczyć na pół etapu. Przy lekcji na cztery zadania osobny etap na jedno
     -- zdanie byłby przerostem formy: dziecko klika „dalej" po trzech kafelkach.
     and (select count(*) from zestaw z where not public.exercise_is_sentence(z.type, z.payload))
         >= public.stage_size() / 2;
$fn$;

comment on function public.lesson_needs_word_stage(uuid) is
  'Czy poziom łatwy lekcji ma i słówka, i zdania — wtedy etapów musi być co najmniej dwa.';

create or replace function public.lesson_stage_count(p_lesson uuid, p_user uuid)
returns integer
language sql stable security definer set search_path = ''
as $fn$
  select greatest(
    ceil(public.lesson_exercise_count(p_lesson, p_user)::numeric / public.stage_size())::integer,
    case when public.lesson_needs_word_stage(p_lesson) then 2 else 1 end,
    1
  );
$fn$;

-- 5. Etap zadania. Ciało przepisane z `20261116100000_shuffle_exercise_order.sql` — dochodzi
-- grupa (słówko przed zdaniem) i dolna granica etapu dla zdań.

create or replace function public.exercise_stage(p_exercise uuid, p_lesson uuid)
returns integer
language sql stable security definer set search_path = ''
as $fn$
  with numbered as (
    select ex.id,
           case when public.exercise_is_sentence(ex.type, ex.payload) then 1 else 0 end as grp,
           row_number() over (
             order by case when public.exercise_is_sentence(ex.type, ex.payload) then 1 else 0 end,
                      public.exercise_order(ex.id),
                      ex.id
           ) as nr,
           count(*) over () as total
      from public.exercises ex
     where ex.lesson_id = p_lesson
       and ex.is_active
       and ex.id in (select v.exercise_id
                       from public.lesson_exercises_at_level(p_lesson, 1::smallint) v)
  ),
  z_etapami as (
    -- Ta sama liczba etapów co w `lesson_stage_count`, tylko bez ucznia: dla lekcji zwykłej
    -- zestaw poziomu łatwego i tak nie zależy od tego, kto się uczy.
    select n.*,
           greatest(
             ceil(n.total::numeric / public.stage_size())::integer,
             case when public.lesson_needs_word_stage(p_lesson) then 2 else 1 end,
             1
           ) as stages
      from numbered n
  )
  select greatest(
           (((z.nr - 1) * z.stages) / z.total + 1)::integer,
           -- Zdanie nigdy w pierwszym etapie — chyba że etap jest tylko jeden i nie ma dokąd
           -- go przesunąć.
           case when z.grp = 1 and z.stages > 1 then 2 else 1 end
         )
    from z_etapami z
   where z.id = p_exercise;
$fn$;

-- 6. Wydawanie zadań. Ciało przepisane w całości z `20261118100000_unit_practice.sql`; zmieniają
-- się dwa miejsca: kolejność poziomu łatwego (`grp`) i wyliczenie etapu.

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
  v_limit   integer;
begin
  if v_user is null then
    raise exception 'Trzeba być zalogowanym' using errcode = '42501';
  end if;
  if v_level < 1 or v_level > 3 then
    raise exception 'Poziom to 1, 2 albo 3' using errcode = '22023';
  end if;

  -- Administrator widzi też lekcję przed publikacją — to jego podgląd roboczy.
  select l.kind,
         case
           when l.kind = 'review' and l.review_scope_unit_id is not null then public.unit_practice_limit()
           when l.kind = 'review' then public.review_limit()
           when l.kind = 'test' then public.test_limit()
           else 1000000
         end
    into v_kind, v_limit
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
    left join public.pick_review_exercises(p_lesson, v_user) r on r.exercise_id = ex.id
    left join public.pick_test_exercises(p_lesson, v_user) t on t.exercise_id = ex.id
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

-- 7. Treść, która jest już w bazie: każde pojęcie dostaje wejście słówkowe. Hamulec zamiast
-- wyłączania wyzwalacza — wyłączenie bierze blokadę wyłączną na `exercises` i zatrzymuje
-- każdego, kto właśnie robi lekcję.
do $backfill$
declare
  v_lesson uuid;
begin
  perform set_config('lingomemo.skip_variants', 'on', true);

  for v_lesson in
    select distinct li.lesson_id from public.lesson_items li
  loop
    perform public.build_easy_variants(v_lesson);
  end loop;
end;
$backfill$;

-- 8. Nadania.

revoke execute on function public.exercise_is_sentence(public.exercise_type, jsonb) from anon, public;
revoke execute on function public.lesson_needs_word_stage(uuid) from anon, public;
revoke execute on function public.lesson_exercises_at_level(uuid, smallint) from anon, public;
revoke execute on function public.lesson_stage_count(uuid, uuid) from anon, public;
revoke execute on function public.build_easy_variants(uuid) from anon, public;
revoke execute on function public.exercise_stage(uuid, uuid) from anon, public;
revoke execute on function public.get_lesson_exercises(uuid, integer, smallint, boolean) from anon, public;
grant execute on function public.exercise_is_sentence(public.exercise_type, jsonb) to authenticated;
grant execute on function public.lesson_needs_word_stage(uuid) to authenticated;
grant execute on function public.lesson_exercises_at_level(uuid, smallint) to authenticated;
grant execute on function public.lesson_stage_count(uuid, uuid) to authenticated;
grant execute on function public.exercise_stage(uuid, uuid) to authenticated;
grant execute on function public.get_lesson_exercises(uuid, integer, smallint, boolean) to authenticated;
