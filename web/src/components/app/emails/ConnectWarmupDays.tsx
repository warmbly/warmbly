import { Checkbox } from "@/components/ui/checkbox";
import { warmupDaysLabel } from "@/lib/warmupSchedule";
import type { ImportBatch } from "./import/useImportSettings";
import WarmupDaysPicker from "./WarmupDaysPicker";

export default function ConnectWarmupDays({ batch, busy }: { batch: ImportBatch; busy: boolean }) {
    if (!batch.canWarmup) return null;
    const days = batch.settings.warmup_days ?? 0;
    return (
        <details className="rounded-md border border-slate-200 text-xs text-slate-700">
            <summary className="cursor-pointer px-3 py-2">
                Warmup sending days <span className="ml-1 font-medium text-slate-900">{warmupDaysLabel(days)}</span>
            </summary>
            <fieldset disabled={busy} className="min-w-0 space-y-2 border-t border-slate-100 p-3">
                <p>These days apply when you start warmup. Connecting alone leaves it off.</p>
                <WarmupDaysPicker value={days} onChange={(warmup_days) => batch.setSettings({ warmup_days })} />
                {batch.changed && !batch.loadFailed && (
                    <label className="flex items-center gap-2 cursor-pointer">
                        <Checkbox tone="slate" checked={batch.rememberNext} onChange={(e) => batch.setRememberNext(e.target.checked)} />
                        Remember these days for new mailboxes and imports in this workspace
                    </label>
                )}
            </fieldset>
            {batch.loadFailed && <p role="status" className="px-3 pb-2 text-amber-700">Couldn't load saved days. Changes apply to this mailbox only.</p>}
        </details>
    );
}
