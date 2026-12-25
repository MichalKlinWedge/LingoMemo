-- Nieaktualne lekcje w telefonie.
--
-- Import lekcji wymienia zadania w całości, więc paczka pobrana wcześniej wskazuje na zadania,
-- których już nie ma. `sync_offline_session` nie ma czym ocenić takich odpowiedzi i je pomija:
-- dziecko uczyło się w podróży, a nic się nie zapisało. Telefon pyta teraz, które z jego lekcji
-- się zestarzały, i pobiera je od nowa, póki jest internet.
--
-- Paczka pamięta swoje zadania (`offline_packs.stage_exercises`), dlatego odpowiedź jest dobra
-- także dla lekcji pobranych przed tą migracją.

-- 1. Kiedy zadanie się zmieniło. Potrzebne dla poprawki z panelu: zmienia treść, a identyfikator
-- zostaje ten sam. Zadania sprzed migracji dostają „od zawsze” — chwila migracji kazałaby każdemu
-- telefonowi pobrać wszystko od nowa bez powodu.
alter table public.exercises add column changed_at timestamptz not null default '-infinity';
alter table public.exercises alter column changed_at set default now();

comment on column public.exercises.changed_at is
  'Ostatnia zmiana zadania. Paczka wydana wcześniej jest nieaktualna (stale_offline_packs).';

create or replace function app_private.touch_exercise()
returns trigger
language plpgsql set search_path = ''
as $fn$
begin
  if new is distinct from old then
    new.changed_at := now();
  end if;
  return new;
end;
$fn$;

revoke execute on function app_private.touch_exercise() from anon, authenticated, public;

-- Nazwa na „z”: wyzwalacze idą alfabetycznie, a ten ma zobaczyć zadanie już po poprawkach reszty.
create trigger exercises_z_touch
  before update on public.exercises
  for each row execute function app_private.touch_exercise();

-- 2. Lekcje do pobrania od nowa. Wynik to identyfikatory lekcji, bez słowa o treści zadań.
create or replace function public.stale_offline_packs(p_packs uuid[])
returns setof uuid
language sql stable security definer set search_path = ''
as $fn$
  select distinct p.lesson_id
    from public.offline_packs p
   where p.id = any (p_packs)
     and p.user_id = (select auth.uid())
     -- Lekcji ukrytej albo z kursu, z którego dziecko wypisano, i tak nie da się pobrać.
     and public.can_download_lesson(p.lesson_id, p.user_id)
     and (
       -- Zadanie z paczki skasowane, wyłączone albo poprawione. Testy i powtórki biorą zadania
       -- z innych lekcji, więc patrzymy na zawartość paczki, a nie na samą lekcję.
       exists (
         select 1
           from jsonb_each(p.stage_exercises) part
          cross join lateral jsonb_array_elements_text(part.value) item(id)
           left join public.exercises ex on ex.id = item.id::uuid
          where ex.id is null or not ex.is_active or ex.changed_at > p.issued_at
       )
       -- Zadanie dołożone do lekcji po pobraniu.
       or exists (
         select 1 from public.exercises ex
          where ex.lesson_id = p.lesson_id and ex.is_active and ex.changed_at > p.issued_at
       )
     );
$fn$;

comment on function public.stale_offline_packs(uuid[]) is
  'Które z podanych paczek ucznia mają starą treść. Oddaje identyfikatory lekcji.';

revoke execute on function public.stale_offline_packs(uuid[]) from anon, public;
grant execute on function public.stale_offline_packs(uuid[]) to authenticated;
