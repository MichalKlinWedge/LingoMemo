-- Dowolna kolejność lekcji w dziale: prawo, które administrator nadaje wybranemu uczniowi.
--
-- Lekcje działu otwierają się po kolei (`prerequisite_lesson_id`). Dziecku, które część materiału
-- już zna albo ma jutro w szkole akurat czwartą lekcję, ta kolejność tylko przeszkadza. Z tym
-- prawem każda zwykła lekcja w OTWARTYM dziale jest do wzięcia od razu.
--
-- Prawo zastępuje wyłącznie warunek wstępny lekcji. Bez zmian zostają: zapis na kurs, bramka
-- zaległych powtórek, zamek działu (`is_unit_unlocked` — zdane testy wcześniejszych działów),
-- test i powtórka działu czekające na komplet lekcji oraz kolejność poziomów w lekcji.
--
-- Uzasadnienie i odrzucone warianty: `docs/DECYZJE.md`, wpis z 2026-12-22.

-- 1. Kolumny NIE ma w `grant update (...)` z `20261115090700_rls.sql`, więc uczeń sam sobie
-- tego prawa nie nada, choć widzi swój profil. Zmienia ją wyłącznie `set_free_lesson_order`.
alter table public.profiles
  add column if not exists free_lesson_order boolean not null default false;

comment on column public.profiles.free_lesson_order is
  'Czy uczeń robi lekcje otwartego działu w dowolnej kolejności. Ustawia administrator.';

create or replace function public.set_free_lesson_order(p_user uuid, p_enabled boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $fn$
begin
  perform app_private.assert_admin();
  if p_enabled is null then
    raise exception 'Nie wiadomo, czy nadać prawo, czy je odebrać' using errcode = '22023';
  end if;
  update public.profiles
     set free_lesson_order = p_enabled, updated_at = now()
   where id = p_user;
  if not found then
    raise exception 'Nie ma takiego ucznia' using errcode = '22023';
  end if;
end;
$fn$;

comment on function public.set_free_lesson_order(uuid, boolean) is
  'Administrator nadaje albo odbiera uczniowi prawo do dowolnej kolejności lekcji w dziale.';

revoke execute on function public.set_free_lesson_order(uuid, boolean) from anon, public;
grant execute on function public.set_free_lesson_order(uuid, boolean) to authenticated;

-- 2. Otwarcie lekcji. Dochodzi jedna gałąź — reszta ciała przepisana
-- z `20261118110000_review_test_min.sql`.
create or replace function public.is_lesson_unlocked(p_lesson uuid, p_user uuid)
returns boolean
language sql stable security definer set search_path = ''
as $fn$
  select case
    when not public.is_enrolled(
           (select u.course_id from public.units u where u.id = l.unit_id), p_user
         ) then false
    -- Test powtórkowy: otwarty od `review_test_min` zaległych słówek, a przy stojącej bramce
    -- zawsze — jest wtedy jedynym wejściem w kurs. Krótka kolejka zostaje na jutro, bo lekcja
    -- z dwóch zadań nie jest warta wejścia.
    when l.review_scope_course_id is not null then
      public.review_test_open(l.review_scope_course_id, p_user)
    -- Bramka stoi przed zamkiem działu: zamyka cały kurs, razem z powtórkami i testami działów.
    when public.review_gate_on(
           (select u.course_id from public.units u where u.id = l.unit_id), p_user
         ) then false
    -- Zamek działu stoi przed wszystkim innym: zamknięty dział zamyka też swoją powtórkę
    -- i swój test, inaczej dałoby się przeskoczyć dział testem.
    when not public.is_unit_unlocked(l.unit_id, p_user) then false
    -- Lekcja kupiona za punkt odblokowania. Tylko zwykła: test i powtórka otwierają się same.
    when l.kind = 'standard' and exists (
      select 1 from public.lesson_unlocks lu
      where lu.user_id = p_user and lu.lesson_id = l.id
    ) then true
    -- Test działu i powtórka działu czekają na to samo: komplet zaliczonych lekcji działu.
    -- Lekcje nieopublikowane się nie liczą — dziecko ich nie widzi, nie ma jak ich zaliczyć.
    -- Powtórka jest dobrowolna, więc sama niczego nie zamyka: `is_unit_unlocked` pyta tylko
    -- o test, a warunkiem wstępnym zwykłej lekcji powtórka nigdy nie jest.
    when l.kind = 'test' or (l.kind = 'review' and l.review_scope_unit_id is not null) then
      not exists (
        select 1 from public.lessons sl
        where sl.unit_id = l.unit_id and sl.kind = 'standard' and sl.is_published
          and not exists (
            select 1 from public.lesson_progress lp
            where lp.user_id = p_user and lp.lesson_id = sl.id and lp.status = 'completed'
          )
      )
    when l.prerequisite_lesson_id is null then true
    -- Dowolna kolejność: zastępuje sam warunek wstępny, więc stoi po wszystkich zamkach wyżej.
    when l.kind = 'standard' and exists (
      select 1 from public.profiles p where p.id = p_user and p.free_lesson_order
    ) then true
    else exists (
      select 1 from public.lesson_progress lp
      where lp.user_id = p_user
        and lp.lesson_id = l.prerequisite_lesson_id
        and lp.status = 'completed'
    )
  end
  from public.lessons l
  where l.id = p_lesson;
$fn$;

comment on function public.is_lesson_unlocked(uuid, uuid) is
  'Czy lekcja jest dla tego ucznia otwarta: zapis na kurs, bramka powtórek, otwarty dział, '
  'a w nim warunek wstępny lekcji, punkt odblokowania albo prawo do dowolnej kolejności. Test '
  'działu i powtórka działu czekają na komplet lekcji działu; test powtórkowy kursu otwiera się '
  'od pięciu zaległych słówek.';
