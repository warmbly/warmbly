// Landing page: instance problems, then customers and where they come from,
// then sending and the platform. Every analytics endpoint here gates on
// ViewAnalytics, so the queries are not mounted for an admin without that bit.

import { useState } from "react";
import { Link } from "react-router-dom";
import { keepPreviousData, useQuery } from "@tanstack/react-query";
import { ArrowRight, Lock, Send } from "lucide-react";
import { PageHeader } from "@/components/layout/PageHeader";
import { ErrorState } from "@/components/ErrorState";
import { Skeleton } from "@/components/ui/skeleton";
import { EmptyState, Panel, Section, Segmented, Stat, StatGrid } from "@/components/ui/kit";
import { BarSeries, ChartLegend } from "@/components/charts/BarSeries";
import { Delta, PercentDelta } from "@/components/charts/Delta";
import { InstanceProblemsPanel } from "./InstanceHealthPanel";
import { channelInfo } from "./acquisition/channels";
import { useAdminPerm } from "@/hooks/useAdminPerm";
import { AdminPerm } from "@/lib/auth/permissions";
import { formatBucket, formatCents, formatNum } from "@/lib/format";
import { TONE_DOT, TONE_TEXT } from "@/lib/tones";
import { cn } from "@/lib/utils";
import {
    getAcquisition,
    getAnalyticsTrends,
    getDailyEmailStats,
    getHourlyEmailStats,
    getPlatformOverview,
    type AcquisitionSource,
} from "@/lib/api/client/admin/analytics";

const RANGES = [7, 30, 90] as const;
type RangeDays = (typeof RANGES)[number];

const TOP_SOURCES = 7;

function sum(values: number[]): number {
    return values.reduce((a, b) => a + b, 0);
}

export default function OverviewPage() {
    const canView = useAdminPerm(AdminPerm.ViewAnalytics);
    const [days, setDays] = useState<RangeDays>(30);

    return (
        <div>
            <PageHeader
                title="Overview"
                description="Problems that need a decision, who is paying and where they come from, and what the platform is sending."
            >
                {canView && (
                    <Segmented
                        value={days}
                        onChange={setDays}
                        ariaLabel="Period"
                        options={RANGES.map((d) => ({ value: d, label: `${d}d` }))}
                    />
                )}
            </PageHeader>

            <InstanceProblemsPanel />

            {!canView ? (
                <div className="rounded-lg border border-dashed border-border-strong">
                    <EmptyState
                        icon={Lock}
                        title="Analytics permission required"
                        hint="Platform counters and trends need the View analytics permission."
                    />
                </div>
            ) : (
                <>
                    <Customers days={days} />
                    <Platform days={days} />
                </>
            )}
        </div>
    );
}

// ---- Customers ---------------------------------------------------------------

function Customers({ days }: { days: RangeDays }) {
    const { data: a, error, isPlaceholderData, refetch } = useQuery({
        queryKey: ["admin", "analytics", "acquisition", days, ""],
        queryFn: () => getAcquisition(days),
        staleTime: 60_000,
        placeholderData: keepPreviousData,
    });
    const more = (
        <Link
            to={days === 30 ? "/acquisition" : `/acquisition?days=${days}`}
            className="inline-flex items-center gap-1 rounded text-[12.5px] font-medium text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring/40"
        >
            All acquisition <ArrowRight className="size-3.5" />
        </Link>
    );

    if (error && !a) {
        return (
            <Section title="Customers" className="mt-0">
                <ErrorState error={error} title="Couldn’t load customers" onRetry={() => void refetch()} />
            </Section>
        );
    }
    // A backend from before this report answers without sources.
    if (a && !a.sources) return null;

    const labels = a?.series.map((p) => formatBucket(p.date, a.bucket)) ?? [];
    const titles = a?.series.map((p) => formatBucket(p.date, a.bucket, true)) ?? [];

    return (
        <Section title="Customers" actions={more} className="mt-0">
            <div className={cn("space-y-4 transition-opacity", isPlaceholderData && "opacity-60")}>
                <StatGrid>
                    <Stat
                        label="Paying customers"
                        value={formatNum(a?.customers)}
                        sub={a && `${formatCents(a.mrr_cents)} MRR at list price`}
                        loading={!a}
                    />
                    <Stat
                        label={`New customers, ${days}d`}
                        value={formatNum(a?.new_customers)}
                        sub={a && <Delta now={a.new_customers} before={a.previous_new_customers} days={days} />}
                        loading={!a}
                    />
                    <Stat
                        label={`Signups, ${days}d`}
                        value={formatNum(a?.signups)}
                        sub={a && <Delta now={a.signups} before={a.previous_signups} days={days} />}
                        loading={!a}
                    />
                    <Stat
                        label="Trials running"
                        value={formatNum(a?.trials_running)}
                        sub={a && `${formatNum(a.trials_expiring_7d)} end within 7 days`}
                        loading={!a}
                    />
                </StatGrid>

                {!a ? (
                    <Skeleton className="h-96" />
                ) : (
                    <div className="grid gap-4 lg:grid-cols-5">
                        <div className="flex min-w-0 flex-col gap-4 lg:col-span-3">
                            <Panel title="Signups" description={`Per ${a.bucket}, last ${days} days`}>
                                <BarSeries
                                    label="Signups"
                                    labels={labels}
                                    titles={titles}
                                    height="h-28"
                                    series={[{ label: "signups", color: "bg-chart-2", values: a.series.map((p) => p.signups) }]}
                                />
                            </Panel>
                            <Panel title="New customers" description={`Started paying, per ${a.bucket}`}>
                                <BarSeries
                                    label="New customers"
                                    labels={labels}
                                    titles={titles}
                                    height="h-28"
                                    series={[{ label: "started paying", color: TONE_DOT.success, values: a.series.map((p) => p.new_customers) }]}
                                />
                            </Panel>
                        </div>
                        <TopSources sources={a.sources} days={days} />
                    </div>
                )}
            </div>
        </Section>
    );
}

