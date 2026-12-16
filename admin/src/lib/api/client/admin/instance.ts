// /admin/instance/* : the operator's view of this deployment.
//
// The environment is authoritative, so configuration and limits are read
// only. Instance settings is the one editable document and it holds only
// keys that no environment variable owns, so there is no precedence to
// resolve between the two tiers.

import { Request } from "@/lib/api/client";

export type ConfigSource = "env" | "default" | "derived" | "unset";
export type RuntimeChangeable = "boot-only" | "per-request";

export interface InstanceConfigEntry {
    key: string;
    // Always empty for a sensitive key: the fingerprint is the only disclosure.
    value: string;
    source: ConfigSource;
    sensitive: boolean;
    set: boolean;
    // First 4 hex chars of SHA-256 of the value, so two services can be
    // compared (same AUTH_SECRET?) without either secret being shown.
    fingerprint: string;
    group: string;
    effect: string;
    docs: string;
    runtime_changeable: RuntimeChangeable;
}

export interface InstanceConfigResult {
    entries: InstanceConfigEntry[];
}

export function getInstanceConfig(): Promise<InstanceConfigResult> {
    return Request({
        method: "GET",
        url: "/admin/instance/config",
        authorization: true,
    });
}

export type CheckSeverity = "error" | "warning" | "info";

export interface InstanceCheck {
    id: string;
    severity: CheckSeverity;
    title: string;
    message: string;
    // Site-relative docs path, e.g. "/development/configuration/#secrets".
    docs?: string;
    // Free-text subject (a mailbox address, a worker name); empty when instance-wide.
    target?: string;
}

export interface InstanceHealthSummary {
    error: number;
    warning: number;
    info: number;
}

export interface InstanceHealthResult {
    // Only findings are returned; absent findings do not prove check coverage.
    checks: InstanceCheck[];
    summary: InstanceHealthSummary;
    execution_coverage?: string;
    operational_monitoring_path?: string;
}

export function getInstanceHealth(): Promise<InstanceHealthResult> {
    return Request({
        method: "GET",
        url: "/admin/instance/health",
        authorization: true,
    });
}

export function deleteExpiredInvitations(): Promise<{ cleaned: boolean }> {
    return Request({
        method: "DELETE",
        url: "/admin/instance/invitations/expired",
        authorization: true,
    });
}

export interface InstanceLimitEntry {
    name: string;
    value: string;
    unit?: string;
    description?: string;
}

export interface InstanceLimitGroup {
    title: string;
    entries: InstanceLimitEntry[];
}

export interface InstanceLimitsResult {
    groups: InstanceLimitGroup[];
}

export function getInstanceLimits(): Promise<InstanceLimitsResult> {
    return Request({
        method: "GET",
        url: "/admin/instance/limits",
        authorization: true,
    });
}

export interface InstanceSettings {
    invitations: {
        links_enabled: boolean;
        ttl_hours: number;
    };
    access: {
        allow_invited_signup: boolean;
    };
    // Mailbox sync fair use. Zero is never stored: the backend clamps every
    // value into its band and resolves an absent key to the compiled default.
    sync: {
        backfill_days: number;
        backfill_messages: number;
        daily_messages_per_mailbox: number;
        daily_messages_per_org: number;
        // Bounds of the full check interval in minutes; absent from a backend
        // older than the setting.
        full_check_min_minutes?: number;
        full_check_max_minutes?: number;
    };
    // Campaigns one organization may create per UTC day, duplicates and copies
    // included. Instance-wide, never per organization. Optional so an older
    // backend that does not send the section reads as the compiled 20.
    campaigns?: {
        daily_new_per_org: number;
    };
    // How long event-level history is kept. Every window bounds personal data:
    // opens and clicks carry a client, a device and a location, funnel events
    // carry a visitor's path, and the audit trail carries IP addresses, user
    // agents and change payloads. None of them affect a count or a routing
    // decision; campaign progress keeps its own summary.
    retention: {
        engagement_event_days: number;
        form_event_days: number;
        audit_log_days: number;
        // Warmup mail is deleted from each mailbox after this many days (a
        // mailbox may set its own); the per-message warmup records after the
        // second. The daily warmup statistics are never pruned.
        warmup_mail_days: number;
        warmup_event_days: number;
        // History shown in the product: a campaign's activity feed, in-app
        // notifications, and each webhook endpoint's delivery log.
        campaign_log_days: number;
        notification_days: number;
        webhook_delivery_days: number;
    };
    // How soon after a send an open or click is recorded as automated. The
    // clock starts at dispatch to the worker, so the window also covers the
    // provider's queue and transit to the recipient, not just reading time.
    // Nothing is discarded: an automated event stays as delivery evidence but
    // does not count as engagement or fire anything.
    tracking: {
        machine_window_open_seconds: number;
        machine_window_click_seconds: number;
        // The window used instead of those two when the tracking edge
        // recognised a scanner network that also carries people's own
        // requests, which browser isolation makes true of Proofpoint and
        // Mimecast. Such a match cannot settle the verdict, so it widens the
        // window rather than deciding: inside it the event is classified as
        // the delivery-time scan, outside it as the person who read the mail
        // later. A genuine click inside the window is classified automated
        // too, which is the cost of the widening.
        machine_window_probable_seconds: number;
    };
    // The sending-domain authentication gate. A mailbox whose domain has been
    // failing SPF or DMARC for longer than the grace window stops sending cold
    // mail and warmup mail until the records are fixed.
    deliverability: {
        enforce_domain_auth: boolean;
        auth_grace_hours: number;
    };
    // Whether an inbox vendor that can sign in for Warmbly reconnects its
    // Google mailboxes without full mail access on its own. Optional so an
    // older backend that does not send the section reads as on, its default.
    mailbox_signin?: {
        auto_vendor_reconnect: boolean;
    };
    // Opens the Premium pool: the admission sweep runs and workspaces on
    // Stripe billing may buy a size. Optional so an older backend that does
    // not send the section reads as off, its default.
    warmup?: {
        premium_pool_enabled: boolean;
    };
    // Inbox placement tests. The monthly allowances count tests on the
    // instance and cloud panels only, and a self-hosted instance does not
    // meter at all. Zero or negative on write resolves to the default. A test
    // past the allowance is priced by the placement_test unit under usage.
    placement: {
        tests_per_month_trial: number;
        tests_per_month_paid: number;
        seeds_per_test: number;
        spacing_seconds: number;
        /** Legacy credit price, read by older backends; the form no longer sends it. */
        credits_per_test?: number;
        /** Most senders one placement batch may hold. */
        batch_senders_max: number;
        /** A workspace's batch senders sending probes at the same time. */
        batch_sender_concurrency: number;
        /** Batch senders sending at once across every workspace. */
        batch_instance_concurrency: number;
        /** Senders one batch starts per minute. */
        batch_starts_per_minute: number;
    };
    // Operator notification channels. Targets and secrets are redacted on
    // read: a chat webhook URL is a bearer credential, so the server returns a
    // recognisable preview and treats the preview (or an empty string) as
    // "keep what is stored" on write.
    // Optional so a client that does not manage channels (the instance
    // settings page) can PUT without them; an absent section keeps the
    // stored channels untouched.
    notifications?: {
        channels: NotifyChannel[];
    };
    // What a workspace's balance is charged for usage: the provider price
    // below plus the markup. Absent on a backend from before the balance.
    usage?: UsageSettings;
    // Retail prices for domains and mailboxes bought in the dashboard. Absent
    // on a backend from before the store.
    store?: StoreSettings;
}

