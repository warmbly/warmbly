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
import { NumberInput } from "@/components/ui/field";
import { fmtMoney, fromMinorUnits } from "@/lib/pricing";
import { cn } from "@/lib/utils";
import { Section } from "../_components/SectionShell";

interface SizeTile {
    mailboxes: number;
    /** What this workspace pays per its interval for the size, after what its plan includes. */
    charge: number;
    included: boolean;
}

const usd = (cents: number) => `$${fmtMoney(cents / 100).replace(/\B(?=(\d{3})+(?!\d))/g, ",")}`;

function errorMessage(e: AppError): string {
    if (e.code === "premium_pool_payment_failed") return "The card on file was declined. Update the payment method and try again.";
    return buildError(e);
}

// A size above the last listed one is that size plus whole blocks.
function priceAbove(st: PremiumPoolStatus, mailboxes: number): number {
    const top = st.sizes[st.sizes.length - 1];
    const monthly = top.monthly_cents + Math.round((mailboxes - top.mailboxes) / st.block) * st.block_cents;
    const includedMonthly = st.sizes.find((s) => s.mailboxes === st.included)?.monthly_cents ?? 0;
    return Math.max(monthly - includedMonthly, 0) * (st.yearly ? 10 : 1);
}

export default function PremiumPoolCard() {
    const canManageBilling = usePermission("MANAGE_BILLING");
    const pool = usePremiumPool(canManageBilling);
    if (!canManageBilling || pool.isError) return null;
    if (pool.isPending) {
        return (
            <Section eyebrow="Premium pool">
                <div className="h-28 rounded bg-slate-100 animate-pulse" />
            </Section>
        );
    }
    if (!pool.data.available) return null;
    return <PremiumPoolBody st={pool.data} />;
}

