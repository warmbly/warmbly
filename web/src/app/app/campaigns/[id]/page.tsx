import { useEffect, useMemo, useState, type ReactNode } from "react";
import useBrowseState from "@/hooks/useBrowseState";
import { useAccessRestricted } from "@/hooks/usePermission";
import { campaignPeriodSchema, hiddenMetricsSchema } from "@/lib/browse-contacts-campaigns";
import {
    MailCheckIcon,
    MousePointerClickIcon,
    ReplyIcon,
    SendIcon,
    ThumbsUpIcon,
    TriangleAlertIcon,
    UserCheckIcon,
} from "lucide-react";
import { useCampaign } from "@/hooks/context/campaign";
import useCampaignAnalytics from "@/lib/api/hooks/app/analytics/useCampaignAnalytics";
import type { CampaignEngagementBreakdown, CampaignSocialStats, CampaignSummary, EngagementBucket } from "@/lib/api/models/app/analytics/CampaignAnalytics";
import ChannelMark from "@/components/app/social/ChannelMark";
import { CHANNELS, channelLabel } from "@/lib/social/channels";
import useCampaignDailyStats from "@/lib/api/hooks/app/analytics/useCampaignDailyStats";
import { SectionBar, StatStrip } from "@/components/layout/Page";
import { TrendStat } from "@/components/ui/TrendStat";
import { dailyPoints, utcDayRange } from "@/lib/trendPoints";
import { MultiTrend, type TrendSeries } from "@/components/ui/charts";
import { TONE_DOT } from "@/components/ui/tones";
import type { DitherTone } from "@/components/ui/dither";
import AnalyticsShareButton from "@/components/app/analytics/AnalyticsShareButton";
import ShareCampaignReportButton from "@/components/app/reports/ShareCampaignReportButton";
import TaskPreview from "@/components/app/campaigns/TaskPreview";
import SendPlanCard from "@/components/app/campaigns/SendPlanCard";
import DraftSetupCard from "@/components/app/campaigns/DraftSetupCard";
import CampaignFormsPanel from "@/components/app/campaigns/CampaignFormsPanel";
import AnimatedNumber from "@/components/ui/AnimatedNumber";
import AdvisorStrip from "@/components/app/advisor/AdvisorStrip";
import CampaignPeriodPicker from "@/components/app/campaigns/CampaignPeriodPicker";
import { trackedRate, trackedUnit } from "@/lib/trackedRate";
import { formatWindow, loadCampaignPeriod, periodWindow, utcDay, utcToday, type CampaignPeriod, type DayWindow } from "@/lib/campaignPeriod";

const AUTO_OPENS_TIP = "Auto-opens: pixel fetches from privacy proxies (e.g. Apple Mail) or within seconds of sending, not a person reading. Logged as delivery proof, not counted as opens";
const AUTO_CLICKS_TIP = "Auto-clicks: links followed by a security gateway scanning the email, not a person; not counted as clicks";

const pctFmt = (v: number) => `${v.toFixed(1)}%`;

type Metric = "sent" | "opens" | "clicks" | "replies" | "positive_replies";

const METRICS: { key: Metric; label: string; tone: DitherTone }[] = [
    { key: "sent", label: "Sent", tone: "sky" },
    { key: "opens", label: "Opens", tone: "emerald" },
    { key: "clicks", label: "Clicks", tone: "violet" },
    { key: "replies", label: "Replies", tone: "amber" },
    { key: "positive_replies", label: "Positive", tone: "lime" },
];

function pct(v: number | undefined): string {
    return v == null ? "—" : `${v.toFixed(1)}%`;
}
function num(v: number | undefined): string {
    return (v ?? 0).toLocaleString();
}

