// Hosted workspace, Accounts page: one line on how many mailboxes are warming and
// what the plan allows. An empty workspace gets the start screen instead.

import { Link } from "@tanstack/react-router";
import { CloudIcon } from "lucide-react";
import useFeatureAccess from "@/hooks/useFeatureAccess";
import useAuthConfig from "@/lib/api/hooks/auth/useAuthConfig";
import { usePoolLinkInstances } from "@/lib/api/hooks/app/cloudlink/useCloudLink";
import { isWarmupOnlyPlan } from "@/lib/plans";
import usePartnerManaged from "@/hooks/usePartnerManaged";

const FREE_MAILBOXES = 10;

export default function CloudPathsPanel({ mailboxCount }: { mailboxCount: number }) {
    const authConfig = useAuthConfig();
    const access = useFeatureAccess();
    const hosted = authConfig.data?.self_hosted === false;
    const instances = usePoolLinkInstances(hosted);
    const partner = usePartnerManaged();
    // Both hops are optional: a list endpoint whose rows come back as a nil
    // slice serialises `data` as null, not [], so the inner one throws.
    const linked = instances.data?.data?.length ?? 0;
    const plan = instances.data?.plan;

    if (!hosted || access.loading) return null;
    // The pool plan decides this once it has loaded; the subscription only
    // stands in while it is in flight.
    // A managed workspace has no free allowance: its reseller pays per enabled mailbox.
    const limit = partner ? null : plan ? plan.mailbox_limit : access.paid ? null : FREE_MAILBOXES;
    const used = plan?.enrolled ?? mailboxCount;
    // The server counts the whole workspace; the page's list is filtered and paged, so it only stands in for the total.
    const total = plan?.enrolled ?? mailboxCount;
    // Only the server knows how many warm across the workspace; without it the banner says nothing about warming.
    const warming = plan?.warming;
    const free = limit !== null;
    const allowance = limit ?? FREE_MAILBOXES;
    const canBuy = free && access.billing && access.isOwner;
    const onWarmupPlan = isWarmupOnlyPlan(access.plan);

    if (total === 0 && linked === 0) return null;

    const linkedLabel = linked > 0 ? ` ${linked} linked instance${linked === 1 ? "" : "s"}.` : "";

    return (
        <div>
            <div className="flex flex-wrap items-center gap-x-2.5 gap-y-1.5 rounded-md border border-slate-200 bg-white px-3 py-2 text-[12.5px] text-slate-700">
                <CloudIcon className="w-4 h-4 shrink-0 text-sky-600" />
                <span className="min-w-0 flex-1 basis-56 leading-snug">
                    <span className="font-medium">
                        {free ? `${used} of ${allowance} free mailboxes used. ` : ""}
                        {warming === undefined
                            ? free
                                ? ""
                                : `${total} mailbox${total === 1 ? "" : "es"} connected.`
                            : warming === 0
                              ? "No mailbox is warming yet."
                              : `${warming} of ${total} mailbox${total === 1 ? "" : "es"} warming in the ${onWarmupPlan ? "Regular " : ""}pool.`}
                    </span>
                    {warming === 0 && total > 0 && (
                        <span className="text-slate-500"> Turn on warmup from a mailbox&apos;s Warmup tab, or select several and start it for all.</span>
                    )}
                    {(linkedLabel || (free && canBuy)) && (
                        <span className="text-slate-500">
                            {linkedLabel}
                            {free && canBuy ? " Paid plans warm every mailbox in the Regular pool." : ""}
                        </span>
                    )}
                </span>
                {canBuy && (
                    <Link
                        to="/app/settings/billing/{-$tab}"
                        params={{ tab: undefined }}
                        className="shrink-0 h-6 px-2 inline-flex items-center rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[12px] font-medium transition-colors"
                    >
                        Upgrade
                    </Link>
                )}
                {linked > 0 && (
                    <Link to="/app/settings/warmbly-cloud" className="shrink-0 text-[12px] font-medium text-sky-700 hover:text-sky-900 underline underline-offset-2">
                        Linked instances
                    </Link>
                )}
            </div>
        </div>
    );
}
