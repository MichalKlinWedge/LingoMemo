-- Lekcje bez internetu: kto dostaje paczkę z kluczami i co baza robi z odpowiedziami z telefonu.
--
-- Najważniejsze jest to, czego dziecko nie zobaczy na ekranie: data odpowiedzi, seria dni i terminy
-- powtórek. Wczorajsza nauka zapisana jako dzisiejsza psuje je po cichu.

begin;
select plan(53);

create or replace function pg_temp.make_user(p_email text) returns uuid
language plpgsql as $$
declare
  v_id uuid := gen_random_uuid();
begin
  insert into auth.users (
    id, instance_id, aud, role, email, encrypted_password,
    email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
  )
  values (
    v_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
    p_email, 'test-nie-do-logowania',
    now(), '{}'::jsonb, jsonb_build_object('display_name', split_part(p_email, '@', 1)), now(), now()
  );
  return v_id;
end;
$$;

create temporary table t_user as
  select pg_temp.make_user('zosia-offline@test.local') as id,
         pg_temp.make_user('obcy-offline@test.local') as stranger;
create temporary table t_lesson (first uuid, second uuid, later uuid, concept uuid, test uuid, review uuid, hard uuid);

do $setup$
declare
  v_course  uuid;
  v_unit    uuid;
  v_first   uuid;
  v_second  uuid;
  v_later   uuid;
  v_concept uuid;
  v_test    uuid;
  v_hard    uuid;
begin
  perform set_config('lingomemo.skip_variants', 'on', true);
  select c.id into v_course from public.courses c where c.slug = 'pl-en-starter';
  -- Lekcja z działu, który przez test działu poniżej będzie zamknięty.
  select l.id into v_later
    from public.lessons l join public.units u on u.id = l.unit_id
   where u.course_id = v_course and l.kind = 'standard' and l.is_published
   order by u.sort_order desc limit 1;

  insert into public.units (course_id, slug, title, sort_order, is_published)
  values (v_course, 'offline-test', 'Offline', 0, true) returning id into v_unit;
  insert into public.lessons (unit_id, slug, title, kind, sort_order, is_published, xp_reward)
  values (v_unit, 'pierwsza', 'Pierwsza', 'standard', 1, true, 50) returning id into v_first;
  insert into public.lessons (unit_id, slug, title, kind, sort_order, is_published, xp_reward, prerequisite_lesson_id)
  values (v_unit, 'druga', 'Druga', 'standard', 2, true, 50, v_first) returning id into v_second;
  insert into public.lessons (unit_id, slug, title, kind, sort_order, is_published, review_scope_unit_id)
  values (v_unit, 'sprawdzian', 'Test działu', 'test', 3, true, v_unit) returning id into v_test;

  insert into public.concepts (course_id, key) values (v_course, 'offline-slowo') returning id into v_concept;

  -- Dwadzieścia zadań to dwa etapy po dziesięć. Druga lekcja jest krótka: jeden etap.
  insert into public.exercises (lesson_id, type, sort_order, payload, points)
  select v_first, 'translate_ba', g,
         jsonb_build_object('prompt', 'word' || g, 'accepted', jsonb_build_array('slowo' || g)), 10
    from generate_series(1, 20) g;
  insert into public.exercises (lesson_id, type, sort_order, payload, points, concept_id)
  select v_second, 'translate_ba', g,
         jsonb_build_object('prompt', 'next' || g, 'accepted', jsonb_build_array('nastepne' || g)), 10,
         case when g = 1 then v_concept end
    from generate_series(1, 4) g;

  -- Lekcja z poziomem trudnym: dwanaście zadań, czyli więcej niż jedno wejście. Osobna, bo słówko
  -- bez łatwego zadania pożycza na poziom łatwy trudniejsze i zmieniłoby liczbę etapów pierwszej.
  insert into public.lessons (unit_id, slug, title, kind, sort_order, is_published, xp_reward, prerequisite_lesson_id)
  values (v_unit, 'trzecia', 'Trzecia', 'standard', 4, true, 50, v_second) returning id into v_hard;
  insert into public.exercises (lesson_id, type, sort_order, payload, points, level)
  select v_hard, 'translate_ba', g,
         jsonb_build_object('prompt', 'hard' || g, 'accepted', jsonb_build_array('trudne' || g)), 10, 3
    from generate_series(1, 12) g;
  insert into public.lesson_items (lesson_id, concept_id, sort_order) values (v_second, v_concept, 1);

  insert into t_lesson values (v_first, v_second, v_later, v_concept, v_test, public.review_gate_lesson(v_course), v_hard);
  insert into public.enrollments (user_id, course_id) select id, v_course from t_user on conflict do nothing;
