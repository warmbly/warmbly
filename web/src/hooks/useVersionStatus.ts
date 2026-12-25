// The running version of a self-hosted instance and what this viewer may do about it.
// The header shows it while an update waits or runs; the workspace menu shows it always.

import useInstanceVersion from "@/lib/api/hooks/auth/useInstanceVersion";
import useUser from "@/lib/api/hooks/auth/useUser";
import { isUpdateRunning, useInstanceUpdate } from "@/lib/api/hooks/auth/useInstanceUpdate";
import { readUpdateStarted } from "@/lib/updateSession";

// Platform admin permission bits, mirroring internal/models/admin_permission.go.
const ADMIN_VIEW_ANALYTICS = 1 << 11;
const ADMIN_MANAGE_SETTINGS = 1 << 14;

export default function useVersionStatus() {
    const versionQ = useInstanceVersion();
    const { data: user } = useUser();
    // Mirrors the backend gates: view_analytics reads the update state,
    // manage_settings is what check and apply require, and every admin route
    // refuses a session that never presented a second factor. An admin without
    // the latter sees the same read-only version as a member; one whose session
    // lacks 2FA gets told so on click instead of a refused request.
    const perms = user?.admin_permissions ?? 0;
    const mfaOK = user?.session_mfa_verified === true;
    const holdsAdmin = (perms & ADMIN_MANAGE_SETTINGS) === ADMIN_MANAGE_SETTINGS;
    const canView = mfaOK && (perms & ADMIN_VIEW_ANALYTICS) === ADMIN_VIEW_ANALYTICS;
    const v = versionQ.data;
    const selfHosted = !!v?.self_hosted;
    const adminQ = useInstanceUpdate(canView && selfHosted);
    const isAdmin = mfaOK && holdsAdmin;
    const updating = isUpdateRunning(adminQ.data);
    const restarting = !!readUpdateStarted() && (adminQ.isError || versionQ.isError);

    return {
        selfHosted,
        running: v?.version && v.version !== "dev" ? v.version : v?.commit ? `dev ${v.commit.slice(0, 7)}` : "dev",
        available: !!v?.update_available,
        latest: v?.latest?.tag,
        admin: adminQ.data,
        isAdmin,
        needsMFA: holdsAdmin && !mfaOK,
        updating,
        /** An update is running, or the backend is restarting after one this browser started. */
        busy: isAdmin && (updating || restarting),
        restarting,
    };
}
