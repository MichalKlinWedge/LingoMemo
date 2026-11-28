-- Pierwszy etap poziomu łatwego to same słówka.
--
-- Dziecko wchodzi w nową lekcję i ma najpierw poznać słowa, a dopiero potem użyć ich w zdaniu.
-- Sprawdzamy, że słówko oddaje swój jeden kafelek zadaniu słówkowemu, że zdania wychodzą
-- dopiero od drugiego etapu i że etap liczony osobno (`exercise_stage`) zgadza się z tym,
-- w którym zadanie naprawdę wyszło.

begin;
select plan(8);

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
    p_email, 'test-nie-do-logowania', now(), '{}'::jsonb,
    jsonb_build_object('display_name', split_part(p_email, '@', 1)), now(), now()
  );
  return v_id;
end;
$$;

create temporary table t_ids (name text primary key, id uuid);
insert into t_ids values ('admin', pg_temp.make_user('admin-etap1@test.local'));
insert into t_ids values ('uczen', pg_temp.make_user('uczen-etap1@test.local'));
insert into app_private.admin_users (user_id) values ((select id from t_ids where name = 'admin'));

create temporary table t_ctx as
with k as (
  insert into public.courses (slug, source_lang, target_lang, title, is_published)
  values ('test-etap1', 'pl', 'en', 'Kurs testowy', true) returning id
), d as (
  insert into public.units (course_id, slug, title, sort_order, is_published)
  select id, 'dzial', 'Dział', 1, true from k returning id, course_id
), l as (
  insert into public.lessons (unit_id, slug, title, sort_order, is_published)
  select id, 'lekcja', 'Lekcja', 1, true from d returning id
)
select (select course_id from d) as course_id, (select id from l) as lesson_id;

insert into public.enrollments (user_id, course_id)
select (select id from t_ids where name = 'uczen'), course_id from t_ctx;

grant select on t_ids, t_ctx to authenticated;

-- Dwanaście słówek działu. Zadania słówkowe dorobi do nich generator wariantów łatwych.
select set_config('role', 'authenticated', true),
       set_config('request.jwt.claims',
         (select json_build_object('sub', u.id, 'role', 'authenticated',
                 'app_metadata', coalesce(u.raw_app_meta_data, '{}'::jsonb))::text
            from auth.users u where u.id = (select id from t_ids where name = 'admin')), true);

select public.admin_add_word((select lesson_id from t_ctx), 'dom.book',   'książka',  'book');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.pen',    'długopis', 'pen');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.bag',    'plecak',   'bag');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.door',   'drzwi',    'door');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.window', 'okno',     'window');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.chair',  'krzesło',  'chair');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.table',  'stół',     'table');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.lamp',   'lampa',    'lamp');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.floor',  'podłoga',  'floor');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.wall',   'ściana',   'wall');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.key',    'klucz',    'key');
select public.admin_add_word((select lesson_id from t_ctx), 'dom.clock',  'zegar',    'clock');

reset role;

-- Osiem zdań z luką wspólnych dla lekcji (bez słówka): to one mają zejść z pierwszego etapu.
insert into public.exercises (lesson_id, type, sort_order, payload, points)
select (select lesson_id from t_ctx), 'fill_blank_choice', 200 + g.i,
       jsonb_build_object(
         'sentence', 'This is my {{blank}} number ' || g.i || '.',
         'options', jsonb_build_array('book', 'pen', 'bag'),
         'answer', 'book'
       ),
       10
  from generate_series(1, 8) as g(i);

-- Dziewiąte zdanie jest przypisane do słówka — ma przegrać z jego zadaniem słówkowym.
insert into public.exercises (lesson_id, type, sort_order, concept_id, payload, points)
select (select lesson_id from t_ctx), 'fill_blank_choice', 300,
       (select c.id from public.concepts c where c.key = 'dom.key'),
       jsonb_build_object(
         'sentence', 'Where is my {{blank}}?',
         'options', jsonb_build_array('key', 'pen', 'bag'),
         'answer', 'key'
       ),
       10;