// The busiest sources in the window; each opens the acquisition page narrowed to it.
function TopSources({ sources, days }: { sources: AcquisitionSource[]; days: RangeDays }) {
    const ranked = sources
        .filter((s) => s.signups > 0 || s.new_customers > 0)
        .sort((x, y) => y.signups - x.signups || y.new_customers - x.new_customers);
    const rows = ranked.slice(0, TOP_SOURCES);
    const peak = Math.max(1, ...rows.map((s) => s.signups));
    return (
        <Panel title="Where they come from" description={`Last ${days} days`} className="lg:col-span-2" bodyClassName="p-0">
            {rows.length === 0 ? (
                <EmptyState title="No signups in this period" hint="Sources appear here as people sign up." />
            ) : (
                <>
                    <div className="flex h-8 items-center justify-end gap-3 px-4 text-xs text-muted-foreground">
                        <span className="w-14 text-right">Signups</span>
                        <span className="w-20 text-right">New paying</span>
                    </div>
                    <ul className="space-y-1 px-2 pb-2">
                        {rows.map((s) => {
                            const Icon = channelInfo(s.channel).icon;
                            return (
                                <li key={s.key}>
                                    <Link
                                        to={`/acquisition?${new URLSearchParams({ ...(days === 30 ? {} : { days: String(days) }), source: s.key })}`}
                                        className="relative flex h-9 items-center gap-3 rounded-[5px] px-2 text-[13px] outline-none hover:bg-accent/60 focus-visible:ring-2 focus-visible:ring-ring/40"
                                    >
                                        <span
                                            className="absolute inset-y-0 left-0 rounded-[5px] bg-[var(--admin-accent-soft)] opacity-70"
                                            style={{ width: `${Math.max(2, (s.signups / peak) * 100)}%` }}
                                        />
                                        <Icon className="relative size-4 shrink-0 text-subtle-foreground" />
                                        <span className="relative min-w-0 flex-1 truncate text-foreground">{s.label}</span>
                                        <span className="relative w-14 text-right font-medium tabular-nums text-foreground">{formatNum(s.signups)}</span>
                                        <span
                                            className={cn(
                                                "relative w-20 text-right tabular-nums",
                                                s.new_customers > 0 ? cn("font-medium", TONE_TEXT.success) : "text-subtle-foreground",
                                            )}
                                        >
                                            {formatNum(s.new_customers)}
                                        </span>
                                    </Link>
                                </li>
                            );
                        })}
                    </ul>
                    {ranked.length > rows.length && (
                        <p className="border-t border-border px-4 py-2.5 text-xs text-muted-foreground">
                            {formatNum(ranked.length - rows.length)} more sources on the acquisition page.
                        </p>
                    )}
                </>
            )}
        </Panel>
    );
}

// ---- Platform ----------------------------------------------------------------

