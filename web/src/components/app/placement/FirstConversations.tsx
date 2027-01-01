import { useState } from "react";
import useWarmupPlacement from "@/lib/api/hooks/app/analytics/useWarmupPlacement";
import type { FirstConversationPlacement } from "@/lib/api/models/app/analytics/WarmupPlacement";
import type { PlacementTestDetail } from "@/lib/api/models/app/placement/Placement";
import { cn } from "@/lib/utils";
import { GROUP_LABEL, GROUP_ORDER, RANGES, fmtNum, utcWindow, type GroupFilter, type RangeKey } from "./placement";
import { RangeTabs } from "./PlacementCharts";
import { MANAGED_PROVIDERS } from "./tests/placementTests";

type Outcome = Omit<FirstConversationPlacement, "group"> & { label: string };
const columns = [
    ["sent", "Sent", "text-slate-900"],
    ["inbox", "Inbox", "text-emerald-700"],
    ["tabs", "Tabs", "text-violet-600"],
    ["spam", "Spam", "text-rose-600"],
    ["other", "Other", "text-slate-600"],
    ["unobserved", "Unobserved", "text-slate-600"],
] as const;

function Outcomes({ rows }: { rows: Outcome[] }) {
    return (
        <div className="divide-y divide-slate-200/60">
            {rows.map((row) => (
                <div key={row.label} className="flex flex-col gap-2 py-3 lg:flex-row lg:items-center lg:gap-4">
                    <h4 className="text-[12.5px] font-medium text-slate-900 lg:w-36">{row.label}</h4>
                    <dl className="grid min-w-0 flex-1 grid-cols-3 gap-x-2 gap-y-2 sm:grid-cols-6">
                        {columns.map(([key, title, tone]) => (
                            <div key={key} className="min-w-0">
                                <dt className="text-[11px] text-slate-500 break-words">{title}</dt>
                                <dd className={cn("text-[16px] tabular-nums", row[key] ? tone : "text-slate-400")}>{fmtNum(row[key])}</dd>
                            </div>
                        ))}
                    </dl>
                </div>
            ))}
            <p className="pt-2 text-[11.5px] text-slate-500 leading-relaxed">
                Other covers archived mail, custom folders and unknown folders. Unobserved means no matching receipt was recorded.
                These counts describe the participating mailboxes. A prospect’s filters may differ.
            </p>
        </div>
    );
}

export function FirstConversations({ data, group = "all" }: { data?: FirstConversationPlacement[]; group?: GroupFilter }) {
    const rows = GROUP_ORDER.flatMap((g) => {
        const row = data?.find((r) => r.group === g);
        return row && (group === "all" || g === group) ? [{ ...row, label: GROUP_LABEL[g] }] : [];
    });
    const total = rows.reduce((sum, r) => sum + r.sent, 0);
    return (
        <section className="border-y border-slate-200/60 px-5 py-4">
            <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1">
                <h3 className="text-[13px] font-medium text-slate-900">First conversations</h3>
                {total > 0 && <span className="text-[11px] text-slate-500 tabular-nums">{fmtNum(total)} warmup opener{total === 1 ? "" : "s"}</span>}
            </div>
            <p className="mt-1 text-[11.5px] leading-relaxed text-slate-500">
                The first folder seen when two mailboxes have no earlier warmup or managed test between them in Warmbly’s retained records.
                Replies and repeat conversations are excluded. This uses existing warmup mail and sends nothing extra.
            </p>
            {rows.length ? <Outcomes rows={rows} /> : (
                <p className="mt-3 text-[12px] text-slate-600">
                    {data ? "No qualifying first conversations in this window. New ones appear automatically." : "First conversations are unavailable on this API version."}
                </p>
            )}
        </section>
    );
}

export function AutomaticInsights() {
    const [range, setRange] = useState<RangeKey>("30d");
    const { from, to } = utcWindow(RANGES.find((r) => r.key === range)?.days ?? 30);
    const query = useWarmupPlacement(undefined, from, to);
    return (
        <div className="min-h-0 flex-1 overflow-y-auto">
            <div className="flex flex-wrap items-center justify-between gap-2 px-5 py-3">
                <span className="text-[12px] text-slate-600">All workspace senders · UTC</span>
                <RangeTabs value={range} onChange={setRange} />
            </div>
            {query.isPending || query.isPlaceholderData ? (
                <p role="status" className="px-5 py-4 text-[12px] text-slate-500">Loading first conversations…</p>
            ) : query.isError ? (
                <p role="alert" className="px-5 py-4 text-[12px] text-slate-600">
                    Couldn’t load first conversations.{" "}
                    <button type="button" className="text-sky-700 hover:underline" onClick={() => query.refetch()}>Retry</button>
                </p>
            ) : (
                <FirstConversations data={query.data.first_conversations} />
            )}
        </div>
    );
}

export function ManagedReport({ test }: { test: PlacementTestDetail }) {
    const providers = Object.entries(MANAGED_PROVIDERS)
        .filter(([id]) => test.managed_providers?.includes(id))
        .map(([, label]) => label);
    const rows = (test.families ?? []).map(({ label, counts: c }) => ({
        label,
        sent: c.total,
        inbox: c.inbox,
        tabs: c.promotions + c.other,
        spam: c.spam,
        other: (c.archive ?? 0) + (c.custom ?? 0) + (c.unknown ?? 0),
        unobserved: c.missing,
    }));
    return (
        <section className="px-5 py-4">
            <h2 className="text-[13px] font-medium text-slate-900">Managed placement by provider</h2>
            {providers.length > 0 && (
                <p className="mt-1 text-[12px] text-slate-700">
                    {providers.join(" and ")}
                    {test.gap_minutes ? ` · ${test.gap_minutes} min between emails plus 20–60 seconds` : ""}
                </p>
            )}
            <p role="status" className="mt-1 text-[12px] leading-relaxed text-slate-600">
                {test.status === "running"
                    ? `One run with ${test.summary.total} emails. Results appear together when all copies are accounted for or up to 30 minutes after the last send.`
                    : test.status === "cancelled"
                      ? "This test was cancelled. No provider report is available."
                    : test.managed_incomplete || rows.length === 0
                      ? "This test ended without a full sample. Each selected provider needs four confirmed sends for a report."
                      : "Each mailbox was a first conversation for this sender in Warmbly. These are the first folders observed. No automated replies or folder moves were requested."}
                {" "}The report keeps individual recipients and their results private.
            </p>
            {rows.length > 0 && <Outcomes rows={rows} />}
        </section>
    );
}
