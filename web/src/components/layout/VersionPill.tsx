// VersionPill: a self-hosted instance's update, in the header only while there is one.
//
// Everyone in the workspace sees that a newer release exists; only a platform
// admin can act on it. For them it opens the update dialog, follows a running
// update with a spinner, and reports the outcome once the backend is back.
// The running version itself is a row in the workspace menu, which opens the
// same dialog. Hosted deployments never render either.

import React from "react";
import toast from "react-hot-toast/headless";
import { useQueryClient } from "@tanstack/react-query";
import { ArrowUpCircleIcon, Loader2Icon } from "lucide-react";
import useVersionStatus from "@/hooks/useVersionStatus";
import { showAdminMFARequired } from "@/hooks/usePermission";
import { runningLabel } from "@/lib/api/hooks/auth/useInstanceUpdate";
import { clearUpdateStarted, readUpdateStarted } from "@/lib/updateSession";
import { useAppStore } from "@/stores";
import { cn } from "@/lib/utils";
import UpdateDialog from "./UpdateDialog";

export function VersionPill() {
    const { selfHosted, running, available, latest, admin, isAdmin, needsMFA, updating, busy, restarting } = useVersionStatus();
    const qc = useQueryClient();
    const open = useAppStore((s) => s.updateDialogOpen);
    const setOpen = useAppStore((s) => s.setUpdateDialogOpen);
    const started = readUpdateStarted();

    // The backend is back after an update this browser started: say so once,
    // then refresh everything so no page keeps stale data. The dialog handles
    // the reload itself when it is open.
    React.useEffect(() => {
        if (!started || !admin || updating || open) return;
        const last = admin.updater.last_job;
        const moved =
            (admin.running.commit && admin.running.commit !== started.fromCommit) ||
            (admin.running.version && admin.running.version !== started.fromVersion);
        if (last?.status === "failed") {
            clearUpdateStarted();
            toast.error(`The update failed: ${last.error ?? "open the version in the workspace menu for the log"}`);
        } else if (moved || last?.status === "succeeded") {
            clearUpdateStarted();
            toast.success(`Updated to ${runningLabel(admin)}`);
            void qc.invalidateQueries();
        }
    }, [started, admin, updating, open, qc]);

    if (!selfHosted) return null;

    const dialog = isAdmin && <UpdateDialog open={open} onClose={() => setOpen(false)} />;
    if (!available && !busy) return dialog;

    const label = busy ? (restarting ? "Reconnecting" : "Updating") : latest ? `Update to ${latest}` : "Update available";
    const title = busy
        ? restarting
            ? "The backend is restarting after an update"
            : `Update in progress: ${admin?.updater.job?.step ?? ""}`
        : `Warmbly ${latest ?? "newer"} is available; this instance runs ${running}. ${
              isAdmin
                  ? "Click to update."
                  : needsMFA
                    ? "Updating needs a session with two-factor authentication."
                    : "Ask a platform admin to update."
          }`;
    const className = cn(
        "hidden sm:inline-flex items-center gap-1.5 h-7 px-2 rounded-md text-[12.5px] font-medium whitespace-nowrap transition-colors",
        busy ? "text-sky-700" : "text-amber-700",
        (isAdmin || needsMFA) && (busy ? "hover:bg-sky-50" : "hover:bg-amber-50"),
    );
    const body = (
        <>
            {busy ? <Loader2Icon className="w-3.5 h-3.5 animate-spin" /> : <ArrowUpCircleIcon className="w-3.5 h-3.5" />}
            {label}
        </>
    );

    if (!isAdmin && !needsMFA) {
        return (
            <span title={title} className={cn(className, "cursor-default")}>
                {body}
            </span>
        );
    }
    return (
        <>
            <button type="button" onClick={needsMFA ? showAdminMFARequired : () => setOpen(true)} title={title} className={className}>
                {body}
            </button>
            {dialog}
        </>
    );
}
