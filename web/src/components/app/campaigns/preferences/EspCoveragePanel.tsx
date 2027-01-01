// EspCoveragePanel — what provider matching and the provider rules add up to:
// for each recipient provider, which of this campaign's mailboxes may write to it.
//
// Mirrors the scheduler (internal/scheduler/provider_policy.go):
//   • a lead on a provider with a rule follows the rule; a single provider's
//     rule replaces its family's.
//   • everyone else follows the match mode. Google and Microsoft leads match
//     same-provider mailboxes; other SMTP/IMAP ones are a wildcard outside
//     strict; leads on other providers match every mailbox.
//   • only / never / strict with no allowed mailbox hold the lead; prefer falls back.
//   • skip never emails the lead.

import useSearchContacts from "@/lib/api/hooks/app/contacts/useSearchContacts";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import type { EspRule, EspRules } from "@/lib/api/models/app/campaigns/Campaign";
import ProviderLogo from "@/components/app/emails/ProviderLogo";
import { ESP_FAMILIES, espFamily, espProviderLabel, espRuleKeys, isEspFamily, mailboxHost, ruleSelects, type EspFamily } from "@/lib/espRules";

type Mode = "off" | "prefer" | "strict";
type Status = "ok" | "warn" | "blocked" | "any" | "skipped";
type Variant = "match" | "wildcard" | "fallback";

interface Coverage {
    status: Status;
    /** Allowed mailboxes by their own family; empty with status "any" means the whole pool. */
    via: { family: EspFamily; count: number; variant: Variant }[];
    note?: string;
}

function byFamily(pool: Inbox[], variant: (f: EspFamily) => Variant): Coverage["via"] {
    return ESP_FAMILIES.map((family) => ({
        family,
        count: pool.filter((m) => espFamily(mailboxHost(m)) === family).length,
        variant: variant(family),
    })).filter((v) => v.count > 0);
}

function cover(recipient: string, rule: EspRule | undefined, mode: Mode, pool: Inbox[]): Coverage {
    switch (rule?.action) {
        case "skip":
            return { status: "skipped", via: [], note: "Not emailed by this campaign" };
        case "any":
            return { status: "any", via: [] };
        case "only":
        case "never":
        case "prefer": {
            const wanted = rule.action !== "never";
            const allowed = pool.filter((m) => ruleSelects(rule, m) === wanted);
            if (allowed.length > 0) return { status: "ok", via: byFamily(allowed, () => "match") };
            if (rule.action === "prefer") return { status: "warn", via: byFamily(pool, () => "fallback") };
            return { status: "blocked", via: [], note: "No mailbox allowed" };
        }
    }
    const family = isEspFamily(recipient) ? recipient : espFamily(recipient);
    if (mode === "off" || family === "other") return { status: "any", via: [] };
    const allowed = pool.filter((m) => {
        const f = espFamily(mailboxHost(m));
        return f === family || (f === "other" && mode === "prefer");
    });
    if (allowed.length > 0) return { status: "ok", via: byFamily(allowed, (f) => (f === family ? "match" : "wildcard")) };
    if (mode === "prefer") return { status: "warn", via: byFamily(pool, () => "fallback") };
    return { status: "blocked", via: [], note: "No matching mailbox" };
}

