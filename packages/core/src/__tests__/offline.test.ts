import { describe, expect, it } from 'vitest';

import { lessonsToDownload, offlineCourse, type OfflineLesson, type OfflineLevel, type OfflineProgress, pickLevelRun, stageResult } from '../offline.ts';

const lesson = (id: string, extra: Partial<OfflineLesson> = {}): OfflineLesson => ({
  id,
  status: 'new',
  stars: 0,
  stage_count: 2,
  stages_done: 0,
  is_unlocked: false,
  is_unlockable: true,
  ...extra,
});
const hard: OfflineLevel = { lesson_id: 'a', level: 3, status: 'new', stars: 0, is_unlocked: false };
const course = { lessons: [lesson('a'), lesson('b')], levels: [hard], stageStars: {} };
const progress = (extra: Partial<OfflineProgress> = {}): OfflineProgress => ({ stages: {}, levels: {}, ...extra });

describe('lessonsToDownload', () => {
  const all = ['a', 'b', 'c'];

  it('bierze brakujące razem z nieaktualnymi', () => {
    expect(lessonsToDownload(all, new Set(['a', 'b']), new Set(['b']))).toEqual(['b', 'c']);
  });

  it('nie rusza lekcji innego kursu', () => {
    expect(lessonsToDownload(all, new Set(['a', 'b', 'x']), new Set(['x']))).toEqual(['c']);
  });

  it('komplet bez zmian pobiera od nowa', () => {
    expect(lessonsToDownload(all, new Set(all), new Set())).toEqual(all);
  });
});

describe('offlineCourse', () => {
  it('otwiera wszystko, co jest w telefonie, i nic ponadto', () => {
    const result = offlineCourse(course, progress(), new Set(['a']));
    expect(result.lessons.map((l) => l.is_unlocked)).toEqual([true, false]);
    expect(result.levels[0]).toMatchObject({ is_unlocked: true, status: 'new' });
    expect(offlineCourse(course, progress(), new Set(['b'])).levels[0]?.is_unlocked).toBe(false);
  });

  it('łączy etapy z bazy z etapami z telefonu i pokazuje słabszy wynik', () => {
    const result = offlineCourse({ ...course, stageStars: { a: { 1: 3 } } }, progress({ stages: { a: { 2: 2 } } }), new Set(['a']));
    expect(result.lessons[0]).toMatchObject({ status: 'completed', stars: 2, stages_done: 2 });
  });

  it('etap bez gwiazdki nie jest zaliczony', () => {
    const result = offlineCourse(course, progress({ stages: { a: { 1: 3, 2: 0 } } }), new Set(['a']));
    expect(result.lessons[0]).toMatchObject({ status: 'new', stages_done: 1 });
  });

  it('poziom nie miesza się z etapem o tym samym numerze i nie traci gwiazdek z bazy', () => {
    const result = offlineCourse(course, progress({ levels: { a: { 3: 2 } } }), new Set(['a']));
    expect(result.levels[0]).toMatchObject({ status: 'completed', stars: 2 });
    expect(result.lessons[0]?.stages_done).toBe(0);

    const before = { ...course, levels: [{ ...hard, status: 'completed', stars: 3 }] };
    expect(offlineCourse(before, progress({ levels: { a: { 3: 0 } } }), new Set(['a'])).levels[0]).toMatchObject({
      status: 'completed',
      stars: 3,
    });
    expect(offlineCourse(course, progress({ levels: { a: { 3: 0 } } }), new Set(['a'])).levels[0]?.status).toBe('in_progress');
  });
});

describe('pickLevelRun', () => {
  it('bierze najwyżej tyle zadań, ile trzeba, i każde słówko raz', () => {
    const pool = Array.from({ length: 30 }, (_, i) => ({ id: `z${i}`, concept_id: i < 20 ? `s${i % 10}` : null }));
    const run = pickLevelRun(pool, 8);
    expect(run).toHaveLength(8);
    const words = run.map((e) => e.concept_id ?? e.id);
    expect(new Set(words).size).toBe(8);
    expect(pickLevelRun(pool.slice(0, 20), 99)).toHaveLength(10);
  });
});

describe('stageResult', () => {
  it('liczy jak baza: zaokrąglenie do trzech miejsc i progi gwiazdek', () => {
    expect(stageResult([true, true, true, true, false])).toMatchObject({ score: 0.8, stars: 1 });
    expect(stageResult(Array(15).fill(true))).toMatchObject({ stars: 3 });
    expect(stageResult([])).toMatchObject({ total: 1, stars: 0 });
  });
});
