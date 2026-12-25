import { starsFor } from './scoring.ts';

/**
 * Stan kursu na telefonie bez internetu: ostatnia kopia z bazy z dołożonym tym, co dziecko zrobiło
 * od tamtej pory. Zamków bez sieci nie ma — otwarte jest wszystko, co leży w telefonie, razem
 * z poziomami i testami. Po powrocie sieci ten stan idzie do kosza, a ekran pokazuje znowu to,
 * co mówi baza.
 */

/** Gwiazdki: identyfikator lekcji -> (numer etapu albo poziomu -> gwiazdki). */
export type StageStars = Record<string, Record<number, number>>;

/** To, co zrobione bez sieci. Poziomy osobno, bo etap drugi i poziom drugi mają ten sam numer. */
export type OfflineProgress = { stages: StageStars; levels: StageStars };

export type OfflineLesson = {
  id: string;
  status: string | null;
  stars: number | null;
  stage_count: number | null;
  stages_done: number | null;
  is_unlocked: boolean | null;
  is_unlockable: boolean | null;
};

export type OfflineLevel = {
  lesson_id: string | null;
  level: number | null;
  status: string | null;
  stars: number | null;
  is_unlocked: boolean | null;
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

export function offlineCourse<L extends OfflineLesson, V extends OfflineLevel>(
  course: { lessons: L[]; levels: V[]; stageStars: StageStars },
  local: OfflineProgress,
  downloaded: ReadonlySet<string>,
): { lessons: L[]; levels: V[]; stageStars: StageStars } {
  const stageStars = mergeStageStars(course.stageStars, local.stages);

  return {
    stageStars,
    lessons: course.lessons.map((lesson) => {
      const stages = lesson.stage_count ?? 1;
      const passed = passedStages(stageStars[lesson.id], stages).length;
      const before = lesson.status === 'completed';
      const done = before || passed >= stages;
      return {
        ...lesson,
        status: done ? 'completed' : lesson.status,
        // Baza liczy gwiazdki lekcji ze średniej etapów. Telefon zna same gwiazdki, więc pokazuje
        // najsłabszy etap: to nigdy nie jest więcej, niż potem policzy baza.
        stars: done && !before ? Math.min(...Object.values(stageStars[lesson.id] ?? {})) : lesson.stars,
        stages_done: passed,
        is_unlocked: downloaded.has(lesson.id),
        is_unlockable: false,
      };
    }),
    levels: course.levels.map((row) => {
      const stars = local.levels[row.lesson_id ?? '']?.[row.level ?? 0];
      return {
        ...row,
        stars: Math.max(row.stars ?? 0, stars ?? 0),
        status:
          stars === undefined || row.status === 'completed' ? row.status : stars > 0 ? 'completed' : 'in_progress',
        is_unlocked: row.lesson_id !== null && downloaded.has(row.lesson_id),
      };
    }),
  };
}

/**
 * Co pobrać po dotknięciu przycisku kursu: lekcje, których w telefonie nie ma, i te, które się
 * zestarzały. Gdy jest komplet i wszystko aktualne — cały kurs od nowa.
 */
export function lessonsToDownload(
  course: readonly string[],
  downloaded: ReadonlySet<string>,
  stale: ReadonlySet<string>,
): string[] {
  const needed = course.filter((id) => !downloaded.has(id) || stale.has(id));
  return needed.length > 0 ? needed : [...course];
}

/** Kopia listy w losowej kolejności. */
export function shuffled<T>(items: readonly T[], random: () => number = Math.random): T[] {
  const copy = [...items];
  for (let i = copy.length - 1; i > 0; i -= 1) {
    const j = Math.floor(random() * (i + 1));
    [copy[i], copy[j]] = [copy[j]!, copy[i]!];
  }
  return copy;
}

/**
 * Jedno wejście na poziom średni albo trudny, wylosowane z całej puli: po jednym zadaniu na słówko,
 * najwyżej `size`. Ta sama reguła co `pick_level_exercises` w bazie.
 */
export function pickLevelRun<E extends { id: string; concept_id: string | null }>(
  pool: readonly E[],
  size: number,
  random?: () => number,
): E[] {
  const seen = new Set<string>();
  return shuffled(pool, random)
    .filter((exercise) => {
      const word = exercise.concept_id ?? exercise.id;
      if (seen.has(word)) return false;
      seen.add(word);
      return true;
    })
    .slice(0, size);
}

/** Wynik etapu z listy ocen — ten sam rachunek co w `finish_lesson_session`. */
export function stageResult(answers: boolean[]): { total: number; correct: number; score: number; stars: 0 | 1 | 2 | 3 } {
  const total = Math.max(answers.length, 1);
  const correct = answers.filter(Boolean).length;
  const score = Math.round((correct / total) * 1000) / 1000;
  return { total, correct, score, stars: starsFor(score) };
}
