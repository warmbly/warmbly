// Billing > Overview: the Premium pool, a paid warmup tier above the Regular pool, sized in mailbox slots.

import React from "react";
import toast from "react-hot-toast/headless";
import { CrownIcon, InfoIcon, Loader2Icon } from "lucide-react";
import { useConfirm } from "@/hooks/context/confirm";
import { usePermission } from "@/hooks/usePermission";
import usePremiumPool, { usePremiumPoolPreview, useSetPremiumPoolSize } from "@/lib/api/hooks/app/subscription/usePremiumPool";
import type PremiumPoolStatus from "@/lib/api/models/app/subscription/PremiumPool";
import type { AppError } from "@/lib/api/client/normalizeError";
import buildError from "@/lib/helper/buildError";
import { fmtMoney, fromMinorUnits } from "@/lib/pricing";
import { cn } from "@/lib/utils";
import { Section } from "../_components/SectionShell";

interface SizeTile {
    mailboxes: number;
    title: string;
    charge: number;
    standardPrice?: number;
    included: boolean;
}

const usd = (cents: number) => `$${fmtMoney(cents / 100).replace(/\B(?=(\d{3})+(?!\d))/g, ",")}`;

function errorMessage(e: AppError): string {
    if (e.code === "premium_pool_payment_failed") return "The card on file was declined. Update the payment method and try again.";
    return buildError(e);
}

function sizeLabel(mailboxes: number, unlimited: boolean) {
    return unlimited ? "Unlimited mailboxes" : `${mailboxes.toLocaleString()} slots`;
}

export default function PremiumPoolCard() {
    const canManageBilling = usePermission("MANAGE_BILLING");
    const pool = usePremiumPool(canManageBilling);
    if (!canManageBilling) return null;
    if (pool.isError) {
        return (
            <Section eyebrow="Premium pool">
                <p className="text-[12px] text-slate-600" role="alert">
                    Couldn't load Premium pool pricing.{" "}
                    <button type="button" className="text-sky-700 underline" disabled={pool.isFetching} onClick={() => void pool.refetch()}>
                        {pool.isFetching ? "Retrying…" : "Try again"}
                    </button>
                </p>
            </Section>
        );
    }
    if (pool.isPending) {
        return (
            <Section eyebrow="Premium pool">
                <div className="h-28 rounded bg-slate-100 animate-pulse" />
            </Section>
        );
    }
    if (!pool.data.available || !pool.data.sizes.some((offer) => offer.unlimited)) return null;
    const st = pool.data;
    return <PremiumPoolBody key={`${st.size}-${st.included}-${st.yearly}-${st.purchasable}`} st={st} />;
}

