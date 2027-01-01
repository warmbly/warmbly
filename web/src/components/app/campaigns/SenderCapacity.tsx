import { useMemo, useState } from "react";
import { Link } from "@tanstack/react-router";
import { ChevronDownIcon, Clock3Icon, Loader2Icon } from "lucide-react";
import { DitherMeter } from "@/components/ui/dither";
import useDebouncedValue from "@/hooks/useDebouncedValue";
import { useAccessRestricted, usePermission } from "@/hooks/usePermission";
import useSenderCapacity from "@/lib/api/hooks/app/campaigns/useSenderCapacity";
import { allocationLabel, type SenderAllocation, type SenderDay } from "@/lib/api/models/app/campaigns/SenderCapacity";
import { cn } from "@/lib/utils";

const time = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit", timeZoneName: "short" });

function CapacityNotice({ retry }: { retry?: () => void }) {
    return (
        <p role="status" className="flex items-center gap-2 text-[12px] text-slate-500">
            {retry ? <>
                Sender forecast unavailable.
                <button type="button" className="font-medium text-sky-700 hover:underline" onClick={retry}>Try again</button>
            </> : <><Loader2Icon className="size-3 animate-spin" /> Checking shared capacity…</>}
        </p>
    );
}

function SenderBreakdown({ sender, focus }: { sender: SenderDay; focus?: string }) {
    const restricted = useAccessRestricted();
    const rows = sender.campaigns ?? [];
    const queue = sender.queue ?? [];
    return (
        <div className="space-y-4 text-[12px] text-slate-600">
            <section>
                <div className="mb-2 flex flex-wrap items-baseline justify-between gap-1">
                    <span><strong className="text-[16px] font-semibold tabular-nums text-slate-900">{sender.sent_today}</strong> of {sender.daily_cap} cold email slots used</span>
                    <span className="font-medium tabular-nums text-slate-800">{sender.remaining} left</span>
                </div>
                <DitherMeter frac={sender.daily_cap ? Math.min(1, sender.sent_today / sender.daily_cap) : 0} height={5} />
                <p className="mt-2 text-[11.5px]">Usage includes sends in progress. Warmup emails ({sender.warmup_sent} today) use a separate budget. Health and pacing can lower available capacity.</p>
                {sender.reason && <p className="mt-1 font-medium text-slate-800">{sender.reason}</p>}
            </section>
            {rows.length > 0 && (
                <section>
                    <div className="grid grid-cols-[1fr_42px_72px] gap-2 pb-1 text-[10px] font-medium uppercase tracking-[0.12em] text-slate-500">
                        <span>Campaign</span><span className="text-right">Used</span><span className="text-right">Expected</span>
                    </div>
                    <div className="divide-y divide-slate-100 border-y border-slate-200">
                        {rows.map((row) => (
                            <div key={row.campaign_id} className={cn("py-2", row.campaign_id === focus && "-mx-2 rounded-md bg-sky-50 px-2")}>
                                <div className="grid grid-cols-[minmax(0,1fr)_42px_72px] items-baseline gap-2 tabular-nums">
                                    {focus || restricted ? <span className="break-words font-medium text-slate-900">{row.name}</span> : (
                                        <Link to="/app/campaigns/$id/preferences" params={{ id: row.campaign_id }} hash="capacity"
                                            className="break-words font-medium text-sky-700 hover:underline">{row.name}</Link>
                                    )}
                                    <span className="text-right">{row.sent_today}</span>
                                    <span className="text-right font-medium text-slate-900">
                                        {focus && row.previous_expected_today !== row.expected_today && (
                                            <span className="text-slate-500">{row.previous_expected_today} → </span>
                                        )}
                                        {row.expected_today}
                                    </span>
                                </div>
                                <p className="mt-0.5 text-[11.5px] text-slate-600">{allocationLabel(row)}</p>
                                {row.remaining > 0 && (
                                    <p className="mt-1 text-[11.5px]">
                                        {row.remaining} left · {row.follow_ups} {row.follow_ups === 1 ? "follow-up" : "follow-ups"}
                                        {row.next_at && <> · Next around {time.format(new Date(row.next_at))}</>}
                                    </p>
                                )}
                                {row.reason && <p className="mt-1 text-[11.5px] text-slate-700">{row.reason}</p>}
                            </div>
                        ))}
                    </div>
                </section>
            )}
            <section>
                <h4 className="mb-2 flex items-center gap-1.5 font-medium text-slate-800"><Clock3Icon className="size-3.5" /> Upcoming sends</h4>
                {queue.length > 0 ? (
                    <ol className="space-y-1.5">
                        {queue.map((item, index) => (
                            <li key={index} className="flex flex-wrap items-baseline gap-x-2 gap-y-0.5">
                                <time dateTime={item.at} className="tabular-nums text-slate-800">{time.format(new Date(item.at))}</time>
                                <span className={cn("font-medium", item.action === "follow_up" && "text-sky-700")}>
                                    {item.action === "follow_up" ? "Follow-up" : "First email"}
                                </span>
                                <span className="min-w-0 break-words">{item.name}</span>
                            </li>
                        ))}
                    </ol>
                ) : <p>No sends queued for today.</p>}
            </section>
        </div>
    );
}

