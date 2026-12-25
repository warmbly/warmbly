import React from "react";
import { Link } from "@tanstack/react-router";
import { useAppStore, type Organization as StoreOrganization } from "@/stores";
import { FieldError, TextInput } from "@/components/ui/field";
import { WORKSPACE_NAME_MAX, nameError, normalizeName } from "@/lib/displayName";
import { Textarea } from "@/components/ui/textarea";
import { SelectMenu } from "@/components/ui/select-menu";
import { MAIL_LANGUAGES } from "@/lib/api/models/app/outreach/OutreachSettings";
import toast from "react-hot-toast/headless";
import useUpdateOrganization from "@/lib/api/hooks/app/organizations/useUpdateOrganization";
import type Organization from "@/lib/api/models/app/organizations/Organization";
import { AvatarUploader } from "@/components/app/avatar/AvatarUploader";
import {
    useDeleteOrgAvatar,
    useUploadOrgAvatar,
} from "@/lib/api/hooks/app/avatar/useOrgAvatar";
import { Row, Section, SectionShell, ToggleRow } from "../_components/SectionShell";
import SaveStatus from "../_components/SaveStatus";
import { useAutosave } from "@/hooks/useAutosave";
import { useRegisterUnsaved } from "@/hooks/context/unsaved";
import useCurrentOrganization from "@/lib/api/hooks/app/organizations/useCurrentOrganization";
import { usePermission } from "@/hooks/usePermission";
import useAiMetered from "@/hooks/useAiMetered";
import { fmtUsdAbout } from "@/lib/money";
import { AI_ESTIMATE_USD } from "@/lib/aiEstimates";
import AdvisorSettingsSection from "@/components/app/advisor/AdvisorSettingsSection";
import { useUserProfile } from "@/hooks/context/user";
import { Checkbox } from "@/components/ui/checkbox";
import useUpdateCategory from "@/lib/api/hooks/app/categories/useUpdateCategory";
import type Category from "@/lib/api/models/app/Category";
import InboxReplyRules from "../_components/InboxReplyRules";
import AgentControls from "../_components/AgentControls";
import RemieToolPolicies from "../_components/RemieToolPolicies";

const aiLanguages = [
    { value: "", label: "Automatic" },
    ...MAIL_LANGUAGES.map(({ code, name }) => ({ value: code, label: name })),
];

// Keyed on the workspace id, which is what makes a switch re-seed the editors
// below. Each of them takes its initial value from the org it mounted with, and
// nothing here re-reads that on a change: the name field kept the previous
// workspace's name while the autosave baseline moved to the new one, so merely
// switching workspaces (or creating one, which switches to it) saved the old
// name over the new workspace's. That is the reported bug where renaming one
// workspace renamed the other.
export default function WorkspaceSettingsPage() {
    const currentOrg = useAppStore((s) => s.currentOrganization);
    return <WorkspaceSettings key={currentOrg?.id ?? "none"} org={currentOrg} />;
}

function ConversationLabels() {
    const { user } = useUserProfile();
    const canManage = usePermission("MANAGE_CONTACTS");
    const labels = user.categories?.filter((label) => label.clear_on_reply !== undefined) ?? [];
    if (!labels.length) return null;
    return (
        <Section
            eyebrow="Clear labels on reply and archive"
            description="Select the task labels to remove when a teammate replies or archives a conversation. Labels on contacts stay in place."
        >
            <div className="grid max-h-64 grid-cols-1 gap-1 overflow-y-auto sm:grid-cols-2">
                {labels.map((label) => (
                    <TaskLabel key={label.id} label={label} disabled={!canManage} />
                ))}
            </div>
        </Section>
    );
}

function TaskLabel({ label, disabled }: { label: Category; disabled: boolean }) {
    const update = useUpdateCategory(label.id);
    return (
        <label className="flex min-w-0 items-center gap-2 rounded-md p-1.5 text-[12px] text-slate-700 hover:bg-slate-50">
            <Checkbox
                disabled={disabled || update.isPending}
                checked={!!label.clear_on_reply}
                onChange={(e) => update.mutate({ clear_on_reply: e.target.checked }, {
                    onError: () => toast.error(`Could not update ${label.title}`),
                })}
            />
            <span className="size-2 shrink-0 rounded-full" style={{ backgroundColor: label.color }} />
            <span className="truncate">{label.title}</span>
        </label>
    );
}

