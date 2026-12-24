// What the workspace is paying for, as one label. The workspace menu shows it as a
// row; the header shows it only when `alert` is set.

import useCloudPool from "@/hooks/useCloudPool";
import useFeatureAccess from "@/hooks/useFeatureAccess";
import { usePermission } from "@/hooks/usePermission";
import { cloudAddsNeedSubscription } from "@/lib/cloudPlan";
import { getPlan } from "@/lib/plans";
import { useAppStore } from "@/stores";

export interface PlanBadge {
    /** Where the plan is managed, or explained for someone who cannot manage it. */
    to: string;
    label: string;
    title: string;
    /** The subscription needs someone to act. */
    alert?: "past_due" | "canceled";
}

/** Null while the plan is still loading. */
export default function usePlanBadge(): PlanBadge | null {
    const access = useFeatureAccess();
    const pool = useCloudPool();
    // The Warmbly Cloud page is manage-settings gated and only exists for a linked instance; everyone else lands on their profile.
    const cloudTo = usePermission("MANAGE_SETTINGS") && pool.connected ? "/app/settings/warmbly-cloud" : "/app/settings/profile";
    const isTest = useAppStore((s) => s.currentOrganization?.category === "test");
    if (isTest) return { to: "/app/settings/profile", label: "Test", title: "Dedicated tester workspace" };
    if (access.loading) return null;

    // No billing provider: the one plan a self-hosted instance can hold is its
    // Warmbly Cloud pool plan, shown once it is linked.
    if (!access.billing) {
        if (pool.selfHosted && pool.connected && pool.plan) {
            const paid = pool.plan.tier === "paid";
            return {
                to: cloudTo,
                label: paid ? "Cloud · Regular" : "Cloud · Free",
                title: paid
                    ? "Warmbly Cloud: every mailbox warms in the Regular pool"
                    : cloudAddsNeedSubscription(pool.plan)
                      ? `Warmbly Cloud: ${pool.plan.enrolled} mailboxes keep warming. Subscribe to add more`
                      : `Warmbly Cloud: ${pool.plan.enrolled} of ${pool.plan.mailbox_limit ?? 10} free pool mailboxes used`,
            };
        }
        return { to: cloudTo, label: "Self-hosted", title: "Self-hosted: every feature is unlocked, with no support from Warmbly" };
    }

    const to = access.isOwner ? "/app/settings/billing" : "/app/settings/roles";
    if (access.status === "past_due") return { to, label: "Past due", title: "The last payment did not go through", alert: "past_due" };
    if (access.status === "canceled") return { to, label: "Canceled", title: "The subscription is canceled", alert: "canceled" };

    const name = access.planLabel ?? getPlan(access.plan).label;
    return {
        to,
        label: access.status === "trialing" && !access.managed ? `${name} · Trial` : name,
        title: `Workspace plan: ${name}${access.isOwner ? " (manage)" : ""}`,
    };
}
