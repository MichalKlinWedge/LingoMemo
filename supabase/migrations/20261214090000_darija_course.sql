-- Marokański (darija): język w słowniku i kurs dla początkujących przed wyjazdem do Maroka.
--
-- Kurs zakłada MIGRACJA z tego samego powodu co `…_italian_course.sql`: `admin_import_lesson`
-- celowo nie tworzy kursu z pola `course`, a `seed.sql` nie leci w chmurze.
--
-- Kod języka `ar-MA`, nie `ary` (ISO 639-3 dla dariji): kolumna `languages.code` i schemat
-- importu przyjmują tylko dwie litery z opcjonalnym regionem. `ar-MA` znaczy „arabski
-- w Maroku", czyli dokładnie to.
--
-- `tts_lang` to 'pl-PL', choć kurs uczy arabskiego. Słówka są zapisane po polsku fonetycznie
-- („szukran", „bslama", „ła alejkum salam") — dziecko nie przeczyta ani nie wpisze pisma
-- arabskiego, a pisownia łacińska spotykana w Maroku („choukran") jest francuska i Polak czyta
-- ją źle. Głos arabski z przeglądarki łacinki nie przeczyta wcale, a na wielu telefonach go
-- nie ma; polski jest wszędzie i zapis fonetyczny wymawia blisko oryginału. Wpisanie innych
-- popularnych pisowni (shukran, choukran) też jest zaliczane — stoją w `terms` jako synonimy.
-- Zapis arabski jest w notce przy każdym słówku. Patrz docs/DECYZJE.md.
--
-- Działy, lekcje i słówka wchodzą importem plików z `content/pl-darija/`:
--
--   npm run import:lesson -- content/pl-darija/*.json            # lokalna baza
--   npm run import:lesson -- content/pl-darija/*.json --remote    # projekt w chmurze

insert into public.languages (code, name_native, name_pl, tts_lang) values
  ('ar-MA', 'darija', 'marokański (darija)', 'pl-PL')
on conflict (code) do nothing;

insert into public.courses (slug, source_lang, target_lang, title, description, icon, sort_order, is_published)
values ('pl-darija-starter', 'pl', 'ar-MA', 'Marokański dla początkujących',
        'Darija na wyjazd do Maroka: powitania, suk, jedzenie i zwiedzanie.', '🇲🇦', 4, true)
on conflict (slug) do nothing;
