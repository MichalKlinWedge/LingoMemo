import { dbErrorMessage, NO_CONNECTION } from '@lingomemo/core';

import { prefetchPictures } from '@/components/picture';
import { boardCopy, loadBoard } from '@/features/words/load';
import { mediaUrl } from '@/lib/media';
import { supabase } from '@/lib/supabase';

import { hasLiveToken } from './copy';
import { type Pack, writeCopy, writePack } from './store';

/** Obrazki z zadań i z planszy słówek — bez nich „wskaż obrazek” jest bez sieci puste. */
function pictures(pack: Pack, words: { imagePath: string | null }[]): string[] {
  const options = pack.stages
    .flatMap((stage) => stage.exercises)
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

/**
 * Pobranie działu, lekcja po lekcji. Błąd jednej nie zatrzymuje reszty (poza brakiem sieci) —
 * lepiej mieć w podróży pięć lekcji z sześciu niż żadnej.
 *
 * @returns komunikat pierwszego błędu albo `null`
 */
export async function downloadLessons(
  userId: string,
  lessonIds: string[],
  onProgress: (done: number) => void,
): Promise<string | null> {
  if (!(await hasLiveToken())) return NO_CONNECTION;
  let failure: string | null = null;
  for (const [i, id] of lessonIds.entries()) {
    const error = await downloadLesson(userId, id).catch(() => 'Nie udało się zapisać lekcji w telefonie.');
    failure ??= error;
    if (error === NO_CONNECTION) break;
    onProgress(i + 1);
  }
  return failure;
}
