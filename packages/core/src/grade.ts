/**
 * Wstępna ocena odpowiedzi bez internetu — wyłącznie dla lekcji pobranych na telefon.
 *
 * Źródłem prawdy zostaje `submit_attempt` w bazie. Ten werdykt służy tylko do pokazania dziecku
 * „Brawo” albo poprawnej odpowiedzi; po powrocie sieci surowe odpowiedzi idą do
 * `sync_offline_session` i tam są oceniane od nowa. Werdyktu stąd nikt do bazy nie wysyła.
 *
 * Druga implementacja tej samej reguły rozjeżdża się po cichu, więc pilnuje jej test:
 * `npm run gen:grade` zapisuje werdykty stąd do `supabase/tests/grade_cases.psql`,
 * a pgTAP porównuje je z tym, co odpowiada baza. Po każdej zmianie `submit_attempt`,
 * `normalize_answer` albo tego pliku: przegeneruj przypadki i uruchom `npm run test:db`.
 */

/** Klucz zadania z paczki offline. Odpowiedzi są już znormalizowane przez bazę. */
export type AnswerKey = {
  expected: string[];
  pairs: [string, string][];
  /** Co pokazać po błędzie. */
  shown: string | null;
  /** Znaczenie usłyszanego słowa — tylko przy zadaniu ze słuchu. */
  meaning: string | null;
};

export type GradedAnswer = {
  correct: boolean;
  nearMiss: boolean;
  /** Prośba o poprawkę zamiast oceny — raz na zadanie w sesji. */
  retry: boolean;
  reason?: 'typo' | 'order';
};

/** Litery, których rozkład Unicode nie sprowadza do podstawowych, a `unaccent` w bazie tak. */
const SPECIAL: Record<string, string> = {
  ł: 'l', Ł: 'L', ø: 'o', Ø: 'O', đ: 'd', Đ: 'D', ð: 'd', Ð: 'D', ħ: 'h', Ħ: 'H', ı: 'i',
  ß: 'ss', ẞ: 'SS', æ: 'ae', Æ: 'AE', œ: 'oe', Œ: 'OE', þ: 'th', Þ: 'TH', ŋ: 'n', Ŋ: 'N',
  ŧ: 't', Ŧ: 'T', ĳ: 'ij', Ĳ: 'IJ', ŀ: 'l', Ŀ: 'L', ĸ: 'q', ŉ: "'n", ſ: 's', ẜ: 's', ẝ: 's', ẚ: 'a',
  Ỻ: 'LL', ỻ: 'll', Ỽ: 'V', ỽ: 'v', Ỿ: 'Y', ỿ: 'y',
  '’': "'", '‘': "'", '‛': "'", '′': "'", ʼ: "'", '´': "'", '`': "'",
  '«': '<<', '»': '>>', '‹': '<', '›': '>', '‖': '||', '©': '(C)', '®': '(R)', '±': '+/-', '×': '*', '÷': '/', '⁄': '/',
  '¼': ' 1/4', '½': ' 1/2', '¾': ' 3/4', '\u00ad': '-',
};

const WORD = '[\\p{L}\\p{N}_]';
const start = `(?<!${WORD})`;
const end = `(?!${WORD})`;

/** Te same skróty i ta sama kolejność co w `expand_contractions` w bazie. */
const CONTRACTIONS: [RegExp, string][] = (
  [
    [`${start}can't${end}`, 'can not'],
    [`${start}won't${end}`, 'will not'],
    [`${start}shan't${end}`, 'shall not'],
    [`${start}cannot${end}`, 'can not'],
    [`${start}let's${end}`, 'let us'],
    [`n't${end}`, ' not'],
    [`'ll${end}`, ' will'],
    [`'re${end}`, ' are'],
    [`'ve${end}`, ' have'],
    [`'m${end}`, ' am'],
    [`'d${end}`, ' would'],
    [`${start}(it|he|she|that|this|there|here|what|who|where|when|how|why)'s${end}`, '$1 is'],
  ] as const
).map(([pattern, to]) => [new RegExp(pattern, 'gu'), to]);

/**
 * Odpowiednik `normalize_answer`: bez wielkości liter, ogonków, interpunkcji i zbędnych spacji.
 *
 * Sama `\p{P}`, bez symboli (`\p{S}`): dla Postgresa „+”, „=” ani „€” nie są interpunkcją i zostają
 * w odpowiedzi.
 */
