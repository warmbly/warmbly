// A mailbox's warmup deliverability: where its warmup mail landed, day by day
// and per recipient provider, and the trailing inbox rate behind the list's
// percentage. Live: WARMUP_PLACEMENT events refresh the query.
import { useMemo, type ReactNode } from "react";
import useBrowseState from "@/hooks/useBrowseState";
import { placementRange, placementGroupFilter } from "@/lib/browse-accounts-analytics";
import { InboxIcon } from "lucide-react";
import { DitherRing } from "@/components/ui/dither";
import { Loading } from "@/components/loader";
import useWarmupPlacement from "@/lib/api/hooks/app/analytics/useWarmupPlacement";
import { FirstConversations } from "./FirstConversations";
import type { WarmupHealthInfo } from "@/lib/api/models/app/analytics/AccountStatus";
import type { PlacementGroup } from "@/lib/api/models/app/analytics/WarmupPlacement";
import { cn } from "@/lib/utils";
import { cloudStandingUnavailable } from "@/lib/mailboxStatus";
import {
    BAND,
    GROUP_LABEL,
    GROUP_ORDER,
    RANGES,
    bandForRate,
    fmtNum,
    fmtPct,
    otherHostsNote,
    rateSentence,
    rescueSummary,
    sampledShare,
    shareWithheld,
    totals,
    utcWindow,
    viewDays,
    type GroupFilter,
    type RangeKey,
} from "./placement";
import { BandChip, GroupFilterChips, LandedLegend, PlacementColumns, ProviderBreakdown, RangeTabs, RateTrend } from "./PlacementCharts";

const POOL_STATE_LABEL: Record<string, string> = {
    watch: "Pool standing: watch",
    throttled: "Pool standing: throttled",
    quarantined: "Pool standing: quarantined",
    blocked: "Pool standing: blocked",
};

