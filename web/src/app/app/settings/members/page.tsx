// Members: invitation flow and roster with inline role and access change.
//
// Restructured to the flat Section + Row shape so the page reads as
// a single document, not a stack of cards. The role pill on each row
// is clickable (for the owner): pops a picker, PATCH /organization/
// members/:id with the new role, and the matrix at /app/settings/
// roles re-renders accordingly.

import React from "react";
import { AnimatePresence } from "framer-motion";
import {
    CheckIcon,
    CopyIcon,
    KeyRoundIcon,
    Loader2Icon,
    MailIcon,
    SendIcon,
    ShieldCheckIcon,
    TrashIcon,
    XIcon,
} from "lucide-react";
import toast from "react-hot-toast/headless";
import { Label } from "@/components/ui/field";
import { useConfirm } from "@/hooks/context/confirm";
import useFeatureAccess from "@/hooks/useFeatureAccess";
import useMembers from "@/lib/api/hooks/app/organizations/useMembers";
import usePendingInvitations from "@/lib/api/hooks/app/organizations/usePendingInvitations";
import useInviteMember from "@/lib/api/hooks/app/organizations/useInviteMember";
import useRemoveMember from "@/lib/api/hooks/app/organizations/useRemoveMember";
import useCancelInvitation from "@/lib/api/hooks/app/organizations/useCancelInvitation";
import useUpdateMemberRole from "@/lib/api/hooks/app/organizations/useUpdateMemberRole";
import useTransferOwnership from "@/lib/api/hooks/app/organizations/useTransferOwnership";
import useRoles from "@/lib/api/hooks/app/organizations/useRoles";
import useAuthConfig from "@/lib/api/hooks/auth/useAuthConfig";
import type OrganizationRole from "@/lib/api/models/app/organizations/OrganizationRole";
import type Invitation from "@/lib/api/models/app/organizations/Invitation";
import { useAppStore } from "@/stores";
import type { AppError } from "@/lib/api/client/normalizeError";
import buildError from "@/lib/helper/buildError";
import getInvitationLink from "@/lib/api/client/app/organizations/getInvitationLink";
import { useSetMemberAccess } from "@/lib/api/hooks/app/organizations/useMemberAccess";
import useEnsureClientRole from "@/lib/api/hooks/app/organizations/useEnsureClientRole";
import type MemberAccess from "@/lib/api/models/app/organizations/MemberAccess";
import { WORKSPACE_ACCESS } from "@/lib/api/models/app/organizations/MemberAccess";
import type OrganizationMember from "@/lib/api/models/app/organizations/OrganizationMember";
import RoleMultiSelect, { RoleChips } from "../_components/RoleMultiSelect";
import MemberAccessDialog, { AccessBadge } from "./MemberAccessDialog";
import {
    RolePill,
    Section,
    SectionShell,
    TableSurface,
    initials,
    safeEmail,
} from "../_components/SectionShell";

function isValidEmail(s: string) {
    return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(s);
}

