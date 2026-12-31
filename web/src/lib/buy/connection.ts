// A domain the customer already owns, connected to Warmbly: what to show while its DNS moves over.
import type { StoreDomain } from "@/lib/api/models/app/store/Store";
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

/** A subdomain without its own last records check once its parent's DNS is with Warmbly: that check can predate the parent's move. */
export function followParent(d: StoreDomain, parent: StoreDomain | undefined): StoreDomain {
    if (!parentOf(d) || !d.connection?.records_check || !parent) return d;
    if (parent.source === "connected" && (parent.connection?.status !== "active" || recordsByHand(parent))) return d;
    return { ...d, connection: { ...d.connection, records_check: null } };
}

/** Warmbly does not manage its DNS: a manual connection, or a subdomain under one (only those are checked). */
export function recordsByHand(d: Pick<StoreDomain, "source" | "connection" | "parent_domain">): boolean {
    const c = d.connection;
    return d.source === "connected" && (c?.method === "manual" || (c?.method === "subdomain" && !!c.records_check));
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
