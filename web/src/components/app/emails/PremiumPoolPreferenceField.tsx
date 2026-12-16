// Whether this mailbox should take one of the workspace's Premium pool slots.

import toast from "react-hot-toast/headless";
import { Segmented } from "@/components/app/campaigns/preferences/components/CampaignPreferenceBoolBox";
import { usePermission } from "@/hooks/usePermission";
import usePremiumPool from "@/lib/api/hooks/app/subscription/usePremiumPool";
import usePremiumPoolPreference from "@/lib/api/hooks/app/emails/usePremiumPoolPreference";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import type { PremiumPoolPreference } from "@/lib/api/models/app/subscription/PremiumPool";
import type { AppError } from "@/lib/api/client/normalizeError";
import buildError from "@/lib/helper/buildError";

const OPTIONS: { value: PremiumPoolPreference; label: string }[] = [
    { value: "auto", label: "Auto" },
    { value: "prefer", label: "Prefer" },
    { value: "never", label: "Never" },
];

const HINTS: Record<PremiumPoolPreference, string> = {
    auto: "Takes a free slot once it qualifies.",
    prefer: "Gets a slot ahead of other qualifying mailboxes.",
    never: "Stays in the Regular pool.",
};

export default function PremiumPoolPreferenceField({ mailbox }: { mailbox: Inbox }) {
    // The workspace status needs Manage billing; without it the server answers the change instead.
    const canBilling = usePermission("MANAGE_BILLING");
    const status = usePremiumPool(canBilling);
    const save = usePremiumPoolPreference(mailbox.id);

    if (mailbox.premium_pool_preference === undefined) return null;
    if (status.data && !status.data.available) return null;
    if (mailbox.warmup_tier === "free") return null;

    const value = mailbox.premium_pool_preference;
    const admittedAt = mailbox.premium_pool_admitted_at ? new Date(mailbox.premium_pool_admitted_at) : null;
    const change = (next: PremiumPoolPreference) => {
        if (next === value) return;
        save.mutate(next, { onError: (e) => toast.error(buildError(e as unknown as AppError)) });
    };

    return (
        <div className="px-5 py-4">
            <div className="flex items-start justify-between gap-3">
                <div className="min-w-0">
                    <div className="text-[12px] font-medium text-slate-700">Premium pool slot</div>
                    <p className="text-[10.5px] text-slate-400 mt-0.5 leading-relaxed">
                        {admittedAt && !Number.isNaN(admittedAt.getTime())
                            ? `Holds a slot since ${admittedAt.toLocaleDateString()}. `
                            : "No slot right now. "}
                        {HINTS[value]}
                    </p>
                </div>
                <Segmented<PremiumPoolPreference> value={value} onChange={change} options={OPTIONS} className="shrink-0" />
            </div>
        </div>
    );
}