// The counters poll: EMAIL_SENT invalidates nothing on purpose, so without
// this the "today" numbers never move.
function Platform({ days }: { days: RangeDays }) {
    const { data: ov, isLoading, error, refetch } = useQuery({
        queryKey: ["admin", "analytics", "overview"],
        queryFn: getPlatformOverview,
        refetchInterval: 60_000,
    });
    const { data: trends } = useQuery({
        queryKey: ["admin", "analytics", "trends", days],
        queryFn: () => getAnalyticsTrends(days),
        staleTime: 60_000,
    });
    const workersDown = !!ov && (ov.total_workers ?? 0) > 0 && (ov.active_workers ?? 0) === 0;
    const blocked = ov?.warmup_blocked_count ?? 0;
    const appeals = ov?.pending_appeals ?? 0;

    return (
        <Section title="Sending and platform">
            {error && !ov ? (
                <ErrorState error={error} title="Couldn’t load the platform counters" onRetry={() => void refetch()} />
            ) : (
                <StatGrid className="lg:grid-cols-4">
                    <Stat
                        label="Emails sent today"
                        value={formatNum(ov?.emails_sent_today)}
                        sub={`${formatNum(ov?.total_emails_sent)} all time`}
                        loading={isLoading}
                    />
                    <Stat
                        label="Campaigns active"
                        value={formatNum(ov?.active_campaigns)}
                        sub={`${formatNum(ov?.total_campaigns)} created`}
                        loading={isLoading}
                    />
                    <Stat
                        label="Users active, 30d"
                        value={formatNum(ov?.active_users)}
                        sub={`of ${formatNum(ov?.total_users)} accounts`}
                        loading={isLoading}
                    />
                    <Stat
                        label="Workers active"
                        value={formatNum(ov?.active_workers)}
                        sub={`${formatNum(ov?.total_workers)} registered`}
                        loading={isLoading}
                        tone={workersDown ? "warning" : undefined}
                    />
                </StatGrid>
            )}
            <div className="mt-4 grid gap-4 lg:grid-cols-3">
                <DailyEmails days={days} growth={trends?.emails_growth_percent} className="lg:col-span-2" />
                <HourlyEmails />
            </div>
            {(blocked > 0 || appeals > 0) && (
                <p className="mt-3 text-[12.5px] text-muted-foreground">
                    {blocked > 0 && `${formatNum(blocked)} ${blocked === 1 ? "mailbox is" : "mailboxes are"} blocked from warmup. `}
                    {appeals > 0 && `${formatNum(appeals)} ${appeals === 1 ? "appeal is" : "appeals are"} waiting for an answer.`}
                </p>
            )}
        </Section>
    );
}

function DailyEmails({ days, growth, className }: { days: RangeDays; growth?: number; className?: string }) {
    const { data, error, isPlaceholderData, refetch } = useQuery({
        queryKey: ["admin", "analytics", "emails", "daily", days],
        queryFn: () => getDailyEmailStats(days),
        staleTime: 60_000,
        placeholderData: keepPreviousData,
    });
    const rows = data ?? [];
    const campaign = rows.map((r) => r.campaign_sent);
    const warmup = rows.map((r) => r.warmup_sent);

    return (
        <Panel
            title="Emails sent"
            description={`Per day, last ${days} days`}
            className={className}
            actions={
                <span className="text-xs text-muted-foreground">
                    <PercentDelta pct={growth} note={`on the ${days} days before, without today`} />
                </span>
            }
        >
            {!data ? (
                error ? <ErrorState error={error} title="Couldn’t load emails sent" onRetry={() => void refetch()} /> : <Skeleton className="h-48" />
            ) : sum(rows.map((r) => r.total_sent)) === 0 ? (
                <EmptyState icon={Send} title="Nothing sent in this period" hint="Bars appear here once a campaign or warmup email goes out." className="py-10" />
            ) : (
                <div className={cn("transition-opacity", isPlaceholderData && "opacity-60")}>
                    <ChartLegend
                        items={[
                            { label: "Campaigns", color: "bg-chart-1", value: formatNum(sum(campaign)) },
                            { label: "Warmup", color: "bg-chart-3", value: formatNum(sum(warmup)) },
                        ]}
                    />
                    <div className="mt-5">
                        <BarSeries
                            label="Emails sent"
                            labels={rows.map((r) => formatBucket(r.date, "day"))}
                            titles={rows.map((r) => formatBucket(r.date, "day", true))}
                            height="h-40"
                            series={[
                                { label: "warmup", color: "bg-chart-3", values: warmup },
                                { label: "campaigns", color: "bg-chart-1", values: campaign },
                            ]}
                        />
                    </div>
                </div>
            )}
        </Panel>
    );
}

function HourlyEmails() {
    const { data, error, refetch } = useQuery({
        queryKey: ["admin", "analytics", "emails", "hourly"],
        queryFn: getHourlyEmailStats,
        refetchInterval: 60_000,
    });
    const rows = data ?? [];
    const hours = rows.map((r) => `${String(r.hour).padStart(2, "0")}:00`);
    const sent = sum(rows.map((r) => r.total_sent));
    const failed = sum(rows.map((r) => r.total_failed));

    return (
        <Panel title="Today by hour" description="UTC, as reported by the workers">
            {!data ? (
                error ? <ErrorState error={error} title="Couldn’t load today" onRetry={() => void refetch()} /> : <Skeleton className="h-48" />
            ) : sent + failed === 0 ? (
                <EmptyState icon={Send} title="No sends today yet" hint="The hours fill in as workers send." className="py-10" />
            ) : (
                <>
                    <ChartLegend
                        items={[
                            { label: "Sent", color: "bg-chart-1", value: formatNum(sent) },
                            { label: "Failed", color: TONE_DOT.danger, value: formatNum(failed) },
                        ]}
                    />
                    <div className="mt-5">
                        <BarSeries
                            label="Emails today"
                            labels={hours}
                            titles={hours.map((h) => `${h} UTC`)}
                            height="h-40"
                            ticks={4}
                            series={[
                                { label: "failed", color: TONE_DOT.danger, values: rows.map((r) => r.total_failed) },
                                { label: "sent", color: "bg-chart-1", values: rows.map((r) => r.total_sent) },
                            ]}
                        />
                    </div>
                </>
            )}
        </Panel>
    );
}
