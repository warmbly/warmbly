// Where signups and paying customers come from, and how far each source's
// people get. One query feeds the page, so every figure describes the same
// period and the same source. Range, source and lens live in the URL.

import { useSearchParams, Link } from "react-router-dom";
import { keepPreviousData, useQuery } from "@tanstack/react-query";
import { X } from "lucide-react";
import { PageHeader } from "@/components/layout/PageHeader";
import { ErrorState } from "@/components/ErrorState";
import { Skeleton } from "@/components/ui/skeleton";
import { EmptyState, Panel, Section, Segmented, Stat, StatGrid } from "@/components/ui/kit";
import { BarSeries } from "@/components/charts/BarSeries";
import { Delta } from "@/components/charts/Delta";
import { formatBucket, formatCents, formatNum, formatShare } from "@/lib/format";
import { TONE_DOT, TONE_TEXT } from "@/lib/tones";
import { cn } from "@/lib/utils";
import { getAcquisition, type AcquisitionWorkspace, type AdminAcquisition } from "@/lib/api/client/admin/analytics";
import { Breakdown } from "./Breakdown";
import { channelInfo, filterLabel } from "./channels";
import { SourceTable, type Lens } from "./SourceTable";

const ALL_TIME = 3650;
const RANGES = [
    { value: 7, label: "7d" },
    { value: 30, label: "30d" },
    { value: 90, label: "90d" },
    { value: 365, label: "1y" },
    { value: ALL_TIME, label: "All" },
];

const ANSWERS: Record<string, string> = {
    google: "Google",
    chatgpt: "ChatGPT",
    ai: "Another AI assistant",
    friend: "Friend or colleague",
    linkedin: "LinkedIn",
    youtube: "YouTube",
    x: "X",
    reddit: "Reddit",
    facebook: "Facebook",
    github: "GitHub",
    article: "Blog or article",
    other: "Other",
};
const ROLES: Record<string, string> = {
    founder: "Founder",
    sales: "Sales",
    marketing: "Marketing",
    agency: "Agency",
    recruiter: "Recruiter",
    other: "Other",
};
const TEAM_SIZES: Record<string, string> = { just_me: "Just me" };

export default function AcquisitionPage() {
    const [params, setParams] = useSearchParams();
    const days = RANGES.find((r) => r.value === Number(params.get("days")))?.value ?? 30;
    const source = params.get("source") ?? "";
    const lens: Lens = params.get("show") === "customers" ? "customers" : "signups";

    function set(key: string, value: string) {
        setParams(
            (prev) => {
                const next = new URLSearchParams(prev);
                if (value) next.set(key, value);
                else next.delete(key);
                return next;
            },
            { replace: true },
        );
    }

    const { data, error, isPlaceholderData, refetch } = useQuery({
        queryKey: ["admin", "analytics", "acquisition", days, source],
        queryFn: () => getAcquisition(days, source),
        staleTime: 60_000,
        placeholderData: keepPreviousData,
    });

    return (
        <div>
            <PageHeader
                title="Acquisition"
                description="Where signups and paying customers come from, and how far each source's people get."
            >
                <Segmented
                    value={days}
                    onChange={(d) => set("days", d === 30 ? "" : String(d))}
                    ariaLabel="Period"
                    options={RANGES}
                />
            </PageHeader>

            {source && (
                <div className="mb-4 flex items-center gap-2 text-[13px] text-muted-foreground">
                    Showing only
                    <button
                        type="button"
                        onClick={() => set("source", "")}
                        className="inline-flex h-7 items-center gap-1.5 rounded-md border border-border-strong bg-accent px-2.5 text-[12.5px] font-medium text-foreground outline-none hover:border-foreground/30 focus-visible:ring-2 focus-visible:ring-ring/40"
                    >
                        {filterLabel(source, data?.sources ?? [])}
                        <X className="size-3.5" aria-label="Clear" />
                    </button>
                </div>
            )}

            {data?.sources ? (
                <div aria-busy={isPlaceholderData} className={cn("transition-opacity", isPlaceholderData && "opacity-60")}>
                    <Report
                        a={data}
                        days={days}
                        source={source}
                        lens={lens}
                        onSource={(key) => set("source", key)}
                        onLens={(l) => set("show", l === "customers" ? l : "")}
                    />
                </div>
            ) : error ? (
                <ErrorState error={error} title="Couldn’t load acquisition" onRetry={() => void refetch()} />
            ) : data ? (
                <EmptyState title="This backend is older than the panel" hint="Update the backend to see acquisition by source." />
            ) : (
                <div className="space-y-4">
                    <Skeleton className="h-24" />
                    <Skeleton className="h-56" />
                    <Skeleton className="h-96" />
                </div>
            )}
        </div>
    );
}

