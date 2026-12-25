import type { AnswerKey, OfflineProgress } from '@lingomemo/core';
import { Storage } from 'expo-sqlite/kv-store';

import type { Answer, Exercise } from '@/features/lesson/api';

/**
 * Wszystko, co telefon trzyma na czas bez internetu: kopie ekranów, pobrane lekcje i odpowiedzi
 * czekające na wysłanie. Magazyn klucz–wartość z `expo-sqlite`, które i tak jest w aplikacji
 * (trzyma sesję), więc nie trzeba nowego APK.
 *
 * Każdy klucz zaczyna się od identyfikatora ucznia: z jednego tabletu korzysta czasem dwoje dzieci,
 * a odpowiedzi jednego nie mogą pójść z konta drugiego.
 */

export type PackExercise = Exercise & { key: AnswerKey };

/** Lekcja w postaci, w jakiej wydaje ją `get_offline_pack`. */
export type Pack = {
  packId: string;
  lessonId: string;
  title: string;
  courseSlug: string;
  sourceLang: string;
  targetLang: string;
  autoNextSeconds: number;
  stages: { nr: number; exercises: PackExercise[] }[];
  /** Cała pula poziomu średniego i trudnego. Jedno wejście losuje z niej `levelRunSize` zadań. */
  levels: { level: number; exercises: PackExercise[] }[];
  levelRunSize: number;
};

/** Podejście do etapu zrobione bez sieci. Zapisane po KAŻDEJ odpowiedzi, więc przeżywa zamknięcie. */
export type PendingSession = {
  key: string;
  packId: string;
  lessonId: string;
  courseSlug: string;
  stage: number;
  level: number;
  startedAt: string;
  /** `null`, gdy dziecko wyszło w połowie. */
  finishedAt: string | null;
  answers: {
    exerciseId: string;
    answer: Answer;
    responseMs: number | null;
    at: string;
    /** Telefon poprosił wtedy o poprawkę, zamiast ocenić. */
    retry: boolean;
  }[];
};

const path = (userId: string, ...rest: string[]) => ['offline', userId, ...rest].join('/');

function read<T>(key: string): T | null {
  const raw = Storage.getItemSync(key);
  if (raw === null) return null;
  try {
    return JSON.parse(raw) as T;
  } catch {
    return null;
  }
}

const write = (key: string, value: unknown) => Storage.setItemSync(key, JSON.stringify(value));

/** Identyfikatory zapisane pod wspólnym przedrostkiem. */
const list = (prefix: string): string[] =>
  Storage.getAllKeysSync()
    .filter((key) => key.startsWith(`${prefix}/`))
    .map((key) => key.slice(prefix.length + 1));

// --- kopie ekranów ---

export const readCopy = <T>(userId: string, name: string) => read<T>(path(userId, 'kopia', name));
export const writeCopy = (userId: string, name: string, value: unknown) =>
  write(path(userId, 'kopia', name), value);

// --- pobrane lekcje ---

export const readPack = (userId: string, lessonId: string) => read<Pack>(path(userId, 'paczka', lessonId));
export const writePack = (userId: string, pack: Pack) => write(path(userId, 'paczka', pack.lessonId), pack);
export const removePack = (userId: string, lessonId: string) =>
  void Storage.removeItemSync(path(userId, 'paczka', lessonId));
export const downloadedLessons = (userId: string): Set<string> => new Set(list(path(userId, 'paczka')));

export const savedPacks = (userId: string): Pack[] =>
  [...downloadedLessons(userId)]
    .map((lessonId) => readPack(userId, lessonId))
    .filter((pack): pack is Pack => pack !== null);

// --- odpowiedzi do wysłania ---

export const writePending = (userId: string, session: PendingSession) =>
  write(path(userId, 'wyslij', session.key), session);
export const removePending = (userId: string, key: string) =>
  void Storage.removeItemSync(path(userId, 'wyslij', key));

/** W kolejności nauki: lekcja druga nie może dojechać do bazy przed pierwszą. */
export const pendingSessions = (userId: string): PendingSession[] =>
  list(path(userId, 'wyslij'))
    .map((key) => read<PendingSession>(path(userId, 'wyslij', key)))
    .filter((session): session is PendingSession => session !== null && session.answers.length > 0)
    .sort((a, b) => a.startedAt.localeCompare(b.startedAt));

// --- gwiazdki zdobyte bez sieci ---
//
// Osobno od odpowiedzi: po wysłaniu odpowiedzi znikają, a kopia ekranu kursu jest jeszcze sprzed
// lekcji. Gdyby sieć padła akurat wtedy, dziecko zobaczyłoby lekcję bez zdobytych gwiazdek.

export const readProgress = (userId: string, courseSlug: string): OfflineProgress =>
  read<OfflineProgress>(path(userId, 'postep', courseSlug)) ?? { stages: {}, levels: {} };
export const writeProgress = (userId: string, courseSlug: string, progress: OfflineProgress) =>
  write(path(userId, 'postep', courseSlug), progress);
export const clearProgress = (userId: string, courseSlug: string) =>
  void Storage.removeItemSync(path(userId, 'postep', courseSlug));
