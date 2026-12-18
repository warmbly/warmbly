import { useCallback } from "react";
import { useAppStore } from "@/stores";
import { hasPermission, PERMISSION_BITS } from "@/lib/permissions";
import useUser from "@/lib/api/hooks/auth/useUser";
import { scopeCanAct } from "@/lib/accessScope";
import useWorkspaceWritable, { showWorkspaceReadOnly } from "@/hooks/useWorkspaceWritable";

export type PermissionKey = keyof typeof PERMISSION_BITS;

// usePermission reports whether the current member holds a permission in the
// active workspace. The owner always passes. Returns true while permissions
// are still unknown (undefined) so pages don't flash a denial during load.
export function usePermission(key: PermissionKey): boolean {
    const org = useAppStore((s) => s.currentOrganization);
    return orgHasPermission(org, key);
}

// checkPermission is the non-hook variant for event handlers (keyboard
// shortcuts, store actions) — same semantics as usePermission.
export function checkPermission(key: PermissionKey): boolean {
    return orgHasPermission(useAppStore.getState().currentOrganization, key);
}

export function orgHasPermission(
    org: { role?: string; permissions?: number } | null | undefined,
    key: PermissionKey,
): boolean {
    if (!org) return true; // no org context yet — don't gate prematurely
    if (org.role === "owner") return true;
    if (org.permissions === undefined) return true; // unknown — assume yes until loaded
    return hasPermission(org.permissions, PERMISSION_BITS[key]);
}

const ADMIN_MANAGE_SETTINGS = 1 << 14; // mirrors AdminPermManageSettings

// useInstanceAdmin reports whether the user may change instance-wide settings:
// the manage_settings admin bit, on a session that presented a second factor.
export function useInstanceAdmin(): { holdsAdmin: boolean; allowed: boolean } {
    const { data: user } = useUser();
    const holdsAdmin = ((user?.admin_permissions ?? 0) & ADMIN_MANAGE_SETTINGS) === ADMIN_MANAGE_SETTINGS;
    return { holdsAdmin, allowed: holdsAdmin && user?.session_mfa_verified === true };
}

// Friendly label for each permission, used in the "you don't have permission"
// popup so the message names exactly what the member is missing.
export const PERMISSION_LABELS: Record<PermissionKey, string> = {
    MANAGE_TEAM: "Manage team",
    MANAGE_BILLING: "Manage billing",
    MANAGE_CAMPAIGNS: "Manage campaigns",
    MANAGE_CONTACTS: "Manage contacts",
    MANAGE_EMAILS: "Manage mailboxes",
    VIEW_ANALYTICS: "View analytics",
    SEND_CAMPAIGNS: "Send campaigns",
    ACCESS_UNIBOX: "Use unified inbox",
    MANAGE_SEQUENCES: "Manage steps",
    MANAGE_SETTINGS: "Manage settings",
    VIEW_CAMPAIGNS: "View campaigns",
    VIEW_CONTACTS: "View contacts",
    TRANSFER_OWNERSHIP: "Transfer ownership",
    MANAGE_API_KEYS: "Manage API keys",
    USE_INTEGRATIONS: "Use integrations",
    USE_AI: "Use AI",
    REVIEW_CAMPAIGNS: "Review campaign copy",
    APPROVE_CAMPAIGNS: "Approve campaign copy",
};

// Fire the global permission-denied popup (the same one the API client raises
// on a 403). Used to explain a blocked action proactively, before any request.
export function showPermissionDenied(key: PermissionKey) {
    if (typeof window === "undefined") return;
    window.dispatchEvent(
        new CustomEvent("permission-denied", {
            detail: {
                message: `You need the ${PERMISSION_LABELS[key]} permission to do that.`,
            },
        }),
    );
}

// An admin action from a session that never presented a second factor. The
// backend answers admin_mfa_required; raising it before the request gives the
// same dialog without a round trip that is known to fail.
export function showAdminMFARequired() {
    if (typeof window === "undefined") return;
    window.dispatchEvent(
        new CustomEvent("permission-denied", {
            detail: {
                code: "admin_mfa_required",
                message:
                    "Administrative access requires two-factor authentication. Turn on 2FA or add a passkey under Settings > Security, then sign in again.",
            },
        }),
    );
}

export interface WriteGuard {
    /** Whether the current member may perform this write, in a workspace that takes writes. */
    allowed: boolean;
    /** Convenience: !allowed — render a lock affordance when true. */
    locked: boolean;
    /** Why the write is locked, for a tooltip; undefined while allowed. */
    reason: string | undefined;
    /**
     * Wrap a click/submit handler. When the member lacks the permission or the
     * workspace is paused, the wrapped handler swallows the event and opens the
     * permission dialog with the reason instead.
     */
    guard: <E extends { preventDefault?: () => void; stopPropagation?: () => void }>(
        fn?: (e: E) => void,
    ) => (e: E) => void;
}

// useWriteGuard gates a write action by permission and by whether the workspace
// takes writes at all (useWorkspaceWritable). Use it to disable/lock an edit
// control AND to wrap its handler so clicking it (e.g. via keyboard) still
// can't perform the action — it explains why instead.
export function useWriteGuard(key: PermissionKey): WriteGuard {
    const permitted = usePermission(key);
    const workspace = useWorkspaceWritable();
    const allowed = permitted && workspace.writable;
    const guard = useCallback(
        <E extends { preventDefault?: () => void; stopPropagation?: () => void }>(
            fn?: (e: E) => void,
        ) =>
            (e: E) => {
                if (!allowed) {
                    e?.preventDefault?.();
                    e?.stopPropagation?.();
                    if (!workspace.writable) showWorkspaceReadOnly(workspace.reason);
                    else showPermissionDenied(key);
                    return;
                }
                fn?.(e);
            },
        [allowed, key, workspace.writable, workspace.reason],
    );
    const reason = !workspace.writable ? workspace.reason : permitted ? undefined : "You don't have permission for this";
    return { allowed, locked: !allowed, reason, guard };
}

// useScopeReadOnly reports whether a restricted member may only read where key
// applies: none of their roles act in scope with it. Unrestricted members never are.
export function useScopeReadOnly(key: PermissionKey): boolean {
    const org = useAppStore((s) => s.currentOrganization);
    return isAccessRestricted(org) && !scopeCanAct(org, PERMISSION_BITS[key]);
}

// useAccessRestricted reports whether the current member reaches only the
// campaigns and mailboxes granted to them. The owner never does.
export function useAccessRestricted(): boolean {
    const org = useAppStore((s) => s.currentOrganization);
    return isAccessRestricted(org);
}

export function isAccessRestricted(org: { role?: string; access_scope?: string } | null | undefined): boolean {
    return !!org && org.role !== "owner" && org.access_scope === "restricted";
}