export default function MailboxPlacementTab({ mailboxId, poolHealth }: { mailboxId: string; poolHealth?: WarmupHealthInfo }) {
    const [range, setRange] = useBrowseState<RangeKey>(`emails.mailbox.${mailboxId}.placement.range`, "30d", placementRange);
    const [group, setGroup] = useBrowseState<GroupFilter>(`emails.mailbox.${mailboxId}.placement.group`, "all", placementGroupFilter);
    const days = RANGES.find((r) => r.key === range)?.days ?? 30;
    const { from, to } = useMemo(() => utcWindow(days), [days]);
    const q = useWarmupPlacement(mailboxId, from, to);
    const report = q.data;

    const groups = useMemo<PlacementGroup[]>(
        () => GROUP_ORDER.filter((g) => report?.providers.some((p) => p.group === g && (p.observed_receipts ?? p.delivered) > 0)
            || report?.first_conversations?.some((p) => p.group === g)),
        [report],
    );
    const activeGroup: GroupFilter = group !== "all" && !groups.includes(group) ? "all" : group;
    const view = useMemo(
        () => (report ? viewDays(report.daily, activeGroup, report.rate.min_sample, report.rate.window_days) : []),
        [report, activeGroup],
    );
    const t = useMemo(() => totals(view), [view]);

    if (q.isPending || q.isPlaceholderData) {
        return (
            <div className="py-20 flex items-center justify-center">
                <Loading className="w-5 h-5 text-sky-500" />
            </div>
        );
    }
    if (q.isError || !report) {
        return (
            <div className="px-5 py-16 text-center">
                <p className="text-[12.5px] text-slate-700 font-medium">Couldn't load placement</p>
                <button
                    type="button"
                    onClick={() => q.refetch()}
                    className="mt-3 h-7 px-3 rounded-md border border-slate-200 hover:border-slate-300 text-[12px] text-slate-700"
                >
                    Retry
                </button>
            </div>
        );
    }

    const rate = report.rate;
    const style = BAND[rate.band];
    const everDelivered = (report.summary.observed_receipts ?? report.summary.delivered) > 0 || rate.delivered > 0;
    const filtered = activeGroup !== "all";
    const otherNote = otherHostsNote(rate);
    const share = sampledShare(t.inboxRate, t.delivered);
    const spamShare = sampledShare(t.spamRate, t.delivered);

    return (
        <div className="divide-y divide-slate-200/60">
            {/* Headline: the trailing rate the list shows, and what it is made of. */}
            <div className="px-5 py-4 flex items-center gap-4">
                <DitherRing frac={rate.inbox_rate != null ? rate.inbox_rate / 100 : 0} size={84} thickness={7} tone={style.tone}>
                    <div className="text-center leading-none">
                        <div className={cn("text-[19px] font-light tabular-nums", rate.inbox_rate != null ? "text-slate-900" : "text-slate-300")}>
                            {rate.inbox_rate != null ? `${Math.floor(rate.inbox_rate)}%` : "—"}
                        </div>
                        <div className="mt-1 text-[8.5px] uppercase tracking-[0.14em] text-slate-400">inbox</div>
                    </div>
                </DitherRing>
                <div className="min-w-0 flex-1">
                    <div className="flex items-center gap-2 flex-wrap">
                        <BandChip band={rate.band} />
                        {poolHealth && cloudStandingUnavailable(poolHealth) ? (
                            <span className="inline-flex items-center rounded px-1.5 h-5 text-[10px] font-medium border bg-amber-50 text-amber-700 border-amber-200" title="Warmbly Cloud has not reported a current status">
                                Pool standing: unavailable
                            </span>
                        ) : poolHealth && POOL_STATE_LABEL[poolHealth.state] && (
                            <span className="inline-flex items-center rounded px-1.5 h-5 text-[10px] font-medium border bg-orange-50 text-orange-700 border-orange-200" title={poolHealth.reason}>
                                {POOL_STATE_LABEL[poolHealth.state]}
                            </span>
                        )}
                    </div>
                    <p className="mt-2 text-[12.5px] text-slate-700 leading-snug">{rateSentence(rate)}</p>
                    {rate.inbox_rate == null && rate.delivered > 0 && (
                        <div className="mt-2 h-1 w-full max-w-[220px] rounded-full bg-slate-100 overflow-hidden">
                            <div className="h-full rounded-full bg-slate-400 transition-all" style={{ width: `${Math.min(100, (rate.delivered / rate.min_sample) * 100)}%` }} />
                        </div>
                    )}
                    {rate.inbox_rate != null && (
                        <p className="mt-1 text-[11px] text-slate-400 font-mono tabular-nums">
                            {fmtNum(rate.spam)} in spam · {fmtNum(rate.tabs)} in other tabs · 90%+ is healthy
                        </p>
                    )}
                    {otherNote && <p className="mt-1 text-[11px] text-slate-400">{otherNote}</p>}
                </div>
            </div>

            {!everDelivered ? (
                <div className="px-5 py-14 text-center">
                    <InboxIcon className="w-5 h-5 text-slate-300 mx-auto mb-2" />
                    <p className="text-[12.5px] text-slate-700 font-medium">No warmup deliveries in this window</p>
                    <p className="text-[11.5px] text-slate-400 mt-1 max-w-[40ch] mx-auto leading-relaxed">
                        Every warmup email this mailbox sends is checked in the partner's mailbox. Once they start arriving you will see
                        whether each one reached the inbox, another tab or spam, and at which provider.
                    </p>
                    <div className="mt-4 flex justify-center">
                        <RangeTabs value={range} onChange={setRange} />
                    </div>
                </div>
            ) : (
                <>
                    {/* Controls */}
                    <div className="px-5 py-2.5 flex flex-wrap items-center gap-2">
                        <span className="shrink-0 text-[10px] uppercase tracking-[0.14em] text-slate-400 font-medium">History</span>
                        <GroupFilterChips value={activeGroup} onChange={setGroup} groups={groups} className="ml-auto" />
                        <RangeTabs value={range} onChange={setRange} className="shrink-0" />
                    </div>

                    {/* Window counts, narrowed by the provider filter */}
                    <div className="grid grid-cols-3 divide-x divide-y divide-slate-200/60 [&>*:nth-child(-n+3)]:border-t-0">
                        <Cell label="Classified receipts" value={fmtNum(t.delivered)} sub={filtered ? `at ${GROUP_LABEL[activeGroup]}` : `of ${fmtNum(t.sent)} submissions`} />
                        <Cell label="Non-spam share" value={share != null ? fmtPct(share) : fmtNum(t.inbox + t.tabs)} sub={share != null ? `${fmtNum(t.inbox)} primary inbox` : shareWithheld(t.delivered)} tone={share != null ? BAND[bandForRate(share)].text : undefined} />
                        <Cell label="Spam" value={fmtNum(t.spam)} sub={spamShare != null ? `${fmtPct(spamShare)} of classified receipts` : shareWithheld(t.delivered)} tone={t.spam > 0 ? "text-rose-600" : undefined} />
                        <Cell label="Other tabs" value={fmtNum(t.tabs)} sub="Promotions, Updates…" />
                        <Cell label="Confirmed out of spam" value={fmtNum(t.rescueConfirmed)} sub={rescueSummary(t)} wrap tone={t.rescueConfirmed > 0 ? "text-emerald-600" : undefined} />
                        <Cell
                            label="Unconfirmed"
                            value={filtered ? "—" : fmtNum(t.unconfirmed)}
                            sub={filtered ? "not split by provider" : "sent 24h+ ago, not seen"}
                        />
                    </div>

                    <div className="px-5 py-4">
                        <div className="flex items-center justify-between gap-3 mb-3">
                            <Eyebrow>Where it landed each day</Eyebrow>
                            <LandedLegend />
                        </div>
                        <PlacementColumns days={view} height={120} />
                    </div>

                    <div className="px-5 py-4">
                        <div className="mb-3">
                            <Eyebrow>Inbox rate over time</Eyebrow>
                        </div>
                        <RateTrend days={view} windowDays={rate.window_days} height={110} />
                    </div>

                    <div>
                        <div className="px-5 pt-4 pb-2">
                            <Eyebrow>By recipient provider</Eyebrow>
                        </div>
                        <ProviderBreakdown providers={report.providers} browseScope={`emails.mailbox.${mailboxId}.placement`} />
                    </div>
                </>
            )}

            <FirstConversations data={report.first_conversations} group={everDelivered ? activeGroup : "all"} />
            <div className="px-5 py-4">
                <Eyebrow>How this is measured</Eyebrow>
                <ul className="mt-2 space-y-1.5 text-[11.5px] text-slate-500 leading-relaxed">
                    <li>These are controlled partner observations, not real-recipient inbox probabilities or evidence that artificial activity improves reputation.</li>
                    <li>The non-spam share includes inbox and category tabs among classified receipts, over {rate.window_days} days, shown after {rate.min_sample} observations. The headline combines Google, Microsoft and Yahoo families; inspect individual hosts to distinguish consumer and business providers.</li>
                    <li>Confirmed out of spam counts rescues the recipient's mailbox reported done, including mail that was already out of spam when the rescue ran. A rescue does not prove reputation recovery. Unconfirmed means no receipt was reported a day after connector submission, not confirmed loss.</li>
                    <li>Unclassified receipts: {report.summary.unknown == null ? "unavailable on this API version" : `${fmtNum(report.summary.unknown)} unknown, ${fmtNum(report.summary.archived)} archive, ${fmtNum(report.summary.custom)} custom folder`}. Historical classifications are retained, not reconstructed as new first observations.</li>
                    <li>
                        The mailbox's standing is judged at the same three providers. Other mail hosts run their own filters, so what lands in their
                        spam folders is shown in the breakdown and never counted in the rate or held against this mailbox. A business domain at Google or Microsoft
                        that junks far more than its provider does elsewhere still counts in the rate, but not toward the standing. Spam at the major providers only slows sending down; it never removes the
                        mailbox from warmup.
                    </li>
                    <li>Days are UTC. This covers warmup mail only, not campaign sends.</li>
                </ul>
            </div>
        </div>
    );
}

function Eyebrow({ children }: { children: ReactNode }) {
    return <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400 font-medium">{children}</span>;
}

function Cell({ label, value, sub, tone, wrap }: { label: string; value: string; sub?: string; tone?: string; wrap?: boolean }) {
    return (
        <div className="px-4 py-3.5 min-w-0">
            <Eyebrow>{label}</Eyebrow>
            <div className={cn("mt-1 text-[22px] font-light leading-none tabular-nums", tone ?? "text-slate-900")}>{value}</div>
            {sub && <div className={cn("mt-1.5 text-[10.5px] text-slate-400 font-mono", wrap ? "break-words" : "truncate")} title={wrap ? undefined : sub}>{sub}</div>}
        </div>
    );
}