export default function CampaignOverview() {
    const campaign = useCampaign();
    const id = campaign?.id ?? "";
    // The send plan names mailboxes and the forms panel reads contacts, neither in a restricted scope.
    const restricted = useAccessRestricted();

    // One period drives every figure on the page: summary, steps, engagement
    // and the chart all read the same sends.
    const [period, setPeriod] = useBrowseState<CampaignPeriod>(`campaigns:${id}:analytics:period`, loadCampaignPeriod, campaignPeriodSchema);
    // A preset ends today, so a page left open rolls over at UTC midnight.
    const [today, setToday] = useState(utcToday);
    useEffect(() => {
        const t = window.setInterval(() => setToday(utcToday()), 60_000);
        return () => window.clearInterval(t);
    }, []);
    const asked = useMemo(() => periodWindow(period, today), [period, today]);
    const analytics = useCampaignAnalytics(id, asked);
    // All time charts from the campaign's creation day, before any send, so
    // the chart loads alongside the summary instead of after it.
    const created = campaign?.created_at ? new Date(campaign.created_at) : null;
    const createdDay = created && !Number.isNaN(created.getTime()) ? created.toISOString().slice(0, 10) : null;
    const chartWindow: DayWindow | null = asked ?? (createdDay ? { from: createdDay, to: today } : null);
    const daily = useCampaignDailyStats(id, chartWindow);
    // The days the figures cover, as the summary resolved them.
    const covered: DayWindow | null = useMemo(() => {
        if (asked) return asked;
        const r = analytics.isPlaceholderData ? undefined : analytics.data?.date_range;
        return r ? { from: utcDay(r.from), to: utcDay(r.to) } : null;
    }, [asked, analytics.isPlaceholderData, analytics.data?.date_range]);

    // Legend toggles: every metric charts together; hidden ones drop out.
    const [hiddenMetrics, setHiddenMetrics] = useBrowseState<Metric[]>(`campaigns:${id}:analytics:hidden-metrics`, [], hiddenMetricsSchema);
    const toggleMetric = (k: Metric) =>
        setHiddenMetrics((cur) => {
            if (cur.includes(k)) return cur.filter((x) => x !== k);
            // Keep at least one series on the graph.
            if (cur.length >= METRICS.length - 1) return cur;
            return [...cur, k];
        });

    const summary = analytics.data?.summary;
    const sequences = analytics.data?.steps ?? [];
    const dailyStats = daily.data ?? [];

    const trend = useMemo(() => {
        const rows = daily.data ?? [];
        const series: TrendSeries[] = METRICS.filter((m) => !hiddenMetrics.includes(m.key)).map((m) => ({
            key: m.key,
            label: m.label,
            tone: m.tone,
            values: rows.map((d) => d[m.key] ?? 0),
        }));
        return { labels: rows.map((d) => d.date), series };
    }, [daily.data, hiddenMetrics]);

    // The strip's lines span the same days as the chart, quiet days included.
    const chartFrom = chartWindow?.from;
    const chartTo = chartWindow?.to;
    const dayPoints = useMemo(() => {
        const days = chartFrom && chartTo ? utcDayRange(chartFrom, chartTo) : [];
        const rows = daily.data;
        return {
            sent: dailyPoints(days, rows, (d) => d.sent),
            opens: dailyPoints(days, rows, (d) => d.opens),
            clicks: dailyPoints(days, rows, (d) => d.clicks),
            replies: dailyPoints(days, rows, (d) => d.replies),
            positive: dailyPoints(days, rows, (d) => d.positive_replies),
        };
    }, [chartFrom, chartTo, daily.data]);

    // A previous period's figures kept on screen while the new one loads must
    // not sit under the new period's label or reach a share export.
    const loading =
        analytics.isPending ||
        analytics.isPlaceholderData ||
        (!!chartWindow && (daily.isPending || daily.isPlaceholderData));
    const hasSends = (summary?.emails_sent ?? 0) > 0;
    const allTime = period.key === "all";
    const periodLabel = covered ? formatWindow(covered) : null;

    const shared = loading ? undefined : summary;
    const openRate = trackedRate(summary?.open_rate, summary?.open_tracked_sent, summary?.emails_sent);
    const clickRate = trackedRate(summary?.click_rate, summary?.click_tracked_sent, summary?.emails_sent);
    const shareData = {
        title: campaign?.name ?? "Campaign",
        subtitle: periodLabel ? `${allTime ? "All time, " : ""}${periodLabel}` : "Campaign",
        metrics: [
            { label: "Sent", value: shared ? num(shared.emails_sent) : "—", sub: "emails" },
            {
                label: "Open rate",
                value: shared && trackedRate(shared.open_rate, shared.open_tracked_sent, shared.emails_sent) == null ? "Off" : pct(shared?.open_rate),
            },
            { label: "Reply rate", value: pct(shared?.reply_rate) },
            {
                label: "Positive rate",
                value: pct(shared?.positive_reply_rate),
                sub: shared ? `${num(shared.positive_replies)} positive` : undefined,
            },
        ],
        daily: loading ? [] : dailyStats.map((d) => ({ label: d.date, value: d.sent })),
    };

    if (!campaign) {
        return (
            <div className="space-y-4">
                <div className="grid grid-cols-2 md:grid-cols-5 gap-px bg-slate-200 rounded-md overflow-hidden">
                    {[...Array(5)].map((_, i) => (
                        <div key={i} className="h-20 bg-white animate-pulse" />
                    ))}
                </div>
                <div className="h-56 bg-slate-100 rounded-md animate-pulse" />
            </div>
        );
    }

    const breakdown = [
        { label: "Sent", value: summary?.emails_sent, icon: SendIcon, dot: "bg-slate-400" },
        { label: "Opens", value: summary?.unique_opens, icon: MailCheckIcon, dot: "bg-emerald-500", note: summary?.machine_opens ? `${summary.machine_opens} auto, not counted` : undefined, noteTitle: AUTO_OPENS_TIP },
        { label: "Clicks", value: summary?.unique_clicks, icon: MousePointerClickIcon, dot: "bg-violet-500", note: summary?.machine_clicks ? `${summary.machine_clicks} auto` : undefined, noteTitle: AUTO_CLICKS_TIP },
        { label: "Email replies", value: summary?.replies, icon: ReplyIcon, dot: "bg-amber-500" },
        { label: "External replies", value: summary?.external_replies, icon: ReplyIcon, dot: "bg-teal-500", note: "logged by hand" },
        { label: "Total responses", value: summary?.total_responses, icon: UserCheckIcon, dot: "bg-sky-500", note: "unique leads" },
        { label: "Positive replies", value: summary?.positive_replies, icon: ThumbsUpIcon, dot: "bg-lime-500" },
        { label: "Interested leads", value: summary?.interested_leads, icon: UserCheckIcon, dot: "bg-lime-500" },
        { label: "Bounces", value: summary?.bounces, icon: TriangleAlertIcon, dot: "bg-rose-500" },
    ];

    return (
        <div className="space-y-5">
            {/* What the Advisor has found about THIS campaign, above the numbers
                that motivated it. Renders nothing when there is nothing wrong. */}
            <AdvisorStrip entityType="campaign" entityId={id} title="" limit={3} compact />

            <DraftSetupCard campaign={campaign} leads={analytics.isPlaceholderData ? undefined : summary?.total_contacts} />

            {/* What will actually go out today and every limit that decided
                it, read through the scheduler's own gates. This is the number
                the caps added up used to misstate (issue #606). */}
            {!restricted && <SendPlanCard campaignId={id} />}

            <div className="grid lg:grid-cols-[1fr_340px] gap-5 items-start">
                {/* Main analytics column */}
                <div className="space-y-5 min-w-0">
                    <div className="rounded-md border border-slate-200 overflow-hidden bg-white">
                        <SectionBar label="Performance">
                            {campaign.status === "active" && (
                                <span className="inline-flex items-center gap-1 text-[10.5px] font-medium text-emerald-600 mr-1">
                                    <span className="relative flex size-1.5">
                                        <span className="absolute inline-flex h-full w-full rounded-full bg-emerald-500 opacity-60 animate-ping" />
                                        <span className="relative inline-flex size-1.5 rounded-full bg-emerald-500" />
                                    </span>
                                    Live
                                </span>
                            )}
                            {periodLabel && period.key !== "custom" && (
                                <span className="hidden md:inline text-[10.5px] text-slate-400 tabular-nums mr-1" title="UTC days">
                                    {periodLabel}
                                </span>
                            )}
                            <CampaignPeriodPicker value={period} onChange={setPeriod} resolved={covered} />
                            <AnalyticsShareButton
                                data={shareData}
                                filename={`warmbly-${campaign.id}.png`}
                            />
                            {!restricted && <ShareCampaignReportButton campaignId={campaign.id} campaignName={campaign.name} />}
                        </SectionBar>
                        <StatStrip cols={6}>
                            <TrendStat
                                label="Sent"
                                value={loading ? "—" : <AnimatedNumber value={summary?.emails_sent ?? 0} />}
                                unit="emails"
                                points={loading ? undefined : dayPoints.sent}
                                pending={loading}
                                kind="area"
                                tone="sky"
                                format={(v) => `${v.toLocaleString()} sent`}
                            />
                            <TrendStat
                                label="Open rate"
                                value={loading ? "—" : openRate == null ? "Off" : <AnimatedNumber value={openRate} format={pctFmt} />}
                                unit={trackedUnit(summary?.open_tracked_sent, summary?.emails_sent, "after delivery")}
                                points={loading ? undefined : dayPoints.opens}
                                pending={loading}
                                tone="slate"
                                format={(v) => `${v.toLocaleString()} opens`}
                            />
                            <TrendStat
                                label="Click rate"
                                value={loading ? "—" : clickRate == null ? "Off" : <AnimatedNumber value={clickRate} format={pctFmt} />}
                                unit={trackedUnit(summary?.click_tracked_sent, summary?.emails_sent, "of delivered")}
                                points={loading ? undefined : dayPoints.clicks}
                                pending={loading}
                                tone="slate"
                                format={(v) => `${v.toLocaleString()} clicks`}
                            />
                            <TrendStat
                                label="Reply rate"
                                value={loading ? "—" : <AnimatedNumber value={summary?.reply_rate ?? 0} format={pctFmt} />}
                                unit="human replies"
                                points={loading ? undefined : dayPoints.replies}
                                pending={loading}
                                kind="bars"
                                tone="slate"
                                format={(v) => `${v.toLocaleString()} ${v === 1 ? "reply" : "replies"}`}
                            />
                            <TrendStat
                                label="Positive rate"
                                value={loading ? "—" : <AnimatedNumber value={summary?.positive_reply_rate ?? 0} format={pctFmt} />}
                                unit={loading ? undefined : `${num(summary?.interested_leads)} interested`}
                                points={loading ? undefined : dayPoints.positive}
                                pending={loading}
                                kind="bars"
                                tone="emerald"
                                format={(v) => `${v.toLocaleString()} positive`}
                            />
                            <TrendStat
                                label="Bounce rate"
                                value={loading ? "—" : <AnimatedNumber value={summary?.bounce_rate ?? 0} format={pctFmt} />}
                                unit="hard + soft"
                                note={!loading && (summary?.bounce_rate ?? 0) >= 5 ? <span className="text-amber-700">high</span> : undefined}
                                last
                            />
                        </StatStrip>
                    </div>

                    {analytics.isError ? (
                        <div className="rounded-md border border-rose-200 bg-rose-50/40 px-5 py-8 text-center">
                            <p className="text-[12.5px] text-slate-900 font-medium">Couldn't load analytics</p>
                            <p className="text-[11.5px] text-slate-500 mt-1">The request failed — try refreshing.</p>
                        </div>
                    ) : (
                        <div className="rounded-md border border-slate-200 overflow-hidden bg-white">
                            <SectionBar label="Daily performance">
                                <div className="inline-flex items-center gap-0.5 rounded-md bg-slate-100 p-0.5">
                                    {METRICS.map((m) => {
                                        const visible = !hiddenMetrics.includes(m.key);
                                        return (
                                            <button
                                                key={m.key}
                                                type="button"
                                                onClick={() => toggleMetric(m.key)}
                                                className={`h-6 px-2 rounded text-[11px] font-medium transition-colors inline-flex items-center gap-1.5 ${
                                                    visible
                                                        ? "bg-white text-slate-900 shadow-sm"
                                                        : "text-slate-400 hover:text-slate-600"
                                                }`}
                                            >
                                                <span className={`size-1.5 rounded-full ${visible ? TONE_DOT[m.tone] : "bg-slate-300"}`} />
                                                {m.label}
                                            </button>
                                        );
                                    })}
                                </div>
                            </SectionBar>
                            <div className="px-5 py-4">
                                {loading ? (
                                    <div className="h-[280px] rounded-md bg-slate-50 animate-pulse" />
                                ) : (
                                    <MultiTrend
                                        labels={trend.labels}
                                        series={trend.series}
                                        range={chartWindow}
                                        volumeKey="sent"
                                        height={280}
                                        emptyLabel={
                                            hasSends
                                                ? "No activity in this window yet"
                                                : allTime
                                                  ? "No sends yet. Start the campaign to see performance"
                                                  : "Nothing was sent in this period"
                                        }
                                    />
                                )}
                            </div>
                        </div>
                    )}

                    <div className="rounded-md border border-slate-200 overflow-hidden bg-white">
                        <SectionBar label="Step performance" count={sequences.length || undefined}>
                            <span className="ml-auto hidden md:inline text-[10px] text-slate-400">
                                count and % of that step's sends
                            </span>
                        </SectionBar>
                        {loading ? (
                            <div className="divide-y divide-slate-200/60">
                                {[...Array(2)].map((_, i) => (
                                    <div key={i} className="h-12 px-5 flex items-center gap-3">
                                        <div className="size-1.5 rounded-full bg-slate-200" />
                                        <div className="h-3 w-40 bg-slate-100 rounded animate-pulse" />
                                        <div className="ml-auto h-3 w-48 bg-slate-100 rounded animate-pulse" />
                                    </div>
                                ))}
                            </div>
                        ) : sequences.length === 0 ? (
                            <div className="px-5 py-10 text-center">
                                <p className="text-[12.5px] text-slate-700 font-medium mb-1">No step data yet</p>
                                <p className="text-[11.5px] text-slate-400 max-w-[34ch] mx-auto leading-relaxed">
                                    Once steps start sending, per-step opens, clicks, replies and positive replies show up here.
                                </p>
                            </div>
                        ) : (
                            <div className="divide-y divide-slate-200/60">
                                {/* header row */}
                                <div className="h-8 px-5 flex items-center gap-3 text-[10px] uppercase tracking-[0.12em] text-slate-400 font-medium">
                                    <span className="flex-1 min-w-0">Step</span>
                                    <span className="w-14 text-right">Sent</span>
                                    <span className="w-16 text-right">Opens</span>
                                    <span className="w-16 text-right hidden md:block">Clicks</span>
                                    <span className="w-16 text-right">Replies</span>
                                    <span className="w-16 text-right">Positive</span>
                                    <span className="w-16 text-right hidden md:block">Bounces</span>
                                </div>
                                {sequences.map((s) => (
                                    <div key={s.step_id} className="h-12 px-5 flex items-center gap-3">
                                        <span className="flex items-center gap-2 flex-1 min-w-0">
                                            <span className="font-mono text-[10.5px] text-slate-400 tabular-nums shrink-0">
                                                {s.position}
                                            </span>
                                            <span className="text-[12.5px] text-slate-900 truncate">
                                                {s.name?.trim() || `Email ${s.position}`}
                                            </span>
                                        </span>
                                        <span className="w-14 text-right font-mono text-[11.5px] text-slate-700 tabular-nums">
                                            <AnimatedNumber value={s.emails_sent ?? 0} />
                                        </span>
                                        <StepMetric
                                            label="Opens"
                                            count={s.opens ?? 0}
                                            rate={s.open_rate}
                                            sent={s.emails_sent ?? 0}
                                            tracked={s.open_tracked_sent}
                                            tone="text-emerald-600"
                                            auto={s.machine_opens}
                                            autoTip={AUTO_OPENS_TIP}
                                        />
                                        <StepMetric
                                            label="Clicks"
                                            count={s.clicks ?? 0}
                                            rate={s.click_rate}
                                            sent={s.emails_sent ?? 0}
                                            tracked={s.click_tracked_sent}
                                            tone="text-violet-600"
                                            auto={s.machine_clicks}
                                            autoTip={AUTO_CLICKS_TIP}
                                            desktopOnly
                                        />
                                        <StepMetric
                                            label="Replies"
                                            count={s.replies ?? 0}
                                            rate={s.reply_rate}
                                            sent={s.emails_sent ?? 0}
                                            tone="text-amber-600"
                                        />
                                        <StepMetric
                                            label="Positive replies"
                                            count={s.positive_replies ?? 0}
                                            rate={s.positive_reply_rate}
                                            sent={s.emails_sent ?? 0}
                                            tone="text-lime-600"
                                        />
                                        <StepMetric
                                            label="Bounces"
                                            count={s.bounces ?? 0}
                                            rate={s.bounce_rate}
                                            sent={s.emails_sent ?? 0}
                                            tone="text-rose-600"
                                            desktopOnly
                                        />
                                    </div>
                                ))}
                            </div>
                        )}
                    </div>

                    {analytics.data?.social && <SocialResults stats={analytics.data.social} />}

                    <EngagementAudience breakdown={analytics.data?.engagement ?? null} loading={loading} scoped={!allTime} />

                    {!restricted && <CampaignFormsPanel campaignId={id} />}

                    {/* quick breakdown strip below sequence table, mobile-friendly summary */}
                    <div className="rounded-md border border-slate-200 overflow-hidden bg-white lg:hidden">
                        <SectionBar label="Totals" />
                        <div className="divide-y divide-slate-200/60">
                            {breakdown.map((q) => (
                                <div key={q.label} className="h-9 px-5 flex items-center gap-2">
                                    <span className={`size-1.5 rounded-full ${q.dot}`} />
                                    <span className="text-[12px] text-slate-700">{q.label}</span>
                                    {q.note && (
                                        <span
                                            className="text-[9.5px] text-slate-400 font-mono"
                                            title={q.noteTitle}
                                        >
                                            {q.note}
                                        </span>
                                    )}
                                    <span className="ml-auto font-mono text-[11px] text-slate-500 tabular-nums">
                                        {loading || q.value == null ? "—" : <AnimatedNumber value={q.value} />}
                                    </span>
                                </div>
                            ))}
                        </div>
                    </div>

                    <ReplyQuality summary={summary} loading={loading} className="lg:hidden" />
                </div>

                {/* Live panel */}
                <aside className="space-y-5">
                    <TaskPreview campaignId={campaign.id} campaignStatus={campaign.status} idle={!!campaign.idle_since} />

                    <div className="rounded-md border border-slate-200 overflow-hidden bg-white hidden lg:block">
                        <SectionBar label="Totals" />
                        <div className="divide-y divide-slate-200/60">
                            {breakdown.map((q) => (
                                <div key={q.label} className="h-9 px-5 flex items-center gap-2">
                                    <span className={`size-1.5 rounded-full ${q.dot}`} />
                                    <span className="text-[12px] text-slate-700">{q.label}</span>
                                    {q.note && (
                                        <span
                                            className="text-[9.5px] text-slate-400 font-mono"
                                            title={q.noteTitle}
                                        >
                                            {q.note}
                                        </span>
                                    )}
                                    <span className="ml-auto font-mono text-[11px] text-slate-500 tabular-nums">
                                        {loading || q.value == null ? "—" : <AnimatedNumber value={q.value} />}
                                    </span>
                                </div>
                            ))}
                        </div>
                    </div>

                    <ReplyQuality summary={summary} loading={loading} className="hidden lg:block" />
                </aside>
            </div>
        </div>
    );
}

