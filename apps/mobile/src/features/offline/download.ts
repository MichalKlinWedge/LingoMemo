import { dbErrorMessage, NO_CONNECTION } from '@lingomemo/core';
import { useSyncExternalStore } from 'react';

import { prefetchPictures } from '@/components/picture';
import { boardCopy, loadBoard } from '@/features/words/load';
import { mediaUrl } from '@/lib/media';
import { supabase } from '@/lib/supabase';

import { hasLiveToken } from './copy';
import { downloadedLessons, type Pack, writeCopy, writePack } from './store';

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
  if (error) return dbErrorMessage(error, 'Nie udało się pobrać lekcji.');
  const board = await loadBoard(lessonId);
  if (!board.ok) return board.error;

  const pack = data as unknown as Pack;
  const complete = await prefetchPictures(pictures(pack, board.value.words));
  writeCopy(userId, boardCopy(lessonId), board.value);
  // Paczka po planszy: jej obecność znaczy „tę lekcję da się zrobić bez sieci”. Brakujący obrazek
  // tego nie zmienia — zadanie z nim da się pominąć, a reszta lekcji działa.
  writePack(userId, pack);
  return complete ? null : 'Lekcje są w telefonie, ale brakuje części obrazków. Pobierz jeszcze raz.';
}

export type Download = {
  userId: string;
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
const listeners = new Set<() => void>();

function set(next: Download): void {
  state = next;
  for (const listener of listeners) listener();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
};

export const useDownload = (): Download | null => useSyncExternalStore(subscribe, () => state);

/**
 * Pobranie kursu, lekcja po lekcji. Po przerwanym pobieraniu bierze tylko brakujące; gdy jest już
 * komplet — odświeża wszystko. Błąd jednej lekcji nie zatrzymuje reszty (poza brakiem sieci):
 * lepiej mieć w podróży dziesięć lekcji z jedenastu niż żadnej.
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
  if (state?.busy === true) return;
  const saved = downloadedLessons(userId);
  const missing = lessonIds.filter((id) => !saved.has(id));
  const ids = [...(missing.length > 0 ? missing : lessonIds), ...(reviewId === null ? [] : [reviewId])];
  let current: Download = { userId, courseSlug, done: 0, total: ids.length, busy: true, failure: null };
  set(current);

  if (!(await hasLiveToken().catch(() => false))) {
    set({ ...current, busy: false, failure: NO_CONNECTION });
    return;
  }
  for (const id of ids) {
    const error = await downloadLesson(userId, id).catch(() => 'Nie udało się zapisać lekcji w telefonie.');
    current = { ...current, done: current.done + 1, failure: current.failure ?? error };
    if (error === NO_CONNECTION) break;
    set(current);
  }
  set({ ...current, busy: false });
}
