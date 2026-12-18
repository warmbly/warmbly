import type { Order, StoreMailbox } from "@/lib/api/models/app/store/Store";
import { monthlyLine } from "@/lib/buy/checkout";
import { fmtMicrosShort, fmtMonthly } from "@/lib/buy/money";

type Props = { monthly: number; count: number; increase?: number };

export function MailboxRenewals({ monthly, count, increase }: Props) {
    if (monthly <= 0 || count <= 0) return null;
    if (!increase) return <p className="text-[12px] text-slate-700 leading-snug">{monthlyLine(monthly, true)}</p>;
    return (
        <div role="group" aria-label="Mailbox renewals" className="space-y-1 text-[12px] leading-snug text-slate-600">
            <dl className="space-y-1">
                <div className="flex flex-wrap justify-between gap-x-3">
                    <dt>{count} {count === 1 ? "mailbox" : "mailboxes"} · first year</dt>
                    <dd className="font-medium tabular-nums text-slate-900">{fmtMonthly(monthly)}</dd>
                </div>
                <div className="flex flex-wrap justify-between gap-x-3">
                    <dt>After the first year</dt>
                    <dd className="font-medium tabular-nums text-slate-900">{fmtMonthly(monthly + count * increase)}</dd>
                </div>
            </dl>
            <p>+{fmtMicrosShort(increase)} per mailbox per month after year one.</p>
        </div>
    );
}

export function OrderRenewals({ order }: { order: Order }) {
    if (!order.mailbox_count || !order.recurring_monthly_micros || order.status === "failed") return null;
    return (
        <div className="mt-4 mx-auto w-full max-w-[460px] rounded-lg border border-slate-200 bg-slate-50 px-3 py-2.5 text-left">
            <MailboxRenewals monthly={order.recurring_monthly_micros} count={order.mailbox_count} increase={order.after_first_year_increase_micros} />
        </div>
    );
}

export function MailboxRateNote({ mailbox }: { mailbox: StoreMailbox }) {
    const later = mailbox.after_first_year_monthly_micros;
    if (!later || later <= mailbox.monthly_micros || mailbox.cancels_at) return null;
    return (
        <p className="mt-1 text-[11.5px] text-slate-600">
            After the first year, {fmtMonthly(later)} (+{fmtMicrosShort(later - mailbox.monthly_micros)} per month).
        </p>
    );
}
