// /admin/analytics/*
//
// Shapes mirror internal/models/admin.go (PlatformOverview, AnalyticsTrends,
// the *Stats rows) and admin_ops.go (AdminAcquisition). The timeseries
// handlers take start_date/end_date and answer {stats: [...]}, so the
// helpers below translate a "last N days" window and unwrap the rows.

import { Request } from "@/lib/api/client";
import type {
    AnalyticsTrends,
    DailyEmailStat,
    HourlyEmailStat,
} from "@/lib/api/models/admin";

// models.PlatformOverview. Optional so a page renders "—" for a field an
// older backend does not send instead of crashing.
export interface AdminPlatformOverview {
    total_users?: number;
    active_users?: number;
    new_users_today?: number;
    new_users_this_week?: number;
    total_campaigns?: number;
    active_campaigns?: number;
    total_emails_sent?: number;
    emails_sent_today?: number;
    total_workers?: number;
    active_workers?: number;
    warmup_blocked_count?: number;
    pending_appeals?: number;
    active_subscriptions?: number;
    trialing_users?: number;
}

export function getPlatformOverview(): Promise<AdminPlatformOverview> {
    return Request({
        method: "GET",
        url: "/admin/analytics/overview",
        authorization: true,
    });
}

export function getAnalyticsTrends(days: number): Promise<AnalyticsTrends> {
    return Request({
        method: "GET",
        url: `/admin/analytics/trends?days=${days}`,
        authorization: true,
    });
}

function isoDate(d: Date): string {
    return d.toISOString().slice(0, 10);
}

// parseDateRange on the backend reads start_date/end_date as YYYY-MM-DD, both included.
function rangeQuery(days: number): string {
    const end = new Date();
    const start = new Date(end.getTime() - (days - 1) * 24 * 60 * 60 * 1000);
    return `start_date=${isoDate(start)}&end_date=${isoDate(end)}`;
}

export async function getDailyEmailStats(days = 30): Promise<DailyEmailStat[]> {
    const res = await Request<{ stats: DailyEmailStat[] | null }>({
        method: "GET",
        url: `/admin/analytics/emails/daily?${rangeQuery(days)}`,
        authorization: true,
    });
    return res.stats ?? [];
}

export async function getHourlyEmailStats(): Promise<HourlyEmailStat[]> {
    const res = await Request<{ stats: HourlyEmailStat[] | null }>({
        method: "GET",
        url: "/admin/analytics/emails/hourly",
        authorization: true,
    });
    return res.stats ?? [];
}

// models.AdminAcquisition (internal/models/admin_ops.go): where signups and
// paying customers came from over a window.
export type SignupChannel =
    | "search"
    | "ads"
    | "ai"
    | "social"
    | "email"
    | "referral"
    | "partner"
    | "existing"
    | "unknown";

export interface AcquisitionSource {
    key: string;
    label: string;
    channel: SignupChannel;
    signups: number;
    answered: number;
    connected: number;
    sent: number;
    converted: number;
    new_customers: number;
    new_mrr_cents: number;
    customers: number;
    mrr_cents: number;
}

export interface AcquisitionRow {
    value: string;
    signups: number;
    converted: number;
}

export interface AcquisitionWorkspace {
    id: string;
    name: string;
    source_key: string;
    source_label: string;
    channel: SignupChannel;
    evidence: "recorded" | "answer" | "none";
    campaign: string;
    landing_path: string;
    plan: string;
    mrr_cents: number;
    paying: boolean;
    created_at: string;
    first_paid_at: string | null;
}

export interface AdminAcquisition {
    days: number;
    source: string;
    signups: number;
    known: number;
    connected: number;
    sent: number;
    converted: number;
    new_customers: number;
    new_mrr_cents: number;
    canceled: number;
    customers: number;
    mrr_cents: number;
    undated_customers: number;
    trials_running: number;
    trials_expiring_7d: number;
    median_days_to_pay: number | null;
    previous_signups: number | null;
    previous_new_customers: number | null;
    bucket: "day" | "week" | "month";
    series: { date: string; signups: number; new_customers: number }[];
    sources: AcquisitionSource[];
    campaigns: AcquisitionRow[];
    landing_pages: AcquisitionRow[];
    answers: AcquisitionRow[];
    roles: AcquisitionRow[];
    team_sizes: AcquisitionRow[];
    plans: { plan: string; customers: number; mrr_cents: number }[];
    // Absent without the View organizations permission.
    recent_signups?: AcquisitionWorkspace[];
    recent_customers?: AcquisitionWorkspace[];
}

// source is a source key, or "channel:<name>" for a whole channel.
export function getAcquisition(days = 30, source = ""): Promise<AdminAcquisition> {
    const filter = source ? `&source=${encodeURIComponent(source)}` : "";
    return Request({
        method: "GET",
        url: `/admin/analytics/acquisition?days=${days}${filter}`,
        authorization: true,
    });
}
