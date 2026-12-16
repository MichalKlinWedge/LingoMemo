import type { Session } from '@supabase/supabase-js';
import { useEffect, useState } from 'react';

import { storedSession, supabase } from '@/lib/supabase';

/**
 * Bieżąca sesja; `undefined` znaczy „jeszcze nie wiadomo" (trwa odczyt z magazynu).
 *
 * Zaczynamy od sesji z magazynu i do niej wracamy, gdy klient odda `null`: bez internetu nie umie
 * odświeżyć tokenu i zachowuje się tak, jakby nikt nie był zalogowany. Po prawdziwym wylogowaniu
 * magazyn jest pusty, więc `null` zostaje `null`.
 */
export function useSession(): Session | null | undefined {
  const [session, setSession] = useState<Session | null | undefined>(() => storedSession() ?? undefined);
  useEffect(() => {
    void supabase.auth.getSession().then(({ data }) => setSession(data.session ?? storedSession()));
    const { data } = supabase.auth.onAuthStateChange((_event, next) => setSession(next ?? storedSession()));
    return () => data.subscription.unsubscribe();
  }, []);
  return session;
}
