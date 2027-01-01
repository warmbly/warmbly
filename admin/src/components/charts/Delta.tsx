import { ArrowDownRight, ArrowUpRight } from "lucide-react";
import { TONE_TEXT } from "@/lib/tones";
import { formatNum } from "@/lib/format";
import { cn } from "@/lib/utils";

// A count against the same length of time before it. Says so when there is nothing to compare with.
export function Delta({ now, before, days }: { now: number; before: number | null | undefined; days: number }) {
    if (before == null) return <>No earlier {days} days to compare</>;
    if (before === 0) return <>None in the {days} days before</>;
    return <PercentDelta pct={((now - before) / before) * 100} note={`from ${formatNum(before)}`} />;
}

export function PercentDelta({ pct, note }: { pct: number | null | undefined; note: string }) {
    if (pct == null) return null;
    const flat = Math.abs(pct) < 0.5;
    const Arrow = pct > 0 ? ArrowUpRight : ArrowDownRight;
    return (
        <span className="inline-flex items-center gap-1">
            {!flat && <Arrow className={cn("size-3", pct > 0 ? TONE_TEXT.success : TONE_TEXT.danger)} />}
            <span className={cn("font-medium tabular-nums", !flat && (pct > 0 ? TONE_TEXT.success : TONE_TEXT.danger))}>
                {flat ? "No change" : `${Math.abs(pct) < 1000 ? Math.abs(pct).toFixed(0) : "999+"}%`}
            </span>
            {note}
        </span>
    );
}
