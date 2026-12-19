import type { ReactNode } from "react";
import { Link } from "@tanstack/react-router";
import { ExternalLinkIcon, Loader2Icon } from "lucide-react";
import { DashboardImage } from "@/components/ui/dashboard-image";
import useWorkspaceWritable from "@/hooks/useWorkspaceWritable";
import { useGraphKitConnection } from "@/lib/api/hooks/app/social/useGraphKitConnection";
import { cn } from "@/lib/utils";

const reasons = {
    role: "Ask a workspace administrator with billing and full access to the requested services to connect GraphKit.",
    other_member: "Ask the teammate who connected GraphKit to restore access.",
    unavailable: "Your instance administrator has disabled GraphKit workspace connections.",
    disconnecting: "Disconnecting GraphKit. Refresh in a minute to connect again.",
    public_https_required: "Two-way access needs public HTTPS addresses for this dashboard and API. Ask your operator to check APP_URL and API_PUBLIC_URL.",
};

const action = "inline-flex min-h-8 shrink-0 items-center justify-center gap-1.5 rounded-md px-3 text-[12px] font-medium focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-sky-600";

export default function GraphKitWorkspaceCard({ className, children, onMailboxLink }: { className?: string; children?: ReactNode; onMailboxLink?: () => void }) {
    const connection = useGraphKitConnection(onMailboxLink);
    const { writable } = useWorkspaceWritable();
    if (!connection.isEnabled) {
        return (
            <section aria-label="GraphKit connection" className={cn("rounded-lg border border-slate-200 bg-white px-4 py-3.5 text-left text-[12px] text-slate-600", className)}>
                You need Use integrations or Manage mailboxes to view this workspace’s GraphKit connection.
            </section>
        );
    }
    const row = connection.data;
    const privateSocial = !!children && row?.social_workspace_name && !row.connected && row.reason === "public_https_required";
    const restoreSocial = row?.can_link_social && !row.social;
    const restoreMailboxes = row?.can_link_mailboxes && !row.mailboxes;
    const restore = row?.connected && (restoreSocial || restoreMailboxes);
    const canStart = writable && row?.can_connect && row.connect_url?.startsWith("https://app.graphkit.com/connect/warmbly?");
    const retry = connection.isError || row?.reason === "disconnecting";
    const pending = connection.waiting && !connection.isError;

    return (
        <section aria-label="GraphKit connection" className={cn("flex flex-wrap items-center gap-3 rounded-lg border border-slate-200 bg-white px-4 py-3.5 text-left", className)}>
            <DashboardImage src="/logos/vendors/graphkit.svg" alt="" className="size-8 shrink-0" />
            <div className="min-w-0 flex-1 basis-52 text-[12px] leading-relaxed text-slate-600 [overflow-wrap:anywhere]" aria-live="polite">
                <h3 className="text-[13px] font-semibold text-slate-900">
                    {!row || connection.isError ? "GraphKit" : row.connected ? <>Connected to <bdi>{row.workspace_name}</bdi></> : row.workspace_id ? <>Access to <bdi>{row.workspace_name}</bdi> is paused</> : privateSocial ? "GraphKit social accounts" : "Connect your GraphKit workspace"}
                </h3>
                {connection.isError ? <p role="alert">Couldn’t check your GraphKit connection.</p>
                    : pending ? <p>Finish connecting in the GraphKit tab. This page will refresh automatically.</p>
                    : !row ? <p>Checking your connection…</p>
                    : row.connected ? (
                        <>
                            <p>{row.tools ? "Your agents can work in both apps without further approvals." : "Personal agent tools are available to the teammate who connected GraphKit."}</p>
                            {row.social && <p>Social accounts use your GraphKit plan.</p>}
                            {row.mailboxes && connection.canManageMailboxes && <p>Choose GraphKit in Add mailboxes to import more.</p>}
                            {restore && <p>{canStart ? "Reconnect" : "Ask the connecting member to reconnect"} to restore {restoreSocial && restoreMailboxes ? "social accounts and mailboxes" : restoreSocial ? "social accounts" : "mailboxes"}.</p>}
                        </>
                    ) : !writable ? <p>This workspace is read-only.</p>
                    : privateSocial ? null
                    : row.reason ? <p>{reasons[row.reason]}</p>
                    : <p>Connect once for campaigns{row.can_link_social && ", social accounts"}{row.can_link_mailboxes && " and mailboxes"}. Agents can make changes directly. No instance API key needed.</p>}
                {row && !connection.isError && !pending && !row.can_link_social && (
                    row.social_only ? <p>Social accounts are linked separately to <bdi>{row.social_workspace_name}</bdi>.</p>
                        : row.social_workspace_name ? <p>Social access to <bdi>{row.social_workspace_name}</bdi> is paused.</p>
                        : <p>Your existing social setup stays in place.</p>
                )}
                {row && !connection.isError && !pending && !row.can_link_mailboxes && <p>Your separate GraphKit mailbox link stays in place.</p>}
            </div>
            <div className="flex flex-wrap items-center gap-2">
                {retry ? (
                    <button type="button" className={cn(action, "border border-slate-200")} onClick={() => void connection.refetch()}>Try again</button>
                ) : pending ? (
                    <button type="button" className={cn(action, "border border-slate-200")} onClick={connection.stop}><Loader2Icon className="size-3 motion-safe:animate-spin" />Stop waiting</button>
                ) : (
                    <>
                        {canStart && (!row.connected || restore || onMailboxLink) && (
                            <a className={cn(action, "bg-sky-700 text-white hover:bg-sky-800")} href={row.connect_url} target="_blank" rel="noopener noreferrer" onClick={connection.start}>
                                {row.workspace_id ? "Reconnect GraphKit" : "Connect GraphKit"}<ExternalLinkIcon aria-hidden className="size-3.5" />
                            </a>
                        )}
                        {row?.tools && <Link to="/app/settings/security" hash="authorized-apps" className={cn(action, "border border-slate-200 text-slate-700 hover:bg-slate-50")}>Manage access</Link>}
                        {children}
                    </>
                )}
            </div>
        </section>
    );
}