export interface StoreSettings {
    /** What a workspace pays per mailbox per month, any provider, on every plan but the agency ones, in micro-USD. */
    mailbox_monthly_micros: number;
    /** The same price on the Agency plan and its client workspaces. Absent from an older backend. */
    mailbox_agency_micros?: number;
    /** The same price on the Agency Pro plan and its client workspaces. */
    mailbox_agency_pro_micros?: number;
    /** Added to the wholesale domain price, as a whole percent. */
    domain_markup_percent: number;
    /** Added to every domain price after the percent, in micro-USD. */
    domain_markup_fixed_micros: number;
    /** Days before a workspace's billing day its mailbox months are collected, 2 to 10. */
    mailbox_bill_lead_days?: number;
    /** The least a store charge puts on a card, topping the balance up, in micro-USD. */
    min_card_charge_micros?: number;
    /** A connected social account's monthly price, on any channel, on every plan but the agency ones, in micro-USD. Absent from an older backend. */
    social_seat_monthly_micros?: number;
    /** The same price on the Agency plan and its client workspaces. */
    social_seat_agency_micros?: number;
    /** The same price on the Agency Pro plan and its client workspaces. */
    social_seat_agency_pro_micros?: number;
    /** New domain and mailbox purchases are refused; what is already bought keeps renewing. Absent from an older backend. */
    sales_paused?: boolean;
}

export interface UsageSettings {
    /** Added on top of every provider price, 0 to 500. */
    markup_percent: number;
    /** Matched on the model name: exact, then longest prefix, then "*". */
    models: ModelPrice[];
    /** Dollars per unit before the markup, keyed by unit (web_search, placement_test). */
    units: Record<string, number>;
}

export interface ModelPrice {
    model: string;
    /** Dollars per million input tokens, before the markup. */
    input_per_mtok: number;
    /** Dollars per million output tokens, before the markup. */
    output_per_mtok: number;
}

export type NotifyChannelType = "discord" | "slack" | "webhook" | "email";

export interface NotifyChannel {
    id: string;
    name: string;
    type: NotifyChannelType;
    /** Webhook URL, or the address for an email channel. Redacted on read. */
    target: string;
    /** HMAC secret for the generic webhook transport. Redacted on read. */
    secret?: string;
    /** Subscribed event keys. Empty means every event. */
    events: string[];
    enabled: boolean;
}

export type NotifySeverity = "info" | "warning" | "urgent";

export interface NotifyEventDef {
    key: string;
    label: string;
    description: string;
    group: string;
    severity: NotifySeverity;
    self_host_relevant: boolean;
}

export interface NotifyEventsResult {
    events: NotifyEventDef[];
    self_hosted: boolean;
}

export function getNotificationEvents(): Promise<NotifyEventsResult> {
    return Request({
        method: "GET",
        url: "/admin/instance/notifications/events",
        authorization: true,
    });
}

/** Send a test alert. Pass `id` for a saved channel, or the unsaved fields. */
export function testNotificationChannel(body: {
    id?: string;
    type?: NotifyChannelType;
    name?: string;
    target?: string;
    secret?: string;
}): Promise<{ delivered: boolean }> {
    return Request({
        method: "POST",
        url: "/admin/instance/notifications/test",
        data: body,
        authorization: true,
    });
}

export function getInstanceSettings(): Promise<InstanceSettings> {
    return Request({
        method: "GET",
        url: "/admin/instance/settings",
        authorization: true,
    });
}

export function putInstanceSettings(body: InstanceSettings): Promise<InstanceSettings> {
    return Request({
        method: "PUT",
        url: "/admin/instance/settings",
        data: body,
        authorization: true,
    });
}
