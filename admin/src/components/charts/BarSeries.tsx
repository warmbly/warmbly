// A bar chart over time, one or more series stacked. CSS bars, no chart
// library. Hover, touch or the arrow keys move one readout that lists every
// series at that point.

import { useState, type KeyboardEvent, type ReactNode } from "react";
import { formatCompact, formatNum } from "@/lib/format";
import { cn } from "@/lib/utils";

export interface BarSeriesDef {
    label: string;
    // Background class of the bar and its legend swatch.
    color: string;
    values: number[];
}

interface Props {
    // What the chart shows, for screen readers.
    label: string;
    labels: string[];
    // Longer names for the readout; defaults to labels.
    titles?: string[];
    series: BarSeriesDef[];
    height?: string;
    // How many x labels to aim for.
    ticks?: number;
    footer?: (index: number) => ReactNode;
}

// Rounds a peak up so the gridline labels read as round numbers.
function niceCeil(n: number): number {
    if (n <= 2) return 2;
    const p = 10 ** Math.floor(Math.log10(n));
    return ([1, 2, 4, 6, 8, 10].find((s) => n / p <= s) ?? 10) * p;
}

export function BarSeries({ label, labels, titles, series, height = "h-36", ticks = 7, footer }: Props) {
    const [active, setActive] = useState<number | null>(null);
    const count = labels.length;
    const totals = labels.map((_, i) => series.reduce((sum, s) => sum + (s.values[i] ?? 0), 0));
    const max = niceCeil(Math.max(0, ...totals));
    const step = Math.max(1, Math.ceil(count / ticks));
    const index = active === null ? null : Math.min(active, count - 1);

    function onKeyDown(e: KeyboardEvent) {
        if (e.key === "Escape") return setActive(null);
        const move = e.key === "ArrowRight" ? 1 : e.key === "ArrowLeft" ? -1 : 0;
        if (!move) return;
        e.preventDefault();
        setActive((i) => Math.max(0, Math.min(count - 1, (i ?? count) + (i === null && move > 0 ? -1 : move))));
    }

    return (
        <div className="flex gap-2">
            <div aria-hidden className={cn("relative w-9 shrink-0 text-[10.5px] tabular-nums text-subtle-foreground", height)}>
                {[max, max / 2, 0].map((t, i) => (
                    <span key={t} className="absolute right-0 -translate-y-1/2 leading-none" style={{ top: `${i * 50}%` }}>
                        {formatCompact(t)}
                    </span>
                ))}
            </div>
            <div className="min-w-0 flex-1">
                <div
                    role="img"
                    aria-label={`${label}: ${series.map((s) => `${s.label} ${formatNum(s.values.reduce((a, b) => a + b, 0))}`).join(", ")}`}
                    tabIndex={0}
                    onKeyDown={onKeyDown}
                    onBlur={() => setActive(null)}
                    onPointerLeave={() => setActive(null)}
                    className={cn("relative rounded-sm outline-none focus-visible:ring-2 focus-visible:ring-ring/40", height)}
                >
                    {[0, 50, 100].map((top) => (
                        <div
                            key={top}
                            className={cn("pointer-events-none absolute inset-x-0 h-px", top === 100 ? "bg-border-strong" : "bg-border/70")}
                            style={{ top: `${top}%` }}
                        />
                    ))}
                    <div className="relative flex h-full items-end">
                        {labels.map((l, i) => (
                            <div
                                key={l + i}
                                onPointerEnter={() => setActive(i)}
                                onPointerDown={() => setActive(i)}
                                className={cn("flex h-full min-w-0 flex-1 items-end justify-center rounded-[3px] px-px", index === i && "bg-accent")}
                            >
                                {totals[i] > 0 && (
                                    <div
                                        className="flex min-h-[2px] w-full max-w-6 flex-col gap-[2px] overflow-hidden rounded-t-[3px]"
                                        style={{ height: `${(totals[i] / max) * 100}%` }}
                                    >
                                        {series.map(
                                            (s) =>
                                                (s.values[i] ?? 0) > 0 && (
                                                    <div key={s.label} className={s.color} style={{ flex: `${s.values[i]} 0 0` }} />
                                                ),
                                        )}
                                    </div>
                                )}
                            </div>
                        ))}
                    </div>
                    {index !== null && (
                        <div
                            className="pointer-events-none absolute -top-2 z-10 w-max max-w-56 -translate-y-full rounded-md bg-popover px-2.5 py-2 text-xs text-popover-foreground shadow-popover"
                            style={
                                index < count / 2
                                    ? { left: `${(index / count) * 100}%` }
                                    : { right: `${((count - 1 - index) / count) * 100}%` }
                            }
                        >
                            <div className="mb-1 text-muted-foreground">{titles?.[index] ?? labels[index]}</div>
                            {series.map((s) => (
                                <div key={s.label} className="flex items-center gap-1.5">
                                    <span className={cn("h-0.5 w-2.5 shrink-0 rounded-full", s.color)} />
                                    <span className="font-semibold tabular-nums">{formatNum(s.values[index])}</span>
                                    <span className="text-muted-foreground">{s.label}</span>
                                </div>
                            ))}
                            {footer?.(index)}
                        </div>
                    )}
                </div>
                <div aria-hidden className="mt-2 flex h-3.5 text-[10.5px] leading-none tabular-nums text-subtle-foreground">
                    {labels.map((l, i) => (
                        <div key={l + i} className="relative min-w-0 flex-1">
                            {(count - 1 - i) % step === 0 && (
                                <span
                                    className={cn(
                                        "absolute whitespace-nowrap",
                                        count > 4 && i === count - 1 ? "right-0" : "left-1/2 -translate-x-1/2",
                                    )}
                                >
                                    {l}
                                </span>
                            )}
                        </div>
                    ))}
                </div>
            </div>
        </div>
    );
}

export function ChartLegend({ items }: { items: { label: string; color: string; value?: string }[] }) {
    return (
        <div className="flex flex-wrap items-center gap-x-5 gap-y-1.5 text-xs text-muted-foreground">
            {items.map((it) => (
                <span key={it.label} className="inline-flex items-center gap-1.5">
                    <span className={cn("size-2 rounded-[2px]", it.color)} />
                    {it.label}
                    {it.value !== undefined && <span className="font-medium tabular-nums text-foreground">{it.value}</span>}
                </span>
            ))}
        </div>
    );
}
