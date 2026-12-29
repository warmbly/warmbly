import toast from "react-hot-toast/headless";
import { useConfirm } from "@/hooks/context/confirm";
import {
    useAuthorizedApps,
    useRevokeAuthorizedApp,
    useRevokeAuthorizedAppLaunch,
    useRevokeWorkspaceAuthorization,
    useRevokeWorkspaceAuthorizationLaunch,
    useWorkspaceAuthorizations,
} from "@/lib/api/hooks/app/oauth/useAuthorizedApps";
import type { OAuthAuthorizedApp } from "@/lib/api/models/app/oauth/OAuthApp";
import { AppLogo } from "../oauth-apps/parts";

const graphKitWorkspaceId = "19ff72d9-a1c9-46e1-bd42-d7f5301e1a1e";

export function PersonalAuthorizations() {
    const query = useAuthorizedApps();
    const revoke = useRevokeAuthorizedApp();
    const stop = useRevokeAuthorizedAppLaunch();
    return (
        <AuthorizedApps
            query={query}
            entries={(query.data?.authorized_apps ?? []).map((app) => ({
                app,
                revoke: () => revoke.mutateAsync(app.application_id),
                stop: () => stop.mutateAsync(app.application_id),
            }))}
        />
    );
}

export function WorkspaceAuthorizations() {
    const query = useWorkspaceAuthorizations();
    const revoke = useRevokeWorkspaceAuthorization();
    const stop = useRevokeWorkspaceAuthorizationLaunch();
    return (
        <AuthorizedApps
            query={query}
            entries={(query.data?.authorizations ?? []).map((app) => {
                const target = { applicationId: app.application_id, userId: app.user_id };
                return {
                    app,
                    member: { id: app.user_id, label: app.user_name || app.user_email || "a former member" },
                    revoke: () => revoke.mutateAsync(target),
                    stop: () => stop.mutateAsync(target),
                };
            })}
        />
    );
}

type Authorization = {
    app: OAuthAuthorizedApp;
    member?: { id: string; label: string };
    revoke: () => Promise<unknown>;
    stop: () => Promise<unknown>;
};

function AuthorizedApps({ entries, query }: {
    entries: Authorization[];
    query: { isPending: boolean; isError: boolean; isFetching: boolean; refetch: () => Promise<unknown> };
}) {
    const confirm = useConfirm();
    if (query.isPending) return <p role="status" className="text-[12px] text-slate-500">Loading authorized apps…</p>;
    if (query.isError) {
        return (
            <p role="alert" className="text-[12px] text-slate-600">
                Could not load authorized apps.{" "}
                <button type="button" className="text-sky-700 hover:underline" disabled={query.isFetching} onClick={() => void query.refetch()}>
                    Try again
                </button>
            </p>
        );
    }
    if (!entries.length) return <p className="text-[12px] text-slate-500">No authorized apps in this workspace.</p>;

    return (
        <ul className="space-y-2" aria-label="Authorized apps">
            {entries.map(({ app, member, revoke, stop }) => {
                const workspace = app.application_id === graphKitWorkspaceId;
                const subject = member?.label ?? "you";
                const label = workspace ? "Stop sending and launching" : "Stop launching";
                const access = workspace ? "sending and launch" : "launch";
                return (
                    <li key={`${app.application_id}:${member?.id ?? "me"}`} className="flex flex-wrap items-center gap-3 rounded-lg border border-slate-200 p-3">
                        <AppLogo name={app.name} url={app.logo_url} size="md" />
                        <div className="min-w-0 flex-1 basis-44">
                            <div className="flex flex-wrap items-center gap-x-1.5 gap-y-1">
                                <span className="text-[13px] font-semibold text-slate-800 [overflow-wrap:anywhere]">{app.name}</span>
                                {app.launch_campaigns && (
                                    <span className="rounded bg-amber-50 px-1.5 py-0.5 text-[10.5px] font-medium text-amber-700 ring-1 ring-amber-200">
                                        {workspace ? "Can send email and launch campaigns" : "Can launch campaigns"}
                                    </span>
                                )}
                            </div>
                            <div className="text-[11.5px] text-slate-500 [overflow-wrap:anywhere]">
                                Authorized {member && <>by {member.label} </>}on {new Date(app.authorized_at).toLocaleDateString()}
                            </div>
                        </div>
                        <div className="ml-auto flex flex-wrap items-center justify-end gap-2">
                            {app.launch_campaigns && (
                                <button
                                    type="button"
                                    onClick={() => confirm.show(
                                        workspace
                                            ? `Stop GraphKit from sending new messages, replies and placement tests or launching and pausing campaigns for ${subject}? Other access stays in place. Warmup and running campaigns can continue sending.`
                                            : `Stop "${app.name}" from launching and pausing campaigns for ${subject}? It keeps its other access.`,
                                        async () => {
                                            await toast.promise(stop(), {
                                                loading: `Removing ${access} access…`,
                                                success: workspace ? "Sending and launch access removed" : "Launch access removed",
                                                error: `Could not remove ${access} access. Try again.`,
                                            });
                                        },
                                        undefined,
                                        { title: `Remove ${access} access?`, confirmLabel: label },
                                    )}
                                    className="h-8 px-2.5 rounded-md border border-slate-200 text-[12px] text-slate-600 hover:bg-slate-50"
                                >
                                    {label}
                                </button>
                            )}
                            <button
                                type="button"
                                onClick={() => confirm.show(
                                    workspace
                                        ? `Disconnect both workspaces for ${subject}? This ends agent access and campaign sync. Social accounts linked this way leave Warmbly, and imported mailboxes using this connection stop signing in. Your accounts stay in GraphKit.`
                                        : `This ends every connection to "${app.name}" for ${subject} in this workspace. The app loses access immediately.`,
                                    async () => {
                                        await toast.promise(revoke(), {
                                            loading: "Revoking access…",
                                            success: "Access revoked",
                                            error: "Could not revoke access. Try again.",
                                        });
                                    },
                                    undefined,
                                    { title: "Revoke app access?", confirmLabel: "Revoke access" },
                                )}
                                className="h-8 px-2.5 rounded-md border border-slate-200 text-[12px] text-slate-600 hover:bg-rose-50 hover:text-rose-600 hover:border-rose-200"
                            >
                                Revoke
                            </button>
                        </div>
                    </li>
                );
            })}
        </ul>
    );
}