export function MailboxCapacity({ accountId }: { accountId: string }) {
    const restricted = useAccessRestricted();
    const query = useSenderCapacity({ account_id: accountId });
    const sender = query.data?.senders?.find((s) => s.account_id === accountId);
    return (
        <div className="space-y-4 p-5">
            <div>
                <h3 className="text-[13px] font-medium text-slate-900">Sender capacity today</h3>
                <p className="mt-1 text-[11.5px] leading-relaxed text-slate-500">
                    Due follow-ups go first. Expected totals include emails already sent. Queue times are estimates.{" "}
                    {restricted ? "Only campaigns you can access are shown." : "Open a campaign to see its settings."}
                </p>
            </div>
            {query.isError ? <CapacityNotice retry={() => void query.refetch()} /> : query.isPending ? <CapacityNotice />
                : sender ? <SenderBreakdown sender={sender} /> : <p className="text-xs text-slate-500">No forecast for this mailbox yet.</p>}
        </div>
    );
}

function ForecastMailbox({ sender, campaignId }: { sender: SenderDay; campaignId: string }) {
    const [expanded, setExpanded] = useState(false);
    const row = sender.campaigns?.find((r) => r.campaign_id === campaignId);
    return (
        <div>
            <button type="button" aria-expanded={expanded} onClick={() => setExpanded(!expanded)}
                className="flex w-full items-center gap-2 py-2 text-left text-[12px] text-slate-700 hover:text-sky-700">
                <span className="min-w-0 flex-1 truncate">{sender.email}</span>
                <span className="shrink-0 tabular-nums">{row ? row.expected_today + " today" : "No estimate"}</span>
                <ChevronDownIcon className={cn("size-3.5 shrink-0 transition-transform", expanded && "rotate-180")} />
            </button>
            {expanded && <div className="pb-4 pt-1"><SenderBreakdown sender={sender} focus={campaignId} /></div>}
        </div>
    );
}

function Forecast({ campaignId, settings }: { campaignId: string; settings?: SenderAllocation }) {
    const { priority, allocation_mode, allocation_weight, reserved_slots } = settings ?? {};
    const params = useMemo(() => ({ campaign_id: campaignId, priority, allocation_mode, allocation_weight, reserved_slots }),
        [campaignId, priority, allocation_mode, allocation_weight, reserved_slots]);
    const stable = useDebouncedValue(params);
    const query = useSenderCapacity(stable);
    if (query.isPending || params !== stable) return <CapacityNotice />;
    if (query.isError) return <CapacityNotice retry={() => void query.refetch()} />;
    const senders = query.data.senders ?? [];
    if (!senders.length) return <p className="text-xs text-slate-500">No sending mailbox is available for this forecast.</p>;
    const changes = new Map<string, { name: string; before: number; after: number }>();
    let earliest: string | undefined;
    const reasons = new Set<string>();
    for (const sender of senders) {
        for (const row of sender.campaigns ?? []) {
            const item = changes.get(row.campaign_id) ?? { name: row.name, before: 0, after: 0 };
            item.before += row.previous_expected_today;
            item.after += row.expected_today;
            changes.set(row.campaign_id, item);
            if (row.campaign_id === campaignId) {
                if (row.next_at && (!earliest || Date.parse(row.next_at) < Date.parse(earliest))) earliest = row.next_at;
                if (row.reason || sender.reason) reasons.add(row.reason || sender.reason);
            }
        }
    }
    const mine = changes.get(campaignId);
    const affected = [...changes.entries()].filter(([id, row]) => id !== campaignId && row.before !== row.after);
    return (
        <div className="space-y-2 text-[12px] text-slate-600">
            <div role="status">
                <p className="font-medium text-slate-900">
                    {mine ? <>
                        {mine.before !== mine.after && <span className="text-slate-500">{mine.before} → </span>}
                        {mine.after} {mine.after === 1 ? "email" : "emails"} expected today
                    </> : "No estimate for this campaign yet"}
                </p>
                {earliest && <p className="mt-0.5">Next send around {time.format(new Date(earliest))}</p>}
                {!earliest && [...reasons].map((reason) => <p key={reason} className="mt-0.5">{reason}</p>)}
                {affected.length > 0 && (
                    <div className="mt-2 max-h-40 space-y-1 overflow-y-auto rounded-md bg-sky-50 px-2.5 py-2 text-sky-900">
                        <p className="font-medium">Impact on shared mailboxes</p>
                        {affected.map(([id, row]) => (
                            <div key={id} className="flex justify-between gap-2">
                                <span className="min-w-0 break-words">{row.name}</span>
                                <span className="shrink-0 tabular-nums">{row.before} → {row.after} today</span>
                            </div>
                        ))}
                    </div>
                )}
            </div>
            <p className="text-[11.5px] text-slate-500">Estimates include sent mail. Expand a mailbox to see its queue.</p>
            <div className="max-h-80 divide-y divide-slate-100 overflow-y-auto border-y border-slate-200">
                {senders.map((s) => <ForecastMailbox key={s.account_id} sender={s} campaignId={campaignId} />)}
            </div>
        </div>
    );
}

export function CampaignCapacity({ campaignId, settings }: { campaignId: string; settings?: SenderAllocation }) {
    const restricted = useAccessRestricted();
    const canView = usePermission("VIEW_CAMPAIGNS");
    if (!canView) return null;
    return <>
        {restricted && <p className="text-[11.5px] text-slate-500">Estimates cover only mailboxes and campaigns you can access.</p>}
        <Forecast campaignId={campaignId} settings={settings} />
    </>;
}