export default function EspCoveragePanel({
    mode,
    rules,
    pool,
    loading,
    onRetry,
    campaignId,
}: {
    mode: Mode;
    rules: EspRules;
    pool: Inbox[];
    loading: boolean;
    // Set when the mailbox list could not be loaded whole; asks for the missing part again.
    onRetry?: () => void;
    // The campaign whose leads are counted by provider; none on a draft.
    campaignId?: string;
}) {
    const leadSearch = useSearchContacts({
        options: { query: "", custom_field_filters: [], campaign_ids: campaignId ? [campaignId] : [], sort_by: "created_at", reverse: false },
        limit: 1,
        enabled: !!campaignId,
    });
    const leads = leadSearch.data?.pages[0]?.lead_counts?.providers;
    const familyLeads: Record<EspFamily, number | undefined> = { google: leads?.gmail, microsoft: leads?.outlook, other: leads?.other };

    if (onRetry) {
        return (
            <div className="rounded-lg border border-slate-200 bg-slate-50/50 p-4">
                <p className="text-[11.5px] text-slate-500 leading-relaxed">
                    Not every mailbox could be loaded, so provider matching is not shown.{" "}
                    <button type="button" onClick={onRetry} className="font-medium text-sky-700 hover:text-sky-900 underline underline-offset-2">
                        Try again
                    </button>
                </p>
            </div>
        );
    }

    // The counts and verdicts below are about the whole pool, so they wait for every page.
    if (loading) {
        return (
            <div className="rounded-lg border border-slate-200 bg-slate-50/50 p-4">
                <div className="h-4 w-40 bg-slate-200/70 rounded animate-pulse" />
            </div>
        );
    }

    if (pool.length === 0) {
        return (
            <div className="rounded-lg border border-amber-200 bg-amber-50/60 p-4">
                <p className="text-[11.5px] text-amber-700 leading-relaxed">
                    No active mailboxes resolve for this campaign yet, so there's nothing to match against. Add
                    mailboxes or tags under <span className="font-medium">Sending accounts</span>.
                </p>
            </div>
        );
    }

    const hostRules = espRuleKeys(rules).filter((k) => !isEspFamily(k));
    // A single provider with its own rule sits under the family it is carved out of.
    const recipients = ESP_FAMILIES.flatMap((f) => [f as string, ...hostRules.filter((h) => espFamily(h) === f)]);
    const rows = recipients.map((key) => ({ key, rule: rules[key], coverage: cover(key, rules[key], mode, pool) }));
    const blocked = rows.some((r) => r.coverage.status === "blocked");
    const hasRules = Object.keys(rules).length > 0;

    return (
        <div className="rounded-lg border border-slate-200 bg-slate-50/50 p-4 space-y-3.5">
            <div className="flex items-center justify-between gap-2">
                <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400">Your mailboxes</span>
                <ModePill mode={mode} />
            </div>
            <div className="flex items-center gap-2 flex-wrap -mt-1">
                {byFamily(pool, () => "match").map((p) => (
                    <span key={p.family} className="inline-flex items-center gap-1.5 h-7 pl-1.5 pr-2 rounded-md border border-slate-200 bg-white">
                        <ProviderLogo id={p.family} size="sm" framed={false} />
                        <span className="text-[11.5px] text-slate-700">
                            {p.family === "other" ? "Other / SMTP" : espProviderLabel(p.family)} <span className="font-semibold tabular-nums">{p.count}</span>
                        </span>
                    </span>
                ))}
            </div>

            <div className="space-y-1.5">
                {rows.map(({ key, rule, coverage }) => {
                    const single = !isEspFamily(key);
                    // A family's count includes the leads its single-provider rules take, so it would mislead beside one.
                    const count = single || hostRules.some((h) => espFamily(h) === key) ? undefined : familyLeads[key];
                    const skipped = coverage.status === "skipped";
                    return (
                        <div
                            key={key}
                            className={`flex items-center gap-3 rounded-lg border px-3 py-2.5 ${single ? "ml-5" : ""} ${
                                coverage.status === "blocked"
                                    ? "border-rose-200 bg-rose-50/40"
                                    : coverage.status === "warn"
                                      ? "border-amber-200 bg-amber-50/40"
                                      : skipped
                                        ? "border-slate-200 bg-slate-50"
                                        : "border-slate-200 bg-white"
                            }`}
                        >
                            <ProviderLogo id={key} size="xl" muted={skipped} />
                            <div className="min-w-0 flex-1">
                                <div className="text-[12.5px] font-medium text-slate-800 leading-tight">
                                    {key === "other" ? "Other providers" : `${espProviderLabel(key)} recipients`}
                                    {count !== undefined && (
                                        <span className="ml-1.5 text-[11px] font-normal text-slate-400 tabular-nums">
                                            {count.toLocaleString()} {count === 1 ? "lead" : "leads"}
                                        </span>
                                    )}
                                </div>
                                <div className="mt-1.5 flex items-center gap-1.5 flex-wrap">
                                    {coverage.note ? (
                                        <span className={`text-[11px] ${skipped ? "text-slate-500" : "text-rose-500 font-medium"}`}>{coverage.note}</span>
                                    ) : (
                                        <>
                                            <span className="text-[10px] uppercase tracking-[0.1em] text-slate-400">via</span>
                                            {coverage.via.length === 0 ? (
                                                <span className="text-[11px] text-slate-400">Any mailbox in the pool</span>
                                            ) : (
                                                coverage.via.map((v) => <Chip key={v.family} {...v} />)
                                            )}
                                        </>
                                    )}
                                    {!!rule?.daily_limit && !skipped && (
                                        <span className="inline-flex h-6 items-center rounded-md border border-slate-200 bg-slate-50 px-1.5 text-[11px] text-slate-600 tabular-nums">
                                            max {rule.daily_limit.toLocaleString()} / day
                                        </span>
                                    )}
                                </div>
                            </div>
                            <StatusBadge status={coverage.status} />
                        </div>
                    );
                })}
            </div>

            {blocked && (
                <p className="rounded-md bg-amber-50 border border-amber-200 px-2.5 py-2 text-[11px] text-amber-700 leading-relaxed">
                    Leads marked Waiting are not emailed until the campaign has a mailbox that is allowed to write to them. Add one under Sending accounts or loosen the setting.
                </p>
            )}

            {leads && leads.undetected > 0 && (
                <p className="text-[11px] text-slate-500 leading-relaxed">
                    {leads.undetected.toLocaleString()} {leads.undetected === 1 ? "lead's provider is" : "leads' providers are"} still being read from their domain's mail records.{" "}
                    {hasRules ? "They are not emailed until it is known." : "Until then only their address is used, so a gmail.com or outlook.com lead still matches."}
                </p>
            )}

            <p className="text-[11px] text-slate-400 leading-relaxed">
                {mode === "off"
                    ? `Provider matching is off: ${hasRules ? "leads without a rule" : "any recipient"} can be emailed from any mailbox in the pool.`
                    : mode === "strict"
                      ? `Strict sends Google and Microsoft recipients${hasRules ? " without a rule" : ""} only from a same-provider mailbox and holds them until one frees up. Other SMTP/IMAP mailboxes only carry recipients on other providers under strict.`
                      : `Prefer uses a same-provider mailbox when one has capacity, otherwise it falls back to another provider${hasRules ? ", for leads without a rule" : ""}. It never holds a recipient, and SMTP/IMAP mailboxes can carry any provider.`}{" "}
                {hasRules && "Rules pick the mailbox for a lead's first email. Skips and daily limits also cover follow-ups."}
            </p>
        </div>
    );
}

