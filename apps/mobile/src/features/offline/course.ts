import { offlineCourse } from '@lingomemo/core';

import { type CourseData, loadCourse, loadMyCourses, type MyCourse } from '@/features/courses/load';

import { type Copied, withCopy } from './copy';
import { clearProgress, downloadedLessons, pendingSessions, readCopy, readProgress } from './store';

const courseCopy = (slug: string) => `kurs/${slug}`;

/** Kurs z ostatniej kopii z dołożonym tym, co zrobione bez sieci. */
export function localCourse(userId: string, courseSlug: string): CourseData | null {
  const copy = readCopy<CourseData>(userId, courseCopy(courseSlug));
  if (copy === null) return null;
  const { lessons, stageStars } = offlineCourse(
    copy.lessons,
    copy.stageStars,
    readProgress(userId, courseSlug),
    downloadedLessons(userId),
    copy.gate?.active === true,
  );
  return {
    ...copy,
    lessons,
    stageStars,
    // Poziom średni i trudny układa baza przy każdym wejściu na nowo, więc w paczce ich nie ma.
    levels: copy.levels.map((row) => ({ ...row, is_unlocked: false })),
    unlockLeft: 0,
    done: lessons.filter((lesson) => lesson.status === 'completed').length,
  };
}

export const isOpenOffline = (userId: string, courseSlug: string, lessonId: string): boolean =>
  localCourse(userId, courseSlug)?.lessons.find((lesson) => lesson.id === lessonId)?.is_unlocked === true;

export const openMyCourses = (userId: string): Promise<Copied<MyCourse[]>> =>
  withCopy(userId, 'kursy', () => loadMyCourses(userId));

/** Kurs z bazy, a bez internetu z kopii razem z tym, co zrobione od tamtej pory. */
export async function openCourse(slug: string, userId: string): Promise<Copied<CourseData>> {
  const result = await withCopy(userId, courseCopy(slug), async () => {
    const fresh = await loadCourse(slug, userId);
    // Baza zna już wszystko, co zrobiło się w podróży, więc własny zapis telefonu jest zbędny.
    // Jeśli coś z tego kursu dalej czeka, zostaje — inaczej zniknęłoby przy następnym braku sieci.
    if (fresh.ok && !pendingSessions(userId).some((session) => session.courseSlug === slug)) {
      clearProgress(userId, slug);
    }
    return fresh;
  });
  if (!result.ok || !result.offline) return result;
  return { ...result, value: localCourse(userId, slug) ?? result.value };
}
