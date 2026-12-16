import { describe, expect, it } from 'vitest';

import { type AnswerKey, gradeAnswer, normalizeAnswer } from '../grade.ts';

/**
 * Zgodność z bazą sprawdza pgTAP (`supabase/tests/grade.test.sql`) na kilkuset przypadkach.
 * Tutaj są te zachowania, które mają być czytelne bez uruchamiania bazy.
 */
const key = (...expected: string[]): AnswerKey => ({ expected, pairs: [], shown: null, meaning: null });
const type = (text: string, k: AnswerKey, retried = false) => gradeAnswer('translate_ba', k, { text }, retried);

describe('normalizeAnswer', () => {
  it('pomija ogonki, wielkość liter i interpunkcję', () => {
    expect(normalizeAnswer('  Zażółć  GĘŚLĄ, jaźń! ')).toBe('zazolc gesla jazn');
  });

  it('rozwija skróty, także z typograficznym apostrofem', () => {
    expect(normalizeAnswer('I can’t')).toBe('i can not');
    expect(normalizeAnswer("Tom's")).toBe('toms');
  });

  it('zostawia symbole, bo dla bazy nie są interpunkcją', () => {
    expect(normalizeAnswer('5 + 5')).toBe('5 + 5');
  });
});

describe('gradeAnswer', () => {
  it('przy literówce prosi o poprawkę, a po niej żąda odpowiedzi dokładnej', () => {
    expect(type('calender', key('calendar'))).toMatchObject({ retry: true, reason: 'typo' });
    expect(type('calender', key('calendar'), true)).toMatchObject({ retry: false, correct: false, nearMiss: true });
    expect(type('calendar', key('calendar'), true)).toMatchObject({ correct: true });
  });

  it('w długim zdaniu jedną literówkę zalicza od razu', () => {
    const sentence = key('my brother plays football');
    expect(type('my brother plays footbal', sentence)).toMatchObject({ correct: true, nearMiss: true, retry: false });
  });

  it('pominięcie jest błędem, a nie prośbą o poprawkę', () => {
    expect(gradeAnswer('translate_ba', key('cat'), { skipped: true }, false)).toMatchObject({ correct: false, retry: false });
  });

  it('pary muszą się zgadzać wszystkie', () => {
    const pairs: AnswerKey = { expected: [], pairs: [['kot', 'cat'], ['pies', 'dog']], shown: null, meaning: null };
    const good = [{ a: 'Pies', b: 'dog' }, { a: 'kot', b: 'cat' }];
    expect(gradeAnswer('match_pairs', pairs, { pairs: good }, false).correct).toBe(true);
    expect(gradeAnswer('match_pairs', pairs, { pairs: good.slice(1) }, false).correct).toBe(false);
  });
});