function SocialResults({ stats }: { stats: CampaignSocialStats }) {
    // Taken from the counts, so the rate always agrees with the numbers beside it.
    const rate = stats.invites_sent > 0 ? (stats.invites_accepted / stats.invites_sent) * 100 : null;
    const cells: { label: string; value: ReactNode }[] = [
        { label: "Invites sent", value: <AnimatedNumber value={stats.invites_sent} /> },
        { label: "Accepted", value: <AnimatedNumber value={stats.invites_accepted} /> },
        { label: "Acceptance", value: rate == null ? "-" : <AnimatedNumber value={rate} format={pctFmt} /> },
        { label: "Messages", value: <AnimatedNumber value={stats.messages_sent} /> },
        { label: "InMails", value: <AnimatedNumber value={stats.inmails_sent} /> },
        { label: "Replies", value: <AnimatedNumber value={stats.replies} /> },
    ];
    if (stats.voice_notes_sent) cells.splice(5, 0, { label: "Voice notes", value: <AnimatedNumber value={stats.voice_notes_sent} /> });
    const byChannel = stats.by_channel ?? {};
    const channels = [...CHANNELS.filter((c) => byChannel[c]), ...Object.keys(byChannel).filter((c) => !(CHANNELS as readonly string[]).includes(c))];
    return (
        <div className="rounded-md border border-slate-200 overflow-hidden bg-white">
            <SectionBar label="Social">
                <span className="ml-auto inline-flex items-center gap-1">
                    {channels.map((c) => (
                        <ChannelMark key={c} channel={c} className="size-3.5" />
                    ))}
                </span>
            </SectionBar>
            <dl className="grid grid-cols-2 sm:grid-cols-3 lg:grid-cols-6 gap-px bg-slate-200/60">
                {cells.map((c) => (
                    <div key={c.label} className="bg-white px-5 py-3">
                        <dt className="text-[10px] uppercase tracking-[0.12em] text-slate-400 font-medium">{c.label}</dt>
                        <dd className="mt-0.5 font-mono text-[15px] text-slate-900 tabular-nums">{c.value}</dd>
                    </div>
                ))}
            </dl>
            {channels.length > 1 && (
                <ul className="divide-y divide-slate-100 border-t border-slate-200">
                    {channels.map((c) => (
                        <li key={c} className="flex items-center gap-2 px-5 py-2 text-[12px]">
                            <ChannelMark channel={c} className="size-3.5" />
                            <span className="text-slate-700">{channelLabel(c)}</span>
                            <span className="ml-auto font-mono tabular-nums text-slate-500">
                                {byChannel[c].actions_sent.toLocaleString()} sent · {byChannel[c].replies.toLocaleString()} {byChannel[c].replies === 1 ? "reply" : "replies"}
                            </span>
                        </li>
                    ))}
                </ul>
            )}
        </div>
    );
}