end;
$setup$;

create temporary table t_pack (name text primary key, pack jsonb);
create temporary table t_sync (name text primary key, result jsonb);

-- Odpowiedzi na cały etap: co minutę jedna, od podanej chwili. `p_wrong` pierwszych jest złych.
create or replace function pg_temp.answers(p_pack text, p_stage integer, p_from timestamptz, p_wrong integer default 0)
returns jsonb language sql as $$
  select jsonb_agg(jsonb_build_object(
           'exerciseId', e.value ->> 'id',
           'answer', jsonb_build_object('text', case when e.nr <= p_wrong then 'qqqqqqqqqq' else e.value -> 'key' -> 'expected' ->> 0 end),
           'responseMs', 2500.4,
           'at', p_from + e.nr * interval '1 minute',
           'retry', false
         ) order by e.nr)
    from t_pack p,
         jsonb_array_elements(p.pack -> 'stages' -> (p_stage - 1) -> 'exercises') with ordinality e(value, nr)
   where p.name = p_pack;
$$;

grant select on t_user, t_lesson to authenticated;
grant select, insert on t_pack, t_sync to authenticated;

-- --- paczka ---
select set_config('role', 'authenticated', true),
       set_config('request.jwt.claims',
         (select json_build_object('sub', id, 'role', 'authenticated', 'app_metadata', '{}'::jsonb)::text from t_user), true);

insert into t_pack select 'first', public.get_offline_pack(first) from t_lesson;
insert into t_pack select 'second', public.get_offline_pack(second) from t_lesson;