function PremiumPoolBody({ st }: { st: PremiumPoolStatus }) {
    const confirm = useConfirm();
    const setSize = useSetPremiumPoolSize();
    const current = st.effective;
    const [picked, setPicked] = React.useState<number | null>(null);
    const interval = st.yearly ? "year" : "month";

    const tiles: SizeTile[] = [
        {
            mailboxes: st.included,
            title: st.included ? sizeLabel(st.included, false) : "No add-on",
            charge: 0,
            included: st.included > 0,
        },
        ...st.sizes
            .filter((s) => !s.included)
            .map((s) => ({
                mailboxes: s.mailboxes,
                title: sizeLabel(s.mailboxes, s.unlimited),
                charge: s.charge_cents,
                standardPrice: s.business_discount ? (st.yearly ? s.yearly_cents : s.monthly_cents) : undefined,
                included: false,
            })),
    ];
    const retired = !tiles.some((tile) => tile.mailboxes === current);
    const selection = tiles.find((tile) => tile.mailboxes === picked);
    const requestSize = selection && st.purchasable ? (selection.included ? 0 : selection.mailboxes) : null;
    const preview = usePremiumPoolPreview(requestSize);
    const ready = preview.isSuccess && !preview.isFetching && !setSize.isPending;
    const price = selection?.charge
        ? `${usd(selection.charge)} per ${interval}${selection.standardPrice ? " with your Business discount" : ""}`
        : "No recurring add-on charge";
    const due = preview.data && fromMinorUnits(preview.data.amount_due_cents, preview.data.currency);
    const proration = preview.data && fromMinorUnits(preview.data.proration_cents, preview.data.currency);
    const nextBill = preview.data ? new Date(preview.data.next_billing_date) : null;
    const immediate = proration && proration < 0
        ? `$${fmtMoney(-proration)} credit on your next invoice`
        : due ? `$${fmtMoney(due)} charged now` : "Nothing charged now";

    const apply = () => {
        if (!selection || requestSize === null || !ready) return;
        const change = requestSize === 0
            ? `Remove the Premium pool add-on?${selection.included ? ` Your plan keeps ${selection.title}.` : ""}`
            : `Switch the Premium pool to ${selection.title}?`;
        const warning = retired ? " You can’t switch back to your current size." : "";
        confirm.show(
            `${change} ${immediate}. ${price}.${warning}`,
            async () => {
                try {
                    await toast.promise(setSize.mutateAsync({ size: requestSize, expected_charge_cents: selection.charge }), {
                        loading: "Updating the Premium pool…",
                        success: "Premium pool updated",
                        error: (e: AppError) => errorMessage(e),
                    });
                    setPicked(null);
                } catch {
                    /* surfaced via toast */
                }
            },
            undefined,
            { title: "Change Premium pool size", confirmLabel: "Confirm change", tone: "primary" },
        );
    };

    return (
        <Section
            eyebrow="Premium pool"
            description="Unlimited covers every qualifying mailbox. Mailboxes that don’t qualify keep warming in the Regular pool."
        >
            <div className="rounded-lg border border-slate-200 overflow-hidden">
                <div className="px-4 py-4 flex flex-wrap items-start gap-4 bg-gradient-to-b from-slate-50/60 to-white">
                    <div className="size-10 rounded-lg flex items-center justify-center shrink-0 border border-amber-200 bg-amber-50 text-amber-600">
                        <CrownIcon className="w-4.5 h-4.5" />
                    </div>
                    <div className="min-w-0 flex-1 basis-[220px]">
                        <div className="text-[15px] font-semibold text-slate-900 tracking-tight">
                            {current > 0 ? sizeLabel(current, st.unlimited) : "No slots"}
                        </div>
                        <p className="text-[12px] text-slate-500 mt-1 leading-relaxed max-w-md">
                            {st.qualifying.toLocaleString()} {st.qualifying === 1 ? "mailbox qualifies" : "mailboxes qualify"}.
                            {st.swept_at ? ` Last filled ${new Date(st.swept_at).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" })}.` : ""}
                        </p>
                    </div>
                    <div className="flex flex-wrap gap-x-6 gap-y-2">
                        {st.current_charge_cents > 0 && (
                            <Stat label="Current rate" value={usd(st.current_charge_cents)} sub={`per ${interval}`} />
                        )}
                        <Stat label="Included" value={st.included > 0 ? st.included.toLocaleString() : "None"} sub="with your plan" />
                        <Stat label="In use" value={st.admitted.toLocaleString()} sub="slots held" />
                    </div>
                </div>

                {!st.unlimited && st.share_cap > 0 && current > st.share_cap && (
                    <div className="px-4 py-2.5 border-t border-slate-200 bg-amber-50/60 text-[11.5px] text-amber-900 leading-relaxed">
                        While the Premium pool is its current size, one workspace holds at most {st.share_cap.toLocaleString()} slots at a time. Slots above that fill as the pool grows.
                    </div>
                )}

                <div className="px-4 py-4 border-t border-slate-200 space-y-3">
                    {!st.purchasable ? (
                        <p className="text-[12px] text-slate-600 leading-relaxed">{st.reason}</p>
                    ) : (
                        <>
                            {retired && (
                                <p className="text-[12px] text-amber-900 leading-relaxed">
                                    You can keep your current size and rate. If you change or remove the add-on, you can’t switch back to this size.
                                </p>
                            )}
                            <div
                                role="group"
                                aria-label="Premium pool size"
                                className="grid gap-2 sm:grid-cols-[repeat(auto-fit,minmax(160px,1fr))]"
                            >
                                {tiles.map((tile) => (
                                    <SizeButton
                                        key={tile.mailboxes}
                                        title={tile.title}
                                        price={tile.included ? "Included in your plan" : tile.charge ? `${usd(tile.charge)} / ${interval}` : "No charge"}
                                        standardPrice={tile.standardPrice}
                                        savings={tile.standardPrice && tile.standardPrice - tile.charge}
                                        current={tile.mailboxes === current}
                                        selected={(picked ?? current) === tile.mailboxes}
                                        disabled={setSize.isPending}
                                        onClick={() => setPicked(tile.mailboxes === current ? null : tile.mailboxes)}
                                    />
                                ))}
                            </div>
                        </>
                    )}

                    {requestSize !== null && (
                        <div className="rounded-md border border-slate-200 bg-slate-50 px-3 py-2.5 flex flex-wrap items-center gap-3">
                            <div className="min-w-0 flex-1 basis-44 text-[11.5px] leading-snug" role="status">
                                <div className="text-slate-700 font-medium tabular-nums">{price}</div>
                                <div className="text-slate-500 tabular-nums">
                                    {preview.isPending || preview.isFetching
                                        ? "Pricing this change…"
                                        : preview.isError
                                          ? errorMessage(preview.error as unknown as AppError)
                                          : immediate}
                                    {ready && nextBill && nextBill.getTime() > 0 && `. Next bill ${nextBill.toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric" })}.`}
                                    {preview.isError && (
                                        <button type="button" className="ml-1 text-sky-700 underline" disabled={preview.isFetching} onClick={() => void preview.refetch()}>
                                            Try again
                                        </button>
                                    )}
                                </div>
                            </div>
                            <button
                                type="button"
                                onClick={() => setPicked(null)}
                                disabled={setSize.isPending}
                                className="h-7 px-2.5 rounded-md text-[12px] text-slate-600 hover:bg-slate-100 disabled:opacity-60"
                            >
                                Cancel
                            </button>
                            <button
                                type="button"
                                onClick={apply}
                                disabled={!ready}
                                className="h-7 px-3 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                            >
                                {setSize.isPending && <Loader2Icon className="w-3 h-3 animate-spin" />}
                                Change size
                            </button>
                        </div>
                    )}
                </div>
            </div>
            <p className="text-[11px] text-slate-400 leading-relaxed inline-flex items-start gap-1.5">
                <InfoIcon className="w-3 h-3 mt-0.5 shrink-0" />
                <span>
                    Warmbly checks eligibility every 15 minutes. Healthy Google and Microsoft mailboxes qualify after 30 days
                    in a warmup pool with at least a 90% inbox rate across Google, Microsoft and Yahoo over 20 or more verified
                    deliveries in the past seven days. The exit threshold is 85%. No warmup pool guarantees inbox placement.
                </span>
            </p>
        </Section>
    );
}

