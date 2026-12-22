-- Dowolna kolejność lekcji w dziale: co prawo otwiera, czego nie rusza i kto je nadaje.
--
-- Najważniejsza jest druga część: prawo zastępuje wyłącznie warunek wstępny lekcji, więc następny
-- dział dalej otwiera tylko zdany test, a test dalej czeka na komplet lekcji.

begin;
select plan(18);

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

/** Claim składamy PRZED zmianą roli: `auth.users` jest niedostępne dla `authenticated`. */
create or replace function pg_temp.jako(p_user uuid) returns void
language plpgsql as $$
declare
  v_claims text;
begin
  select json_build_object('sub', u.id, 'role', 'authenticated',
         'app_metadata', coalesce(u.raw_app_meta_data, '{}'::jsonb))::text
    into v_claims
    from auth.users u where u.id = p_user;

  perform set_config('request.jwt.claims', v_claims, true);
  perform set_config('role', 'authenticated', true);
end;
$$;

create temporary table t_ids (name text primary key, id uuid);
insert into t_ids values ('uczen', pg_temp.make_user('uczen-kolejnosc@test.local'));
insert into t_ids values ('inny',  pg_temp.make_user('inny-kolejnosc@test.local'));
insert into t_ids values ('admin', pg_temp.make_user('admin-kolejnosc@test.local'));
insert into app_private.admin_users (user_id) values ((select id from t_ids where name = 'admin'));

-- Pierwszy dział: trzy lekcje w łańcuchu i test. Drugi: dwie lekcje w łańcuchu.
create temporary table t_ctx as
with k as (
  insert into public.courses (slug, source_lang, target_lang, title, is_published)
  values ('test-kolejnosci', 'pl', 'en', 'Kurs testowy', true) returning id
), d1 as (
  insert into public.units (course_id, slug, title, sort_order, is_published)
  select id, 'dzial-1', 'Dział 1', 1, true from k returning id, course_id
), d2 as (
  insert into public.units (course_id, slug, title, sort_order, is_published)
  select id, 'dzial-2', 'Dział 2', 2, true from k returning id
), l1 as (
  insert into public.lessons (unit_id, slug, title, sort_order, is_published)
  select id, 'lekcja-1', 'Lekcja 1', 1, true from d1 returning id
), l2 as (
  insert into public.lessons (unit_id, slug, title, sort_order, is_published, prerequisite_lesson_id)
  select d1.id, 'lekcja-2', 'Lekcja 2', 2, true, l1.id from d1, l1 returning id
), l3 as (
  insert into public.lessons (unit_id, slug, title, sort_order, is_published, prerequisite_lesson_id)
  select d1.id, 'lekcja-3', 'Lekcja 3', 3, true, l2.id from d1, l2 returning id
), t1 as (
  insert into public.lessons (unit_id, slug, title, sort_order, is_published, kind)
  select id, 'test-dzialu', 'Test działu', 100, true, 'test' from d1 returning id
), m1 as (
  insert into public.lessons (unit_id, slug, title, sort_order, is_published, prerequisite_lesson_id)
  select d2.id, 'dalsza-1', 'Dalsza 1', 1, true, l3.id from d2, l3 returning id
), m2 as (
  insert into public.lessons (unit_id, slug, title, sort_order, is_published, prerequisite_lesson_id)
  select d2.id, 'dalsza-2', 'Dalsza 2', 2, true, m1.id from d2, m1 returning id
)
select (select course_id from d1) as course_id,
       (select id from d2) as dzial_2,
       (select id from l1) as l1, (select id from l2) as l2, (select id from l3) as l3,
       (select id from t1) as test_1, (select id from m2) as m2,
       (select id from t_ids where name = 'uczen') as uczen,
       (select id from t_ids where name = 'inny') as inny;

insert into public.enrollments (user_id, course_id)
select u.id, c.course_id from t_ids u, t_ctx c where u.name in ('uczen', 'inny');

grant select on t_ids, t_ctx to authenticated;

-- --- 1. Bez prawa i kto może je nadać ---

select is(
  public.is_lesson_unlocked((select l3 from t_ctx), (select uczen from t_ctx)), false,
  'bez prawa trzecia lekcja czeka na drugą');