export default function MembersSettingsPage() {
    const confirm = useConfirm();
    const access = useFeatureAccess();
    const members = useMembers();
    const invites = usePendingInvitations();
    const invite = useInviteMember();
    const removeMember = useRemoveMember();
    const cancelInvite = useCancelInvitation();
    const updateRole = useUpdateMemberRole();
    const transferOwnership = useTransferOwnership();
    const setAccess = useSetMemberAccess();
    const [editingAccess, setEditingAccess] = React.useState<OrganizationMember | null>(null);
    const customRoles = useRoles();
    const clientRoles = useEnsureClientRole();
    const { config: authConfig, ready: authConfigReady } = useAuthConfig();
    const currentUserId = useAppStore((s) => s.user?.id);
    const currentOrg = useAppStore((s) => s.currentOrganization);

    const memberList = members.data ?? [];
    // Only the owner can hand the workspace over, whatever a custom role holds.
    const ownsWorkspace = currentOrg?.role === "owner";
    const inviteList = invites.data ?? [];
    const expiredCount = inviteList.filter((i) => i.expired).length;

    function doRemove(id: string, label: string) {
        confirm?.show(`Remove ${label}?`, async () => {
            try {
                await toast.promise(removeMember.mutateAsync(id), {
                    loading: "Removing…",
                    success: "Member removed",
                    error: (e: AppError) => buildError(e),
                });
            } catch {
                /* surfaced */
            }
        });
    }
    // Ownership is the server's to move, so the roster waits for its answer.
    function doTransfer(id: string, label: string) {
        confirm?.show(
            `Make ${label} the owner of ${currentOrg?.name || "this workspace"}? They get full control, including billing, ownership and deleting the workspace. You stay a member as an Admin, and only they can hand ownership back.`,
            async () => {
                try {
                    await toast.promise(transferOwnership.mutateAsync(id), {
                        loading: "Transferring ownership…",
                        success: "Ownership transferred",
                        error: (e: AppError) => buildError(e),
                    });
                } catch {
                    /* surfaced */
                }
            },
            undefined,
            { title: "Transfer ownership?", confirmLabel: "Transfer ownership" },
        );
    }
    function doCancelInvite(id: string) {
        confirm?.show(`Cancel this invitation?`, async () => {
            try {
                await toast.promise(cancelInvite.mutateAsync(id), {
                    loading: "Cancelling…",
                    success: "Invitation cancelled",
                    error: (e: AppError) => buildError(e),
                });
            } catch {
                /* surfaced */
            }
        });
    }
    const [resending, setResending] = React.useState<string | null>(null);
    // Inviting the same address again replaces the expired row with a fresh link and expiry.
    async function resendInvite(inv: Invitation) {
        const roleIds = inv.roles?.length ? inv.roles.map((r) => r.id) : inv.role_id ? [inv.role_id] : undefined;
        setResending(inv.id);
        try {
            await toast.promise(invite.mutateAsync({ email: inv.email, role_ids: roleIds, access: inv.access }), {
                loading: "Sending…",
                success: `Invitation sent again to ${inv.email}`,
                error: (e: AppError) => buildError(e),
            });
        } catch {
            /* surfaced */
        } finally {
            setResending(null);
        }
    }
    async function copyInviteLink(invitationId: string) {
        // Each copy mints a new link and retires the last, so the write starts inside the click:
        // ClipboardItem takes the pending URL, which keeps Safari's user gesture.
        const pending = getInvitationLink(invitationId).then(
            ({ token }) => `${window.location.origin}/invite?token=${encodeURIComponent(token)}`,
        );
        let url = "";
        try {
            if (typeof ClipboardItem !== "undefined" && navigator.clipboard?.write) {
                await navigator.clipboard.write([
                    new ClipboardItem({
                        "text/plain": pending.then((u) => {
                            url = u;
                            return new Blob([u], { type: "text/plain" });
                        }),
                    }),
                ]);
            } else {
                url = await pending;
                await navigator.clipboard.writeText(url);
            }
            toast.success("Invite link copied. Links you copied before no longer work.");
        } catch (e) {
            if (url) {
                toast.error(`Could not copy. The new invite link is ${url}`, { duration: 60000 });
            } else {
                toast.error(buildError(e as AppError));
            }
        }
    }
    async function changeRoles(memberId: string, roleIds: string[]) {
        try {
            await toast.promise(
                updateRole.mutateAsync({ id: memberId, data: { role_ids: roleIds } }),
                {
                    loading: "Saving…",
                    success: "Roles updated",
                    error: (e: AppError) => buildError(e),
                },
            );
        } catch {
            /* surfaced */
        }
    }

    return (
        <SectionShell
            title="Members"
            description={`Everyone with access to ${currentOrg?.name ?? "this workspace"}.`}
        >
            {access.canManage && (
                <Section
                    eyebrow="Invite teammates"
                    description="Paste any number of emails and they are separated automatically. Pick a role, or under Access limit them to selected mailboxes and campaigns; you can change either later."
                >
                    <InviteFlow
                        pending={invite.isPending}
                        mailDelivers={!authConfigReady || authConfig.mail_delivers}
                        customRoles={customRoles.data ?? []}
                        onSubmit={async (emails, roleIds, inviteAccess) => {
                            let ok = 0;
                            let failed = 0;
                            for (const e of emails) {
                                try {
                                    await invite.mutateAsync({ email: e, role_ids: roleIds, access: inviteAccess });
                                    ok++;
                                } catch {
                                    failed++;
                                }
                            }
                            if (ok && !failed) toast.success(`Invited ${ok} ${ok === 1 ? "person" : "people"}`);
                            else if (ok && failed) toast.success(`Invited ${ok} · ${failed} failed`);
                            else toast.error("All invitations failed");
                        }}
                    />
                </Section>
            )}

            <AnimatePresence>
                {editingAccess && (
                    <MemberAccessDialog
                        title="Member access"
                        subject={safeEmail(editingAccess.email) || editingAccess.user_id}
                        initial={editingAccess.access}
                        currentRoles={editingAccess.roles}
                        onClose={() => setEditingAccess(null)}
                        onSave={async (next, preset) => {
                            // Scope first, then the role, so the member never holds more than either allows.
                            const save = async () => {
                                await setAccess.mutateAsync({ userId: editingAccess.user_id, access: next });
                                if (preset) {
                                    const roleId = await clientRoles.ensure(preset);
                                    await updateRole.mutateAsync({ id: editingAccess.user_id, data: { role_ids: [roleId] } });
                                }
                            };
                            await toast.promise(save(), {
                                loading: "Saving…",
                                success: "Access updated",
                                error: (e: AppError) => buildError(e),
                            });
                        }}
                    />
                )}
            </AnimatePresence>

            <Section
                eyebrow="Members"
                description={`${memberList.length} ${memberList.length === 1 ? "member" : "members"} in this workspace.`}
            >
                {members.isPending ? (
                    <p className="text-[11.5px] text-slate-400 py-2">Loading…</p>
                ) : memberList.length === 0 ? (
                    <p className="text-[11.5px] text-slate-400 py-2">No members yet.</p>
                ) : (
                    <TableSurface>
                    <div className="overflow-x-auto">
                        <table className="w-full text-left">
                            <thead>
                                <tr className="border-b border-slate-200">
                                    <Th>Member</Th>
                                    <Th className="md:w-44">Role</Th>
                                    <Th className="md:w-48">Access</Th>
                                    <Th className="w-40 hidden md:table-cell">Joined</Th>
                                    <th className={`${ownsWorkspace ? "w-20" : "w-12"} px-3 py-2`}></th>
                                </tr>
                            </thead>
                            <tbody>
                                {memberList.map((m) => {
                                    // The visible address, or the name for someone shown without one (a reseller's people and its account).
                                    const email = safeEmail(m.email) || m.name?.trim() || `(user ${m.user_id.slice(0, 8)})`;
                                    const isSelf = m.user_id === currentUserId;
                                    const isOwner = m.role === "owner";
                                    return (
                                        <tr
                                            key={m.user_id}
                                            className="group h-12 border-b border-slate-200/60 last:border-0 hover:bg-slate-50/80 transition-colors"
                                        >
                                            <td className="px-4">
                                                <div className="flex items-center gap-2.5">
                                                    <div className="size-7 rounded-full bg-slate-100 flex items-center justify-center shrink-0">
                                                        <span className="text-[10px] font-semibold text-slate-600">
                                                            {initials(m.email || m.name, m.user_id)}
                                                        </span>
                                                    </div>
                                                    <div className="min-w-0">
                                                        <div className="text-[12.5px] text-slate-900 truncate leading-tight">
                                                            {email}
                                                            {isSelf && (
                                                                <span className="ml-1.5 text-[10px] text-slate-400 uppercase tracking-[0.1em]">
                                                                    you
                                                                </span>
                                                            )}
                                                        </div>
                                                        <div className="text-[10.5px] text-slate-400 truncate font-mono leading-tight">
                                                            {m.user_id.slice(0, 8)}
                                                        </div>
                                                    </div>
                                                </div>
                                            </td>
                                            <td className="px-3">
                                                {access.canManage && !isOwner && !isSelf ? (
                                                    <RoleMultiSelect
                                                        roles={customRoles.data ?? []}
                                                        value={(m.roles ?? []).map((r) => r.id)}
                                                        onChange={(ids) => changeRoles(m.user_id, ids)}
                                                        pending={updateRole.isPending}
                                                    />
                                                ) : isOwner ? (
                                                    <span className="inline-flex items-center gap-1 text-[10px] uppercase tracking-[0.08em] font-semibold rounded-sm px-1.5 py-0.5 border bg-sky-50 text-sky-700 border-sky-100">
                                                        <ShieldCheckIcon className="w-2.5 h-2.5" />
                                                        Owner
                                                    </span>
                                                ) : (
                                                    <RoleChips roles={m.roles ?? []} />
                                                )}
                                            </td>
                                            <td className="px-3 max-w-[12rem]">
                                                <AccessBadge
                                                    access={isOwner ? null : m.access}
                                                    onClick={access.canManage && !isOwner && !isSelf ? () => setEditingAccess(m) : undefined}
                                                />
                                            </td>
                                            <td className="px-3 font-mono text-[11px] text-slate-500 tabular-nums hidden md:table-cell">
                                                {m.joined_at
                                                    ? new Date(m.joined_at).toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric" })
                                                    : "—"}
                                            </td>
                                            <td className="px-3">
                                                <div className="flex items-center justify-end gap-1">
                                                    {ownsWorkspace && !isOwner && !isSelf && (
                                                        <button
                                                            type="button"
                                                            onClick={() => doTransfer(m.user_id, email)}
                                                            disabled={transferOwnership.isPending}
                                                            aria-label="Transfer ownership"
                                                            title="Transfer ownership"
                                                            className="size-6 rounded text-slate-400 hover:text-sky-700 hover:bg-sky-50 inline-flex items-center justify-center transition-colors opacity-100 md:opacity-0 md:group-hover:opacity-100 focus-visible:opacity-100 disabled:opacity-50"
                                                        >
                                                            <KeyRoundIcon className="w-3 h-3" />
                                                        </button>
                                                    )}
                                                    {access.canManage && !isOwner && !isSelf && (
                                                        <button
                                                            type="button"
                                                            onClick={() => doRemove(m.user_id, email)}
                                                            aria-label="Remove member"
                                                            className="size-6 rounded text-slate-400 hover:text-red-600 hover:bg-red-50 inline-flex items-center justify-center transition-colors opacity-100 md:opacity-0 md:group-hover:opacity-100"
                                                        >
                                                            <TrashIcon className="w-3 h-3" />
                                                        </button>
                                                    )}
                                                </div>
                                            </td>
                                        </tr>
                                    );
                                })}
                            </tbody>
                        </table>
                    </div>
                    </TableSurface>
                )}
            </Section>

            <Section
                eyebrow="Pending invitations"
                description={
                    expiredCount > 0
                        ? `${inviteList.length - expiredCount} awaiting acceptance, ${expiredCount} expired. An invitation works for up to 48 hours.`
                        : `${inviteList.length} awaiting acceptance. An invitation works for up to 48 hours.`
                }
            >
                {invites.isPending ? (
                    <p className="text-[11.5px] text-slate-400 py-2">Loading…</p>
                ) : inviteList.length === 0 ? (
                    <p className="text-[11.5px] text-slate-400 py-2">Nothing pending. Invite somebody above.</p>
                ) : (
                    <TableSurface>
                    <div className="overflow-x-auto">
                        <table className="w-full text-left">
                            <thead>
                                <tr className="border-b border-slate-200">
                                    <Th>Email</Th>
                                    <Th className="w-32">Role</Th>
                                    <Th className="md:w-48">Access</Th>
                                    <Th className="w-40 hidden md:table-cell">Expires</Th>
                                    <th className="w-28 md:w-32 px-3 py-2"></th>
                                </tr>
                            </thead>
                            <tbody>
                                {inviteList.map((inv) => (
                                    <tr
                                        key={inv.id}
                                        className="group h-11 border-b border-slate-200/60 last:border-0 hover:bg-slate-50/80 transition-colors"
                                    >
                                        <td className="px-4">
                                            <div className="flex items-center gap-2.5">
                                                <MailIcon className="w-3.5 h-3.5 text-slate-400" />
                                                <span className={`text-[12.5px] truncate ${inv.expired ? "text-slate-500" : "text-slate-900"}`}>
                                                    {inv.email}
                                                </span>
                                                {inv.expired && (
                                                    <span className="md:hidden">
                                                        <ExpiredBadge />
                                                    </span>
                                                )}
                                            </div>
                                        </td>
                                        <td className="px-3">
                                            {(inv.roles?.length ?? 0) > 0 ? <RoleChips roles={inv.roles!} /> : <RolePill role={inv.role} color={(customRoles.data ?? []).find((r) => r.id === inv.role_id)?.color} />}
                                        </td>
                                        <td className="px-3 max-w-[12rem]">
                                            <AccessBadge access={inv.access} />
                                        </td>
                                        <td className="px-3 font-mono text-[11px] text-slate-500 tabular-nums hidden md:table-cell">
                                            {inv.expired ? (
                                                <ExpiredBadge />
                                            ) : (
                                                new Date(inv.expires_at).toLocaleString("en-US", { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" })
                                            )}
                                        </td>
                                        <td className="px-3">
                                            {access.canManage && (
                                                <div className="flex items-center gap-0.5 justify-end">
                                                    {inv.expired ? (
                                                        <button
                                                            type="button"
                                                            onClick={() => resendInvite(inv)}
                                                            disabled={resending === inv.id}
                                                            aria-label="Send invitation again"
                                                            title="Send invitation again"
                                                            className="h-6 px-2 rounded-md border border-slate-200 text-[11.5px] text-slate-700 hover:border-sky-300 hover:text-sky-700 hover:bg-sky-50 inline-flex items-center gap-1 transition-colors disabled:opacity-50"
                                                        >
                                                            {resending === inv.id ? (
                                                                <Loader2Icon className="w-3 h-3 animate-spin" />
                                                            ) : (
                                                                <SendIcon className="w-3 h-3" />
                                                            )}
                                                            Resend
                                                        </button>
                                                    ) : (
                                                        <button
                                                            type="button"
                                                            onClick={() => copyInviteLink(inv.id)}
                                                            aria-label="Copy invite link"
                                                            title="Copy invite link"
                                                            className="size-6 rounded text-slate-400 hover:text-slate-900 hover:bg-slate-100 inline-flex items-center justify-center transition-colors opacity-100 md:opacity-0 md:group-hover:opacity-100"
                                                        >
                                                            <CopyIcon className="w-3 h-3" />
                                                        </button>
                                                    )}
                                                    <button
                                                        type="button"
                                                        onClick={() => doCancelInvite(inv.id)}
                                                        aria-label="Cancel invitation"
                                                        title="Cancel invitation"
                                                        className="size-6 rounded text-slate-400 hover:text-red-600 hover:bg-red-50 inline-flex items-center justify-center transition-colors opacity-100 md:opacity-0 md:group-hover:opacity-100"
                                                    >
                                                        <TrashIcon className="w-3 h-3" />
                                                    </button>
                                                </div>
                                            )}
                                        </td>
                                    </tr>
                                ))}
                            </tbody>
                        </table>
                    </div>
                    </TableSurface>
                )}
            </Section>
        </SectionShell>
    );
}

function ExpiredBadge() {
    return (
        <span className="inline-flex items-center h-[18px] px-1.5 rounded bg-amber-50 text-amber-700 text-[10.5px] font-medium font-sans">
            Expired
        </span>
    );
}

function Th({ children, className }: { children: React.ReactNode; className?: string }) {
    return (
        <th
            className={`px-3 py-2 text-[10px] font-medium text-slate-400 uppercase tracking-[0.14em] ${className ?? ""}`}
        >
            {children}
        </th>
    );
}


/**
 * Multi-email invite flow. Email chips + role selector + send button,
 * with the role-description rail on the right so the owner sees what
 * they're granting before committing.
 */
function InviteFlow({
    onSubmit,
    pending,
    mailDelivers,
    customRoles,
}: {
    onSubmit: (emails: string[], roleIds: string[], access: MemberAccess) => Promise<void>;
    pending: boolean;
    mailDelivers: boolean;
    customRoles: OrganizationRole[];
}) {
    const [chips, setChips] = React.useState<{ email: string; valid: boolean }[]>([]);
    const [draft, setDraft] = React.useState("");
    const [roleIds, setRoleIds] = React.useState<string[]>([]);
    const [inviteAccess, setInviteAccess] = React.useState<MemberAccess>(WORKSPACE_ACCESS);
    const [editingAccess, setEditingAccess] = React.useState(false);
    const clientRoles = useEnsureClientRole();
    // Default to the seeded Viewer (least privilege), else the first role.
    const defaultRole = customRoles.find((r) => r.name === "Viewer") ?? customRoles[0];
    const effectiveRoleIds = roleIds.length > 0 ? roleIds : defaultRole ? [defaultRole.id] : [];
    const selectedRoles = customRoles.filter((r) => effectiveRoleIds.includes(r.id));
    const SEPARATOR_RE = /[\s,;]+/;

    function commitDrafts(value: string) {
        const parts = value.split(SEPARATOR_RE).map((s) => s.trim()).filter(Boolean);
        if (parts.length === 0) return;
        setChips((curr) => {
            const seen = new Set(curr.map((c) => c.email.toLowerCase()));
            const next = [...curr];
            for (const p of parts) {
                const key = p.toLowerCase();
                if (seen.has(key)) continue;
                seen.add(key);
                next.push({ email: p, valid: isValidEmail(p) });
            }
            return next;
        });
    }

    function onKey(e: React.KeyboardEvent<HTMLInputElement>) {
        if (e.key === "Enter") {
            e.preventDefault();
            commitDrafts(draft);
            setDraft("");
        } else if (e.key === "," || e.key === ";" || e.key === " ") {
            if (draft.trim()) {
                e.preventDefault();
                commitDrafts(draft);
                setDraft("");
            }
        } else if (e.key === "Backspace" && draft === "") {
            setChips((c) => c.slice(0, -1));
        }
    }

    function removeChip(email: string) {
        setChips((c) => c.filter((x) => x.email !== email));
    }

    async function submit() {
        if (draft.trim()) commitDrafts(draft);
        const final = [
            ...chips.map((c) => c.email),
            ...draft.split(SEPARATOR_RE).map((s) => s.trim()).filter(Boolean),
        ];
        const unique = Array.from(new Set(final.map((s) => s.toLowerCase())));
        const valid = unique.filter(isValidEmail);
        const invalid = unique.filter((e) => !isValidEmail(e));

        if (invalid.length > 0 && valid.length === 0) {
            toast.error("No valid email addresses entered");
            return;
        }
        if (invalid.length > 0) {
            toast(`Skipping ${invalid.length} invalid: ${invalid.slice(0, 3).join(", ")}${invalid.length > 3 ? "…" : ""}`, {
                icon: "⚠️",
            });
        }
        if (effectiveRoleIds.length === 0) {
            toast.error("Create a role first (Settings → Roles & access)");
            return;
        }
        await onSubmit(valid, effectiveRoleIds, inviteAccess);
        setChips([]);
        setDraft("");
    }

    const totalCount = chips.length + (draft.trim() ? draft.trim().split(SEPARATOR_RE).filter(Boolean).length : 0);
    const activeLabel =
        selectedRoles.length === 0
            ? "No roles yet"
            : selectedRoles.map((r) => r.name).join(", ");
    const activeDescription =
        selectedRoles.length === 0
            ? "Create a role under Settings → Roles & access before inviting members."
            : selectedRoles.length === 1
                ? (selectedRoles[0].description || "This role's permissions apply to the invitee.")
                : "The invitee gets the combined permissions of every selected role.";

    return (
        <div className="grid grid-cols-1 lg:grid-cols-[1fr_220px] gap-4">
            <div className="space-y-3">
                {/* MAIL_TRANSPORT=log puts the invitation in the backend log,
                    not in anyone's inbox. Say so before they wait for it. */}
                {!mailDelivers && (
                    <div className="flex items-start gap-2 rounded-md border border-amber-200 bg-amber-50 px-3 py-2 text-[12px] leading-relaxed text-amber-800">
                        <MailIcon className="w-3.5 h-3.5 shrink-0 mt-0.5" />
                        <span>
                            This server does not deliver mail, so the invitation email will not arrive. Invite the
                            person anyway, then use <span className="font-medium">Copy invite link</span> on their
                            row under Pending invitations and send it to them yourself.
                        </span>
                    </div>
                )}

                <div>
                    <Label>Emails</Label>
                    <div
                        className="min-h-[36px] w-full px-2 py-1.5 rounded-md border border-slate-200 bg-white flex flex-wrap items-center gap-1.5 focus-within:border-sky-400 focus-within:ring-2 focus-within:ring-sky-100 transition-colors"
                        onClick={(e) => {
                            const input = (e.currentTarget as HTMLDivElement).querySelector("input");
                            input?.focus();
                        }}
                    >
                        {chips.map((c) => (
                            <span
                                key={c.email}
                                className={`inline-flex items-center gap-1 h-5 px-1.5 rounded text-[11px] font-medium max-w-full min-w-0 ${
                                    c.valid ? "bg-slate-100 text-slate-700" : "bg-red-50 text-red-700"
                                }`}
                            >
                                <span className="truncate min-w-0">{c.email}</span>
                                <button
                                    type="button"
                                    onClick={(ev) => {
                                        ev.stopPropagation();
                                        removeChip(c.email);
                                    }}
                                    className="opacity-60 hover:opacity-100 shrink-0"
                                    aria-label={`Remove ${c.email}`}
                                >
                                    <XIcon className="w-2.5 h-2.5" />
                                </button>
                            </span>
                        ))}
                        <input
                            value={draft}
                            onChange={(e) => setDraft(e.target.value)}
                            onKeyDown={onKey}
                            onPaste={(e) => {
                                const text = e.clipboardData.getData("text");
                                if (SEPARATOR_RE.test(text)) {
                                    e.preventDefault();
                                    commitDrafts(text);
                                    setDraft("");
                                }
                            }}
                            onBlur={() => {
                                if (draft.trim()) {
                                    commitDrafts(draft);
                                    setDraft("");
                                }
                            }}
                            placeholder={chips.length === 0 ? "name@company.com, another@…" : ""}
                            className="flex-1 min-w-[120px] h-5 bg-transparent text-[12.5px] text-slate-900 placeholder:text-slate-400 outline-none"
                        />
                    </div>
                    <p className="text-[11px] text-slate-400 mt-1">
                        Separate with comma, semicolon, space or enter. Paste any list — we'll split it.
                    </p>
                </div>

                <div className="flex items-center gap-2">
                    <Label className="!mb-0 w-16">Roles</Label>
                    <RoleMultiSelect
                        roles={customRoles}
                        value={effectiveRoleIds}
                        onChange={setRoleIds}
                    />
                </div>

                <div className="flex items-center gap-2">
                    <Label className="!mb-0 w-16">Access</Label>
                    <AccessBadge access={inviteAccess} onClick={() => setEditingAccess(true)} />
                </div>
                <AnimatePresence>
                    {editingAccess && (
                        <MemberAccessDialog
                            title="Access for this invitation"
                            subject="Applies to everyone invited with it, from the moment they join."
                            initial={inviteAccess}
                            saveLabel="Use this access"
                            onClose={() => setEditingAccess(false)}
                            onSave={async (next, preset) => {
                                if (preset) {
                                    try {
                                        setRoleIds([await clientRoles.ensure(preset)]);
                                    } catch (e) {
                                        toast.error(buildError(e as AppError));
                                        throw e;
                                    }
                                }
                                setInviteAccess(next);
                            }}
                        />
                    )}
                </AnimatePresence>

                <div className="flex items-center gap-2 pt-1">
                    <span className="text-[11px] text-slate-500">
                        {totalCount > 0
                            ? `${totalCount} ${totalCount === 1 ? "email" : "emails"} ready`
                            : "Enter at least one email."}
                    </span>
                    <button
                        type="button"
                        onClick={submit}
                        disabled={pending || (chips.length === 0 && draft.trim() === "")}
                        className="ml-auto h-7 px-2.5 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                    >
                        {pending ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <SendIcon className="w-3 h-3" />}
                        Send invitations
                    </button>
                </div>
            </div>

            <div className="rounded-md border border-slate-200 bg-slate-50/40 p-3">
                <div className="text-[10px] uppercase tracking-[0.14em] text-slate-400 font-medium mb-1.5 flex items-center gap-1.5">
                    <CheckIcon className="w-3 h-3 text-slate-400" />
                    {activeLabel}
                </div>
                <p className="text-[12px] text-slate-700 leading-relaxed">
                    {activeDescription}
                </p>
            </div>
        </div>
    );
}