function SizeButton({
    title,
    price,
    standardPrice,
    savings,
    current,
    selected,
    disabled,
    onClick,
}: {
    title: string;
    price: string;
    standardPrice?: number;
    savings?: number;
    current: boolean;
    selected: boolean;
    disabled: boolean;
    onClick: () => void;
}) {
    return (
        <button
            type="button"
            aria-pressed={selected}
            disabled={disabled}
            onClick={onClick}
            className={cn(
                "rounded-md border px-3 py-2 text-left transition-colors outline-none focus-visible:ring-2 focus-visible:ring-sky-100 disabled:cursor-not-allowed disabled:opacity-60",
                selected ? "border-sky-300 bg-sky-50" : "border-slate-200 bg-white hover:border-slate-300 hover:bg-slate-50",
            )}
        >
            <span className="flex flex-wrap items-center gap-x-1.5 gap-y-0.5">
                <span className={cn("text-[12px] font-medium tabular-nums", selected ? "text-sky-700" : "text-slate-700")}>{title}</span>
                {current && <span className="text-[9.5px] uppercase tracking-[0.12em] text-slate-400">Current</span>}
            </span>
            <span className={cn("mt-0.5 block text-[12px] tabular-nums", selected ? "text-sky-700" : "text-slate-600")}>
                {standardPrice && (
                    <span className="mr-1.5 text-slate-500 line-through">
                        <span className="sr-only">Standard rate </span>{usd(standardPrice)}
                    </span>
                )}
                {price}
            </span>
            {savings && (
                <span className="mt-1 block text-[11px] font-medium text-emerald-700">
                    Business discount · Save {usd(savings)}
                </span>
            )}
        </button>
    );
}

function Stat({ label, value, sub }: { label: string; value: string; sub?: string }) {
    return (
        <div>
            <div className="text-[10px] uppercase tracking-[0.12em] text-slate-400 font-medium">{label}</div>
            <div className="text-[14px] font-semibold text-slate-900 tabular-nums mt-0.5">{value}</div>
            {sub && <div className="text-[10.5px] text-slate-400">{sub}</div>}
        </div>
    );
}