function WorkspaceSettings({ org: currentOrg }: { org: StoreOrganization | null }) {
    const [name, setName] = React.useState(currentOrg?.name ?? "");
    const orgID = currentOrg?.id;

    const uploadOrgAvatar = useUploadOrgAvatar();
    const removeOrgAvatar = useDeleteOrgAvatar();
    const updateOrg = useUpdateOrganization();

    // Every save here renames whatever workspace the server session has
    // selected, and a debounce or a blur armed on this page can land after a
    // switch. orgID is the workspace this editor was opened for, so a write
    // that would reach a different one is dropped rather than applied to it.
    const saveToThisWorkspace = React.useCallback(
        async (patch: Partial<Organization>) => {
            if (!orgID || useAppStore.getState().currentOrganization?.id !== orgID) return;
            await updateOrg.mutateAsync(patch);
        },
        [orgID, updateOrg],
    );

    // Team presence privacy. The full org (with the flags) comes from
    // /organization/current; toggling saves immediately and the realtime
    // service re-gates everyone live. Only admins with Manage settings can edit.
    const orgQuery = useCurrentOrganization();
    const canManageSettings = usePermission("MANAGE_SETTINGS");
    const metered = useAiMetered();
    const [showOnline, setShowOnline] = React.useState(true);
    const [showActivity, setShowActivity] = React.useState(true);
    React.useEffect(() => {
        if (!orgQuery.data) return;
        setShowOnline(orgQuery.data.presence_show_online ?? true);
        setShowActivity(orgQuery.data.presence_show_activity ?? true);
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [orgQuery.data?.presence_show_online, orgQuery.data?.presence_show_activity]);

    const onToggleOnline = (next: boolean) => {
        setShowOnline(next);
        void saveToThisWorkspace({ presence_show_online: next });
    };
    const onToggleActivity = (next: boolean) => {
        setShowActivity(next);
        void saveToThisWorkspace({ presence_show_activity: next });
    };

    // AI voice profile. Grounds every AI writing surface. Saved on blur when
    // changed. Manage settings only.
    const [productDesc, setProductDesc] = React.useState("");
    const [icpNotes, setIcpNotes] = React.useState("");
    const [voiceProfile, setVoiceProfile] = React.useState("");
    React.useEffect(() => {
        if (!orgQuery.data) return;
        setProductDesc(orgQuery.data.product_description ?? "");
        setIcpNotes(orgQuery.data.icp_notes ?? "");
        setVoiceProfile(orgQuery.data.voice_profile ?? "");
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [
        orgQuery.data?.product_description,
        orgQuery.data?.icp_notes,
        orgQuery.data?.voice_profile,
    ]);
    const saveVoiceField = (key: "product_description" | "icp_notes" | "voice_profile", value: string, saved: string) => {
        if (value !== saved) void saveToThisWorkspace({ [key]: value });
    };

    const pending = updateOrg.isPending ? updateOrg.variables : undefined;
    const inboxAgent = pending?.inbox_agent_enabled ?? orgQuery.data?.inbox_agent_enabled ?? false;
    const saveAISetting = (patch: Partial<Organization>) => {
        void saveToThisWorkspace(patch).catch(() => toast.error("Could not save this AI setting"));
    };
    const [sharedHistory, setSharedHistory] = React.useState(false);
    React.useEffect(() => {
        setSharedHistory(orgQuery.data?.assistant_shared_history ?? false);
    }, [orgQuery.data?.assistant_shared_history]);
    const onToggleSharedHistory = (next: boolean) => {
        setSharedHistory(next);
        void saveToThisWorkspace({ assistant_shared_history: next });
    };

    // Auto-save the workspace name ~700ms after typing stops. A name the server
    // would refuse is never sent; the field shows why and stays unsaved.
    const nameInvalid = nameError("Workspace name", name, "workspace");
    const autosave = useAutosave({
        value: normalizeName(name),
        debounceMs: 700,
        save: async (v) => {
            const invalid = nameError("Workspace name", v, "workspace");
            if (invalid) throw new Error(invalid);
            await saveToThisWorkspace({ name: v });
        },
    });
    useRegisterUnsaved(autosave, () => setName(autosave.savedValue));

    React.useEffect(() => {
        const next = currentOrg?.name ?? "";
        // An untouched field follows a rename made elsewhere; left on the old name, it would save it back.
        if (!autosave.dirty) setName(next);
        autosave.markSaved(next);
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [currentOrg?.name]);

    return (
        <SectionShell
            title="Workspace"
            description="Org-wide settings. Visible only to the owner."
            actions={<SaveStatus status={autosave.status} onRetry={autosave.retry} />}
        >
            <Section
                eyebrow="Identity"
                description="How this workspace is named and addressed."
            >
                <Row
                    label="Workspace avatar"
                    description="Square logo or initials. Shown in the org switcher and on shared report URLs."
                    align="start"
                >
                    <AvatarUploader
                        current={currentOrg?.avatar_url ?? currentOrg?.avatar}
                        fallbackInitials={(currentOrg?.name ?? "WS").slice(0, 2).toUpperCase()}
                        shape="square"
                        onUpload={async (blob) => {
                            await uploadOrgAvatar.mutateAsync(blob);
                        }}
                        onRemove={async () => {
                            await removeOrgAvatar.mutateAsync();
                        }}
                    />
                </Row>
                <Row label="Workspace name" description="Shown in the sidebar and invitation emails.">
                    <div className="w-full max-w-[280px]">
                        <TextInput
                            value={name}
                            onChange={setName}
                            invalid={!!nameInvalid}
                            title={nameInvalid ?? undefined}
                            maxLength={WORKSPACE_NAME_MAX}
                            className="w-full"
                        />
                        <FieldError message={nameInvalid} />
                    </div>
                </Row>
                <Row
                    label="Workspace ID"
                    description="Stable identifier. Used in API calls and support tickets."
                    align="start"
                >
                    <input
                        type="text"
                        value={currentOrg?.id ?? ""}
                        readOnly
                        className="w-full max-w-[300px] h-7 px-2.5 rounded-md border border-slate-200 bg-slate-50 text-[12px] text-slate-500 font-mono"
                    />
                </Row>
            </Section>

            <Section
                eyebrow="Sending defaults"
                description="Used by new campaigns unless overridden."
            >
                <Row
                    label="Default daily cap"
                    description="Built-in safety: 50/day per cold mailbox. Raise per-campaign if needed."
                >
                    <input
                        type="text"
                        value="50 / day"
                        disabled
                        className="w-full max-w-[120px] h-7 px-2.5 rounded-md border border-slate-200 bg-slate-50 text-[12px] text-slate-500"
                    />
                </Row>
            </Section>

            <Section
                eyebrow="Privacy & compliance"
                description="Headers and identifiers attached to every send."
            >
                <Row
                    label="Unsubscribe and opt-out"
                    description="The opt-out line every campaign email carries, and the suppression list, live under Sending."
                >
                    <Link to="/app/settings/sending" className="text-[12px] text-sky-700 hover:text-sky-800 font-medium">
                        Open sending settings
                    </Link>
                </Row>
                <ToggleRow
                    label="Track opens by default"
                    description="Inserts a 1×1 pixel. Disable for highest deliverability."
                />
            </Section>

            <Section
                eyebrow="Team presence"
                description="What members can see about each other in real time. Applies to everyone in the workspace."
            >
                <ToggleRow
                    label="Show who's online"
                    description="Display the live avatar stack of members currently in the dashboard. Off hides all online presence from teammates."
                    checked={showOnline}
                    onChange={onToggleOnline}
                    disabled={!canManageSettings}
                />
                <ToggleRow
                    label="Show activity"
                    description="Let teammates see what someone is viewing, editing, or replying to. Off keeps online status but hides the detail."
                    checked={showActivity && showOnline}
                    onChange={onToggleActivity}
                    disabled={!canManageSettings || !showOnline}
                />
            </Section>

            <Section
                eyebrow="AI voice profile"
                description="Grounds every AI writing surface (Remie, reply drafts, research openers) so drafts sound like you and know what you sell. All optional."
            >
                <Row
                    label="AI writing language"
                    description="Choose a language for AI writing across this workspace. Automatic lets replies follow the conversation."
                >
                    <SelectMenu
                        aria-label="AI writing language"
                        className="w-[180px]"
                        options={aiLanguages}
                        value={pending?.ai_language ?? orgQuery.data?.ai_language ?? ""}
                        onChange={(ai_language) => saveAISetting({ ai_language })}
                        disabled={!canManageSettings || !orgQuery.data || updateOrg.isPending}
                    />
                </Row>
                <Row
                    label="What you sell"
                    description="One or two sentences on your product and the outcome it delivers."
                    align="start"
                >
                    <Textarea
                        value={productDesc}
                        onChange={(e) => setProductDesc(e.target.value)}
                        onBlur={() => saveVoiceField("product_description", productDesc, orgQuery.data?.product_description ?? "")}
                        disabled={!canManageSettings}
                        rows={3}
                        maxLength={2000}
                        placeholder="We help RevOps teams keep their CRM clean by..."
                        className="w-full max-w-[420px] text-[12.5px]"
                    />
                </Row>
                <Row
                    label="Who you sell to"
                    description="Your ideal customer: role, company type, the pain they feel."
                    align="start"
                >
                    <Textarea
                        value={icpNotes}
                        onChange={(e) => setIcpNotes(e.target.value)}
                        onBlur={() => saveVoiceField("icp_notes", icpNotes, orgQuery.data?.icp_notes ?? "")}
                        disabled={!canManageSettings}
                        rows={3}
                        maxLength={2000}
                        placeholder="Heads of RevOps at 50-500 person B2B SaaS companies who..."
                        className="w-full max-w-[420px] text-[12.5px]"
                    />
                </Row>
                <Row
                    label="House voice"
                    description="How you want to sound. Casual or formal, phrases to use or avoid."
                    align="start"
                >
                    <Textarea
                        value={voiceProfile}
                        onChange={(e) => setVoiceProfile(e.target.value)}
                        onBlur={() => saveVoiceField("voice_profile", voiceProfile, orgQuery.data?.voice_profile ?? "")}
                        disabled={!canManageSettings}
                        rows={3}
                        maxLength={2000}
                        placeholder="Direct and warm, lowercase openers are fine, never salesy."
                        className="w-full max-w-[420px] text-[12.5px]"
                    />
                </Row>
            </Section>

            {orgID && canManageSettings && <AgentControls key={orgID} orgID={orgID} />}

            <Section
                eyebrow="Inbox agent"
                description={`Suggest replies in your voice. Generated drafts wait for review. You can authorize an exact reply for specific requests.${metered ? ` Each generated draft costs ${fmtUsdAbout(AI_ESTIMATE_USD.inboxAgentThread)}.` : ""}`}
            >
                <ToggleRow
                    label="Draft replies for me"
                    description="Draft replies for campaign conversations in Unibox. Turning this off also clears automatic reply rules."
                    checked={inboxAgent}
                    onChange={(inbox_agent_enabled) => saveAISetting({ inbox_agent_enabled })}
                    disabled={!canManageSettings || !orgQuery.data || updateOrg.isPending}
                />
                <ToggleRow
                    label="Include other conversations we started"
                    description="Also draft for human replies to messages sent by a workspace mailbox, including replies after a manual follow-up."
                    checked={pending?.inbox_agent_all_replies ?? orgQuery.data?.inbox_agent_all_replies ?? false}
                    onChange={(inbox_agent_all_replies) => saveAISetting({ inbox_agent_all_replies })}
                    disabled={!canManageSettings || !inboxAgent || updateOrg.isPending}
                />
                {orgQuery.data?.inbox_agent_enabled && canManageSettings && (
                    <InboxReplyRules
                        key={JSON.stringify(orgQuery.data.inbox_reply_rules ?? {})}
                        saved={orgQuery.data.inbox_reply_rules ?? {}}
                        allReplies={!!orgQuery.data.inbox_agent_all_replies}
                        disabled={updateOrg.isPending}
                        save={(inbox_reply_rules) => saveToThisWorkspace({ inbox_reply_rules })}
                    />
                )}
            </Section>

            <ConversationLabels />

            <Section
                eyebrow="Remie"
                description="How conversations with Remie work across the team."
            >
                <ToggleRow
                    label="Shared history"
                    description="Every member with the Use AI permission sees and can continue every Remie conversation in this workspace, instead of only their own. Results of tools a member's role cannot use stay hidden from them. Turning it on exposes existing conversations to the whole team."
                    checked={sharedHistory}
                    onChange={onToggleSharedHistory}
                    disabled={!canManageSettings}
                />
                <RemieToolPolicies canManage={canManageSettings} />
            </Section>

            <AdvisorSettingsSection canManage={canManageSettings} />

            <Section
                eyebrow="Workspace stats"
                description="Snapshot of how this workspace is being used."
            >
                <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-6">
                    <Stat label="Members" value={1} />
                    <Stat label="Mailboxes" value={0} />
                    <Stat label="Campaigns" value={0} />
                </div>
            </Section>
        </SectionShell>
    );
}

function Stat({ label, value }: { label: string; value: string | number }) {
    return (
        <div>
            <div className="text-[10px] uppercase tracking-[0.14em] text-slate-400 font-medium">
                {label}
            </div>
            <div className="text-[18px] font-semibold text-slate-900 tabular-nums leading-tight mt-0.5">
                {value}
            </div>
        </div>
    );
}
