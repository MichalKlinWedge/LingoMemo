-- Jedna literówka w długim zdaniu jest zaliczana od razu, bez prośby o poprawkę.
--
-- Przy krótkiej odpowiedzi pomyłka o literę wraca jako „Prawie! Zajrzyj w litery i popraw"
-- i trzeba ją poprawić — tak ma zostać. Przy odpowiedzi od `typo_pass_length()` znaków
-- przepisywanie całego zdania bez błędu jest zadaniem na spostrzegawczość, nie na język,
-- więc jeden znak obok po prostu przechodzi (jako „prawie", z punktami).
--
-- Prośba o poprawkę przy długiej odpowiedzi zostaje dla dwóch znaków obok i dla przestawionych
-- wyrazów — a to znaczy, że stara luka („Sprawdź" drugi raz bez dotykania pola) się tu nie
-- otwiera: ta sama odpowiedź ma tę samą odległość i pod tolerancję nie wpada.

begin;
select plan(10);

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

-- Próg stoi w jednym miejscu i stąd bierze go reszta pliku.
select is(public.typo_pass_length(), 20, 'próg darowanej literówki to dwadzieścia znaków');

create temporary table t_ids (name text primary key, id uuid);
insert into t_ids values ('uczen', pg_temp.make_user('uczen-dlugie-zdanie@test.local'));

with c as (
  insert into public.courses (slug, source_lang, target_lang, title, is_published)
  values ('test-dlugie-zdanie', 'pl', 'en', 'Kurs testowy', true)
  returning id
), u as (
  insert into public.units (course_id, slug, title, sort_order, is_published)
  select id, 'dzial', 'Dział', 1, true from c returning id
)
insert into public.lessons (unit_id, slug, title, sort_order, is_published)
select id, 'lekcja', 'Lekcja', 1, true from u;

create temporary table t_lesson as
select l.id from public.lessons l
  join public.units un on un.id = l.unit_id
  join public.courses co on co.id = un.course_id
 where co.slug = 'test-dlugie-zdanie';

-- Zadania bez `concept_id`: sprawdzamy ocenę odpowiedzi, a nie harmonogram powtórek.
-- Klucz „I go to school every day" ma po normalizacji dwadzieścia cztery znaki, czyli jest
-- „długi"; „calendar" ma osiem, czyli krótki.
insert into public.exercises (lesson_id, type, sort_order, payload, points)
select id, 'translate_ab', 1,
       jsonb_build_object('prompt', 'Chodzę do szkoły codziennie',
         'accepted', jsonb_build_array('I go to school every day')), 15 from t_lesson;
insert into public.exercises (lesson_id, type, sort_order, payload, points)
select id, 'translate_ab', 2,
       jsonb_build_object('prompt', 'Chodzę do szkoły codziennie (drugie)',
         'accepted', jsonb_build_array('I go to school every day')), 15 from t_lesson;
insert into public.exercises (lesson_id, type, sort_order, payload, points)
select id, 'translate_ab', 3,
       jsonb_build_object('prompt', 'Chodzę do szkoły codziennie (trzecie)',
         'accepted', jsonb_build_array('I go to school every day')), 15 from t_lesson;
insert into public.exercises (lesson_id, type, sort_order, payload, points)
select id, 'translate_ab', 4,
       jsonb_build_object('prompt', 'kalendarz',
         'accepted', jsonb_build_array('calendar')), 10 from t_lesson;

create temporary table t_ex as
select e.sort_order, e.id from public.exercises e where e.lesson_id = (select id from t_lesson);

insert into public.enrollments (user_id, course_id)
select (select id from t_ids where name = 'uczen'), u.course_id
  from public.lessons l
  join public.units u on u.id = l.unit_id
 where l.id = (select id from t_lesson)
on conflict do nothing;

grant select on t_ids, t_lesson, t_ex to authenticated;

select set_config('role', 'authenticated', true),
       set_config('request.jwt.claims',
         (select json_build_object('sub', u.id, 'role', 'authenticated',
                 'app_metadata', coalesce(u.raw_app_meta_data, '{}'::jsonb))::text
            from auth.users u where u.id = (select id from t_ids where name = 'uczen')), true);

create temporary table t_sesja as
select public.start_lesson_session((select id from t_lesson), 'dlugie-zdanie-1') as id;
grant select on t_sesja to authenticated;

create temporary table t_r (step text primary key, v jsonb);
grant select, insert on t_r to authenticated;

create or replace function pg_temp.ex(p_order integer) returns uuid
language sql stable as $$ select id from t_ex where sort_order = p_order $$;

-- 1. Jeden znak obok w długim zdaniu: brakuje „e" w „every".
insert into t_r values ('jeden', public.submit_attempt(
  (select id from t_sesja), pg_temp.ex(1),
  jsonb_build_object('text', 'I go to school evry day'), 9000, false));

select is((select (v ->> 'retry')::boolean from t_r where step = 'jeden'), false,
          'długie zdanie z jednym znakiem obok nie wraca do poprawki');
select is((select (v ->> 'correct')::boolean from t_r where step = 'jeden'), true,
          'długie zdanie z jednym znakiem obok jest zaliczone');
select is((select (v ->> 'nearMiss')::boolean from t_r where step = 'jeden'), true,
          'zaliczenie jest odnotowane jako „prawie"');
select is((select (v ->> 'points')::integer from t_r where step = 'jeden'), 15,
          'zaliczone zdanie płaci punkty');

-- 2. Dwa znaki obok w tym samym zdaniu: prośba o poprawkę zostaje.
insert into t_r values ('dwa', public.submit_attempt(
  (select id from t_sesja), pg_temp.ex(2),
  jsonb_build_object('text', 'I go to schol evry day'), 9000, false));

select is((select (v ->> 'retry')::boolean from t_r where step = 'dwa'), true,
          'dwa znaki obok w długim zdaniu dalej dostają poprawkę');

-- 3. Ta sama odpowiedź wysłana drugi raz nie przechodzi — luka „Sprawdź jeszcze raz" zamknięta.
insert into t_r values ('dwa-drugi-raz', public.submit_attempt(
  (select id from t_sesja), pg_temp.ex(2),
  jsonb_build_object('text', 'I go to schol evry day'), 9000, false));

select is((select (v ->> 'correct')::boolean from t_r where step = 'dwa-drugi-raz'), false,
          'ta sama odpowiedź wysłana po prośbie o poprawkę nie jest zaliczana');

-- 4. Ale poprawione do jednego znaku obok już tak: przy długim zdaniu tolerancja działa
-- też po „Prawie!".
insert into t_r values ('poprawione-prawie', public.submit_attempt(
  (select id from t_sesja), pg_temp.ex(3),
  jsonb_build_object('text', 'I go to schol evry day'), 9000, false));
insert into t_r values ('poprawione-jeden', public.submit_attempt(
  (select id from t_sesja), pg_temp.ex(3),
  jsonb_build_object('text', 'I go to school evry day'), 9000, false));

select is((select (v ->> 'retry')::boolean from t_r where step = 'poprawione-prawie'), true,
          'pierwsze podejście do trzeciego zdania to prośba o poprawkę');
select is((select (v ->> 'correct')::boolean from t_r where step = 'poprawione-jeden'), true,
          'po poprawce jeden znak obok w długim zdaniu jest zaliczany');

-- 5. Krótka odpowiedź bez zmian: jedna litera obok wraca do poprawki.
insert into t_r values ('krotkie', public.submit_attempt(
  (select id from t_sesja), pg_temp.ex(4),
  jsonb_build_object('text', 'calendal'), 4000, false));

select is((select (v ->> 'retry')::boolean from t_r where step = 'krotkie'), true,
          'krótkie słowo z literówką dalej dostaje prośbę o poprawkę');

reset role;

select * from finish();
rollback;