function Chip({ family, count, variant }: { family: EspFamily; count: number; variant: Variant }) {
    const cls =
        variant === "match"
            ? "border-sky-200 bg-sky-50/60"
            : variant === "fallback"
              ? "border-amber-200 bg-amber-50/60 border-dashed"
              : "border-slate-200 bg-slate-50";
    return (
        <span className={`inline-flex items-center gap-1 h-6 pl-1 pr-1.5 rounded-md border ${cls}`}>
            <ProviderLogo id={family} size="xs" framed={false} muted={variant !== "match"} />
            <span className={`text-[11px] tabular-nums ${variant === "match" ? "text-slate-700" : "text-slate-500"}`}>×{count}</span>
            {variant === "wildcard" && <span className="text-[9px] uppercase tracking-[0.1em] text-slate-400 ml-0.5">any</span>}
            {variant === "fallback" && <span className="text-[9px] uppercase tracking-[0.1em] text-amber-500 ml-0.5">fallback</span>}
        </span>
    );
}

function StatusBadge({ status }: { status: Status }) {
    const map = {
        ok: { text: "Covered", cls: "bg-emerald-50 text-emerald-700", dot: "bg-emerald-500" },
        warn: { text: "Fallback", cls: "bg-amber-50 text-amber-700", dot: "bg-amber-500" },
        blocked: { text: "Waiting", cls: "bg-rose-50 text-rose-700", dot: "bg-rose-500" },
        any: { text: "Any", cls: "bg-slate-100 text-slate-500", dot: "bg-slate-400" },
        skipped: { text: "Skipped", cls: "bg-slate-200/70 text-slate-600", dot: "bg-slate-500" },
    }[status];
    return (
        <span className={`shrink-0 inline-flex items-center gap-1.5 h-5 px-2 rounded text-[10px] uppercase tracking-[0.08em] font-medium ${map.cls}`}>
            <span className={`size-1.5 rounded-full ${map.dot}`} />
            {map.text}
        </span>
    );
}

function ModePill({ mode }: { mode: Mode }) {
    const m = {
        off: { t: "Matching off", c: "bg-slate-100 text-slate-500" },
        prefer: { t: "Prefer same", c: "bg-sky-50 text-sky-700" },
        strict: { t: "Strict same", c: "bg-sky-50 text-sky-700" },
    }[mode];
    return <span className={`inline-flex items-center h-5 px-2 rounded text-[10px] uppercase tracking-[0.08em] font-medium ${m.c}`}>{m.t}</span>;
}
