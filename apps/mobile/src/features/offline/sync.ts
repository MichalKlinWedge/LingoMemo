import { dbErrorMessage, NO_CONNECTION } from '@lingomemo/core';
import type { Json } from '@lingomemo/db';
import { useEffect } from 'react';
import { AppState } from 'react-native';

import { barChanged } from '@/features/stats/load';
import { supabase } from '@/lib/supabase';

import { pendingSessions, removePending } from './store';

/**
 * Wysyłka odpowiedzi udzielonych bez sieci. Idą surowe odpowiedzi i ich czas — bez werdyktów,
 * punktów i gwiazdek, bo te liczy baza (`sync_offline_session`).
 */

/** Podejście, które właśnie trwa. Nie wysyłamy go w połowie: klucz da się zużyć tylko raz. */
let current: string | null = null;
export const setCurrentSession = (key: string | null) => {
  current = key;
};

const EVERY_MS = 60_000;
let running: Promise<void> | null = null;

async function sendAll(userId: string): Promise<void> {
  let sent = false;
  for (const session of pendingSessions(userId)) {
    if (session.key === current) continue;
    const { error } = await supabase.rpc('sync_offline_session', {
      p_pack: session.packId,
      p_key: session.key,
      p_stage: session.stage,
      p_level: session.level,
      p_started_at: session.startedAt,
      // Typ z generatora nie wie, że ten argument może być pusty (podejście przerwane w połowie).
      p_finished_at: session.finishedAt as string,
      p_sent_at: new Date().toISOString(),
      p_answers: session.answers as unknown as Json,
    });
    if (error) {
      if (dbErrorMessage(error) === NO_CONNECTION) break;
      // Odmowa z bazy dotyczy tej jednej lekcji. Zostaje w telefonie i spróbuje znowu później,
      // a następne idą dalej.
      continue;
    }
    removePending(userId, session.key);
    sent = true;
  }
  if (sent) barChanged();
}

/** Wysyła, co czeka. Równoległe wołania dostają tę samą wysyłkę, a nie drugą. */
export function sendPending(userId: string): Promise<void> {
  running ??= sendAll(userId)
    .catch(() => undefined)
    .finally(() => {
      running = null;
    });
  return running;
}

/**
 * Próby w tle: po powrocie do aplikacji i co minutę, dopóki coś czeka. Modułu, który zgłasza powrót
 * sieci, w aplikacji nie ma, a jego dołożenie znaczyłoby nowy APK — pytanie co minutę wystarcza.
 */
export function usePendingSync(userId: string | null): void {
  useEffect(() => {
    if (userId === null) return;
    const attempt = () => {
      if (AppState.currentState === 'active' && pendingSessions(userId).length > 0) void sendPending(userId);
    };
    attempt();
    const timer = setInterval(attempt, EVERY_MS);
    const listener = AppState.addEventListener('change', attempt);
    return () => {
      clearInterval(timer);
      listener.remove();
    };
  }, [userId]);
}
