// Headless realtime wiring for the admin app. Mount once inside the
// QueryClientProvider: connects the singleton socket, feeds every event the
// admin's role covers into the events store, and runs a throttled query-invalidation spine
// so admin lists stay live without per-page refetch intervals.

import { useEffect } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";
import { getRefusal, onEvent, onStatusChange, refusalMessage, startRealtime, stopRealtime } from "./socket";
import { pushEvent } from "./eventsStore";

// At most one invalidation per group per window; the feed itself is
// unthrottled. High-frequency events (EMAIL_SENT/OPENED/CLICKED/REPLIED/
// RECEIVED, TASK_PROGRESS, ...) match no group on purpose: feed only.
const THROTTLE_MS = 5_000;

interface SpineGroup {
    id: string;
    match: (name: string) => boolean;
    keys: string[][];
}

const SPINE: SpineGroup[] = [
    {
        id: "warmup",
        match: (n) => n.includes("ACCOUNT") || n.includes("WARMUP"),
        keys: [
            ["admin", "warmup"],
            ["admin", "mailboxes"],
        ],
    },
    {
        id: "placement",
        match: (n) => n.includes("PLACEMENT"),
        keys: [["admin", "placement"]],
    },
    {
        id: "campaigns",
        match: (n) => n.includes("CAMPAIGN"),
        keys: [["admin", "campaigns"]],
    },
    {
        id: "users",
        match: (n) =>
            n.includes("MEMBER") ||
            n.includes("USER") ||
            n.includes("SUBSCRIPTION") ||
            n.includes("BILLING"),
        keys: [
            ["admin", "users"],
            ["admin", "organizations"],
        ],
    },
    {
        id: "workers",
        match: (n) => n.includes("WORKER"),
        keys: [["admin", "workers"]],
    },
    {
        id: "sync",
        match: (n) => n.includes("SYNC_STATE") || n.includes("EMAIL_ACCOUNT") || n.includes("ACCOUNT"),
        keys: [["admin", "sync"]],
    },
    {
        id: "audit",
        match: (n) => n.includes("AUDIT"),
        keys: [["admin", "audit"]],
    },
];

export default function RealtimeManager() {
    const queryClient = useQueryClient();

    useEffect(() => {
        const lastFired = new Map<string, number>();
        startRealtime();
        const unsubscribe = onEvent((name, payload) => {
            pushEvent(name, payload);

            const upper = name.toUpperCase();
            for (const group of SPINE) {
                if (!group.match(upper)) continue;
                const now = Date.now();
                const last = lastFired.get(group.id) ?? 0;
                if (now - last < THROTTLE_MS) continue;
                lastFired.set(group.id, now);
                for (const queryKey of group.keys) {
                    queryClient.invalidateQueries({ queryKey });
                }
            }
        });
        // A refused join stops the socket for good; say why once.
        const unwatch = onStatusChange((next) => {
            if (next !== "refused") return;
            const message = refusalMessage(getRefusal());
            if (message) toast.error(message, { id: "realtime-refused", duration: 15_000 });
        });
        return () => {
            unsubscribe();
            unwatch();
            stopRealtime();
        };
    }, [queryClient]);

    return null;
}