function PremiumPoolBody({ st }: { st: PremiumPoolStatus }) {
    const confirm = useConfirm();
    const setSize = useSetPremiumPoolSize();
    const top = st.sizes[st.sizes.length - 1];
    // The tile the workspace is on: what it bought, or what its plan includes.
    const current = st.effective;
    const [picked, setPicked] = React.useState<number | null>(null);
    const [larger, setLarger] = React.useState(() =>
        top && current > top.mailboxes ? current : (top?.mailboxes ?? 0) + st.block,
    );
    const interval = st.yearly ? "year" : "month";

    const tiles: SizeTile[] = [
        ...(st.included === 0 ? [{ mailboxes: 0, charge: 0, included: false }] : []),
        // An included size below the plan's own is the same slots as the plan's, so it is not offered.
        ...st.sizes
            .filter((s) => !(s.included && s.mailboxes < st.included))
            .map((s) => ({ mailboxes: s.mailboxes, charge: s.charge_cents, included: s.included })),
    ];
    const pickedTile = picked === null ? undefined : tiles.find((t) => t.mailboxes === picked);
    const pickedCharge = picked === null ? 0 : pickedTile ? pickedTile.charge : priceAbove(st, picked);
    const pickedIncluded = !!pickedTile?.included;
    // An included size, or none at all, removes the add-on.
    const requestSize = picked === null ? null : pickedIncluded ? 0 : picked;
    const preview = usePremiumPoolPreview(picked !== null && picked !== current ? requestSize : null);

    const pick = (mailboxes: number) => setPicked(mailboxes === current ? null : mailboxes);

    const apply = () => {
        if (picked === null || requestSize === null) return;
        const label = picked === 0 ? "no Premium pool" : `${picked.toLocaleString()} Premium pool slots`;
        const price = pickedIncluded || picked === 0 ? "No Premium pool charge from then on." : `${usd(pickedCharge)} per ${interval} from then on.`;
        confirm.show(
            `Switch this workspace to ${label}? The change is prorated on the current invoice. ${price}`,
            async () => {
                try {
                    await toast.promise(setSize.mutateAsync(requestSize), {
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

    const due = preview.data ? fromMinorUnits(preview.data.amount_due_cents, preview.data.currency) : null;
    const nextBill = preview.data ? new Date(preview.data.next_billing_date) : null;

    return (
        <Section
            eyebrow="Premium pool"
            description="A warmup tier above the Regular pool. Your mailboxes that qualify take its slots; the rest keep warming in the Regular pool."
        >
            <div className="rounded-lg border border-slate-200 overflow-hidden">
                <div className="px-4 py-4 flex flex-wrap items-start gap-4 bg-gradient-to-b from-slate-50/60 to-white">
                    <div className="size-10 rounded-lg flex items-center justify-center shrink-0 border border-amber-200 bg-amber-50 text-amber-600">
                        <CrownIcon className="w-4.5 h-4.5" />
                    </div>
                    <div className="min-w-0 flex-1 basis-[220px]">
                        <div className="text-[15px] font-semibold text-slate-900 tracking-tight">
                            {current > 0 ? `${current.toLocaleString()} slots` : "No slots"}
                        </div>
                        <p className="text-[12px] text-slate-500 mt-1 leading-relaxed max-w-md">
                            {st.qualifying.toLocaleString()} of your mailboxes {st.qualifying === 1 ? "qualifies" : "qualify"},{" "}
                            {st.admitted.toLocaleString()} {st.admitted === 1 ? "holds" : "hold"} a slot.
                            {st.swept_at ? ` Last filled ${new Date(st.swept_at).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" })}.` : ""}
                        </p>
                    </div>
                    <div className="flex flex-wrap gap-x-6 gap-y-2 shrink-0">
                        <Stat label="Included" value={st.included > 0 ? st.included.toLocaleString() : "None"} sub="with your plan" />
                        <Stat label="Bought" value={st.size > st.included ? st.size.toLocaleString() : "None"} sub={`billed per ${interval}`} />
                        <Stat label="In use" value={`${st.admitted.toLocaleString()} / ${current.toLocaleString()}`} sub="slots held" />
                    </div>
                </div>

                {st.share_cap > 0 && current > st.share_cap && (
                    <div className="px-4 py-2.5 border-t border-slate-200 bg-amber-50/60 text-[11.5px] text-amber-900 leading-relaxed">
                        While the Premium pool is its current size, one workspace holds at most {st.share_cap.toLocaleString()} slots at a time. Slots above that fill as the pool grows.
                    </div>
                )}

                <div className="px-4 py-4 border-t border-slate-200 space-y-3">
                    <div className="text-[10px] uppercase tracking-[0.14em] text-slate-400 font-medium">Size</div>
                    {!st.purchasable && st.reason && (
                        <p className="rounded-md border border-slate-200 bg-slate-50 px-3 py-2 text-[11.5px] text-slate-600 leading-relaxed">{st.reason}</p>
                    )}
                    <div role="radiogroup" aria-label="Premium pool size" className="grid grid-cols-2 sm:grid-cols-3 xl:grid-cols-5 gap-1.5">
                        {tiles.map((t) => (
                            <SizeButton
                                key={t.mailboxes}
                                title={t.mailboxes === 0 ? "None" : `${t.mailboxes.toLocaleString()} slots`}
                                price={t.included ? "Included in your plan" : t.mailboxes === 0 ? "No charge" : `${usd(t.charge)} / ${interval}`}
                                current={t.mailboxes === current}
                                selected={(picked ?? current) === t.mailboxes}
                                disabled={!st.purchasable || setSize.isPending}
                                onClick={() => pick(t.mailboxes)}
                            />
                        ))}
                        {top && (
                            <div
                                className={cn(
                                    "rounded-md border px-3 py-2 flex flex-col gap-1.5",
                                    (picked ?? current) > top.mailboxes ? "border-sky-300 bg-sky-50" : "border-slate-200 bg-white",
                                )}
                            >
                                <span className="text-[12px] font-medium text-slate-700">Larger</span>
                                <NumberInput
                                    value={larger}
                                    min={top.mailboxes + st.block}
                                    step={st.block}
                                    disabled={!st.purchasable || setSize.isPending}
                                    onChange={(n) => setLarger(n)}
                                    onCommit={(n) => {
                                        const blocks = Math.max(1, Math.round((n - top.mailboxes) / st.block));
                                        const size = top.mailboxes + blocks * st.block;
                                        setLarger(size);
                                        pick(size);
                                    }}
                                    className="h-7"
                                />
                                <span className="text-[11px] text-slate-400 tabular-nums">
                                    {usd(priceAbove(st, top.mailboxes + Math.max(1, Math.round((larger - top.mailboxes) / st.block)) * st.block))} / {interval}
                                </span>
                            </div>
                        )}
                    </div>

                    {picked !== null && (
                        <div className="rounded-md border border-slate-200 bg-slate-50 px-3 py-2.5 flex flex-wrap items-center gap-3">
                            <div className="min-w-0 flex-1 text-[11.5px] leading-snug">
                                <div className="text-slate-700 font-medium tabular-nums">
                                    {pickedIncluded || picked === 0 ? "No Premium pool charge" : `${usd(pickedCharge)} per ${interval}`}
                                </div>
                                <div className="text-slate-500 tabular-nums">
                                    {preview.isPending
                                        ? "Pricing this change…"
                                        : preview.isError
                                          ? errorMessage(preview.error as unknown as AppError)
                                          : due !== null
                                            ? `${due > 0 ? `Charged now $${fmtMoney(due)}` : due < 0 ? `Credit $${fmtMoney(Math.abs(due))}` : "Nothing charged now"}${nextBill && !Number.isNaN(nextBill.getTime()) ? `, next bill ${nextBill.toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric" })}` : ""}`
                                            : ""}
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
                                disabled={!st.purchasable || setSize.isPending || preview.isError}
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
                    Slots are filled every 15 minutes. A mailbox qualifies when it is a Google or Microsoft mailbox, has been in a
                    warmup pool for at least 30 days, is healthy, and at least 90% of 20 or more verified warmup deliveries to
                    Google, Microsoft and Yahoo reached the inbox. It keeps its slot until that falls below 85%. A slot does not
                    guarantee inbox placement.
                </span>
            </p>
        </Section>
    );
}

function SizeButton({
    title,
    price,
    current,
    selected,
    disabled,
    onClick,
}: {
    title: string;
    price: string;
    current: boolean;
    selected: boolean;
    disabled: boolean;
    onClick: () => void;
}) {
    return (
        <button
            type="button"
            role="radio"
            aria-checked={selected}
            disabled={disabled}
            onClick={onClick}
            className={cn(
                "rounded-md border px-3 py-2 text-left transition-colors outline-none focus-visible:ring-2 focus-visible:ring-sky-100 disabled:cursor-not-allowed disabled:opacity-60",
                selected ? "border-sky-300 bg-sky-50" : "border-slate-200 bg-white hover:border-slate-300 hover:bg-slate-50",
            )}
        >
            <span className="flex items-center gap-1.5">
                <span className={cn("text-[12px] font-medium tabular-nums", selected ? "text-sky-700" : "text-slate-700")}>{title}</span>
                {current && <span className="text-[9.5px] uppercase tracking-[0.12em] text-slate-400">Current</span>}
            </span>
            <span className={cn("mt-0.5 block text-[11px] tabular-nums", selected ? "text-sky-600/80" : "text-slate-400")}>{price}</span>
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
