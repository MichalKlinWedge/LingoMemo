-- Kurs „Angielski klasa 4" zakładany migracją, a nie ręką.
--
-- Treść tego kursu leży w repozytorium (`content/pl-en-class4/`, dwadzieścia jeden plików), ale
-- samego kursu nie tworzyło nic: wiersz w `public.courses` powstał kiedyś ręcznie w bazie
-- w chmurze. Skutek widać przy każdym `npm run db:reset` — lokalna baza wstaje bez tego kursu,
-- a import odbija wszystkie pliki komunikatem „Nie ma kursu o nazwie pl-en-class4"
-- (`admin_import_lesson` celowo nie zakłada kursu z pola `course`, bo zakładałby go też
-- z literówki). Nie dało się więc odtworzyć u siebie tego, co jest na produkcji, ani sprawdzić
-- zmiany w doborze zadań na prawdziwych lekcjach.
--
-- `on conflict (slug) do nothing` — w chmurze ten kurs już jest i ma swoje działy, lekcje
-- i zapisanych uczniów; migracja ma tam nie zmienić niczego, a tylko dopełnić bazy, w których
-- kursu nie ma.
--
-- Działy, lekcje i słówka wchodzą importem plików, tak samo jak w pozostałych kursach:
--
--   npm run import:lesson -- content/pl-en-class4/*.json            # lokalna baza
--   npm run import:lesson -- content/pl-en-class4/*.json --remote   # projekt w chmurze
--
-- Języka dopisywać nie trzeba: angielski jest w `languages` od pierwszej migracji z kursem
-- „Angielski od zera", a flaga `apps/web/public/flagi/en.svg` też już jest.

-- Wartości przepisane z wiersza, który stoi w chmurze — razem z dwoma, które wyglądają na
-- pomyłkę, a nią nie są:
--
--   * `icon` to dwuznakowy tekst „GB", nie emoji flagi. Tak samo ma „Angielski od zera".
--     Ikona kursu jest tylko zapasem dla flagi (`components/flag.tsx` rysuje `target_lang`
--     z pliku SVG), więc na ekranie nie widać różnicy — ale migracja ma odtwarzać to, co jest,
--     a nie to, co ładniejsze.
--   * `sort_order` to 0, czyli tyle samo co „Angielski od zera". Przy dwóch zerach o kolejności
--     na liście kursów decyduje już coś innego; wpisanie tu własnej liczby przestawiłoby kursy
--     w aplikacji.
insert into public.courses (slug, source_lang, target_lang, title, description, icon, sort_order, is_published)
values ('pl-en-class4', 'pl', 'en', 'Angielski klasa 4',
        'Lekcje powtórkowe z klasy 4', 'GB', 0, true)
on conflict (slug) do nothing;
