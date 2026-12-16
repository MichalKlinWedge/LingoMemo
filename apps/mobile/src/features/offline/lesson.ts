import { gradeAnswer, mergeStageStars, passedStages, stageResult } from '@lingomemo/core';
import type { Json } from '@lingomemo/db';

import { type LessonEngine, type Verdict } from '@/features/lesson/api';
import { type LessonData, loadLesson } from '@/features/lesson/load';

import { online, withinPatience } from './copy';
import { localCourse } from './course';
import {
  type Pack,
  type PackExercise,
  type PendingSession,
  readPack,
  readProgress,
  writePending,
  writeProgress,
} from './store';
import { sendPending, setCurrentSession } from './sync';

type Result<T> = { ok: true; value: T } | { ok: false; error: string };

function shuffled<T>(items: T[]): T[] {
  const copy = [...items];
  for (let i = copy.length - 1; i > 0; i -= 1) {
    const j = Math.floor(Math.random() * (i + 1));
    [copy[i], copy[j]] = [copy[j], copy[i]];
  }
  return copy;
}

/** Listy, których kolejność z siecią losuje baza przy każdym wydaniu zadania. */
const MIXED = ['options', 'tokens', 'pairsLeft', 'pairsRight', 'audio', 'words'];

function mixed(exercise: PackExercise): PackExercise {
  const payload = { ...exercise.payload };
  for (const name of MIXED) {
    const value = payload[name];
    if (Array.isArray(value)) payload[name] = shuffled<Json>(value);
  }
  return { ...exercise, payload };
}

/**
 * Silnik etapu bez sieci. Werdykt jest wstępny — pokazuje dziecku „Brawo” albo poprawną odpowiedź.
 * Do bazy pójdą same odpowiedzi i tam zostaną ocenione od nowa.
 */
function offlineEngine(userId: string, pack: Pack, stage: number): LessonEngine {
  const exercises = new Map(
    pack.stages.find((row) => row.nr === stage)?.exercises.map((row) => [row.id, row] as const) ?? [],
  );
  const retried = new Set<string>();
  const results: boolean[] = [];
  let session: PendingSession | null = null;

  return {
    start: (_lesson, key) => {
      session = {
        key,
        packId: pack.packId,
        lessonId: pack.lessonId,
        courseSlug: pack.courseSlug,
        stage,
        startedAt: new Date().toISOString(),
        finishedAt: null,
        answers: [],
      };
      setCurrentSession(key);
      return Promise.resolve({ ok: true, value: key });
    },

    submit: (_session, exerciseId, answer, responseMs) => {
      const exercise = exercises.get(exerciseId);
      if (session === null || exercise === undefined) {
        return Promise.resolve({ ok: false, error: 'Nie udało się sprawdzić odpowiedzi.' });
      }
      const graded = gradeAnswer(exercise.type, exercise.key, answer, retried.has(exerciseId));
      session.answers.push({
        exerciseId,
        answer,
        responseMs,
        at: new Date().toISOString(),
        retry: graded.retry,
      });
      writePending(userId, session);

      if (graded.retry) retried.add(exerciseId);
      else results.push(graded.correct);

      const verdict: Verdict = {
        ...graded,
        skipped: answer.skipped === true,
        points: graded.correct ? exercise.points : 0,
        correctAnswer: graded.correct || graded.retry ? null : exercise.key.shown,
        meaning: graded.retry ? null : exercise.key.meaning,
      };
      return Promise.resolve({ ok: true, value: verdict });
    },

    // Pulę podpowiedzi na dziś liczy baza, więc bez sieci przycisku nie ma (`hintsLeft` = 0).
    hint: () => Promise.resolve({ ok: false, error: 'Podpowiedzi działają tylko z internetem.' }),

    finish: () => {
      if (session === null) return Promise.resolve({ ok: false, error: 'Nie udało się zamknąć lekcji.' });
      session.finishedAt = new Date().toISOString();
      writePending(userId, session);

      const { total, correct, score, stars } = stageResult(results);
      const local = mergeStageStars(readProgress(userId, pack.courseSlug), {
        [pack.lessonId]: { [stage]: stars },
      });
      writeProgress(userId, pack.courseSlug, local);

      const known = localCourse(userId, pack.courseSlug)?.stageStars ?? local;
      const stages = pack.stages.length;
      const stagesDone = passedStages(known[pack.lessonId], stages).length;

      setCurrentSession(null);
      // Sieć mogła wrócić w trakcie etapu. Nie czekamy na to — podsumowanie ma stanąć od razu.
      void sendPending(userId);

      return Promise.resolve({
        ok: true,
        value: {
          hintsLeft: 0,
          unlockLeft: 0,
          summary: {
            total,
            correct,
            score,
            stars,
            passed: stars > 0,
            // Punktów, serii i odznak telefon nie zgaduje: policzy je baza po wysłaniu.
            xp: 0,
            streak: 0,
            badges: [],
            stage,
            stages,
            stagesDone,
            level: 1,
            lessonPassed: stagesDone >= stages,
            offline: true,
          },
        },
      });
    },

    leave: () => setCurrentSession(null),
  };
}

function fromPack(userId: string, pack: Pack, wanted: number | undefined): Result<LessonData> {
  const course = localCourse(userId, pack.courseSlug);
  if (course?.lessons.find((lesson) => lesson.id === pack.lessonId)?.is_unlocked !== true) {
    return { ok: false, error: 'Ta lekcja jest jeszcze zamknięta. Najpierw skończ poprzednią.' };
  }

  const stages = pack.stages.length;
  const done = new Set(passedStages(course.stageStars[pack.lessonId], stages));
  const firstOpen = pack.stages.map((row) => row.nr).find((nr) => !done.has(nr)) ?? 1;
  const stage = wanted !== undefined && wanted >= 1 && wanted <= stages ? wanted : firstOpen;

  return {
    ok: true,
    value: {
      title: pack.title,
      courseSlug: pack.courseSlug,
      sourceLang: pack.sourceLang,
      targetLang: pack.targetLang,
      exercises: (pack.stages.find((row) => row.nr === stage)?.exercises ?? []).map(mixed),
      stage,
      stages,
      level: 1,
      hintsLeft: 0,
      unlockLeft: 0,
      autoNextMs: pack.autoNextSeconds * 1000,
      badgeNames: {},
      engine: offlineEngine(userId, pack, stage),
    },
  };
}

/** Lekcja z bazy, a bez internetu z telefonu — o ile jest pobrana. */
export async function openLesson(
  lessonId: string,
  userId: string,
  wanted: { stage?: number; level?: number },
): Promise<Result<LessonData>> {
  const pack = readPack(userId, lessonId);
  const fresh = online(userId, () => loadLesson(lessonId, userId, wanted));
  if (pack === null) return fresh;

  const result = await withinPatience(fresh);
  if (result !== null) return result;
  if ((wanted.level ?? 1) > 1) {
    return { ok: false, error: 'Poziom średni i trudny potrzebuje internetu. Bez niego zrobisz poziom łatwy.' };
  }
  return fromPack(userId, pack, wanted.stage);
}

