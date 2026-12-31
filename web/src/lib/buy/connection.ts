// A domain the customer already owns, connected to Warmbly: what to show while its DNS moves over.
import type { DnsRecord, StoreDomain } from "@/lib/api/models/app/store/Store";
import type { OwnedDomain } from "./cart";

/** What a typed domain is sent as: lowercase, no scheme, path or leading www. */
export function normalizeDomainInput(raw: string): string {
    return raw
        .trim()
        .toLowerCase()
        .replace(/^https?:\/\//, "")
        .replace(/^www\./, "")
        .replace(/[/?#].*$/, "")
        .replace(/\.$/, "");
}

/** A light check before asking the server: two or more labels of letters, digits and dashes. */
export function looksLikeDomain(d: string): boolean {
    return /^(?=.{3,253}$)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$/.test(d);
}

/** Mailboxes can be bought for it: purchased and active, or connected, active, with DNS Warmbly writes and nothing in the way. */
export function readyForMailboxes(d: StoreDomain): boolean {
    if (d.source === "connected") return d.connection?.status === "active" && !recordsByHand(d) && (d.dns_conflicts ?? []).length === 0;
    return d.status === "active";
}

/** The cart's view of a domain the workspace already has. */
export function ownedFromDomain(d: StoreDomain): OwnedDomain {
    return { domain: d.name, provider: d.mailbox_count > 0 ? d.provider : null, hasAdmin: d.mailbox_count > 0 };
}

/** A subdomain's parent, whose DNS holds its records, or null for any other domain. */
export function parentOf(d: Pick<StoreDomain, "parent_domain" | "connection">): string | null {
    return d.connection?.method === "subdomain" ? (d.parent_domain ?? null) : null;
}

/** Its records are typed in by hand at a DNS provider: a manual connection, or a subdomain under one (only those are checked). */
export function recordsByHand(d: Pick<StoreDomain, "source" | "connection" | "parent_domain">): boolean {
    const c = d.connection;
    return d.source === "connected" && (c?.method === "manual" || (c?.method === "subdomain" && !!c.records_check));
}

/** A record name as the zone it is typed into has it: a subdomain's records sit under its label in its parent's zone. */
export function zoneRecordName(name: string, d: Pick<StoreDomain, "name" | "parent_domain" | "connection">): string {
    const parent = parentOf(d);
    if (!parent || !d.name.endsWith(`.${parent}`)) return name;
    const label = d.name.slice(0, -parent.length - 1);
    return !name || name === "@" ? label : `${name}.${label}`;
}

/** Records to add at the DNS provider, the ownership record first. */
export function manualRecords(dns: DnsRecord[] | undefined): DnsRecord[] {
    const rank = (r: DnsRecord) => (r.purpose === "ownership" ? 0 : r.purpose === "verification" ? 1 : 2);
    return [...(dns ?? [])].sort((a, b) => rank(a) - rank(b));
}

/** "47 h 12 min left", "12 min left", or null once it has passed or when there is no deadline. */
export function timeLeft(expiresAt: Date | string | null | undefined, now = Date.now()): string | null {
    if (!expiresAt) return null;
    const t = (expiresAt instanceof Date ? expiresAt : new Date(expiresAt)).getTime();
    if (Number.isNaN(t)) return null;
    const mins = Math.floor((t - now) / 60_000);
    if (mins <= 0) return null;
    const h = Math.floor(mins / 60);
    const m = mins % 60;
    return h > 0 ? `${h} h ${m} min left` : `${m} min left`;
}

/** The host a record name stands for, so it can be pasted into a provider that wants the full name. */
export function fullRecordName(name: string, domain: string): string {
    if (!name || name === "@") return domain;
    return name.endsWith(`.${domain}`) || name === domain ? name : `${name}.${domain}`;
}

/** Where the buy flow's own-domain panel reopens, with the domain filled in, after Cloudflare's sign-in. */
export const OWN_DOMAIN_PARAM = "own_domain";

/** The dashboard path Cloudflare's sign-in sends the browser back to, without a previous sign-in's answer. */
export function cloudflareReturnPath(extra: Record<string, string>): string {
    const params = new URLSearchParams(window.location.search);
    params.delete("dns_connection");
    params.delete("dns_connection_error");
    for (const [k, v] of Object.entries(extra)) params.set(k, v);
    return `${window.location.pathname}?${params.toString()}`;
}
