-- Wypadanie słówka z powtórek na stałe.
--
-- FSRS zakłada powroty bez końca: każde słówko dostaje kolejny termin, choćby za pięć lat.
-- Przy kilkuset słówkach robi z tego kolejkę, której dziecko nie ma jak obsłużyć, więc słowo
-- z terminem od kwartału wzwyż wypada z obiegu — dostaje datę sto lat naprzód i przestaje się
-- liczyć do zaległych. Stan FSRS zostaje nietknięty, żeby dało się to kiedyś cofnąć.
--
-- Test pilnuje obu stron tej reguły: że świeże słówko po jednym trafieniu JESZCZE nie wypada,
-- i że mocne wypada — bo pomyłka w progu kasowałaby albo wszystko, albo nic.

begin;
select plan(5);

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

create temporary table t_ids as select pg_temp.make_user('uczen-absolwent@test.local') as uczen;

with k as (
  insert into public.courses (slug, source_lang, target_lang, title, is_published)
  values ('test-absolwent', 'pl', 'en', 'Kurs testowy', true) returning id
), d as (
  insert into public.units (course_id, slug, title, sort_order, is_published)
  select id, 'dzial', 'Dział', 1, true from k returning id, course_id
), l as (
  insert into public.lessons (unit_id, slug, title, sort_order, is_published)
  select id, 'lekcja', 'Lekcja', 1, true from d returning id
), p as (
  insert into public.concepts (course_id, key)
  select (select id from k), 'absolwent.1' returning id
), i as (
  insert into public.lesson_items (lesson_id, concept_id, sort_order)
  select (select id from l), (select id from p), 1 returning lesson_id
)
select (select id from k) as kurs, (select id from l) as lekcja, (select id from p) as slowko
  into temporary t_ctx;

-- Zadanie dla tego słówka: bez niego `course_due_words` i tak go nie policzy.
insert into public.exercises (lesson_id, type, sort_order, concept_id, payload, points)
select lekcja, 'translate_ba', 1, slowko,
       jsonb_build_object('prompt', 'dog', 'accepted', jsonb_build_array('pies')), 10
  from t_ctx;

insert into public.enrollments (user_id, course_id) select uczen, kurs from t_ids, t_ctx;

-- 1. Próg.
select is(public.srs_graduate_days(), 90, 'słówko wypada z powtórek od kwartału');

-- 2. Pierwsze w życiu trafienie: słówko zostaje w obiegu.
select public.srs_apply(
  (select uczen from t_ids), (select slowko from t_ctx), (select kurs from t_ctx), 4::smallint);

select cmp_ok(
  (select due_on from public.srs_state where user_id = (select uczen from t_ids)),
  '<',
  current_date + public.srs_graduate_days(),
  'pierwsze trafienie jeszcze nie wyrzuca słówka z obiegu'
);

-- 3. Słówko mocne: stabilność z wieloletniej historii, trafienie po tygodniu.
update public.srs_state set stability = 400, difficulty = 4, last_reviewed_at = now() - interval '7 days'
 where user_id = (select uczen from t_ids);

select public.srs_apply(
  (select uczen from t_ids), (select slowko from t_ctx), (select kurs from t_ctx), 4::smallint);

select cmp_ok(
  (select due_on from public.srs_state where user_id = (select uczen from t_ids)),
  '>',
  current_date + 3650,
  'mocne słówko wypada z obiegu — termin idzie dziesięciolecia naprzód'
);

-- 4. I nie liczy się już jako zaległe.
select is(
  public.course_due_words((select kurs from t_ctx), (select uczen from t_ids)),
  0,
  'słówko poza obiegiem nie podbija licznika zaległych'
);

-- 5. Stan FSRS zostaje, żeby dało się tę decyzję kiedyś cofnąć.
select cmp_ok(
  (select stability from public.srs_state where user_id = (select uczen from t_ids)),
  '>',
  400::double precision,
  'stabilność zostaje zapisana, wypadnięcie z obiegu jej nie kasuje'
);

select * from finish();
rollback;
