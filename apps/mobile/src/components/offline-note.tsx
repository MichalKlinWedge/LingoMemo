import { LESSONS, plural } from '@lingomemo/core';

import { Body, Button, Card } from '@/components/ui';
import { tryAgain } from '@/features/offline/copy';

/**
 * Pasek „nie ma internetu” nad listą kursów i nad kursem. Dziecko ma wiedzieć dwie rzeczy: że to,
 * co zrobi, nie przepadnie, i dlaczego część lekcji jest szara.
 */
export function OfflineNote({ pending, onRetry }: { pending: number; onRetry: () => void }) {
  return (
    <Card>
      <Body>📴 Nie ma internetu. Możesz robić lekcje, które są w telefonie.</Body>
      {pending > 0 && (
        <Body muted>
          Do wysłania: {plural(pending, LESSONS)}. Punkty i gwiazdki doliczymy, gdy wróci internet.
        </Body>
      )}
      <Button
        kind="quiet"
        label="Spróbuj połączyć"
        onPress={() => {
          tryAgain();
          onRetry();
        }}
      />
    </Card>
  );
}
