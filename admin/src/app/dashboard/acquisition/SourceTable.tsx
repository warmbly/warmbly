// Where people came from, one row per source or channel. Two readings of the
// same sources: everyone who signed up in the window and how far they got, or
// everyone who pays. Picking a row narrows the page to it.

import { useState } from "react";
import { EmptyState, Panel, Section, Segmented } from "@/components/ui/kit";
import { TONE_DOT, TONE_TEXT } from "@/lib/tones";
import { formatCents, formatNum, formatShare } from "@/lib/format";
import { cn } from "@/lib/utils";
import type { AcquisitionSource } from "@/lib/api/client/admin/analytics";
import { byChannel, CHANNEL_FILTER, channelInfo } from "./channels";

export type Lens = "signups" | "customers";

const COLLAPSED_ROWS = 10;

export function SourceTable({
    sources,
    selected,
    onSelect,
    lens,
    onLens,
    period,
}: {
    sources: AcquisitionSource[];
    selected: string;
    onSelect: (key: string) => void;
    lens: Lens;
    onLens: (lens: Lens) => void;
    period: string;
}) {
    const [group, setGroup] = useState<"source" | "channel">("source");
    const [expanded, setExpanded] = useState(false);

    const paying = lens === "customers";
    const all = (group === "channel" ? byChannel(sources) : [...sources])
        .filter((s) => (paying ? s.customers > 0 || s.new_customers > 0 : s.signups > 0))
        .sort((a, b) => (paying ? b.mrr_cents - a.mrr_cents || b.customers - a.customers : b.signups - a.signups));
    const rows = expanded ? all : all.slice(0, COLLAPSED_ROWS);
    const total = all.reduce((sum, s) => sum + (paying ? s.mrr_cents : s.signups), 0);
    const peak = Math.max(1, ...all.map((s) => (paying ? s.mrr_cents : s.signups)));
    const answered = sources.reduce((sum, s) => sum + s.answered, 0);

    const head = "h-9 px-3 text-right text-xs font-medium whitespace-nowrap text-muted-foreground";
    const cell = "px-3 text-right tabular-nums whitespace-nowrap";

    return (
        <Section
            title="Where they came from"
            description="Pick a row to narrow the whole page to it."
            actions={
                <div className="flex flex-wrap items-center gap-1.5">
                    <Segmented
                        value={lens}
                        onChange={onLens}
                        ariaLabel="Whom to show"
                        options={[
                            { value: "signups", label: "Signups" },
                            { value: "customers", label: "Paying customers" },
                        ]}
                    />
                    <Segmented
                        value={group}
                        onChange={setGroup}
                        ariaLabel="Group by"
                        options={[
                            { value: "source", label: "Source" },
                            { value: "channel", label: "Channel" },
                        ]}
                    />
                </div>
            }
        >
            <Panel bodyClassName="p-0">
                {all.length === 0 ? (
                    <EmptyState
                        title={paying ? "No paying customers yet" : "No signups in this period"}
                        hint={paying ? "A source appears here once one of its workspaces subscribes." : "Pick a longer period to see earlier signups."}
                    />
                ) : (
                    <div className="overflow-x-auto">
                        <table className="w-full min-w-[640px] text-[13px]">
                            <thead className="border-b border-border">
                                <tr>
                                    <th className={cn(head, "pl-4 text-left")}>{group === "channel" ? "Channel" : "Source"}</th>
                                    {paying ? (
                                        <>
                                            <th className={cn(head, "w-[24%] text-left")}>MRR</th>
                                            <th className={head}>Share of MRR</th>
                                            <th className={head}>Paying now</th>
                                            <th className={cn(head, "pr-4")}>New, {period}</th>
                                        </>
                                    ) : (
                                        <>
                                            <th className={cn(head, "w-[24%] text-left")}>Signups</th>
                                            <th className={head}>Share</th>
                                            <th className={head} title="Connected at least one mailbox">Connected</th>
                                            <th className={head} title="Sent at least one campaign email">Sent</th>
                                            <th className={cn(head, "pr-4")} title="Paying today">Now paying</th>
                                        </>
                                    )}
                                </tr>
                            </thead>
                            <tbody className="divide-y divide-border">
                                {rows.map((s) => {
                                    const channel = channelInfo(s.channel);
                                    const Icon = channel.icon;
                                    const value = paying ? s.mrr_cents : s.signups;
                                    const active = s.key === selected;
                                    const within = active || selected === CHANNEL_FILTER + s.channel;
                                    return (
                                        <tr
                                            key={s.key}
                                            onClick={() => onSelect(active ? "" : s.key)}
                                            className={cn("h-11 cursor-pointer transition-colors hover:bg-accent/60", within && "bg-accent")}
                                        >
                                            <td className="max-w-64 pl-4 pr-3">
                                                <button
                                                    type="button"
                                                    aria-pressed={active}
                                                    onClick={(e) => {
                                                        e.stopPropagation();
                                                        onSelect(active ? "" : s.key);
                                                    }}
                                                    title={channel.hint}
                                                    className="flex max-w-full items-center gap-2 rounded text-left outline-none focus-visible:ring-2 focus-visible:ring-ring/40"
                                                >
                                                    <Icon className="size-4 shrink-0 text-subtle-foreground" />
                                                    <span className="truncate font-medium text-foreground">{s.label}</span>
                                                    {group === "source" && s.channel !== "unknown" && channel.label !== s.label && (
                                                        <span className="hidden shrink-0 text-xs text-muted-foreground lg:inline">{channel.label}</span>
                                                    )}
                                                </button>
                                            </td>
                                            <td className="px-3">
                                                <div className="flex items-center gap-2.5">
                                                    <div className="h-2 min-w-0 flex-1">
                                                        <div
                                                            className={cn("h-full min-w-[3px] rounded-r-[3px]", paying ? TONE_DOT.success : "bg-chart-2")}
                                                            style={{ width: `${(value / peak) * 100}%` }}
                                                        />
                                                    </div>
                                                    <span className="w-14 shrink-0 text-right font-medium tabular-nums text-foreground">
                                                        {paying ? formatCents(value) : formatNum(value)}
                                                    </span>
                                                </div>
                                            </td>
                                            <td className={cn(cell, "text-muted-foreground")}>{formatShare(value, total)}</td>
                                            {paying ? (
                                                <>
                                                    <td className={cell}>{formatNum(s.customers)}</td>
                                                    <td className={cn(cell, "pr-4")}>
                                                        {s.new_customers > 0 ? (
                                                            <span className={cn("font-medium", TONE_TEXT.success)}>+{formatNum(s.new_customers)}</span>
                                                        ) : (
                                                            <span className="text-subtle-foreground">0</span>
                                                        )}
                                                    </td>
                                                </>
                                            ) : (
                                                <>
                                                    <Step part={s.connected} of={s.signups} className={cell} />
                                                    <Step part={s.sent} of={s.signups} className={cell} />
                                                    <Step part={s.converted} of={s.signups} className={cn(cell, "pr-4")} strong />
                                                </>
                                            )}
                                        </tr>
                                    );
                                })}
                            </tbody>
                        </table>
                    </div>
                )}
                {(all.length > COLLAPSED_ROWS || (!paying && answered > 0)) && (
                    <div className="flex flex-wrap items-center justify-between gap-2 border-t border-border px-4 py-2.5 text-xs text-muted-foreground">
                        <span>
                            {!paying && answered > 0 &&
                                `${formatNum(answered)} signups carried no link or referrer and are placed by their onboarding answer.`}
                        </span>
                        {all.length > COLLAPSED_ROWS && (
                            <button
                                type="button"
                                onClick={() => setExpanded((v) => !v)}
                                className="rounded font-medium text-foreground outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring/40"
                            >
                                {expanded ? "Show fewer" : `Show all ${all.length}`}
                            </button>
                        )}
                    </div>
                )}
            </Panel>
        </Section>
    );
}

function Step({ part, of, className, strong }: { part: number; of: number; className: string; strong?: boolean }) {
    return (
        <td className={className}>
            <span className={cn(part === 0 ? "text-subtle-foreground" : strong && cn("font-medium", TONE_TEXT.success))}>
                {formatNum(part)}
            </span>
            <span className="ml-1.5 inline-block w-9 text-xs text-muted-foreground">{part > 0 ? formatShare(part, of) : ""}</span>
        </td>
    );
}
