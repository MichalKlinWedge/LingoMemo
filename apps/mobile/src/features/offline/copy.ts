import { NO_CONNECTION } from '@lingomemo/core';

import { supabase } from '@/lib/supabase';

import { readCopy, writeCopy } from './store';
import { sendPending } from './sync';

type Result<T> = { ok: true; value: T } | { ok: false; error: string };
export type Copied<T> = { ok: true; value: T; offline: boolean } | { ok: false; error: string };

/**
 * Ile czekamy na bazę, gdy w telefonie leży kopia. Bez kopii obowiązuje zwykły limit z klienta
 * Supabase — wtedy nie ma czego pokazać zamiast.
 */
const PATIENCE_MS = 4_000;

/**
 * Zaraz po nieudanej próbie czekamy już tylko chwilę: cztery sekundy „Wczytuję…” przed każdym etapem
 * byłyby w samolocie nie do zniesienia. Pierwsza udana odpowiedź bazy, nawet spóźniona, kasuje ten
 * stan, więc po powrocie sieci następny ekran jest już z bazy.
 */
const SHORT_PATIENCE_MS = 300;
const OFFLINE_FOR_MS = 60_000;
let offlineUntil = 0;

/** „Spróbuj połączyć”: następna próba ma dostać pełny czas. */
export const tryAgain = () => {
  offlineUntil = 0;
};

/**
 * Czy jest z czym iść do bazy. Token żyje godzinę i bez sieci nie ma jak go odświeżyć, a zapytanie
 * bez tokenu wraca PUSTE, nie z błędem — „nie masz żadnego kursu” nadpisałoby dobrą kopię.
 */
export async function hasLiveToken(): Promise<boolean> {
  const { data } = await supabase.auth.getSession();
  return data.session !== null;
}

/** Najpierw zaległe odpowiedzi, potem odczyt: inaczej ekran pokazałby stan sprzed podróży. */
export async function online<T>(userId: string, load: () => Promise<Result<T>>): Promise<Result<T>> {
  if (!(await hasLiveToken())) return { ok: false, error: NO_CONNECTION };
  await sendPending(userId);
  const result = await load();
  if (result.ok) offlineUntil = 0;
  return result;
}

/** Wynik z bazy albo `null`, gdy sieci nie ma lub odpowiada za wolno. */
export async function withinPatience<T>(fresh: Promise<Result<T>>): Promise<Result<T> | null> {
  const patience = Date.now() < offlineUntil ? SHORT_PATIENCE_MS : PATIENCE_MS;
  const late = new Promise<null>((resolve) => setTimeout(() => resolve(null), patience));
  const result = await Promise.race([fresh, late]);
  if (result === null || (!result.ok && result.error === NO_CONNECTION)) {
    offlineUntil = Date.now() + OFFLINE_FOR_MS;
    return null;
  }
  return result;
}

/** Dane ekranu z bazy, a bez internetu z ostatniej kopii. Inny błąd niż brak sieci widać zawsze. */
export async function withCopy<T>(
  userId: string,
  name: string,
  load: () => Promise<Result<T>>,
): Promise<Copied<T>> {
  const fresh = online(userId, load).then((result) => {
    if (result.ok) writeCopy(userId, name, result.value);
    return result;
  });

  const copy = readCopy<T>(userId, name);
  const result = copy === null ? await fresh : await withinPatience(fresh);
  if (result === null) return { ok: true, value: copy as T, offline: true };
  return result.ok ? { ...result, offline: false } : result;
}
