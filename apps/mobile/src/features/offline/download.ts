import { dbErrorMessage, lessonsToDownload, NO_CONNECTION } from '@lingomemo/core';
import { useEffect, useSyncExternalStore } from 'react';
import { AppState } from 'react-native';

import { prefetchPictures } from '@/components/picture';
import { boardCopy, loadBoard } from '@/features/words/load';
import { mediaUrl } from '@/lib/media';
import { supabase } from '@/lib/supabase';

import { hasLiveToken } from './copy';
import { downloadedLessons, type Pack, removePack, savedPacks, writeCopy, writePack } from './store';

/** Kod, którym `get_offline_pack` mówi, że lekcja nie ma teraz żadnych zadań. */
const NO_EXERCISES = '22023';

/** Obrazki z zadań i z planszy słówek — bez nich „wskaż obrazek” jest bez sieci puste. */
function pictures(pack: Pack, words: { imagePath: string | null }[]): string[] {
  const options = [...pack.stages, ...pack.levels]
    .flatMap((part) => part.exercises)
    .filter((exercise) => exercise.type === 'image_choice')
    .flatMap((exercise) => (Array.isArray(exercise.payload.options) ? exercise.payload.options : []))
    .filter((option): option is string => typeof option === 'string');
  const paths = [...options, ...words.flatMap((word) => word.imagePath ?? [])];
  return [...new Set(paths)].map(mediaUrl).filter((url): url is string => url !== null);
}

async function downloadLesson(userId: string, lessonId: string): Promise<string | null> {
  const { data, error } = await supabase.rpc('get_offline_pack', { p_lesson: lessonId });
  if (error?.code === NO_EXERCISES && isStale(userId, lessonId)) {
    // Test powtórkowy, w którym nie ma już czego powtarzać. Stary zestaw jest do niczego: baza nie
    // przyjmie z niego odpowiedzi.
    removePack(userId, lessonId);
    setFresh(userId, lessonId);
    return null;
  }
  if (error) return dbErrorMessage(error, 'Nie udało się pobrać lekcji.');
  const board = await loadBoard(lessonId);
  if (!board.ok) return board.error;

  const pack = data as unknown as Pack;
  const complete = await prefetchPictures(pictures(pack, board.value.words));
  writeCopy(userId, boardCopy(lessonId), board.value);
  // Paczka po planszy: jej obecność znaczy „tę lekcję da się zrobić bez sieci”. Brakujący obrazek
  // tego nie zmienia — zadanie z nim da się pominąć, a reszta lekcji działa.
  writePack(userId, pack);
  setFresh(userId, lessonId);
  return complete ? null : 'Lekcje są w telefonie, ale brakuje części obrazków. Pobierz jeszcze raz.';
}

export type Download = {
  userId: string;
  /** `update`: telefon sam odświeża nieaktualne lekcje. */
  kind: 'download' | 'update';
  courseSlug: string;
  done: number;
  total: number;
  busy: boolean;
  /** Komunikat pierwszego błędu ostatniego pobierania. */
  failure: string | null;
};

/**
 * Stan pobierania poza ekranem: cały kurs idzie kilkanaście sekund, a dziecko może w tym czasie
 * wejść w lekcję i wrócić. Licznik ma wtedy dalej iść, a drugie dotknięcie nie może zacząć
 * pobierania od nowa.
 */
let state: Download | null = null;
/** Pobrane lekcje, których treść w bazie jest już inna. Konto obok, bo telefon miewa dwoje dzieci. */
let stale: { userId: string | null; lessons: ReadonlySet<string> } = { userId: null, lessons: new Set() };
const NONE: ReadonlySet<string> = new Set();
const listeners = new Set<() => void>();

const notify = () => {
  for (const listener of listeners) listener();
};

function set(next: Download): void {
  state = next;
  notify();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
};

const isBusy = () => state?.busy === true;
const staleLessons = (userId: string | null) => (stale.userId === userId ? stale.lessons : NONE);
const isStale = (userId: string, lessonId: string) => staleLessons(userId).has(lessonId);

function setFresh(userId: string, lessonId: string): void {
  if (!isStale(userId, lessonId)) return;
  stale = { userId, lessons: new Set([...stale.lessons].filter((id) => id !== lessonId)) };
  notify();
}

export const useDownload = (): Download | null => useSyncExternalStore(subscribe, () => state);
export const useStaleLessons = (userId: string): ReadonlySet<string> =>
  useSyncExternalStore(subscribe, () => staleLessons(userId));

