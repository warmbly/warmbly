// Purchased Google mailboxes Google refused because their domain already has an active Google Workspace subscription:
// the line was refunded, and what the customer can do about it.
import { AlertTriangleIcon } from "lucide-react";
import type { Order } from "@/lib/api/models/app/store/Store";
import { domainsInUse } from "@/lib/buy/domainInUse";

export default function DomainInUse({ order }: { order: Order }) {
    const domains = domainsInUse(order);
    if (domains.length === 0) return null;
    return (
        <div className="mt-4 space-y-2.5">
            {domains.map((domain) => (
                <div key={domain} className="rounded-lg border border-amber-200 bg-amber-50/60 px-3.5 py-3">
                    <div className="flex items-start gap-2.5">
                        <AlertTriangleIcon className="w-4 h-4 text-amber-600 mt-px shrink-0" />
                        <div className="min-w-0 flex-1">
                            <div className="text-[12.5px] font-semibold text-slate-900">{domain} already has Google Workspace</div>
                            <p className="mt-0.5 text-[12px] text-slate-700 leading-relaxed">
                                Google refused this domain because it already has an active Google Workspace subscription. Remove {domain} from that
                                Workspace and order again once Google releases it (usually a few hours, sometimes up to a day or two), or order on a
                                subdomain like <span className="font-medium text-slate-900 break-all">mail.{domain}</span> instead.
                            </p>
                        </div>
                    </div>
                </div>
            ))}
        </div>
    );
}