// One step-performance cell: the count, and under it the same number as a
// share of that step's own sends, which is what makes two steps comparable
// when a follow-up reached far fewer contacts than the first touch.
function StepMetric({
    label,
    count,
    rate,
    sent,
    tracked,
    tone,
    auto,
    autoTip,
    desktopOnly,
}: {
    label: string;
    count: number;
    rate: number | undefined;
    sent: number;
    // The sends that could register this metric, when it needs tracking.
    tracked?: number;
    tone: string;
    auto?: number;
    autoTip?: string;
    desktopOnly?: boolean;
}) {
    // A step that has not sent has no rate, and neither has one sent with
    // tracking off: 0.0% would read as a result.
    const off = sent > 0 && tracked === 0;
    const base = tracked ?? sent;
    const share = off ? "off" : sent > 0 ? `${(rate ?? 0).toFixed(1)}%` : "—";
    const flagged = !!auto && !!autoTip;
    const title = [
        `${label}: ${count.toLocaleString()}`,
        off
            ? "not tracked: tracking was off for this step's sends"
            : sent > 0
              ? `${share} of ${base.toLocaleString()} ${base < sent ? "tracked sends" : "sent"}`
              : "nothing sent yet",
        flagged ? `${auto} automated. ${autoTip}` : null,
    ]
        .filter(Boolean)
        .join(" · ");
    return (
        <span
            className={`w-16 text-right font-mono text-[11.5px] tabular-nums ${desktopOnly ? "hidden md:block" : ""}`}
            title={title}
        >
            <span className={`block leading-none ${tone}`}>
                <AnimatedNumber value={count} />
            </span>
            <span
                className={`block leading-none mt-1 text-[9.5px] text-slate-400 ${
                    flagged ? "underline decoration-dotted decoration-slate-300 underline-offset-2" : ""
                }`}
            >
                {share}
            </span>
        </span>
    );
}