function Report({
    a,
    days,
    source,
    lens,
    onSource,
    onLens,
}: {
    a: AdminAcquisition;
    days: number;
    source: string;
    lens: Lens;
    onSource: (key: string) => void;
    onLens: (lens: Lens) => void;
}) {
    const allTime = days === ALL_TIME;
    const period = allTime ? "all time" : days === 365 ? "1y" : `${days}d`;
    const labels = a.series.map((p) => formatBucket(p.date, a.bucket));
    const titles = a.series.map((p) => formatBucket(p.date, a.bucket, true));
    const people = lens === "customers" ? a.recent_customers : a.recent_signups;

    return (
        <>
            <StatGrid>
                <Stat
                    label={`Signups, ${period}`}
                    value={formatNum(a.signups)}
                    sub={allTime ? "Workspaces opened" : <Delta now={a.signups} before={a.previous_signups} days={days} />}
                />
                <Stat
                    label={`New customers, ${period}`}
                    value={formatNum(a.new_customers)}
                    sub={allTime ? "With a known start date" : <Delta now={a.new_customers} before={a.previous_new_customers} days={days} />}
                />
                <Stat
                    label="Paying now"
                    value={formatNum(a.customers)}
                    sub={a.canceled > 0 ? `${formatNum(a.canceled)} cancelled, ${period}` : `None cancelled, ${period}`}
                />
                <Stat
                    label="MRR at list price"
                    value={formatCents(a.mrr_cents)}
                    sub={a.new_mrr_cents > 0 ? `${formatCents(a.new_mrr_cents)} from new customers` : "Discounts and add-ons not counted"}
                />
            </StatGrid>

            <div className="mt-4 grid gap-4 lg:grid-cols-3">
                <Panel title="Signups" description={`Per ${a.bucket}`}>
                    <BarSeries
                        label="Signups"
                        labels={labels}
                        titles={titles}
                        ticks={4}
                        series={[{ label: "signups", color: "bg-chart-2", values: a.series.map((p) => p.signups) }]}
                    />
                </Panel>
                <Panel title="New customers" description={`Started paying, per ${a.bucket}`}>
                    <BarSeries
                        label="New customers"
                        labels={labels}
                        titles={titles}
                        ticks={4}
                        series={[{ label: "started paying", color: TONE_DOT.success, values: a.series.map((p) => p.new_customers) }]}
                    />
                    {a.undated_customers > 0 && (
                        <p className="mt-3 text-xs text-muted-foreground">
                            {formatNum(a.undated_customers)} of the customers paying now started before start dates were recorded, so they are not in this chart.
                        </p>
                    )}
                </Panel>
                <Funnel a={a} period={period} />
            </div>

            <SourceTable sources={a.sources} selected={source} onSelect={onSource} lens={lens} onLens={onLens} period={period} />

            <Section title="What brought them in" description="The links and pages behind these signups, and what people said about themselves at onboarding.">
                <div className="grid items-start gap-4 md:grid-cols-2 xl:grid-cols-3">
                    <Breakdown
                        title="Landing pages"
                        description="First page they opened"
                        rows={a.landing_pages}
                        empty="No signup here recorded a landing page."
                    />
                    <Breakdown
                        title="Campaigns"
                        description="utm_campaign on the link"
                        rows={a.campaigns}
                        empty="No signup here came from a link tagged with utm_campaign."
                    />
                    <Breakdown
                        title="“How did you find us?”"
                        description="Their answer at onboarding"
                        rows={a.answers}
                        names={ANSWERS}
                        empty="Nobody here has answered yet."
                    />
                    <Breakdown title="Role" description="Their answer at onboarding" rows={a.roles} names={ROLES} empty="Nobody here has answered yet." />
                    <Breakdown
                        title="Team size"
                        description="Their answer at onboarding"
                        rows={a.team_sizes}
                        names={TEAM_SIZES}
                        empty="Nobody here has answered yet."
                    />
                    <Plans a={a} />
                </div>
            </Section>

            {people && (
                <Section
                    title={lens === "customers" ? "Latest customers" : "Latest signups"}
                    actions={
                        <Segmented
                            value={lens}
                            onChange={onLens}
                            ariaLabel="Whom to list"
                            options={[
                                { value: "signups", label: "Signups" },
                                { value: "customers", label: "Paying customers" },
                            ]}
                        />
                    }
                >
                    <People rows={people} customers={lens === "customers"} />
                </Section>
            )}
        </>
    );
}