-- Warianty dorabiają się wyzwalaczem więzowym, czyli przy zatwierdzeniu transakcji — a test
-- cały siedzi w jednej transakcji i nigdy nie commituje.
set constraints all immediate;

-- Wyzwalacz robi generatory raz na lekcję i na transakcję, a zdania z luką doszły po nim.
-- W aplikacji import jest jednym poleceniem, więc kolejność jest odwrotna; tu domykamy ją ręką.
select public.build_easy_variants((select lesson_id from t_ctx));

create temporary table t_poziom1 as
  select ex.id, ex.type, ex.concept_id,
         public.exercise_is_sentence(ex.type, ex.payload) as zdaniowe
    from public.exercises ex
   where ex.lesson_id = (select lesson_id from t_ctx)
     and ex.id in (select v.exercise_id
                     from public.lesson_exercises_at_level((select lesson_id from t_ctx), 1::smallint) v);
grant select on t_poziom1 to authenticated;

-- Ile dokładnie — zależy od wariantów, które dorobi baza (z każdej luki robi się jeszcze
-- wersja do wpisania, a ta bez słówka wraca na poziom łatwy ratunkiem). Ważne, że są.
select cmp_ok(
  (select count(*)::integer from t_poziom1 where zdaniowe),
  '>=',
  8,
  'zdania bez słówka zostają na poziomie łatwym');

select is(
  (select count(*)::integer from t_poziom1 p
    where p.concept_id = (select c.id from public.concepts c where c.key = 'dom.key')
      and p.zdaniowe),
  0,
  'zdanie przypisane do słówka przegrywa z zadaniem słówkowym tego słówka');

-- Każde pojęcie ma wejście słówkowe, choćby zdanie z luką już o nim było.
select is(
  (select count(*)::integer
     from public.lesson_items li
    where li.lesson_id = (select lesson_id from t_ctx)
      and not exists (
        select 1 from t_poziom1 p
         where p.concept_id = li.concept_id and not p.zdaniowe)),
  0,
  'każde pojęcie lekcji ma na poziomie łatwym zadanie słówkowe');

-- --- jako uczeń ---
select set_config('role', 'authenticated', true),
       set_config('request.jwt.claims',
         (select json_build_object('sub', u.id, 'role', 'authenticated',
                 'app_metadata', coalesce(u.raw_app_meta_data, '{}'::jsonb))::text
            from auth.users u where u.id = (select id from t_ids where name = 'uczen')), true);

select cmp_ok(
  public.lesson_stage_count((select lesson_id from t_ctx), (select id from t_ids where name = 'uczen')),
  '>=',
  2,
  'lekcja ze słówkami i zdaniami ma co najmniej dwa etapy');

create or replace function pg_temp.wydane()
returns table (etap integer, id uuid, typ public.exercise_type, zdaniowe boolean)
language sql stable as $$
  select g.etap, x.id, x.type, public.exercise_is_sentence(x.type, x.payload)
    from generate_series(
           1,
           public.lesson_stage_count((select lesson_id from t_ctx),
                                     (select id from t_ids where name = 'uczen'))
         ) as g(etap),
         lateral public.get_lesson_exercises((select lesson_id from t_ctx), g.etap) x;
$$;

select is(
  (select count(*)::integer from pg_temp.wydane() w where w.etap = 1 and w.zdaniowe),
  0,
  'w pierwszym etapie nie ma ani jednego zadania ze zdaniem');

select cmp_ok(
  (select count(*)::integer from pg_temp.wydane() w where w.etap = 1),
  '>=',
  8,
  'pierwszy etap nie skurczył się przy tym do kilku zadań');

select is(
  (select count(*)::integer from pg_temp.wydane() w),
  (select count(*)::integer from t_poziom1),
  'etapy razem wydają cały poziom łatwy — żadne zadanie nie wypadło');

select is(
  (select count(*)::integer from pg_temp.wydane() w
    where public.exercise_stage(w.id, (select lesson_id from t_ctx)) is distinct from w.etap),
  0,
  'etap liczony osobno zgadza się z etapem, w którym zadanie wyszło');

reset role;

select * from finish();
rollback;