/**
 * Pobranie podanych lekcji, jedna po drugiej. Błąd jednej nie zatrzymuje reszty (poza brakiem
 * sieci): lepiej mieć w podróży dziesięć lekcji z jedenastu niż żadnej.
 */
async function run(userId: string, courseSlug: string, ids: string[], kind: Download['kind']): Promise<void> {
  let current: Download = { userId, kind, courseSlug, done: 0, total: ids.length, busy: true, failure: null };
  set(current);

  // Odświeżania nikt nie zlecał, więc zerwana sieć nie jest błędem do pokazania. Lekcja zostaje
  // oznaczona jako nieaktualna i dojedzie przy następnej okazji.
  const visible = (error: string | null) => (kind === 'update' && error === NO_CONNECTION ? null : error);

  if (!(await hasLiveToken().catch(() => false))) {
    set({ ...current, busy: false, failure: visible(NO_CONNECTION) });
    return;
  }
  for (const id of ids) {
    const error = await downloadLesson(userId, id).catch(() => 'Nie udało się zapisać lekcji w telefonie.');
    current = { ...current, done: current.done + 1, failure: current.failure ?? visible(error) };
    if (error === NO_CONNECTION) break;
    set(current);
  }
  set({ ...current, busy: false });
}

/**
 * Pobranie kursu przyciskiem: brakujące i nieaktualne lekcje, a gdy jest komplet — wszystko od nowa.
 *
 * @param reviewId test powtórkowy kursu, gdy są zaległe słówka. Pobierany za każdym razem, bo jego
 *   zestaw zależy od dnia.
 */
export async function downloadCourse(
  userId: string,
  courseSlug: string,
  lessonIds: string[],
  reviewId: string | null,
): Promise<void> {
  if (isBusy()) return;
  const ids = lessonsToDownload(lessonIds, downloadedLessons(userId), staleLessons(userId));
  await run(userId, courseSlug, [...ids, ...(reviewId === null ? [] : [reviewId])], 'download');
}

/** Po udanym sprawdzeniu bez zmian tyle czekamy z następnym: ekran kursu otwiera się po każdej lekcji. */
const CHECK_EVERY_MS = 5 * 60_000;
let checked: { userId: string; at: number } | null = null;
let updating: Promise<void> | null = null;

async function checkAndUpdate(userId: string): Promise<void> {
  if (isBusy()) return;
  const recent = checked?.userId === userId && Date.now() - checked.at < CHECK_EVERY_MS;
  if (recent && staleLessons(userId).size === 0) return;

  const packs = savedPacks(userId);
  if (packs.length === 0 || !(await hasLiveToken())) return;
  const { data, error } = await supabase.rpc('stale_offline_packs', { p_packs: packs.map((pack) => pack.packId) });
  // Bez sieci nie ma czego odświeżać ani o czym mówić: telefon zapyta przy następnej okazji.
  if (error) return;
  checked = { userId, at: Date.now() };
  stale = { userId, lessons: new Set(data) };
  notify();

  for (const courseSlug of new Set(packs.map((pack) => pack.courseSlug))) {
    const ids = packs
      .filter((pack) => pack.courseSlug === courseSlug && isStale(userId, pack.lessonId))
      .map((pack) => pack.lessonId);
    // Dziecko mogło w międzyczasie samo dotknąć pobierania — ono bierze też nieaktualne lekcje.
    if (isBusy()) return;
    if (ids.length > 0) await run(userId, courseSlug, ids, 'update');
  }
}

/** Odświeża nieaktualne lekcje. Równoległe wołania dostają to samo odświeżanie, a nie drugie. */
export function updateStaleLessons(userId: string): Promise<void> {
  updating ??= checkAndUpdate(userId)
    .catch(() => undefined)
    .finally(() => {
      updating = null;
    });
  return updating;
}

/** Sprawdzenie przy starcie aplikacji i po powrocie do niej. Ekran kursu robi to jeszcze raz sam. */
export function useLessonUpdates(userId: string | null): void {
  useEffect(() => {
    if (userId === null) return;
    const attempt = () => {
      if (AppState.currentState === 'active') void updateStaleLessons(userId);
    };
    attempt();
    const listener = AppState.addEventListener('change', attempt);
    return () => listener.remove();
  }, [userId]);
}