// How far this period's signups got, each step as a share of all of them.
function Funnel({ a, period }: { a: AdminAcquisition; period: string }) {
    const steps = [
        { label: "Signed up", value: a.signups, color: "bg-chart-2" },
        { label: "Connected a mailbox", value: a.connected, color: "bg-chart-2" },
        { label: "Sent a campaign", value: a.sent, color: "bg-chart-2" },
        { label: "Paying now", value: a.converted, color: TONE_DOT.success },
    ];
    return (
        <Panel title="From signup to paying" description={`Workspaces opened, ${period}`}>
            <ul className="space-y-3">
                {steps.map((s) => (
                    <li key={s.label} className="text-[13px]">
                        <div className="flex items-baseline justify-between gap-2">
                            <span className="text-foreground">{s.label}</span>
                            <span className="tabular-nums">
                                <span className="font-medium text-foreground">{formatNum(s.value)}</span>
                                <span className="ml-1.5 inline-block w-9 text-right text-xs text-muted-foreground">{formatShare(s.value, a.signups)}</span>
                            </span>
                        </div>
                        <div className="mt-1.5 h-2 overflow-hidden rounded-r-[3px] bg-muted">
                            {s.value > 0 && (
                                <div className={cn("h-full min-w-[3px] rounded-r-[3px]", s.color)} style={{ width: `${(s.value / Math.max(1, a.signups)) * 100}%` }} />
                            )}
                        </div>
                    </li>
                ))}
            </ul>
            <p className="mt-3 text-xs leading-relaxed text-muted-foreground">
                {a.median_days_to_pay != null && `Half of new customers pay within ${formatDays(a.median_days_to_pay)} of signing up. `}
                {formatNum(a.trials_running)} trials are still running.
            </p>
        </Panel>
    );
}

function formatDays(days: number): string {
    if (days < 1) return "a day";
    const rounded = Math.round(days);
    return rounded === 1 ? "1 day" : `${rounded} days`;
}

