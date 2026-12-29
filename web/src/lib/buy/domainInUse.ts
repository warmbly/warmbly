// Purchased Google mailboxes Google refused because their domain already has an active Google Workspace subscription.
import type { Order } from "@/lib/api/models/app/store/Store";

/** The order's domains whose Google mailboxes failed because the domain already has a Google Workspace subscription. */
export function domainsInUse(order: Order): string[] {
    const out = new Set<string>();
    for (const m of order.mailboxes) {
        if (m.status !== "failed" || m.failure_reason !== "domain_in_use") continue;
        out.add(order.domains.find((d) => d.id === m.domain_id)?.name ?? m.email.slice(m.email.lastIndexOf("@") + 1));
    }
    return [...out];
}
