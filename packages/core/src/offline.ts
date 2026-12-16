import { starsFor } from './scoring.ts';

/**
 * Stan kursu na telefonie bez internetu: ostatnia kopia z bazy z dołożonym tym, co dziecko zrobiło
 * od tamtej pory. Reguły zamków liczy normalnie baza (`is_lesson_unlocked`) — tutaj jest tylko tyle,
 * ile trzeba, żeby w podróży po skończonej lekcji otworzyła się następna. Po powrocie sieci ten stan
 * idzie do kosza, a ekran pokazuje znowu to, co mówi baza.
 */

/** Gwiazdki etapów: identyfikator lekcji -> (numer etapu -> gwiazdki). */
export type StageStars = Record<string, Record<number, number>>;

export type OfflineLesson = {
  id: string;
  kind: string;
  status: string | null;
  stars: number | null;
  stage_count: number | null;
  stages_done: number | null;
  is_unlocked: boolean | null;
  is_unlockable: boolean | null;
  prerequisite_lesson_id: string | null;
};

/** Suma dwóch map gwiazdek — z każdego etapu zostaje lepszy wynik, tak jak w bazie. */
export function mergeStageStars(base: StageStars, extra: StageStars): StageStars {
  const merged: StageStars = { ...base };
  for (const [lesson, stages] of Object.entries(extra)) {
    const row = { ...merged[lesson] };
    for (const [nr, stars] of Object.entries(stages)) {
      row[Number(nr)] = Math.max(row[Number(nr)] ?? 0, stars);
    }
    merged[lesson] = row;
  }
  return merged;
}

/** Numery etapów z co najmniej jedną gwiazdką, czyli zaliczonych. */
export function passedStages(stars: Record<number, number> | undefined, stages: number): number[] {
  return Array.from({ length: stages }, (_, i) => i + 1).filter((nr) => (stars?.[nr] ?? 0) > 0);
}

/**
 * @param courseClosed czy w ostatniej kopii stała bramka powtórek. Zostaje zamknięta także bez
 *   sieci — inaczej wyłączenie Wi-Fi byłoby sposobem na ominięcie powtórek.
 */
export function offlineCourse<L extends OfflineLesson>(
  lessons: L[],
  base: StageStars,
  local: StageStars,
  downloaded: ReadonlySet<string>,
  courseClosed: boolean,
): { lessons: L[]; stageStars: StageStars } {
  const stageStars = mergeStageStars(base, local);
  const passed = new Map(
    lessons.map((lesson) => [lesson.id, passedStages(stageStars[lesson.id], lesson.stage_count ?? 1)]),
  );
  const isDone = (lesson: L) =>
    lesson.status === 'completed' || (passed.get(lesson.id)?.length ?? 0) >= (lesson.stage_count ?? 1);
  const done = new Set(lessons.filter(isDone).map((lesson) => lesson.id));

  return {
    stageStars,
    lessons: lessons.map((lesson) => {
      const before = lesson.prerequisite_lesson_id;
      const open = lesson.is_unlocked === true || before === null || done.has(before);
      const stars = Object.values(stageStars[lesson.id] ?? {});
      return {
        ...lesson,
        status: done.has(lesson.id) ? 'completed' : lesson.status,
        // Baza liczy gwiazdki lekcji ze średniej etapów. Telefon zna same gwiazdki, więc pokazuje
        // najsłabszy etap: to nigdy nie jest więcej, niż potem policzy baza.
        stars:
          done.has(lesson.id) && lesson.status !== 'completed' ? Math.min(...stars) : lesson.stars,
        stages_done: passed.get(lesson.id)?.length ?? 0,
        is_unlocked: !courseClosed && lesson.kind === 'standard' && downloaded.has(lesson.id) && open,
        is_unlockable: false,
      };
    }),
  };
}

/** Wynik etapu z listy ocen — ten sam rachunek co w `finish_lesson_session`. */
export function stageResult(answers: boolean[]): { total: number; correct: number; score: number; stars: 0 | 1 | 2 | 3 } {
  const total = Math.max(answers.length, 1);
  const correct = answers.filter(Boolean).length;
  const score = Math.round((correct / total) * 1000) / 1000;
  return { total, correct, score, stars: starsFor(score) };
}
