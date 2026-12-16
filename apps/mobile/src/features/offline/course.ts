import { offlineCourse } from '@lingomemo/core';

import { type CourseData, loadCourse, loadMyCourses, type MyCourse } from '@/features/courses/load';

import { type Copied, withCopy } from './copy';
import { clearProgress, downloadedLessons, pendingSessions, readCopy, readProgress } from './store';

const courseCopy = (slug: string) => `kurs/${slug}`;

/**
 * Kurs z ostatniej kopii z dołożonym tym, co zrobione bez sieci. Zamków tu nie ma: otwarte jest
 * wszystko, co leży w telefonie — także poziomy, testy i działy, które z siecią jeszcze czekają.
 */
export function localCourse(userId: string, courseSlug: string): CourseData | null {
  const copy = readCopy<CourseData>(userId, courseCopy(courseSlug));
  if (copy === null) return null;
  const progress = readProgress(userId, courseSlug);
  const downloaded = downloadedLessons(userId);
  const course = offlineCourse(copy, progress, downloaded);

  // Test powtórkowy nie zamyka bez sieci kursu, ale da się go zrobić — raz, bo drugi raz byłby tym
  // samym zestawem. Nowy ułoży baza po wysłaniu odpowiedzi.
  const review = copy.gate?.lessonId ?? null;
  const reviewOpen =
    review !== null &&
    downloaded.has(review) &&
    progress.stages[review] === undefined &&
    (copy.gate?.due ?? 0) > 0;

  return {
    ...copy,
    ...course,
    gate: copy.gate && { ...copy.gate, active: false, testOpen: reviewOpen, due: reviewOpen ? copy.gate.due : 0 },
    unlockLeft: 0,
    done: course.lessons.filter((lesson) => lesson.status === 'completed').length,
  };
}

export async function openMyCourses(userId: string): Promise<Copied<MyCourse[]>> {
  const result = await withCopy(userId, 'kursy', () => loadMyCourses(userId));
  if (!result.ok || !result.offline) return result;
  // Bramka powtórek bez sieci nie zamyka, więc karta kursu nie może wyglądać na zamkniętą.
  return { ...result, value: result.value.map((course) => ({ ...course, gate: null })) };
}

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
