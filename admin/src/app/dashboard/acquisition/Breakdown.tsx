// A small ranked list: one value per row, its signups as a bar, and how many pay.

import { useState } from "react";
import { Panel } from "@/components/ui/kit";
import { TONE_TEXT } from "@/lib/tones";
import { formatNum, formatShare } from "@/lib/format";
import { cn } from "@/lib/utils";
import type { AcquisitionRow } from "@/lib/api/client/admin/analytics";

const COLLAPSED_ROWS = 6;

export function Breakdown({
    title,
    description,
    rows,
    empty,
    names,
}: {
    title: string;
    description: string;
    rows: AcquisitionRow[];
    empty: string;
    names?: Record<string, string>;
}) {
    const [expanded, setExpanded] = useState(false);
    const peak = Math.max(1, ...rows.map((r) => r.signups));
    const shown = expanded ? rows : rows.slice(0, COLLAPSED_ROWS);
    return (
        <Panel title={title} description={description} bodyClassName="p-0">
            {rows.length === 0 ? (
                <p className="px-4 py-8 text-center text-[12.5px] text-muted-foreground">{empty}</p>
            ) : (
                <>
                    <div className="flex h-8 items-center justify-end gap-3 px-4 text-xs text-muted-foreground">
                        <span className="w-12 text-right">Signups</span>
                        <span className="w-20 text-right">Now paying</span>
                    </div>
                    <ul className="space-y-1 px-2 pb-2">
                        {shown.map((r) => (
                            <li key={r.value} className="relative flex h-8 items-center gap-3 px-2 text-[13px]">
                                <span
                                    className="absolute inset-y-0 left-0 rounded-[5px] bg-[var(--admin-accent-soft)] opacity-70"
                                    style={{ width: `${Math.max(2, (r.signups / peak) * 100)}%` }}
                                />
                                <span className="relative min-w-0 flex-1 truncate text-foreground" title={names?.[r.value] ?? r.value}>
                                    {names?.[r.value] ?? r.value}
                                </span>
                                <span className="relative w-12 text-right font-medium tabular-nums text-foreground">{formatNum(r.signups)}</span>
                                <span className="relative w-20 text-right tabular-nums">
                                    <span className={r.converted > 0 ? cn("font-medium", TONE_TEXT.success) : "text-subtle-foreground"}>
                                        {formatNum(r.converted)}
                                    </span>
                                    <span className="ml-1.5 inline-block w-9 text-xs text-muted-foreground">
                                        {r.converted > 0 ? formatShare(r.converted, r.signups) : ""}
                                    </span>
                                </span>
                            </li>
                        ))}
                    </ul>
                    {rows.length > COLLAPSED_ROWS && (
                        <button
                            type="button"
                            onClick={() => setExpanded((v) => !v)}
                            className="w-full border-t border-border px-4 py-2 text-left text-xs font-medium text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring/40 focus-visible:ring-inset"
                        >
                            {expanded ? "Show fewer" : `Show ${rows.length - COLLAPSED_ROWS} more`}
                        </button>
                    )}
                </>
            )}
        </Panel>
    );
}