function Plans({ a }: { a: AdminAcquisition }) {
    return (
        <Panel title="Plans" description="Everyone paying now" bodyClassName="p-0">
            {a.plans.length === 0 ? (
                <p className="px-4 py-8 text-center text-[12.5px] text-muted-foreground">Nobody here is paying yet.</p>
            ) : (
                <>
                    <div className="flex h-8 items-center justify-end gap-3 px-4 text-xs text-muted-foreground">
                        <span className="w-16 text-right">Customers</span>
                        <span className="w-16 text-right">MRR</span>
                    </div>
                    <ul className="px-4 pb-2">
                        {a.plans.map((p) => (
                            <li key={p.plan} className="flex h-9 items-center gap-3 text-[13px]">
                                <span className="min-w-0 flex-1 truncate text-foreground">{p.plan || "Unnamed plan"}</span>
                                <span className="w-16 text-right tabular-nums text-foreground">{formatNum(p.customers)}</span>
                                <span className="w-16 text-right font-medium tabular-nums text-foreground">{formatCents(p.mrr_cents)}</span>
                            </li>
                        ))}
                    </ul>
                </>
            )}
        </Panel>
    );
}

function People({ rows, customers }: { rows: AcquisitionWorkspace[]; customers: boolean }) {
    if (rows.length === 0) {
        return (
            <div className="rounded-lg border border-dashed border-border-strong">
                <EmptyState
                    title={customers ? "Nobody started paying in this period" : "No signups in this period"}
                    hint="Pick a longer period or clear the source filter."
                    className="py-10"
                />
            </div>
        );
    }
    const head = "h-9 px-3 text-left text-xs font-medium whitespace-nowrap text-muted-foreground";
    return (
        <Panel bodyClassName="p-0">
            <div className="overflow-x-auto">
                <table className="w-full min-w-[720px] text-[13px]">
                    <thead className="border-b border-border">
                        <tr>
                            <th className={cn(head, "pl-4")}>Workspace</th>
                            <th className={head}>Came from</th>
                            <th className={head}>Landed on</th>
                            <th className={head}>Plan</th>
                            <th className={cn(head, "text-right")}>Signed up</th>
                            {customers && <th className={cn(head, "pr-4 text-right")}>Started paying</th>}
                        </tr>
                    </thead>
                    <tbody className="divide-y divide-border">
                        {rows.map((w) => {
                            const channel = channelInfo(w.channel);
                            const Icon = channel.icon;
                            return (
                                <tr key={w.id} className="h-11 transition-colors hover:bg-accent/60">
                                    <td className="max-w-56 truncate pl-4 pr-3">
                                        <Link to={`/organizations/${w.id}`} className="font-medium text-foreground hover:underline">
                                            {w.name}
                                        </Link>
                                    </td>
                                    <td className="max-w-64 px-3">
                                        <span className="flex items-center gap-2">
                                            <Icon className="size-4 shrink-0 text-subtle-foreground" />
                                            <span className="truncate text-foreground">{w.source_label}</span>
                                            {(w.campaign || w.evidence === "answer") && (
                                                <span className="truncate text-xs text-muted-foreground">{w.campaign || "told us"}</span>
                                            )}
                                        </span>
                                    </td>
                                    <td className="max-w-56 truncate px-3 text-muted-foreground" title={w.landing_path}>
                                        {w.landing_path || "Not recorded"}
                                    </td>
                                    <td className="px-3 whitespace-nowrap">
                                        {w.paying ? (
                                            <>
                                                <span className={cn("font-medium", TONE_TEXT.success)}>{w.plan || "Paying"}</span>
                                                <span className="ml-1.5 text-xs tabular-nums text-muted-foreground">{formatCents(w.mrr_cents)}/mo</span>
                                            </>
                                        ) : (
                                            <span className="text-muted-foreground">{customers ? "Cancelled" : "Not paying"}</span>
                                        )}
                                    </td>
                                    <td className={cn("px-3 text-right whitespace-nowrap tabular-nums text-muted-foreground", !customers && "pr-4")}>
                                        {formatBucket(w.created_at, "day")}
                                    </td>
                                    {customers && (
                                        <td className="pr-4 pl-3 text-right whitespace-nowrap tabular-nums text-foreground">
                                            {w.first_paid_at ? formatBucket(w.first_paid_at, "day") : "—"}
                                        </td>
                                    )}
                                </tr>
                            );
                        })}
                    </tbody>
                </table>
            </div>
        </Panel>
    );
}
