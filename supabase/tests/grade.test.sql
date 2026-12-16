-- Wstępna ocena z telefonu i ocena w bazie mają dawać ten sam werdykt.
--
-- Przypadki w grade_cases.psql są generowane z `packages/core/src/grade.ts`
-- (`node scripts/grade-fixtures.mjs`). Rozjazd nie rzuca wyjątku: dziecko widzi bez sieci „Brawo”,
-- a po synchronizacji w statystykach zostaje błąd. Ten test jest jedynym miejscem, w którym to widać.

begin;
select plan(5);

\ir grade_cases.psql

select is_empty(
  $$ select given, expected as telefon, public.normalize_answer(given) as baza
       from normalize_cases
      where public.normalize_answer(given) is distinct from expected $$,
  'telefon i baza tak samo normalizują każdy znak i każdy zwrot'
);

select is_empty(
  $$ select nr, key, app_private.offline_key(type, payload, null) as baza
       from grade_cases
      where app_private.offline_key(type, payload, null) - 'shown' - 'meaning' is distinct from key $$,
  'klucz w paczce ma postać, jakiej oczekuje ocena w telefonie'
);

create temporary table t_graded (nr integer, result jsonb);
create temporary table t_heard (key jsonb, result jsonb);

do $run$
declare
  v_user    uuid := gen_random_uuid();
  v_course  uuid;
  v_unit    uuid;
  v_lesson  uuid;
  v_ex      uuid;
  v_session uuid;
  r         record;
begin
  insert into auth.users (
    id, instance_id, aud, role, email, encrypted_password,
    email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
  )
  values (
    v_user, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
    'zosia-ocena@test.local', 'test-nie-do-logowania',
    now(), '{}'::jsonb, jsonb_build_object('display_name', 'zosia'), now(), now()
  );
  perform set_config('request.jwt.claims', json_build_object('sub', v_user, 'role', 'authenticated')::text, true);
  -- Same podane zadania, bez wariantów dorabianych przez wyzwalacz.
  perform set_config('lingomemo.skip_variants', 'on', true);

  select c.id into v_course from public.courses c where c.slug = 'pl-en-starter';
  insert into public.units (course_id, slug, title, sort_order, is_published)
  values (v_course, 'ocena-test', 'Ocena', 0, true) returning id into v_unit;
  insert into public.lessons (unit_id, slug, title, kind, sort_order, is_published)
  values (v_unit, 'ocena', 'Ocena', 'standard', 1, true) returning id into v_lesson;

  for r in select * from grade_cases order by nr loop
    insert into public.exercises (lesson_id, type, sort_order, payload)
    values (v_lesson, r.type, r.nr, r.payload) returning id into v_ex;
    insert into public.lesson_sessions (user_id, lesson_id, idempotency_key, retried_exercise_ids)
    values (v_user, v_lesson, 'ocena-' || r.nr, case when r.retried then array[v_ex] else '{}'::uuid[] end)
    returning id into v_session;
    insert into t_graded values (r.nr, public.submit_attempt(v_session, v_ex, r.answer));
  end loop;

  -- Prawdziwe zadania ze słuchu: znaczenie słowa bierze się ze słownika kursu, nie z zadania.
  for r in
    select ex.* from public.exercises ex
     where ex.type = 'listening' and ex.is_active and ex.concept_id is not null order by ex.id limit 40
  loop
    insert into public.lesson_sessions (user_id, lesson_id, idempotency_key)
    values (v_user, r.lesson_id, 'sluch-' || r.id) returning id into v_session;
    insert into t_heard values (
      app_private.offline_key(r.type, r.payload, r.concept_id),
      public.submit_attempt(v_session, r.id, '{"skipped": true}')
    );
  end loop;
end;
$run$;

select is_empty(
  $$ select c.nr, c.type, c.payload, c.answer, c.retried, c.expected as telefon, g.result as baza
       from grade_cases c join t_graded g using (nr)
      where jsonb_build_object(
              'correct', g.result -> 'correct', 'nearMiss', g.result -> 'nearMiss',
              'retry', g.result -> 'retry', 'reason', coalesce(g.result -> 'reason', 'null'::jsonb)
            ) is distinct from c.expected $$,
  'telefon i baza oceniają tak samo każdy przypadek'
);

select is_empty(
  $$ select c.nr, c.type, app_private.offline_key(c.type, c.payload, null) -> 'shown' as telefon, g.result -> 'correctAnswer' as baza
       from grade_cases c join t_graded g using (nr)
      where not (g.result ->> 'correct')::boolean and not (g.result ->> 'retry')::boolean
        and app_private.offline_key(c.type, c.payload, null) -> 'shown' is distinct from g.result -> 'correctAnswer' $$,
  'po błędzie telefon pokazuje tę samą poprawną odpowiedź co baza'
);

select is_empty(
  $$ select key, result from t_heard
      where key -> 'meaning' is distinct from result -> 'meaning'
         or key -> 'shown' is distinct from result -> 'correctAnswer' $$,
  'a przy zadaniu ze słuchu to samo znaczenie'
);

select * from finish();
rollback;
