import { ExternalLinkIcon, Link2Icon, Loader2Icon, UnlinkIcon } from "lucide-react";
import toast from "react-hot-toast/headless";
import { useConfirm } from "@/hooks/context/confirm";
import { usePermission } from "@/hooks/usePermission";
import useWorkspaceWritable from "@/hooks/useWorkspaceWritable";
import { useStartSocialLink, useUnlinkSocial } from "@/lib/api/hooks/app/social/useSocial";
import type { SocialStatus } from "@/lib/api/models/app/social/Social";
import { socialErrorMessage } from "@/lib/social/errors";
import { cn } from "@/lib/utils";
import { fmtDay } from "./parts";
import GraphKitWorkspaceCard from "./GraphKitWorkspaceCard";
import { useGraphKitConnectionStatus } from "@/lib/api/hooks/app/social/useGraphKitConnection";

export default function GraphKitLinkCard({ status, completing, className }: { status: SocialStatus; completing: boolean; className?: string }) {
    const confirm = useConfirm();
    const workspace = useGraphKitConnectionStatus();
    const canBill = usePermission("MANAGE_BILLING");
    const { writable } = useWorkspaceWritable();
    const start = useStartSocialLink();
    const unlink = useUnlinkSocial();
    const linked = status.mode === "linked";
    const busy = start.isPending || completing;

    const link = () =>
        start.mutate(!status.available, {
            onSuccess: (r) => {
                if (r.url.startsWith("https://") || r.url.startsWith("http://localhost")) window.location.assign(r.url);
            },
        });

    const doUnlink = () =>
        confirm.show(
            `Unlink ${status.linked_workspace?.name ?? workspace.socialWorkspaceName ?? "your GraphKit workspace"}? Its social accounts leave this workspace and stop running here. They stay in GraphKit.`,
            async () => {
                try {
                    await unlink.mutateAsync();
                    toast.success("Social accounts unlinked. They’re still available in GraphKit.");
                } catch (e) {
                    toast.error(socialErrorMessage(e));
                    throw e;
                }
            },
            undefined,
            { title: "Unlink social accounts", confirmLabel: "Unlink", tone: "danger" },
        );

    if (workspace.data?.social_paused && !workspace.data.social_workspace_name) {
        return <GraphKitWorkspaceCard className={className} />;
    }

    if ((workspace.data?.social && linked) || (!status.available && workspace.socialWorkspaceName)) {
        return (
            <GraphKitWorkspaceCard className={className}>
                {canBill && writable ? (
                    <button type="button" onClick={doUnlink} disabled={unlink.isPending || completing}
                        className="inline-flex min-h-8 items-center gap-1.5 rounded-md border border-slate-200 px-3 text-[12px] font-medium text-slate-700 hover:bg-slate-50 disabled:opacity-60">
                        {unlink.isPending ? <Loader2Icon className="size-3 motion-safe:animate-spin" /> : <UnlinkIcon className="size-3" />}
                        Unlink social accounts
                    </button>
                ) : (
                    <p className="text-[12px] text-slate-500">{writable ? "Unlinking requires Manage billing." : "This workspace is read-only."}</p>
                )}
            </GraphKitWorkspaceCard>
        );
    }

    if ((!status.available && !workspace.data?.can_link_social_only) || (status.mode === "managed" && status.accounts > 0)) {
        return <GraphKitWorkspaceCard className={className} />;
    }

    return (
        <div className={cn("flex min-w-0 flex-col gap-3 text-left", className)}>
            <GraphKitWorkspaceCard />
            <section className="rounded-lg border border-slate-200 bg-white px-4 py-3.5" aria-label="Your own GraphKit workspace">
                <div className="flex flex-wrap items-start gap-3">
                    <span className="size-8 rounded-md bg-slate-100 text-slate-600 inline-flex items-center justify-center shrink-0">
                        <Link2Icon className="w-4 h-4" />
                    </span>
                    <div className="min-w-0 flex-1 basis-44 [overflow-wrap:anywhere]">
                        {linked ? (
                            <>
                                <p className="text-[12.5px] font-semibold text-slate-900">
                                    Linked to {status.linked_workspace?.name ?? "your GraphKit workspace"}
                                </p>
                                <p className="mt-0.5 text-[11.5px] text-slate-500 leading-relaxed">
                                    Social accounts are billed by your GraphKit plan, never by Warmbly
                                    {status.linked_at ? `. Linked on ${fmtDay(status.linked_at)}.` : "."}
                                </p>
                            </>
                        ) : (
                            <>
                                <p className="text-[12.5px] font-semibold text-slate-900">Link social accounts only</p>
                                <p className="mt-0.5 text-[11.5px] text-slate-500 leading-relaxed">
                                    Use your GraphKit plan for social accounts only. Your mailbox and agent access stays unchanged.
                                    {!status.available && " This works with a private Warmbly API and needs no instance key."}
                                </p>
                            </>
                        )}
                    </div>
                    {linked ? (
                        <button
                            type="button"
                            onClick={doUnlink}
                            disabled={!writable || !canBill || unlink.isPending || completing}
                            title={canBill ? undefined : "Unlinking needs the Manage billing permission."}
                            className="h-7 px-2.5 rounded-md border border-slate-200 bg-white hover:bg-slate-50 disabled:opacity-60 text-slate-700 text-[12px] font-medium inline-flex items-center gap-1.5 shrink-0"
                        >
                            {unlink.isPending ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <UnlinkIcon className="w-3 h-3" />}
                            Unlink social accounts
                        </button>
                    ) : (
                        <button
                            type="button"
                            onClick={link}
                            disabled={!writable || !canBill || busy}
                            title={canBill ? undefined : "Linking needs the Manage billing permission."}
                            className="h-7 px-2.5 rounded-md border border-slate-200 bg-white hover:bg-slate-50 disabled:opacity-60 text-slate-700 text-[12px] font-medium inline-flex items-center gap-1.5 shrink-0"
                        >
                            {busy ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <ExternalLinkIcon className="w-3 h-3" />}
                            {completing ? "Linking" : "Link social accounts"}
                        </button>
                    )}
                </div>
                {!writable ? <p className="mt-2 text-[11px] text-slate-500">This workspace is read-only.</p>
                    : !canBill && <p className="mt-2 text-[11px] text-slate-500">Ask someone with the Manage billing permission to {linked ? "unlink" : "link"} it.</p>}
            </section>
        </div>
    );
}