// What the replies said, by the classifier's verdict. The human rows add up
// to the reply count; automated answers are listed apart and never counted.
function ReplyQuality({
    summary,
    loading,
    className,
}: {
    summary: CampaignSummary | undefined;
    loading: boolean;
    className: string;
}) {
    const b = summary?.reply_breakdown;
    const replies = summary?.replies ?? 0;
    const human = [
        { label: "Positive", value: b?.positive, dot: "bg-lime-500" },
        { label: "Neutral", value: b?.neutral, dot: "bg-slate-400" },
        { label: "Negative", value: b?.negative, dot: "bg-rose-500" },
        { label: "Asked to stop", value: b?.unsubscribe, dot: "bg-amber-500" },
        { label: "Unclassified", value: b?.unclassified, dot: "bg-slate-200" },
    ];
    const automated = [
        { label: "Out of office", value: b?.out_of_office },
        { label: "Auto-reply", value: b?.auto_reply },
    ];
    return (
        <div className={`rounded-md border border-slate-200 overflow-hidden bg-white ${className}`}>
            <SectionBar label="Reply quality" />
            {!loading && replies > 0 && (
                <div className="px-5 pt-3">
                    <div className="flex h-1.5 rounded-full overflow-hidden bg-slate-100">
                        {human.map((r) =>
                            r.value ? (
                                <span
                                    key={r.label}
                                    className={r.dot}
                                    style={{ width: `${(r.value / replies) * 100}%` }}
                                    title={`${r.label}: ${r.value}`}
                                />
                            ) : null,
                        )}
                    </div>
                </div>
            )}
            <div className="divide-y divide-slate-200/60">
                {human.map((r) => (
                    <div key={r.label} className="h-9 px-5 flex items-center gap-2">
                        <span className={`size-1.5 rounded-full ${r.dot}`} />
                        <span className="text-[12px] text-slate-700">{r.label}</span>
                        <span className="ml-auto font-mono text-[11px] text-slate-500 tabular-nums">
                            {loading ? "—" : <AnimatedNumber value={r.value ?? 0} />}
                        </span>
                        <span className="w-12 text-right font-mono text-[10px] text-slate-400 tabular-nums">
                            {loading || replies === 0 ? "—" : `${(((r.value ?? 0) / replies) * 100).toFixed(0)}%`}
                        </span>
                    </div>
                ))}
                {automated.map((r) => (
                    <div
                        key={r.label}
                        className="h-9 px-5 flex items-center gap-2"
                        title="Automated answers never count as a reply"
                    >
                        <span className="size-1.5 rounded-full border border-slate-300" />
                        <span className="text-[12px] text-slate-500">{r.label}</span>
                        <span className="text-[9.5px] text-slate-400 font-mono">not counted</span>
                        <span className="ml-auto font-mono text-[11px] text-slate-400 tabular-nums">
                            {loading ? "—" : <AnimatedNumber value={r.value ?? 0} />}
                        </span>
                        <span className="w-12" />
                    </div>
                ))}
            </div>
        </div>
    );
}