select pg_temp.jako((select id from t_ids where name = 'uczen'));

select throws_ok(
  format('select public.set_free_lesson_order(%L, true)', (select uczen from t_ctx)),
  '42501', null, 'uczeń nie nada sobie prawa funkcją');

select throws_ok(
  'update public.profiles set free_lesson_order = true where id = auth.uid()',
  '42501', null, 'uczeń nie nada sobie prawa wpisem do profilu');

reset role;
select pg_temp.jako((select id from t_ids where name = 'admin'));

select lives_ok(
  format('select public.set_free_lesson_order(%L, true)', (select uczen from t_ctx)),
  'administrator nadaje prawo');

select throws_ok(
  format('select public.set_free_lesson_order(%L, true)', gen_random_uuid()),
  '22023', null, 'nie ma takiego ucznia');

select throws_ok(
  format('select public.set_free_lesson_order(%L, null)', (select uczen from t_ctx)),
  '22023', null, 'puste pole niczego nie zmienia');

reset role;

-- --- 2. Co prawo otwiera ---

select pg_temp.jako((select uczen from t_ctx));

select is(
  (select array_agg(v.is_unlocked order by v.sort_order) from public.v_my_lessons v
    where v.id in ((select l1 from t_ctx), (select l2 from t_ctx), (select l3 from t_ctx))),
  array[true, true, true],
  'na ekranie kursu wszystkie lekcje otwartego działu są otwarte');

select lives_ok(
  format('select public.start_lesson_session(%L, ''klucz-kolejnosc'')', (select l3 from t_ctx)),
  'trzecią lekcję da się zacząć od razu');

select is(
  public.can_unlock_lesson((select l3 from t_ctx), (select uczen from t_ctx)), false,
  'za otwartą lekcję nie da się zapłacić punktem');

-- --- 3. Czego prawo nie rusza ---

select is(
  public.is_level_unlocked((select l3 from t_ctx), (select uczen from t_ctx), 2::smallint), false,
  'poziom średni dalej czeka na łatwy');

select is(
  public.is_unit_unlocked((select dzial_2 from t_ctx), (select uczen from t_ctx)), false,
  'następny dział zostaje zamknięty');

select is(
  public.is_lesson_unlocked((select m2 from t_ctx), (select uczen from t_ctx)), false,
  'lekcja z zamkniętego działu też');

select is(
  public.is_lesson_unlocked((select test_1 from t_ctx), (select uczen from t_ctx)), false,
  'test działu dalej czeka na komplet lekcji');

reset role;

select is(
  public.is_lesson_unlocked((select l3 from t_ctx), (select inny from t_ctx)), false,
  'prawo jednego ucznia nie otwiera lekcji drugiemu');

-- Komplet lekcji otwiera test, a zdany test — następny dział. Od tej chwili i tam kolejność
-- jest dowolna.
insert into public.lesson_progress (user_id, lesson_id, status, best_score, stars, completed_at)
select uczen, x, 'completed', 1.0, 3, now() from t_ctx, unnest(array[l1, l2, l3]) x
on conflict (user_id, lesson_id) do update set status = 'completed', stars = 3;

select is(
  public.is_lesson_unlocked((select test_1 from t_ctx), (select uczen from t_ctx)), true,
  'po wszystkich lekcjach test działu jest otwarty');

insert into public.lesson_progress (user_id, lesson_id, status, best_score, stars, completed_at)
select uczen, test_1, 'completed', 1.0, 3, now() from t_ctx;

select is(
  public.is_lesson_unlocked((select m2 from t_ctx), (select uczen from t_ctx)), true,
  'po zdanym teście druga lekcja następnego działu jest otwarta od razu');

-- --- 4. Odebranie prawa ---

select pg_temp.jako((select id from t_ids where name = 'admin'));
select lives_ok(
  format('select public.set_free_lesson_order(%L, false)', (select uczen from t_ctx)),
  'administrator odbiera prawo');
reset role;

select is(
  public.is_lesson_unlocked((select m2 from t_ctx), (select uczen from t_ctx)), false,
  'bez prawa wraca zwykła kolejność');

select * from finish();
rollback;
