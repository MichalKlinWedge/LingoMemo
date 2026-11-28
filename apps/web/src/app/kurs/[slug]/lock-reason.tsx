"use client";

import { useEffect, useRef, useState } from "react";

/**
 * Kółko „i” pod zamkniętą lekcją i okno z powodem zamka.
 *
 * Powód NIE stoi wypisany pod kafelkiem: zamknięte lekcje idą rzędami, więc to samo zdanie
 * powtarzałoby się kilkanaście razy na jednym ekranie (a przy zamkniętym dziale jeszcze raz
 * w jego nagłówku). Przeczytać trzeba je raz, i to przy tej lekcji, w którą dziecko właśnie
 * próbowało wejść — stąd kółko, a nie akapit.
 *
 * Dymek `title` tego nie załatwiał: na telefonie i na tablecie nie pokazuje się wcale, a to na
 * nich dziecko najczęściej klika w kłódkę.
 *
 * Okno jest natywnym `<dialog>` z `showModal()` — pułapka na fokus, Escape i tło blokujące
 * kliknięcia przychodzą z przeglądarki (tak samo jak w `unlock-lesson.tsx`).
 */
export function LockReason({ title, why }: { title: string; why: string }) {
  const [otwarte, setOtwarte] = useState(false);
  const okno = useRef<HTMLDialogElement>(null);

  useEffect(() => {
    if (otwarte) okno.current?.showModal();
    else okno.current?.close();
  }, [otwarte]);

  return (
    <>
      <button
        type="button"
        className="why-mark"
        aria-label={`${title} — dlaczego zamknięta?`}
        title="Dlaczego zamknięta?"
        onClick={() => setOtwarte(true)}
      >
        <span aria-hidden>i</span>
      </button>

      <dialog
        ref={okno}
        className="modal"
        aria-label="Dlaczego lekcja jest zamknięta"
        onClose={() => setOtwarte(false)}
      >
        <div className="flex flex-col gap-4">
          <h2 className="card-title">
            <span aria-hidden>🔒 </span>
            {title}
          </h2>
          <p className="text-base">{why}</p>
          <div className="flex justify-end">
            <button type="button" className="btn-primary" onClick={() => setOtwarte(false)}>
              Rozumiem
            </button>
          </div>
        </div>
      </dialog>
    </>
  );
}
