-- Gwiazdka znaczy „zaliczone" — także przy lekcji z progiem ustawionym wyżej niż 0,8.
--
-- Zgłoszone z „Angielskiego klasa 4": lekcja z progiem 0,9 miała gwiazdki nad wszystkimi etapami,
-- a ostatni kwadracik został pusty i test działu się nie otworzył.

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
    p_email, 'test-nie-do-logowania',
    now(), '{}'::jsonb, jsonb_build_object('display_name', 'zosia'), now(), now()
  );
  return v_id;
end;
$$;

create temporary table t_user as select pg_temp.make_user('zosia-prog@test.local') as id;
create temporary table t_lesson (id uuid, test_id uuid);

do $setup$
declare
  v_course uuid;
  v_unit   uuid;
  v_lesson uuid;
  v_test   uuid;
begin
  select c.id into v_course from public.courses c where c.slug = 'pl-en-starter';

  -- Dział na samym początku kursu, żeby nie czekał na test działu wcześniejszego.
  insert into public.units (course_id, slug, title, sort_order, is_published)
  values (v_course, 'prog-test', 'Próg', 0, true)
  returning id into v_unit;

  insert into public.lessons (unit_id, slug, title, kind, sort_order, is_published, xp_reward, pass_threshold)
  values (v_unit, 'wysoki-prog', 'Wysoki próg', 'standard', 1, true, 50, 0.9)
  returning id into v_lesson;

  insert into public.lessons (unit_id, slug, title, kind, sort_order, is_published)
  values (v_unit, 'prog-dzialu', 'Test działu', 'test', 2, true)
  returning id into v_test;

  insert into t_lesson values (v_lesson, v_test);

  -- Dwadzieścia zadań to dwa etapy po dziesięć.
  insert into public.exercises (lesson_id, type, sort_order, payload, points)
  select v_lesson, 'translate_ba', g,
         jsonb_build_object('prompt', 'word' || g, 'accepted', jsonb_build_array('slowo' || g)), 10
    from generate_series(1, 20) g;

  insert into public.enrollments (user_id, course_id)
  values ((select id from t_user), v_course)
  on conflict do nothing;
end;
$setup$;

create temporary table t_ex as
  select ex.id, ex.payload, public.exercise_stage(ex.id, ex.lesson_id) as stage,
         row_number() over (partition by public.exercise_stage(ex.id, ex.lesson_id) order by ex.sort_order) as nr
    from public.exercises ex
   where ex.lesson_id = (select id from t_lesson);

create temporary table t_fin (stage integer primary key, result jsonb);

grant select on t_user, t_lesson, t_ex to authenticated;
grant select, insert on t_fin to authenticated;

select set_config('role', 'authenticated', true),
       set_config('request.jwt.claims',
         (select json_build_object('sub', u.id, 'role', 'authenticated', 'app_metadata', '{}'::jsonb)::text
            from auth.users u where u.id = (select id from t_user)), true);

-- Pierwszy etap bezbłędnie, drugi na osiem z dziesięciu: jedna gwiazdka, poniżej progu lekcji.
do $run$
declare
  r      record;
  s      integer;
  v_sess uuid;
begin
  for s in 1..2 loop
    v_sess := public.start_lesson_session((select id from t_lesson), 'prog-' || s, s);
    for r in select * from t_ex where stage = s order by nr loop
      perform public.submit_attempt(
        v_sess, r.id,
        jsonb_build_object('text', case when s = 2 and r.nr > 8 then 'zzz' else r.payload -> 'accepted' ->> 0 end),
        9000, false
      );
    end loop;
    insert into t_fin select s, public.finish_lesson_session(v_sess);
  end loop;
end;
$run$;

select is((select (result ->> 'stars')::integer from t_fin where stage = 2), 1,
          'osiem z dziesięciu to jedna gwiazdka');
select is((select (result ->> 'passed')::boolean from t_fin where stage = 2), true,
          'etap z gwiazdką jest zaliczony mimo wyższego progu lekcji');
select is(
  (select count(*)::integer from public.lesson_stage_progress
    where user_id = (select id from t_user) and lesson_id = (select id from t_lesson) and status = 'completed'),
  2,
  'kwadraciki obu etapów są zamalowane'
);
select is(
  (select status from public.v_my_lessons where id = (select id from t_lesson)),
  'completed',
  'gwiazdka z każdego etapu zalicza lekcję'
);
select is(
  (select is_unlocked from public.v_my_lessons where id = (select test_id from t_lesson)),
  true,
  'zaliczona lekcja otwiera test działu'
);

select set_config('role', 'postgres', true), set_config('request.jwt.claims', '', true);

select * from finish();
rollback;
