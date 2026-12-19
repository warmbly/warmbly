import { useEffect, useRef, useState } from "react";
import { queryOptions, useQuery, useQueryClient } from "@tanstack/react-query";
import { usePermission } from "@/hooks/usePermission";
import Request from "@/lib/api/client/Request";
import { VENDORS_KEY } from "@/lib/api/hooks/app/emails/useMailboxVendors";
import { useAppStore } from "@/stores";
import { SOCIAL_KEY } from "./useSocial";

interface GraphKitConnection {
    connect_url?: string;
    can_connect: boolean;
    reason?: "role" | "other_member" | "unavailable" | "disconnecting" | "public_https_required";
    can_link_mailboxes: boolean;
    can_link_social: boolean;
    can_link_social_only: boolean;
    social_only: boolean;
    social_paused?: boolean;
    social_workspace_name?: string;
    workspace_name?: string;
    workspace_id?: string;
    connected_at?: string;
    connected: boolean;
    tools: boolean;
    mailboxes: boolean;
    social: boolean;
}

const reasons = {
    role: "Ask a workspace administrator with billing and full access to the requested services to connect GraphKit.",
    other_member: "Ask the teammate who connected GraphKit to restore access.",
    unavailable: "Your instance administrator has disabled GraphKit workspace connections.",
    disconnecting: "Disconnecting GraphKit. Refresh in a minute to connect again.",
    public_https_required: "Two-way access needs public HTTPS addresses for this dashboard and API. Ask your operator to check APP_URL and API_PUBLIC_URL.",
};

export const graphKitConnectionQuery = (orgId: string | undefined) => queryOptions({
    queryKey: ["graphkit-connection", orgId],
    queryFn: ({ signal }) => Request<GraphKitConnection>({ method: "GET", url: "/graphkit/connection", authorization: true, signal }),
    retry: 1,
    refetchOnWindowFocus: "always",
});

export function useGraphKitConnectionStatus(poll = false) {
    const orgId = useAppStore((s) => s.currentOrganization?.id);
    const integrations = usePermission("USE_INTEGRATIONS");
    const mailboxes = usePermission("MANAGE_EMAILS");
    const query = useQuery({
        ...graphKitConnectionQuery(orgId),
        enabled: !!orgId && (integrations || mailboxes),
        refetchInterval: poll ? 3000 : false,
    });
    const data = query.data;
    const socialWorkspaceName = data?.social_workspace_name ?? (data?.social || data?.social_paused ? data.workspace_name : undefined);
    return { ...query, socialWorkspaceName, canManageMailboxes: mailboxes };
}

export function useGraphKitConnection(onMailboxLink?: () => void) {
    const orgId = useAppStore((s) => s.currentOrganization?.id);
    const qc = useQueryClient();
    const [attempt, setAttempt] = useState<{ org: string; previous?: string; mailboxes: boolean; social: boolean; expires: number }>();
    const waiting = !!orgId && orgId === attempt?.org;
    const query = useGraphKitConnectionStatus(waiting);
    const data = query.data;
    const last = useRef(data);
    useEffect(() => {
        if (!attempt) return;
        const restored = (data?.mailboxes && !attempt.mailboxes) || (data?.social && !attempt.social);
        if (!waiting || (data?.connected && (data.connected_at !== attempt.previous || restored))) {
            setAttempt(undefined);
            if (waiting && data?.mailboxes) onMailboxLink?.();
            return;
        }
        const timer = window.setTimeout(() => setAttempt(undefined), Math.max(0, attempt.expires - Date.now()));
        return () => window.clearTimeout(timer);
    }, [waiting, attempt, data?.connected, data?.connected_at, data?.mailboxes, data?.social, onMailboxLink]);
    useEffect(() => {
        const previous = last.current;
        last.current = data;
        if (!previous || !data || (previous.connected_at === data.connected_at && previous.connected === data.connected &&
            previous.social === data.social && previous.social_only === data.social_only && previous.social_paused === data.social_paused && previous.social_workspace_name === data.social_workspace_name &&
            previous.mailboxes === data.mailboxes)) return;
        for (const queryKey of [SOCIAL_KEY, VENDORS_KEY, ["oauth-authorized-apps"]]) void qc.invalidateQueries({ queryKey }, { cancelRefetch: false });
    }, [data, qc]);
    const start = () => {
        if (orgId) setAttempt({
            org: orgId, previous: data?.connected_at, mailboxes: !!data?.mailboxes, social: !!data?.social,
            expires: Date.now() + 10 * 60_000,
        });
    };
    const connectUrl = data?.can_connect && data.connect_url?.startsWith("https://app.graphkit.com/connect/warmbly?") ? data.connect_url : undefined;
    const connectReason = data?.reason ? reasons[data.reason] : undefined;
    return { ...query, connectUrl, connectReason, waiting, start, stop: () => setAttempt(undefined) };
}
