import { useEffect, useRef, useState } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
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
    social_workspace_name?: string;
    workspace_name?: string;
    workspace_id?: string;
    connected_at?: string;
    connected: boolean;
    tools: boolean;
    mailboxes: boolean;
    social: boolean;
}

export function useGraphKitConnection(onMailboxLink?: () => void) {
    const orgId = useAppStore((s) => s.currentOrganization?.id);
    const integrations = usePermission("USE_INTEGRATIONS");
    const mailboxes = usePermission("MANAGE_EMAILS");
    const qc = useQueryClient();
    const [attempt, setAttempt] = useState<{ org: string; previous?: string }>();
    const waiting = !!orgId && orgId === attempt?.org;
    const query = useQuery({
        queryKey: ["graphkit-connection", orgId],
        queryFn: ({ signal }) => Request<GraphKitConnection>({ method: "GET", url: "/graphkit/connection", authorization: true, signal }),
        enabled: !!orgId && (integrations || mailboxes),
        retry: 1,
        refetchOnWindowFocus: "always",
        refetchInterval: waiting ? 3000 : false,
    });
    const data = query.data;
    const last = useRef(data);
    useEffect(() => {
        if (!attempt) return;
        if (!waiting || (data?.connected && data.connected_at !== attempt.previous)) {
            setAttempt(undefined);
            if (waiting && data?.mailboxes) onMailboxLink?.();
            return;
        }
        const timer = window.setTimeout(() => setAttempt(undefined), 10 * 60_000);
        return () => window.clearTimeout(timer);
    }, [waiting, attempt, data?.connected, data?.connected_at, data?.mailboxes, onMailboxLink]);
    useEffect(() => {
        const previous = last.current;
        last.current = data;
        if (!previous || !data || (previous.connected_at === data.connected_at && previous.connected === data.connected &&
            previous.social === data.social && previous.social_only === data.social_only && previous.mailboxes === data.mailboxes)) return;
        for (const queryKey of [SOCIAL_KEY, VENDORS_KEY, ["oauth-authorized-apps"]]) void qc.invalidateQueries({ queryKey }, { cancelRefetch: false });
    }, [data, qc]);
    const start = () => {
        if (orgId) setAttempt({ org: orgId, previous: data?.connected_at });
    };
    return { ...query, waiting, start, stop: () => setAttempt(undefined) };
}