select is(
  (select jsonb_array_length(pack -> 'stages') from t_pack where name = 'first'), 2,
  'paczka ma wszystkie etapy lekcji'
);
select is(
  (select count(distinct e ->> 'id')::integer
     from t_pack, jsonb_array_elements(pack -> 'stages') s, jsonb_array_elements(s -> 'exercises') e
    where name = 'first'), 20,
  'i każde zadanie dokładnie raz'
);
select is_empty(
  $$ select e from t_pack, jsonb_array_elements(pack -> 'stages') s, jsonb_array_elements(s -> 'exercises') e
      where (e -> 'payload') ?| array['accepted', 'answer', 'solution'] $$,
  'treść zadania jest ta sama co z siecią, klucz leży osobno'
);
select is(
  (select e -> 'key' -> 'expected' ->> 0
     from t_pack, jsonb_array_elements(pack -> 'stages') s, jsonb_array_elements(s -> 'exercises') e
    where name = 'first' and e -> 'payload' ->> 'prompt' = 'word7'), 'slowo7',
  'klucz należy do swojego zadania'
);
select ok(
  (select pack ->> 'packId' is not null from t_pack where name = 'second'),
  'lekcję czekającą na poprzednią też da się zabrać w podróż'
);
select ok(
  not public.is_lesson_unlocked((select later from t_lesson), (select id from t_user)),
  'dział dalej jest zamknięty, dopóki jest sieć'
);
insert into t_pack select 'later', public.get_offline_pack(later) from t_lesson;
insert into t_pack select 'hard', public.get_offline_pack(hard) from t_lesson;
insert into t_pack select 'test', public.get_offline_pack(test) from t_lesson;
select ok(
  (select pack ->> 'packId' is not null from t_pack where name = 'later'),
  'a jego lekcję i tak da się zabrać w podróż'
);
select is(
  (select jsonb_array_length(l -> 'exercises') from t_pack, jsonb_array_elements(pack -> 'levels') l
    where name = 'hard' and l ->> 'level' = '3'), 12,
  'poziom trudny jedzie całą pulą, nie wylosowaną ósemką'
);
select is_empty(
  $$ select e from t_pack, jsonb_array_elements(pack -> 'levels') s, jsonb_array_elements(s -> 'exercises') e
      where (e -> 'payload') ?| array['accepted', 'answer', 'solution'] or e -> 'key' -> 'shown' = 'null' $$,
  'też z kluczem osobno od treści'
);
select is(
  (select pack #>> '{stages,0,exercises,0,key,expected,0}' from t_pack where name = 'test'), 'nastepne1',
  'test działu ma zadania ze swojego działu'
);
select is(
  (select pack -> 'levels' from t_pack where name = 'test'), '[]'::jsonb, 'i nie ma poziomów'
);
select throws_ok(
  $$ select public.get_offline_pack(review) from t_lesson $$, '22023', 'Ta lekcja nie ma jeszcze żadnych zadań',
  'powtórki bez zaległych słówek nie ma z czego złożyć'
);
select throws_ok(
  $$ insert into public.offline_packs (user_id, lesson_id, stage_exercises) select u.id, l.first, '{}' from t_user u, t_lesson l $$,
  '42501', null, 'uczeń nie wystawi sobie paczki sam'
);
select throws_ok(
  $$ select public.bump_streak(stranger, current_date, true) from t_user $$,
  '42501', null, 'ani nie ruszy cudzej serii dni'
);
select throws_ok(
  $$ select app_private.offline_key('translate_ba', '{"accepted":["x"]}', null) $$,
  '42501', null, 'klucze wydaje tylko paczka'
);

-- --- cudza paczka ---
select set_config('request.jwt.claims',
  (select json_build_object('sub', stranger, 'role', 'authenticated', 'app_metadata', '{}'::jsonb)::text from t_user), true);
select is(
  (select public.sync_offline_session((pack ->> 'packId')::uuid, 'obcy', 1, now(), now(), now(), '[]') ->> 'status'
     from t_pack where name = 'first'), 'dropped',
  'cudza paczka nic nie znaczy'
);
select is((select count(*)::integer from public.offline_packs), 0, 'i nie widać jej w tabeli');

-- --- nauka sprzed dwóch dni ---
select set_config('role', 'postgres', true);
delete from public.enrollments e using t_user u where e.user_id = u.stranger;
update public.offline_packs set issued_at = now() - interval '5 days';
select set_config('role', 'authenticated', true);
select throws_ok(
  $$ select public.get_offline_pack(first) from t_lesson $$, '42501', null,
  'kurs bez zapisu nie wydaje paczki'
);
select set_config('request.jwt.claims',
  (select json_build_object('sub', id, 'role', 'authenticated', 'app_metadata', '{}'::jsonb)::text from t_user), true);

insert into t_sync
select 'first-1', public.sync_offline_session(
  (pack ->> 'packId')::uuid, 'klucz-1', 1, now() - interval '2 days', now() - interval '2 days' + interval '15 minutes', now(),
  pg_temp.answers('first', 1, now() - interval '2 days', 1))
from t_pack where name = 'first';

select is(
  (select result -> 'summary' -> 'stars' from t_sync where name = 'first-1'), '2'::jsonb,
  'dziewięć dobrych na dziesięć to dwie gwiazdki — liczy baza'
);
select is(
  (select array[min(a.created_at), max(a.created_at)] from public.attempts a join public.lesson_sessions s on s.id = a.session_id
    where s.idempotency_key = 'klucz-1'),
  array[now() - interval '2 days' + interval '1 minute', now() - interval '2 days' + interval '10 minutes'],
  'odpowiedzi mają czas, w którym padły'
);
select is(
  (select finished_at - started_at from public.lesson_sessions where idempotency_key = 'klucz-1'), interval '15 minutes',
  'a sesja tyle trwała, ile trwała'
);
select is(
  (select max(created_at) from public.points_ledger where reason = 'lesson_completed'), now() - interval '2 days' + interval '15 minutes',
  'punkty też są z tamtego dnia'
);
select is(
  (select last_active_on from public.user_stats where user_id = (select id from t_user)),
  ((now() - interval '2 days' + interval '15 minutes') at time zone 'Europe/Warsaw')::date,
  'dzień nauki to dzień nauki, nie dzień wysyłki'
);
select is(public.learning_now(), now(), 'po synchronizacji zegar wraca do teraz');

-- --- poziom trudny i test działu, których z siecią jeszcze by nie otworzył ---
select ok(
  not public.is_level_unlocked((select hard from t_lesson), (select id from t_user), 3::smallint)
    and not public.is_lesson_unlocked((select test from t_lesson), (select id from t_user)),
  'poziom trudny i test są z siecią zamknięte'
);
insert into t_sync
select 'hard', public.sync_offline_session(
  (pack ->> 'packId')::uuid, 'klucz-trudny', 1, now() - interval '40 hours', now() - interval '39 hours', now(),
  (select jsonb_agg(jsonb_build_object(
            'exerciseId', e.value ->> 'id', 'answer', jsonb_build_object('text', e.value -> 'key' -> 'expected' ->> 0),
            'at', now() - interval '40 hours', 'retry', false))
     from jsonb_array_elements(pack -> 'levels') l, jsonb_array_elements(l -> 'exercises') with ordinality e(value, nr)
    where l ->> 'level' = '3' and e.nr <= 8),
  3::smallint)
from t_pack where name = 'hard';
select is(
  (select array[result #>> '{summary,level}', result #>> '{summary,total}', result #>> '{summary,stars}'] from t_sync where name = 'hard'),
  array['3', '8', '3'], 'osiem zadań z puli zalicza poziom trudny'
);
select is(
  (select status::text from public.lesson_level_progress where lesson_id = (select hard from t_lesson) and level = 3), 'completed',
  'i zapisuje się jako poziom, nie jako etap'
);
select throws_ok(
  $$ select public.sync_offline_session((pack ->> 'packId')::uuid, 'klucz-zly', 1, now(), now(), now(), '[]', 3::smallint)
       from t_pack where name = 'test' $$, '22023', null, 'poziomu, którego w paczce nie ma, nie przyjmie'
);
insert into t_sync
select 'test', public.sync_offline_session(
  (pack ->> 'packId')::uuid, 'klucz-test', 1, now() - interval '38 hours', now() - interval '37 hours', now(),
  pg_temp.answers('test', 1, now() - interval '38 hours'))
from t_pack where name = 'test';
select is(
  (select status::text from public.lesson_progress where lesson_id = (select test from t_lesson)), 'completed',
  'test zdany w podróży jest zdany'
);
-- --- druga wysyłka tej samej sesji ---
insert into t_sync
select 'first-1b', public.sync_offline_session(
  (pack ->> 'packId')::uuid, 'klucz-1', 1, now() - interval '2 days', now(), now(), pg_temp.answers('first', 1, now()))
from t_pack where name = 'first';
select is(
  (select count(*)::integer from public.attempts a join public.lesson_sessions s on s.id = a.session_id
    where s.idempotency_key = 'klucz-1'), 10,
  'ponowna wysyłka nie dopisuje odpowiedzi'
);
select is(
  (select result -> 'summary' -> 'stars' from t_sync where name = 'first-1b'), '2'::jsonb,
  'i oddaje ten sam wynik'
);

-- --- zegar telefonu spieszy się o dobę ---
select lives_ok(
  $$ select public.sync_offline_session(
       (pack ->> 'packId')::uuid, 'klucz-2', 1, now() + interval '23 hours', null, now() + interval '1 day',
       jsonb_build_array(pg_temp.answers('first', 1, now() + interval '23 hours') -> 0))
       from t_pack where name = 'first' $$,
  'lekcja przerwana w połowie też się zapisuje'
);
select is(
  (select array[started_at, finished_at] from public.lesson_sessions where idempotency_key = 'klucz-2'),
  array[now() - interval '1 hour', null],
  'z czasem poprawionym o przesunięcie zegara i bez zamykania etapu'
);

-- --- zadanie wyłączone po pobraniu ---
select set_config('role', 'postgres', true);
update public.exercises set is_active = false
 where id = (select (pack #>> '{stages,1,exercises,0,id}')::uuid from t_pack where name = 'first');
select set_config('role', 'authenticated', true);
insert into t_sync
select 'first-2', public.sync_offline_session(
  (pack ->> 'packId')::uuid, 'klucz-3', 2, now() - interval '30 hours', now() - interval '29 hours', now(),
  pg_temp.answers('first', 2, now() - interval '30 hours'))
from t_pack where name = 'first';
select is(
  (select result -> 'summary' -> 'total' from t_sync where name = 'first-2'), '9'::jsonb,
  'zadanie wyłączone po pobraniu nie blokuje reszty'
);
select is(
  (select status::text from public.lesson_progress where lesson_id = (select first from t_lesson)), 'completed',
  'komplet etapów zalicza lekcję tak samo jak z siecią'
);

-- --- kolejność wysyłki odwrotna do kolejności nauki ---
--
-- Dziś lekcja z siecią, potem dojeżdża odpowiedź na to samo słówko sprzed trzech dni.
do $web$
declare
  v_session uuid;
begin
  v_session := public.start_lesson_session((select second from t_lesson), 'web');
  perform public.submit_attempt(v_session, (e ->> 'id')::uuid, jsonb_build_object('text', e -> 'key' -> 'expected' ->> 0))
    from t_pack, jsonb_array_elements(pack -> 'stages' -> 0 -> 'exercises') e where name = 'second';
  perform public.finish_lesson_session(v_session);
end;
$web$;

create temporary table t_before as
  select due_on, reps, last_reviewed_at from public.srs_state where concept_id = (select concept from t_lesson);
grant select on t_before to authenticated;

select is(
  (select streak_days from public.user_stats where user_id = (select id from t_user)), 3,
  'przedwczoraj, wczoraj i dziś to trzy dni z rzędu'
) where extract(hour from now() at time zone 'Europe/Warsaw') between 6 and 22
union all
select pass('seria dni: pomijane w nocy, gdy „wczoraj” testu wypada w innym dniu')
 where extract(hour from now() at time zone 'Europe/Warsaw') not between 6 and 22;

insert into t_sync
select 'second', public.sync_offline_session(
  (pack ->> 'packId')::uuid, 'klucz-4', 1, now() - interval '3 days', now() - interval '3 days' + interval '10 minutes', now(),
  pg_temp.answers('second', 1, now() - interval '3 days'))
from t_pack where name = 'second';

select is(
  (select last_active_on from public.user_stats where user_id = (select id from t_user)), (now() at time zone 'Europe/Warsaw')::date,
  'spóźniona lekcja nie cofa ostatniego dnia nauki'
);
select cmp_ok(
  (select streak_days from public.user_stats where user_id = (select id from t_user)), '>=', 3,
  'ani nie zeruje serii'
);
select is(
  (select last_reviewed_at from public.srs_state where concept_id = (select concept from t_lesson)),
  (select last_reviewed_at from t_before),
  'stan powtórek nie cofa się w czasie'
);
select is(
  (select reps from public.srs_state where concept_id = (select concept from t_lesson)),
  (select reps + 1 from t_before),
  'ale odpowiedź się liczy'
);

-- --- test powtórkowy kursu: słówka zaległe w chwili pobrania ---
select set_config('role', 'postgres', true);
update public.srs_state set due_on = current_date where concept_id = (select concept from t_lesson);
select set_config('role', 'authenticated', true);
insert into t_pack select 'review', public.get_offline_pack(review) from t_lesson;
select is(
  (select pack #>> '{stages,0,exercises,0,concept_id}' from t_pack where name = 'review'), (select concept::text from t_lesson),
  'test powtórkowy jedzie z zaległym słówkiem'
);
insert into t_sync
select 'review', public.sync_offline_session(
  (pack ->> 'packId')::uuid, 'klucz-powtorka', 1, now(), now(), now(), pg_temp.answers('review', 1, now()))
from t_pack where name = 'review';
select is(
  (select result ->> 'status' from t_sync where name = 'review'), 'saved', 'i zrobiony bez sieci się zapisuje'
);

-- --- paczka upoważnia także wtedy, gdy zamek zdążył się zmienić ---
select set_config('role', 'postgres', true);
delete from public.lesson_progress where user_id = (select id from t_user);
select set_config('role', 'authenticated', true);
select ok(
  not public.is_lesson_unlocked((select second from t_lesson), (select id from t_user)),
  'druga lekcja jest znowu zamknięta'
);
select is(
  (select public.sync_offline_session(
     (pack ->> 'packId')::uuid, 'klucz-5', 1, now() - interval '1 hour', now(), now(), pg_temp.answers('second', 1, now() - interval '1 hour')
   ) #>> '{summary,lessonPassed}' from t_pack where name = 'second'), 'true',
  'a zrobiona w podróży i tak się zapisuje'
);

-- --- nieaktualne paczki ---
--
-- Cały test to jedna transakcja, więc `now()` stoi w miejscu: „po pobraniu” robimy, cofając chwilę
-- wydania paczki.
select set_config('role', 'postgres', true);
update public.exercises set is_active = true;
-- Generatory zadań są odroczone do końca transakcji, a z nimi w kolejce tabeli nie da się zmienić.
set constraints all immediate;
alter table public.exercises disable trigger exercises_z_touch;
update public.exercises set changed_at = '-infinity';
alter table public.exercises enable trigger exercises_z_touch;
update public.offline_packs set issued_at = now() - interval '1 hour';
select set_config('role', 'authenticated', true);

create or replace function pg_temp.stale() returns text[] language sql as $$
  select coalesce(array_agg(p.name order by p.name), '{}')
    from t_pack p
   where p.name in ('first', 'second', 'hard', 'test')
     and (p.pack ->> 'lessonId')::uuid in (
       select public.stale_offline_packs((select array_agg((pack ->> 'packId')::uuid) from t_pack)));
$$;

select is(pg_temp.stale(), '{}'::text[], 'bez zmian w treści nie ma czego odświeżać');

select set_config('role', 'postgres', true);
update public.exercises set payload = payload where lesson_id = (select first from t_lesson);
select set_config('role', 'authenticated', true);
select is(pg_temp.stale(), '{}'::text[], 'zapis bez zmiany treści to nie zmiana');

select set_config('role', 'postgres', true);
update public.exercises set payload = jsonb_set(payload, '{prompt}', '"poprawione"')
 where lesson_id = (select first from t_lesson) and sort_order = 1;
select set_config('role', 'authenticated', true);
select ok('first' = any (pg_temp.stale()), 'poprawka zadania z panelu, z tym samym identyfikatorem');
select ok(not 'second' = any (pg_temp.stale()), 'nie rusza sąsiedniej lekcji');

select set_config('role', 'postgres', true);
insert into public.exercises (lesson_id, type, sort_order, payload, points, level)
select hard, 'translate_ba', 99, '{"prompt": "nowe", "accepted": ["nowe"]}', 10, 3 from t_lesson;
select set_config('role', 'authenticated', true);
select ok('hard' = any (pg_temp.stale()), 'zadanie dołożone po pobraniu');

-- Tak działa import: kasuje zadania i wstawia nowe. Test działu brał je z drugiej lekcji.
select set_config('role', 'postgres', true);
delete from public.exercises where lesson_id = (select second from t_lesson);
select set_config('role', 'authenticated', true);
select ok(pg_temp.stale() @> array['second', 'test'], 'zadania wymienione importem, razem z testem działu');

insert into t_pack select 'first-new', public.get_offline_pack(first) from t_lesson;
select is_empty(
  $$ select public.stale_offline_packs(array[(pack ->> 'packId')::uuid]) from t_pack where name = 'first-new' $$,
  'lekcja pobrana od nowa jest aktualna'
);

select set_config('request.jwt.claims',
  (select json_build_object('sub', stranger, 'role', 'authenticated', 'app_metadata', '{}'::jsonb)::text from t_user), true);
select is(pg_temp.stale(), '{}'::text[], 'o cudzych paczkach nic nie mówi');
select set_config('role', 'anon', true);
select throws_ok(
  $$ select public.stale_offline_packs('{}') $$, '42501', null, 'a niezalogowanemu nie odpowiada'
);
select set_config('role', 'postgres', true);

select * from finish();
rollback;
