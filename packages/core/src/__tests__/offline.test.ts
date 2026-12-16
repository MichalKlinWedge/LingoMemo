import { describe, expect, it } from 'vitest';

import { offlineCourse, type OfflineLesson, stageResult } from '../offline.ts';

const lesson = (id: string, before: string | null, extra: Partial<OfflineLesson> = {}): OfflineLesson => ({
  id,
  kind: 'standard',
  status: 'new',
  stars: 0,
  stage_count: 2,
  stages_done: 0,
  is_unlocked: before === null,
  is_unlockable: false,
  prerequisite_lesson_id: before,
  ...extra,
});
const course = [lesson('a', null), lesson('b', 'a'), lesson('c', 'b')];
const all = new Set(['a', 'b', 'c']);
const open = (result: { lessons: OfflineLesson[] }) => result.lessons.filter((l) => l.is_unlocked).map((l) => l.id);

describe('offlineCourse', () => {
  it('otwiera następną lekcję dopiero po komplecie etapów', () => {
    expect(open(offlineCourse(course, {}, { a: { 1: 3 } }, all, false))).toEqual(['a']);
    expect(open(offlineCourse(course, {}, { a: { 1: 3, 2: 1 } }, all, false))).toEqual(['a', 'b']);
  });

  it('łączy etapy z bazy z etapami z telefonu i pokazuje słabszy wynik', () => {
    const result = offlineCourse(course, { a: { 1: 3 } }, { a: { 2: 2 } }, all, false);
    expect(result.lessons[0]).toMatchObject({ status: 'completed', stars: 2, stages_done: 2 });
  });

  it('etap bez gwiazdki nie jest zaliczony', () => {
    expect(open(offlineCourse(course, {}, { a: { 1: 3, 2: 0 } }, all, false))).toEqual(['a']);
  });

  it('zamyka to, czego nie ma w telefonie, i cały kurs przy bramce powtórek', () => {
    expect(open(offlineCourse(course, {}, { a: { 1: 3, 2: 3 } }, new Set(['a']), false))).toEqual(['a']);
    expect(open(offlineCourse(course, {}, {}, all, true))).toEqual([]);
  });

  it('testu działu bez sieci nie otwiera', () => {
    const test = lesson('t', null, { kind: 'test' });
    expect(open(offlineCourse([test], {}, {}, new Set(['t']), false))).toEqual([]);
  });
});

describe('stageResult', () => {
  it('liczy jak baza: zaokrąglenie do trzech miejsc i progi gwiazdek', () => {
    expect(stageResult([true, true, true, true, false])).toMatchObject({ score: 0.8, stars: 1 });
    expect(stageResult(Array(15).fill(true))).toMatchObject({ stars: 3 });
    expect(stageResult([])).toMatchObject({ total: 1, stars: 0 });
  });
});
