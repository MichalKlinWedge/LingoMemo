-- Skrót z apostrofem to nie błąd: „I'm" znaczy to samo co „I am".
--
-- Dziecko wpisywało „I am happy", a w kluczu stało „I'm happy" — i dostawało „Prawie!", a przy
-- dłuższym zdaniu zwykły czerwony panel. Dotychczasowa normalizacja zamieniała apostrof na
-- spację, więc „I'm" stawało się „i m" i z „i am" nie miało nic wspólnego. To nie literówka,
-- którą trzeba poprawić, tylko druga poprawna forma tego samego zdania.
--
-- Od teraz normalizacja rozwija skróty angielskie po OBU stronach porównania, zanim cokolwiek
-- zestawi. Działa więc w każdą stronę: klucz ze skrótem przyjmuje formę pełną i odwrotnie.
--
-- Resztę apostrofów (dopełniacz „Tom's", włoskie „l'acqua", francuskie „c'est") usuwamy bez
-- śladu, zamiast zamieniać na spację: „toms" i „lacqua" też mają się zaliczać. Apostrof jest
-- interpunkcją i tak samo jak kropka na końcu zdania nie jest treścią odpowiedzi.
--
-- Rozwijamy tylko skróty jednoznaczne. „'s" po zaimku i po słowie pytającym („it's", „what's")
-- to zawsze „is"; po nazwie to dopełniacz, więc tam zostaje nierozwinięte. „He's been" jako
-- „he has been" dalej nie przejdzie — ale i wcześniej nie przechodziło, więc nic nie tracimy.
--
-- Odrzucone: dopisywanie obu form do `accepted` w plikach treści (siedemdziesiąt plików, a
-- następny import i tak by o tym nie wiedział); osobna gałąź porównania w `submit_attempt`
-- (jest ich dziś kilka kopii w migracjach, a normalizacja jest jedna); rozwijanie elizji
-- włoskich i francuskich („l'acqua" → „la acqua" — to nie są dwie formy, tylko jedna).

/**
 * Rozwinięcie angielskich skrótów z apostrofem: „I'm" → „i am", „don't" → „do not".
 *
 * Wynik jest zawsze małymi literami. Apostrof typograficzny („’") z plików treści sprowadzamy
 * do prostego, bo dziecko ma na klawiaturze tylko prosty.
 */
create or replace function public.expand_contractions(p text)
returns text
language plpgsql
immutable
set search_path = ''
as $fn$
declare
  v_apo   text := chr(39);
  v_text  text := lower(translate(coalesce(p, ''), '’‘ʼ´`', repeat(chr(39), 5)));
  v_rule  text[];
  v_rules text[][];
begin
  -- Bez apostrofu nie ma czego rozwijać. Wyjątkiem jest „cannot" — pisane łącznie.
  if position(v_apo in v_text) = 0 and v_text not like '%cannot%' then
    return v_text;
  end if;

  v_rules := array[
    -- Nieregularne najpierw: „can't" nie rozwinie się poprawnie przez samo „n't".
    array['\mcan'  || v_apo || 't\M', 'can not'],
    array['\mwon'  || v_apo || 't\M', 'will not'],
    array['\mshan' || v_apo || 't\M', 'shall not'],
    array['\mcannot\M',               'can not'],
    array['\mlet'  || v_apo || 's\M', 'let us'],
    -- Przeczenie i końcówki czasowników.
    array['n' || v_apo || 't\M',      ' not'],
    array[v_apo || 'll\M',            ' will'],
    array[v_apo || 're\M',            ' are'],
    array[v_apo || 've\M',            ' have'],
    array[v_apo || 'm\M',             ' am'],
    array[v_apo || 'd\M',             ' would'],
    -- „'s" bywa dopełniaczem („Tom's dog"), więc rozwijamy je tylko tam, gdzie nim nie jest.
    array['\m(it|he|she|that|this|there|here|what|who|where|when|how|why)' || v_apo || 's\M',
          '\1 is']
  ];

  foreach v_rule slice 1 in array v_rules loop
    v_text := regexp_replace(v_text, v_rule[1], v_rule[2], 'g');
  end loop;

  return v_text;
end;
$fn$;

comment on function public.expand_contractions(text) is
  'Rozwinięcie angielskich skrótów z apostrofem do form pełnych, żeby skrót i forma pełna były '
  'tą samą odpowiedzią. Rozwijane są tylko skróty jednoznaczne.';

-- Porównanie odpowiedzi: bez wielkości liter, bez ogonków, bez interpunkcji, bez nadmiarowych
-- spacji, ze skrótami rozwiniętymi do form pełnych. Apostrof ginie bez śladu (nie przechodzi
-- w spację), więc „Tom's" i „toms" to ta sama odpowiedź.
-- Dwuargumentowy unaccent() jest IMMUTABLE (jednoargumentowy nie jest).
create or replace function public.normalize_answer(p text)
returns text
language sql immutable set search_path = ''
as $fn$
  select btrim(
    regexp_replace(
      replace(
        public.expand_contractions(
          extensions.unaccent('extensions.unaccent'::regdictionary, btrim(coalesce(p, '')))
        ),
        chr(39), ''
      ),
      '[[:space:][:punct:]]+', ' ', 'g'
    )
  );
$fn$;

comment on function public.normalize_answer(text) is
  'Postać odpowiedzi do porównania: małe litery, bez ogonków, bez interpunkcji, bez nadmiarowych '
  'spacji, skróty z apostrofem rozwinięte do form pełnych.';
