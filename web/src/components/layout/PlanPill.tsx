// The plan in the header, only while the subscription needs someone to act.
// The plan itself is a row in the workspace menu (WorkspaceRows).

import { Link } from "@tanstack/react-router";
import usePlanBadge from "@/hooks/usePlanBadge";
import { hrefTarget } from "@/lib/routerSearch";
import { cn } from "@/lib/utils";

export function PlanPill() {
    const plan = usePlanBadge();
    if (!plan?.alert) return null;
    const pastDue = plan.alert === "past_due";
    return (
        <Link
            {...hrefTarget(plan.to)}
            title={plan.title}
            className={cn(
                "inline-flex items-center gap-1.5 h-7 px-2 rounded-md text-[12.5px] font-medium whitespace-nowrap transition-colors",
                pastDue ? "text-red-600 hover:bg-red-50" : "text-slate-600 hover:text-slate-900 hover:bg-slate-200/60",
            )}
        >
            <span className={cn("size-1.5 rounded-full", pastDue ? "bg-red-500" : "bg-slate-400")} />
            {pastDue ? "Payment past due" : "Plan canceled"}
        </Link>
    );
}
