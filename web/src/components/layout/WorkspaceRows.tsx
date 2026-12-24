// The top of the workspace menu: what this workspace pays for, what it has left
// and which agents work in it. The header repeats a row only when it needs someone.

import { BotIcon, CreditCardIcon, ServerIcon, WalletIcon } from "lucide-react";
import { useNavigate } from "@tanstack/react-router";
import { PopoverMenuItem, PopoverMenuSeparator } from "@/components/ui/popover-menu";
import { balanceAlert, reloadCovers } from "@/components/app/billing/balanceModel";
import { useIsMobile } from "@/hooks/use-mobile";
import useAiMetered from "@/hooks/useAiMetered";
import usePartnerManaged from "@/hooks/usePartnerManaged";
import { showAdminMFARequired, useAccessRestricted, usePermission } from "@/hooks/usePermission";
import usePlanBadge from "@/hooks/usePlanBadge";
import useVersionStatus from "@/hooks/useVersionStatus";
import { useAuthorizedApps } from "@/lib/api/hooks/app/oauth/useAuthorizedApps";
import { useBalance } from "@/lib/api/hooks/app/subscription/useBalance";
import { fmtUsd } from "@/lib/money";
import { hrefTarget } from "@/lib/routerSearch";
import { cn } from "@/lib/utils";
import { useAppStore } from "@/stores";
import { connectedAgents } from "@/lib/connectedAgents";

function Value({ children, tone }: { children: string; tone?: "red" | "amber" }) {
    return (
        <span className={cn("block max-w-36 truncate text-[12px] tabular-nums", tone === "red" ? "text-red-600" : tone === "amber" ? "text-amber-600" : "text-slate-500")}>
            {children}
        </span>
    );
}

export function WorkspaceRows() {
    return (
        <>
            <PlanRow />
            <BalanceRow />
            <AgentsRow />
            <VersionRow />
            <PopoverMenuSeparator />
        </>
    );
}

function PlanRow() {
    const navigate = useNavigate();
    const plan = usePlanBadge();
    if (!plan) return null;
    return (
        <PopoverMenuItem
            onSelect={() => void navigate(hrefTarget(plan.to))}
            icon={<CreditCardIcon className="w-3 h-3" />}
            trailing={<Value tone={plan.alert === "past_due" ? "red" : undefined}>{plan.label}</Value>}
        >
            Plan
        </PopoverMenuItem>
    );
}

function BalanceRow() {
    const navigate = useNavigate();
    const isTest = useAppStore((s) => s.currentOrganization?.category === "test");
    // A reseller bills a managed workspace, so it has no balance to show or top up.
    const managed = usePartnerManaged() !== null;
    const restricted = useAccessRestricted();
    const canBill = usePermission("MANAGE_BILLING");
    const metered = useAiMetered();
    const show = canBill && metered && !managed && !restricted;
    const b = useBalance(show).data;
    if (!show || !b || b.unlimited) return null;
    const alert = balanceAlert(b);
    return (
        <PopoverMenuItem
            onSelect={() => void navigate({ to: "/app/settings/billing/{-$tab}", params: { tab: "balance" } })}
            icon={<WalletIcon className="w-3 h-3" />}
            trailing={<Value tone={alert === "out" ? "red" : alert === "low" && !reloadCovers(b) ? "amber" : undefined}>{fmtUsd(b.balance_usd)}</Value>}
        >
            {isTest ? "Test balance" : "Balance"}
        </PopoverMenuItem>
    );
}

function AgentsRow() {
    const setOpen = useAppStore((s) => s.setAgentMenuOpen);
    const apps = useAuthorizedApps();
    // Its prompt is pasted into a coding agent, so a phone has no use for it.
    if (useIsMobile()) return null;
    const count = connectedAgents(apps.data?.authorized_apps).length;
    return (
        <PopoverMenuItem
            onSelect={() => setOpen(true)}
            icon={<BotIcon className="w-3 h-3" />}
            trailing={apps.isSuccess ? <Value>{count > 0 ? `${count} connected` : "Connect"}</Value> : null}
        >
            AI agents
        </PopoverMenuItem>
    );
}

function VersionRow() {
    const version = useVersionStatus();
    const setOpen = useAppStore((s) => s.setUpdateDialogOpen);
    if (!version.selfHosted) return null;
    const value = <Value tone={version.available ? "amber" : undefined}>{version.running}</Value>;
    if (!version.isAdmin && !version.needsMFA) {
        return (
            <div className="flex h-7 items-center gap-2 px-3 text-[12.5px] text-slate-700">
                <ServerIcon className="w-3 h-3 shrink-0 text-slate-400" />
                <span className="flex-1">Version</span>
                {value}
            </div>
        );
    }
    return (
        <PopoverMenuItem onSelect={version.needsMFA ? showAdminMFARequired : () => setOpen(true)} icon={<ServerIcon className="w-3 h-3" />} trailing={value}>
            Version
        </PopoverMenuItem>
    );
}