// Country names from the browser's own locale data; the code stays as the
// fallback for anything it does not know.
const REGION_NAMES = (() => {
    try {
        return new Intl.DisplayNames(undefined, { type: "region" });
    } catch {
        return null;
    }
})();

function countryName(code: string): string {
    if (!code) return "Unknown";
    try {
        return REGION_NAMES?.of(code.toUpperCase()) ?? code;
    } catch {
        return code;
    }
}

const SURFACE_LABELS: Record<string, string> = {
    mobile_app: "Mobile app",
    desktop_app: "Desktop app",
    tablet_app: "Tablet app",
    webmail: "Webmail",
    mobile: "Mobile",
    desktop: "Desktop",
    tablet: "Tablet",
    hidden: "Hidden by image proxy",
};

const SURFACE_HINTS: Record<string, string> = {
    hidden: "Gmail, Yahoo Mail, Apple Mail Privacy Protection and a few other providers load images through their own servers, which hides the reader's device.",
};

function bucketLabel(kind: "countries" | "clients" | "devices", key: string): string {
    if (kind === "countries") return countryName(key);
    if (!key) return "Unknown";
    if (kind === "devices") return SURFACE_LABELS[key] ?? key.charAt(0).toUpperCase() + key.slice(1);
    return key;
}

// Where and on what people opened and clicked: the busiest countries, mail
// clients and devices, from the per-event logs (human events only, so a
// security scanner's data centre never leads the list).
function EngagementAudience({
    breakdown,
    loading,
    scoped,
}: {
    breakdown: CampaignEngagementBreakdown | null;
    loading: boolean;
    // A period is selected, so an empty list means none of its sends engaged.
    scoped: boolean;
}) {
    const columns: { kind: "countries" | "clients" | "devices"; label: string; rows: EngagementBucket[] }[] = [
        { kind: "countries", label: "Country", rows: breakdown?.countries ?? [] },
        { kind: "clients", label: "Mail client", rows: breakdown?.clients ?? [] },
        { kind: "devices", label: "Device", rows: breakdown?.surfaces ?? breakdown?.devices ?? [] },
    ];
    const empty = columns.every((c) => c.rows.length === 0);
    return (
        <div className="rounded-md border border-slate-200 overflow-hidden bg-white">
            <SectionBar label="Who engaged, and from where" />
            {loading ? (
                <div className="h-24 animate-pulse bg-slate-50" />
            ) : empty ? (
                <div className="px-5 py-8 text-center">
                    <p className="text-[12.5px] text-slate-700 font-medium mb-1">
                        {scoped ? "No opens or clicks on this period's sends" : "No opens or clicks yet"}
                    </p>
                    <p className="text-[11.5px] text-slate-400 max-w-[36ch] mx-auto leading-relaxed">
                        Once people open and click, this shows which countries, mail clients and devices they did it from.
                    </p>
                </div>
            ) : (
                <div className="grid md:grid-cols-3 divide-y md:divide-y-0 md:divide-x divide-slate-200/60">
                    {columns.map((c) => (
                        <div key={c.kind} className="min-w-0">
                            <div className="h-8 px-5 flex items-center gap-3 text-[10px] uppercase tracking-[0.12em] text-slate-400 font-medium">
                                <span className="flex-1 min-w-0">{c.label}</span>
                                <span className="w-12 text-right">Opens</span>
                                <span className="w-12 text-right">Clicks</span>
                            </div>
                            {c.rows.length === 0 ? (
                                <div className="px-5 py-3 text-[11.5px] text-slate-400">Nothing yet</div>
                            ) : (
                                <div className="divide-y divide-slate-200/60">
                                    {c.rows.map((r) => (
                                        <div key={r.key || "unknown"} className="h-9 px-5 flex items-center gap-3">
                                            <span
                                                className="flex-1 min-w-0 text-[12px] text-slate-700 truncate"
                                                title={(c.kind === "devices" && SURFACE_HINTS[r.key]) || r.key || undefined}
                                            >
                                                {bucketLabel(c.kind, r.key)}
                                            </span>
                                            <span className="w-12 text-right font-mono text-[11.5px] text-emerald-600 tabular-nums">
                                                {r.opens}
                                            </span>
                                            <span className="w-12 text-right font-mono text-[11.5px] text-violet-600 tabular-nums">
                                                {r.clicks}
                                            </span>
                                        </div>
                                    ))}
                                </div>
                            )}
                        </div>
                    ))}
                </div>
            )}
        </div>
    );
}
