#!/usr/bin/env node
/**
 * Werdykty wstępnej oceny z telefonu (`packages/core/src/grade.ts`) do pliku SQL, który czyta test
 * pgTAP. Bez internetu odpowiedź ocenia telefon, a po synchronizacji baza — i obie mają powiedzieć
 * to samo, inaczej dziecko widzi „Brawo”, a w statystykach zostaje błąd.
 *
 *   node scripts/grade-fixtures.mjs
 *
 * Uruchamiane ręcznie po zmianie `submit_attempt`, `normalize_answer` albo `grade.ts`; wynik jest
 * commitowany.
 */
import { writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

import { gradeAnswer, normalizeAnswer } from '../packages/core/src/grade.ts';

const root = fileURLToPath(new URL('../', import.meta.url));

// --- normalizacja ---

// Każdy znak, który da się wpisać z klawiatury języków kursów, wciśnięty między dwie litery:
// widać i to, na co się zamienia, i to, czy rozcina słowo. Bez U+1E9B (długie s z kropką) — znak
// z dawnej ortografii irlandzkiej, którego `unaccent` w bazie nie zna.
const ranges = [[0x20, 0x7e], [0xa1, 0x17f], [0x1e00, 0x1e9a], [0x1e9c, 0x1eff], [0x2010, 0x2027], [0x2030, 0x205e]];
const chars = ranges.flatMap(([from, to]) =>
  Array.from({ length: to - from + 1 }, (_, i) => `a${String.fromCodePoint(from + i)}b`),
);
const phrases = [
  '', '   ', 'Dog', '  the   dog ', 'zażółć gęślą jaźń', 'ZAŻÓŁĆ', "I'm", 'I’m', "can't", 'CANNOT', "won't", "shan't",
  "let's go!", "don't", "isn't it?", "they'll", "we're", "I've", "he'd", "it's", "what's", "Tom's dog", "mum's",
  "o'clock", 'ice-cream', 'ice cream', 'co?', '¿Dónde está?', '¡Hola!', 'Straße', 'cœur', 'garçon', 'Übung',
  "l'été", "aujourd'hui", "dell'acqua", 'perché', '3afak', 'ła alejkum salam', 'one, two', 'a_b', '5 + 5', '10 €', '…',
];

// --- ocena ---

const word = (accepted) => ({ type: 'translate_ba', payload: { prompt: 'x', accepted } });
const typed = (accepted, texts) =>
  texts.flatMap((text) => [false, true].map((retried) => ({ ...word(accepted), answer: { text }, retried })));

const sentence = 'My brother plays football at school';
const pairs = [{ a: 'kot', b: 'cat' }, { a: 'pies', b: 'dog' }, { a: 'żółw', b: 'turtle' }];
const matching = { instruction: 'Połącz', pairs };
const order = { tokens: ['I', 'like', "don't", 'milk'], solution: ['I', "don't", 'like', 'milk'] };
const blank = { sentence: 'I {{blank}} milk.', options: ['like', 'likes', 'liked'], answer: 'like' };
const image = { prompt: 'pies', options: ['a/pies-1.png', 'a/pies_1.png', 'a/kot.png'], answer: 'a/pies_1.png' };
const one = (type, payload, ...answers) => answers.map((answer) => ({ type, payload, answer, retried: false }));

const cases = [
  ...typed(['calendar'], ['calendar', 'Calendar!', 'calender', 'kalender', 'kalendar', 'calnedar', 'cat', '', ' ', 'calendars', 'calenda']),
  ...typed(['cat'], ['cat', 'cut', 'act', 'ca', 'cats']),
  ...typed(['dogs'], ['dogs', 'dog', 'gods', 'bogs', 'docs', 'dogss']),
  ...typed(['house'], ['house', 'hause', 'huose', 'home', 'houses', 'hosue']),
  ...typed(['żółty'], ['żółty', 'zolty', 'ZOLTY', 'zlty', 'zloty', 'zoltyy']),
  ...typed(['shukran', 'szukran', 'choukran'], ['shukran', 'szukran', 'shukra', 'szukrn', 'choukan', 'sukran', 'xyz']),
  ...typed(["I don't know"], ["I don't know", 'I do not know', 'i dont know', 'I do not now', 'I not do know', 'know']),
  ...typed([sentence], [
    sentence, `${sentence}.`, 'My brother play football at school', 'My brother plays fotball at shool',
    'My brother plays at school football', 'My sister plays football at school', 'My brothr plas fotball at school',
  ]),
  // Granica dwudziestu znaków: dziewiętnaście, dwadzieścia i dwadzieścia jeden.
  ...typed(['abcdefghij klmnopqrs'], ['abcdefghij klmnopqr', 'abcdefghij klmnopqrx', 'abcdefghij klmnopqxx']),
  ...typed(['abcdefghi klmnopqrs'], ['abcdefghi klmnopqr', 'abcdefghi klmnopqrx', 'abcdefghi klmnopqxx']),
  ...['translate_ab', 'fill_blank_typing', 'inflection', 'listening'].flatMap((type) =>
    ['kitchen', 'kitchn', 'bathroom'].map((text) => ({
      type,
      payload: {
        translate_ab: { prompt: 'kuchnia' },
        fill_blank_typing: { sentence: 'The {{blank}} is big.', translation: 'Kuchnia jest duża.' },
        inflection: { base: 'kitchens', formLabel: 'liczba pojedyncza' },
        listening: { speak: 'kitchen', lang: 'en-GB' },
      }[type],
      answer: { text },
      retried: false,
    })),
  ).map((row) => ({ ...row, payload: { ...row.payload, accepted: ['kitchen'] } })),
  // Wybór z listy nie dostaje prośby o poprawkę, nawet gdy kafelek różni się o literę.
  ...one('translate_ab', { prompt: 'statek', options: ['sheep', 'ship', 'shop'], accepted: ['ship'] }, { choice: 'ship' }, { choice: 'sheep' }, { choice: 'shop' }),
  ...one('translate_ab', { prompt: 'domy', options: ['houses', 'house'], accepted: ['houses'] }, { choice: 'house' }),
  ...one('fill_blank_choice', blank, { choice: 'like' }, { choice: 'Like' }, { choice: 'likes' }, { skipped: true }),
  ...one('image_choice', image, { choice: 'a/pies_1.png' }, { choice: 'a/pies-1.png' }, { choice: 'a/kot.png' }, {}),
  ...one('sentence_order', order, { tokens: order.solution }, { tokens: order.tokens }, { tokens: [] }, { tokens: ['I', 'do', 'not', 'like', 'milk'] }),
  ...['match_pairs', 'listen_match'].flatMap((type) =>
    one(
      type,
      type === 'listen_match' ? { ...matching, lang: 'en-GB' } : matching,
      { pairs },
      { pairs: [...pairs].reverse() },
      { pairs: pairs.map(({ a, b }) => ({ a: a.toUpperCase(), b })) },
      { pairs: [{ a: 'kot', b: 'dog' }, { a: 'pies', b: 'cat' }, pairs[2]] },
      { pairs: pairs.slice(0, 2) },
      { pairs: [] },
      { skipped: true },
    ),
  ),
];

/** Klucz w postaci, w jakiej wydaje go `get_offline_pack`. */
function keyOf({ type, payload }) {
  const n = normalizeAnswer;
  const key = { expected: [], pairs: [], shown: null, meaning: null };
  if (type === 'match_pairs' || type === 'listen_match') key.pairs = payload.pairs.map(({ a, b }) => [n(a), n(b)]);
  else if (type === 'image_choice') key.expected = [payload.answer];
  else if (type === 'fill_blank_choice') key.expected = [n(payload.answer)];
  else if (type === 'sentence_order') key.expected = [n(payload.solution.join(' '))];
  else key.expected = payload.accepted.map(n);
  return key;
}

const q = (text) => `'${text.replaceAll("'", "''")}'`;
const json = (value) => `${q(JSON.stringify(value))}::jsonb`;

const sql = [
  '-- WYGENEROWANE przez scripts/grade-fixtures.mjs — nie edytuj ręcznie.',
  '-- Oczekiwane wyniki liczy wstępna ocena z telefonu (packages/core/src/grade.ts).',
  '',
  'create temporary table normalize_cases (given text not null, expected text not null);',
  'insert into normalize_cases values',
  [...chars, ...phrases].map((text) => `  (${q(text)}, ${q(normalizeAnswer(text))})`).join(',\n') + ';',
  '',
  'create temporary table grade_cases (',
  '  nr integer primary key, type public.exercise_type not null, payload jsonb not null,',
  '  answer jsonb not null, retried boolean not null, expected jsonb not null, key jsonb not null',
  ');',
  'insert into grade_cases values',
  cases
    .map((row, i) => {
      const key = keyOf(row);
      const got = gradeAnswer(row.type, key, row.answer, row.retried);
      const expected = { correct: got.correct, nearMiss: got.nearMiss, retry: got.retry, reason: got.reason ?? null };
      return `  (${i + 1}, ${q(row.type)}, ${json(row.payload)}, ${json(row.answer)}, ${row.retried}, ${json(expected)}, ${json({ expected: key.expected, pairs: key.pairs })})`;
    })
    .join(',\n') + ';',
  '',
].join('\n');

writeFileSync(`${root}supabase/tests/grade_cases.psql`, sql);
console.log(`Zapisane: ${chars.length + phrases.length} przypadków normalizacji, ${cases.length} przypadków oceny.`);