export function normalizeAnswer(value: string | null | undefined): string {
  let text = (value ?? '')
    .normalize('NFD')
    .replace(/\p{M}+/gu, '')
    .replace(/[^\u0000-\u007f]|`/gu, (char) => SPECIAL[char] ?? char)
    .toLowerCase();
  for (const [pattern, to] of CONTRACTIONS) text = text.replace(pattern, to);
  return text
    .replace(/'/g, '')
    .replace(/[\s\p{P}]+/gu, ' ')
    .trim();
}

/** Odległość edycyjna liczona po znakach, jak `levenshtein` w Postgresie. */
function distance(a: string, b: string): number {
  const left = [...a];
  const right = [...b];
  let row = right.map((_, i) => i + 1);
  row.unshift(0);
  for (let i = 1; i <= left.length; i += 1) {
    const next = [i];
    for (let j = 1; j <= right.length; j += 1) {
      const same = left[i - 1] === right[j - 1] ? 0 : 1;
      next.push(Math.min((row[j] ?? 0) + 1, (next[j - 1] ?? 0) + 1, (row[j - 1] ?? 0) + same));
    }
    row = next;
  }
  return row[right.length] ?? 0;
}

const length = (text: string): number => [...text].length;
const sorted = (text: string): string => [...text.replaceAll(' ', '')].sort().join('');

/** Odpowiednik `typo_pass_length()`: od tej długości jedna literówka przechodzi od razu. */
const TYPO_PASS_LENGTH = 20;

const asText = (value: unknown): string | null => (typeof value === 'string' ? value : null);
const asList = (value: unknown): unknown[] => (Array.isArray(value) ? value : []);

const verdict = (correct: boolean, nearMiss = false): GradedAnswer => ({ correct, nearMiss, retry: false });

/** Odpowiedź wpisana albo wybrana z listy — gałąź `accepted` z `submit_attempt`. */
function gradeText(key: AnswerKey, answer: Record<string, unknown>, retried: boolean): GradedAnswer {
  const typed = asText(answer.text);
  const given = normalizeAnswer(typed ?? asText(answer.choice));
  if (key.expected.includes(given)) return verdict(true);

  const closest = key.expected
    .map((text) => ({ text, size: length(text), off: distance(given, text) }))
    .sort((a, b) => a.off - b.off || a.size - b.size)[0];
  if (closest === undefined) return verdict(false);

  const long = closest.size >= TYPO_PASS_LENGTH;
  const swapped = given !== '' && sorted(given) === sorted(closest.text);
  const nearby = closest.off >= (long ? 2 : 1) && closest.off <= (closest.size >= 7 ? 2 : 1);

  if (typed !== null && given !== '' && closest.size >= 4 && (nearby || swapped) && !retried) {
    return { correct: false, nearMiss: true, retry: true, reason: swapped ? 'order' : 'typo' };
  }

  const nearMiss = length(given) > 4 && closest.off <= 1;
  return verdict(nearMiss && (!retried || long), nearMiss);
}

/**
 * @param retried czy to zadanie dostało już w tej sesji prośbę o poprawkę
 */
export function gradeAnswer(
  type: string,
  key: AnswerKey,
  answer: Record<string, unknown>,
  retried: boolean,
): GradedAnswer {
  if (answer.skipped === true) return verdict(false);

  switch (type) {
    case 'match_pairs':
    case 'listen_match': {
      const given = asList(answer.pairs).map((pair) => {
        const row = (pair ?? {}) as Record<string, unknown>;
        return `${normalizeAnswer(asText(row.a))}\n${normalizeAnswer(asText(row.b))}`;
      });
      const hits = key.pairs.reduce(
        (sum, [a, b]) => sum + given.filter((pair) => pair === `${a}\n${b}`).length,
        0,
      );
      return verdict(hits === key.pairs.length);
    }
    case 'image_choice':
      return verdict(asText(answer.choice) !== null && answer.choice === key.expected[0]);
    case 'fill_blank_choice':
      return verdict(normalizeAnswer(asText(answer.choice)) === key.expected[0]);
    case 'sentence_order':
      return verdict(normalizeAnswer(asList(answer.tokens).join(' ')) === key.expected[0]);
    default:
      return gradeText(key, answer, retried);
  }
}
