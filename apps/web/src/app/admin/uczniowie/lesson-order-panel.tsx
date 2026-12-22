"use client";

import { useActionState } from "react";

import { setLessonOrderAction } from "@/app/admin/uczniowie/actions";
import { Form, Status, SubmitButton, type FormState } from "@/components/forms";

/**
 * Prawo do dowolnej kolejności lekcji w dziale. Regułę trzyma baza (`is_lesson_unlocked`), więc
 * działa od razu i na stronie, i w telefonie — tutaj jest tylko przełącznik.
 */
export function LessonOrderPanel({ userId, enabled }: { userId: string; enabled: boolean }) {
  const [state, action] = useActionState(setLessonOrderAction, {} as FormState);

  return (
    <section className="card flex flex-col gap-4 p-5">
      <h2 className="card-title">Kolejność lekcji</h2>

      <p className="text-base text-zinc-600 dark:text-zinc-400">
        Zwykle lekcja otwiera się po skończeniu poprzedniej. Z tym prawem dziecko wybiera dowolną
        lekcję w otwartym dziale. Następny dział dalej otwiera dopiero zdany test działu, a test
        czeka na wszystkie lekcje.
      </p>

      <Form action={action} state={state} className="flex flex-col gap-4">
        <input type="hidden" name="user_id" value={userId} />
        <label className="flex items-center gap-3">
          <input
            type="checkbox"
            name="free_lesson_order"
            defaultChecked={enabled}
            className="h-6 w-6"
          />
          <span className="font-semibold">Dowolna kolejność lekcji w dziale</span>
        </label>
        <Status state={state} />
        <SubmitButton pendingLabel="Zapisuję…">Zapisz kolejność</SubmitButton>
      </Form>
    </section>
  );
}
