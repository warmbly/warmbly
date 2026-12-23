// HubSpot, Pipedrive or Twenty mode, after setup: health, the same choices as the
// wizard as cards that save on their own, and the way back to Warmbly's own CRM.

import React from "react";
import { Link } from "@tanstack/react-router";
import { AnimatePresence } from "framer-motion";
import { useQueryClient } from "@tanstack/react-query";
import {
    AlertTriangleIcon,
    ArrowLeftIcon,
    CopyPlusIcon,
    ExternalLinkIcon,
    KeyRoundIcon,
    Loader2Icon,
    PlugIcon,
    RefreshCwIcon,
} from "lucide-react";
import toast from "react-hot-toast/headless";

import { CrmBadge, CrmMark, CrmSyncedAt } from "@/components/app/crm/crmProviders";
import CopyButton from "@/components/app/store/CopyButton";
import { Checkbox } from "@/components/ui/checkbox";
import { TextInput } from "@/components/ui/field";
import { useConfirm } from "@/hooks/context/confirm";
import useCrmProvider from "@/hooks/useCrmProvider";
import { useAutosave } from "@/hooks/useAutosave";
import { usePermission } from "@/hooks/usePermission";
import updateCrmSettings from "@/lib/api/client/app/crm/provider/updateCrmSettings";
import useCustomFieldKeys from "@/lib/api/hooks/app/contacts/useCustomFieldKeys";
import { useCrmBackfillPreview, useStartCrmBackfill } from "@/lib/api/hooks/app/crm/provider/useCrmBackfill";
import useCrmMetadata from "@/lib/api/hooks/app/crm/provider/useCrmMetadata";
import { useSyncCrmNow } from "@/lib/api/hooks/app/crm/provider/useCrmSyncActions";
import useCrmSyncHealth from "@/lib/api/hooks/app/crm/provider/useCrmSyncHealth";
import useUpdateCrmSettings from "@/lib/api/hooks/app/crm/provider/useUpdateCrmSettings";
import {
    useRevealWebhookSecret,
    useSetConnectionSigningKey,
} from "@/lib/api/hooks/app/integrations/useConnectionWebhookTools";
import { API_URL } from "@/lib/information";
import type { CRMBackfillRequest, CRMProviderConfig, CRMSettings } from "@/lib/api/models/app/crm/CRMProvider";
import type { IntegrationCatalogEntry, IntegrationConnection } from "@/lib/api/models/app/integrations/Integration";
import { useAppStore } from "@/stores";
import { cn } from "@/lib/utils";

import SaveStatus from "@/app/app/settings/_components/SaveStatus";
import ConnectionDetail from "@/app/app/integrations/_components/ConnectionDetail";
import {
    ActivityEditor,
    Card,
    ContactsEditor,
    DisplayPropertiesEditor,
    ExitRulesEditor,
    FieldMappingTable,
    GuardsEditor,
    OwnersTable,
    PipelinesEditor,
    ReplyOutcomeEditor,
    SubLabel,
    WarmblyPropertiesEditor,
} from "./editors";
import { usePageCrm } from "./context";
import { useCrmOAuth } from "./hooks";
import SyncHealthCard from "./SyncHealthCard";
import { type ConfigPatch, errCode, errMessage, joinList, normalizeConfig, plural, replyOutcomeIssue } from "./shared";

export default function CrmSettings({
    settings,
    connection,
    entry,
    onReconnect,
}: {
    settings: CRMSettings;
    connection?: IntegrationConnection;
    entry?: IntegrationCatalogEntry;
    onReconnect?: () => void;
}) {
    const crm = usePageCrm();
    const pd = crm.id === "pipedrive";
    const tw = crm.id === "twenty";
    const queryClient = useQueryClient();
    const confirm = useConfirm();
    const canManage = usePermission("MANAGE_SETTINGS");
    const { appUrl, needsReconnect } = useCrmProvider();
    const health = useCrmSyncHealth();
    const syncNow = useSyncCrmNow();
    const update = useUpdateCrmSettings();
    const oauth = useCrmOAuth();
    const metadata = useCrmMetadata();
    const customKeys = useCustomFieldKeys();
    const [manageOpen, setManageOpen] = React.useState(false);

    // One workspace's settings: hydrate once per workspace, then the save path
    // owns the baseline so a refetch cannot overwrite an edit in flight.
    const orgID = useAppStore((st) => st.currentOrganization?.id);
    const hydratedFor = React.useRef<string | undefined>(undefined);
    const [draft, setDraft] = React.useState<CRMProviderConfig | null>(null);
    const issue = draft ? replyOutcomeIssue(draft) : null;

    const autosave = useAutosave({
        value: draft,
        enabled: !!draft && !issue && canManage,
        debounceMs: 500,
        save: async (v) => {
            if (!v) return;
            if (hydratedFor.current !== useAppStore.getState().currentOrganization?.id) return;
            try {
                const res = await updateCrmSettings({ config: v });
                queryClient.setQueryData(["crm", "settings"], res);
                void queryClient.invalidateQueries({ queryKey: ["crm", "contact"] });
            } catch (err) {
                toast.error(errMessage(err, `Could not save ${crm.name} settings`));
                throw err;
            }
        },
    });

    React.useEffect(() => {
        if (hydratedFor.current === orgID) return;
        hydratedFor.current = orgID;
        const cfg = normalizeConfig(settings.config, crm.id);
        setDraft(cfg);
        autosave.markSaved(cfg);
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [settings, orgID]);

    const patch: ConfigPatch = React.useCallback((fn) => setDraft((c) => (c ? fn(c) : c)), []);

    function runSync() {
        syncNow.mutate(undefined, {
            onSuccess: () => toast.success(`Syncing with ${crm.name}. This takes a minute or two.`),
            onError: (err) =>
                errCode(err) === "crm_sync_running"
                    ? toast(errMessage(err, "A sync just started."))
                    : toast.error(errMessage(err, "Could not start a sync")),
        });
    }

    async function reconnect() {
        if (crm.id === "twenty") {
            if (onReconnect) {
                onReconnect();
                return;
            }
            toast("Use Integrations → Twenty → Connect to replace your API key.");
            return;
        }
        if (settings.connection_id && settings.account) {
            await oauth.reconnect(settings.connection_id);
            return;
        }
        // The connection is gone: connect again and point the CRM at the new one.
        const conn = await oauth.connect();
        if (!conn) return;
        try {
            await update.mutateAsync({ connection_id: conn.id });
        } catch (err) {
            toast.error(errMessage(err, "Could not use the new connection"));
        }
    }

    function stopUsingCrm() {
        confirm.show(
            `Stop using ${crm.name} as your CRM? Warmbly goes back to its own deals, tasks and notes. Records already mirrored stay in Warmbly, nothing is deleted in ${crm.name}, and activity stops being logged there.`,
            async () => {
                try {
                    await update.mutateAsync({ provider: "native" });
                    toast.success("Back on Warmbly's own CRM");
                } catch (err) {
                    toast.error(errMessage(err, "Could not switch back"));
                }
            },
        );
    }

    const account = settings.account;
    const lost = !account;
    const disabled = !canManage;

    return (
        <div className="px-3 sm:px-5 py-4 sm:py-6">
            <div className="max-w-4xl mx-auto space-y-4">
                <div>
                    <Link
                        to="/app/integrations"
                        className="inline-flex items-center gap-1 h-6 -ml-1.5 px-1.5 mb-2 rounded-md text-[11.5px] text-slate-500 hover:text-slate-900 hover:bg-slate-100 transition-colors"
                    >
                        <ArrowLeftIcon className="w-3 h-3" />
                        Integrations
                    </Link>
                    <div className="flex flex-wrap items-start gap-3">
                        <span className={cn("size-10 rounded-lg inline-flex items-center justify-center shrink-0", crm.tint)}>
                            <CrmMark provider={crm.id} className="w-5 h-5" />
                        </span>
                        <div className="min-w-0 flex-1 basis-48">
                            <div className="flex flex-wrap items-center gap-2">
                                <h1 className="text-[18px] font-semibold text-slate-900 tracking-tight">{crm.name}</h1>
                                <StatusPill tone={lost || needsReconnect ? "amber" : account?.health === "degraded" ? "amber" : "emerald"}>
                                    {lost ? "Disconnected" : needsReconnect ? "Needs reconnect" : account?.health === "degraded" ? "Degraded" : "Your CRM"}
                                </StatusPill>
                                {draft && <SaveStatus status={autosave.status} onRetry={autosave.retry} />}
                            </div>
                            <p className="text-[12px] text-slate-500 truncate">
                                {account?.name || `${crm.name} account`}
                                {account?.external_id && (
                                    <span className="text-slate-400">
                                        {" "}
                                        · {pd ? "Company" : tw ? "Workspace" : "Portal"} {account.external_id}
                                    </span>
                                )}
                            </p>
                            <CrmSyncedAt at={health.data?.last_synced_at} provider={crm.id} className="mt-0.5" />
                        </div>
                        <div className="flex flex-wrap items-center gap-1.5">
                            <button
                                type="button"
                                onClick={runSync}
                                disabled={syncNow.isPending || lost}
                                className="h-7 px-2.5 rounded-md border border-slate-200 hover:border-slate-300 text-[12px] text-slate-700 hover:text-slate-900 inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                            >
                                <RefreshCwIcon className={cn("w-3 h-3", syncNow.isPending && "animate-spin")} />
                                Sync now
                            </button>
                            {appUrl && (
                                <a
                                    href={appUrl}
                                    target="_blank"
                                    rel="noopener noreferrer"
                                    className={cn(
                                        "h-7 px-2.5 rounded-md border border-slate-200 hover:border-slate-300 text-[12px] text-slate-700 inline-flex items-center gap-1.5 transition-colors",
                                        crm.hoverText,
                                    )}
                                >
                                    <CrmMark provider={crm.id} className="w-3 h-3" />
                                    Open {crm.name}
                                    <ExternalLinkIcon className="w-3 h-3 opacity-60" />
                                </a>
                            )}
                            {connection && (
                                <button
                                    type="button"
                                    onClick={() => setManageOpen(true)}
                                    className="h-7 px-2.5 rounded-md text-[12px] text-slate-600 hover:text-slate-900 hover:bg-slate-100 inline-flex items-center gap-1.5 transition-colors"
                                >
                                    <PlugIcon className="w-3 h-3" />
                                    Connection
                                </button>
                            )}
                        </div>
                    </div>
                </div>

                {(lost || needsReconnect) && (
                    <div className="rounded-md border border-amber-200 bg-amber-50 px-3.5 py-3 flex flex-col sm:flex-row sm:items-center gap-2.5">
                        <AlertTriangleIcon className="hidden sm:block w-4 h-4 text-amber-600 shrink-0" />
                        <div className="min-w-0 flex-1">
                            <p className="text-[12.5px] font-medium text-amber-900">
                                {lost ? `The ${crm.name} connection was removed` : `Reconnect ${crm.name} to keep syncing`}
                            </p>
                            <p className="text-[11.5px] text-amber-800 leading-relaxed">
                                {lost
                                    ? `Nothing reaches ${crm.name} until it is connected again.`
                                    : account?.missing_scopes?.length
                                      ? `${crm.name} has not granted every permission CRM mode needs. Reconnect and approve the request.`
                                      : `${crm.name} stopped accepting Warmbly's access. Reconnect to pick up where it left off.`}
                            </p>
                        </div>
                        <button
                            type="button"
                            onClick={() => void reconnect()}
                            disabled={oauth.busy || !canManage}
                            className="h-7 px-2.5 rounded-md bg-amber-500 hover:bg-amber-600 text-white text-[12px] font-medium inline-flex items-center gap-1.5 shrink-0 transition-colors disabled:opacity-60"
                        >
                            {oauth.busy ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <RefreshCwIcon className="w-3 h-3" />}
                            {lost ? `Connect ${crm.name}` : `Reconnect ${crm.name}`}
                        </button>
                    </div>
                )}

                {!canManage && (
                    <p className="text-[11.5px] text-slate-500">
                        You can see these settings. Members who manage workspace settings can change them.
                    </p>
                )}

                <SyncHealthCard canManage={canManage} />

                {!draft ? (
                    <p className="text-[12px] text-slate-400 inline-flex items-center gap-1.5">
                        <Loader2Icon className="w-3 h-3 animate-spin" />
                        Loading settings…
                    </p>
                ) : (
                    <>
                        {metadata.error && (
                            <p className="text-[11.5px] text-amber-700">{errMessage(metadata.error, `Could not read your ${crm.name} ${crm.words.properties}.`)}</p>
                        )}
                        <Card
                            title={pd || tw ? "People and fields" : "Contacts and fields"}
                            description={`How Warmbly contacts and ${crm.name} ${crm.words.contacts} stay in step.`}
                            badge={<CrmBadge provider={crm.id} />}
                        >
                            <ContactsEditor config={draft} patch={patch} disabled={disabled} />
                            <div className="space-y-2 pt-4 border-t border-slate-100">
                                <SubLabel>Field mapping</SubLabel>
                                <FieldMappingTable
                                    config={draft}
                                    patch={patch}
                                    properties={metadata.data?.properties ?? []}
                                    customKeys={customKeys.data ?? []}
                                    disabled={disabled}
                                />
                            </div>
                        </Card>

                        <Card
                            title="People"
                            description={`${crm.name} users matched to workspace members. Records owned by someone who is not a member show their ${crm.name} name.`}
                        >
                            <OwnersTable disabled={disabled} />
                        </Card>

                        {tw ? (
                            <Card
                                title="Activity"
                                description="Email and calendar activity stay with Twenty's native integrations."
                            >
                                <p className="text-[12px] text-slate-600 leading-relaxed">
                                    Warmbly mirrors People, Companies, Opportunities, Tasks and Notes without creating synthetic timeline notes.
                                </p>
                            </Card>
                        ) : (
                            <Card
                                title="Activity"
                                description={
                                    pd
                                        ? "Which Warmbly events are logged as activities on the Pipedrive person."
                                        : "Which Warmbly events are logged on the HubSpot contact timeline."
                                }
                            >
                                <ActivityEditor config={draft} patch={patch} disabled={disabled} />
                                <div className="pt-4 border-t border-slate-100">
                                    <WarmblyPropertiesEditor config={draft} patch={patch} disabled={disabled} />
                                </div>
                            </Card>
                        )}

                        <Card title="Rules" description={`What a good reply does in ${crm.name}, and when ${crm.name} should stop a campaign.`}>
                            <div className="space-y-3">
                                <SubLabel>When someone replies with interest</SubLabel>
                                <ReplyOutcomeEditor config={draft} patch={patch} metadata={metadata.data} disabled={disabled} />
                                {issue && <p className="text-[11.5px] text-amber-700">{issue} Nothing is saved until then.</p>}
                            </div>
                            <div className="space-y-3 pt-4 border-t border-slate-100">
                                <SubLabel>Stop the campaign for a contact when</SubLabel>
                                <ExitRulesEditor config={draft} patch={patch} metadata={metadata.data} disabled={disabled} />
                            </div>
                            <div className="space-y-3 pt-4 border-t border-slate-100">
                                <SubLabel>
                                    When importing a {crm.name} {crm.words.list}, skip {crm.words.contacts} who
                                </SubLabel>
                                <GuardsEditor config={draft} patch={patch} metadata={metadata.data} disabled={disabled} />
                            </div>
                        </Card>

                        <div className={cn("grid gap-4", !tw && "md:grid-cols-2")}>
                            {!tw && (
                                <Card
                                    title="Pipelines to mirror"
                                    description={`The ${crm.name} deal pipelines that show up in Warmbly. Leave it on all pipelines unless some belong to another team.`}
                                >
                                    <PipelinesEditor config={draft} patch={patch} metadata={metadata.data} disabled={disabled} />
                                </Card>
                            )}
                            <Card
                                title="Contact properties shown in Warmbly"
                                description={
                                    pd
                                        ? "Extra Pipedrive fields shown on contacts and inbox threads, next to Owner, Label and Organization."
                                        : tw
                                          ? "Extra Twenty fields shown on contacts and inbox threads, next to Owner, Stage and Company."
                                          : "Extra HubSpot properties shown on contacts and inbox threads, next to Owner, Lifecycle stage and Lead status."
                                }
                            >
                                <DisplayPropertiesEditor
                                    config={draft}
                                    patch={patch}
                                    properties={metadata.data?.properties ?? []}
                                    disabled={disabled}
                                />
                            </Card>
                        </div>
                    </>
                )}

                {tw && connection && <TwentyWebhookCard connection={connection} canManage={canManage} />}

                {canManage && <BackfillCard />}

                {canManage && (
                    <section className="rounded-md border border-rose-200 bg-white">
                        <div className="px-4 py-3 flex flex-col sm:flex-row sm:items-center gap-3">
                            <div className="min-w-0 flex-1">
                                <h3 className="text-[12.5px] font-semibold text-rose-700">Stop using {crm.name} as your CRM</h3>
                                <p className="text-[11.5px] text-slate-500 mt-0.5 leading-relaxed">
                                    Warmbly goes back to its own deals, tasks and notes. Everything already mirrored stays in
                                    Warmbly, and nothing is deleted in {crm.name}. {crm.name} stays connected for automations.
                                </p>
                            </div>
                            <button
                                type="button"
                                onClick={stopUsingCrm}
                                disabled={update.isPending}
                                className="h-7 px-3 rounded-md border border-rose-200 text-[12px] font-medium text-rose-600 hover:bg-rose-50 hover:border-rose-300 inline-flex items-center gap-1.5 shrink-0 transition-colors disabled:opacity-60"
                            >
                                Switch back to Warmbly CRM
                            </button>
                        </div>
                    </section>
                )}
            </div>

            <AnimatePresence>
                {manageOpen && connection && (
                    <ConnectionDetail connection={connection} entry={entry} onClose={() => setManageOpen(false)} />
                )}
            </AnimatePresence>
        </div>
    );
}

// Records created in Warmbly's own CRM (before the switch, or while it was
// off) can be copied into the connected CRM at any time.
function BackfillCard() {
    const crm = usePageCrm();
    const preview = useCrmBackfillPreview();
    const start = useStartCrmBackfill();
    const [copy, setCopy] = React.useState<CRMBackfillRequest>({ deals: true, tasks: true, notes: true });
    const p = preview.data;
    const items = (
        [
            ["deals", "deal"],
            ["tasks", "task"],
            ["notes", "note"],
        ] as const
    ).filter(([k]) => (p?.[k] ?? 0) > 0);
    if (items.length === 0) return null;
    const chosen = items.some(([k]) => copy[k]);

    function run() {
        start.mutate(
            { deals: copy.deals && (p?.deals ?? 0) > 0, tasks: copy.tasks && (p?.tasks ?? 0) > 0, notes: copy.notes && (p?.notes ?? 0) > 0 },
            {
                onSuccess: () => toast.success(`Copying into ${crm.name}. Progress shows in Sync health.`),
                onError: (err) => toast.error(errMessage(err, "Could not start copying")),
            },
        );
    }

    return (
        <Card
            title="Warmbly-only records"
            description={`${joinList(items.map(([k, one]) => plural(p?.[k] ?? 0, one)))} exist only in Warmbly. Copy them into ${crm.name} once; nothing is copied twice.`}
            actions={
                <button
                    type="button"
                    onClick={run}
                    disabled={!chosen || start.isPending}
                    title={chosen ? undefined : "Choose what to copy first"}
                    className="h-7 px-2.5 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60 disabled:cursor-not-allowed"
                >
                    {start.isPending ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <CopyPlusIcon className="w-3 h-3" />}
                    Copy into {crm.name}
                </button>
            }
        >
            <div className="flex flex-wrap gap-x-5 gap-y-1.5">
                {items.map(([k, one]) => (
                    <label key={k} className="flex items-center gap-2 text-[12.5px] text-slate-700 cursor-pointer">
                        <Checkbox tone="slate" checked={copy[k]} onChange={(e) => setCopy((c) => ({ ...c, [k]: e.target.checked }))} />
                        {plural(p?.[k] ?? 0, one)}
                    </label>
                ))}
            </div>
        </Card>
    );
}

function TwentyWebhookCard({
    connection,
    canManage,
}: {
    connection: IntegrationConnection;
    canManage: boolean;
}) {
    const confirm = useConfirm();
    const reveal = useRevealWebhookSecret();
    const setKey = useSetConnectionSigningKey();
    const [secret, setSecret] = React.useState<string | null>(null);
    const [customSecret, setCustomSecret] = React.useState("");

    const baseUrl = (API_URL || window.location.origin).replace(/\/+$/, "");
    const webhookUrl = `${baseUrl}/api/v1/integrations/twenty/webhooks/${connection.id}`;
    const secretSet = connection.display_fields?.webhook_secret_set === true;

    function handleReveal() {
        reveal.mutate(connection.id, {
            onSuccess: (res) => setSecret(res.signing_secret),
            onError: (err) => toast.error(errMessage(err, "Could not load webhook secret")),
        });
    }

    async function handleSaveCustom() {
        const trimmed = customSecret.trim();
        if (trimmed.length < 8) {
            toast.error("Webhook secret must be at least 8 characters");
            return;
        }
        try {
            await setKey.mutateAsync({ connectionId: connection.id, signing_key: trimmed });
            setSecret(trimmed);
            setCustomSecret("");
            toast.success("Webhook secret updated");
        } catch (err) {
            toast.error(errMessage(err, "Could not update webhook secret"));
        }
    }

    function handleRotate() {
        confirm.show(
            "Rotate the Twenty webhook secret? Warmbly will generate a new secret and update your webhook in Twenty.",
            async () => {
                try {
                    await setKey.mutateAsync({ connectionId: connection.id, signing_key: "" });
                } catch (err) {
                    toast.error(errMessage(err, "Could not rotate webhook secret"));
                    return;
                }
                setSecret(null);
                try {
                    const res = await reveal.mutateAsync(connection.id);
                    setSecret(res.signing_secret);
                    toast.success("Webhook secret rotated");
                } catch {
                    toast.success("Webhook secret rotated. Click Reveal secret to view it.");
                }
            },
        );
    }

    return (
        <Card
            title="Twenty webhook"
            description="Used to verify incoming webhook deliveries from Twenty (Settings → Developers → Webhooks → Secret)."
            badge={
                <StatusPill tone={secretSet ? "emerald" : "amber"}>
                    {secretSet ? "Secret set" : "Not set"}
                </StatusPill>
            }
        >
            <div className="space-y-3">
                <div className="space-y-1">
                    <SubLabel>Webhook URL</SubLabel>
                    <div className="flex items-center gap-1.5">
                        <code className="flex-1 min-w-0 truncate rounded-md border border-slate-200 bg-slate-50 px-2.5 h-7 inline-flex items-center text-[11.5px] font-mono text-slate-700">
                            {webhookUrl}
                        </code>
                        <CopyButton value={webhookUrl} label="webhook URL" text />
                    </div>
                </div>

                {canManage && (
                    <div className="space-y-2 pt-3 border-t border-slate-100">
                        <div className="flex flex-wrap items-center justify-between gap-2">
                            <SubLabel>Webhook secret</SubLabel>
                            <div className="flex items-center gap-1.5">
                                <button
                                    type="button"
                                    onClick={handleReveal}
                                    disabled={reveal.isPending}
                                    className="h-6 px-2.5 rounded border border-slate-200 hover:border-slate-300 text-[11.5px] text-slate-700 hover:text-slate-900 inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                                >
                                    {reveal.isPending ? (
                                        <Loader2Icon className="w-3 h-3 animate-spin" />
                                    ) : (
                                        <KeyRoundIcon className="w-3 h-3" />
                                    )}
                                    {secret ? "Refresh secret" : "Reveal secret"}
                                </button>
                                <button
                                    type="button"
                                    onClick={handleRotate}
                                    disabled={setKey.isPending || reveal.isPending}
                                    className="h-6 px-2.5 rounded border border-slate-200 hover:border-slate-300 text-[11.5px] text-slate-700 hover:text-slate-900 inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                                >
                                    <RefreshCwIcon className={cn("w-3 h-3", setKey.isPending && "animate-spin")} />
                                    Rotate
                                </button>
                            </div>
                        </div>

                        {secret && (
                            <div className="flex items-center gap-1.5">
                                <code
                                    className="flex-1 min-w-0 truncate rounded-md border border-slate-200 bg-slate-50 px-2.5 h-7 inline-flex items-center text-[11.5px] font-mono text-slate-700"
                                    data-ph-mask=""
                                >
                                    {secret}
                                </code>
                                <CopyButton value={secret} label="webhook secret" text />
                            </div>
                        )}

                        <div className="flex items-center gap-1.5 pt-1">
                            <TextInput
                                type="password"
                                value={customSecret}
                                onChange={setCustomSecret}
                                placeholder="Paste a custom Twenty webhook secret to match an existing webhook"
                                className="font-mono flex-1"
                            />
                            {customSecret.trim() !== "" && (
                                <button
                                    type="button"
                                    onClick={() => void handleSaveCustom()}
                                    disabled={setKey.isPending}
                                    className="h-7 px-2.5 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[12px] font-medium inline-flex items-center gap-1.5 shrink-0 transition-colors disabled:opacity-60"
                                >
                                    {setKey.isPending && <Loader2Icon className="w-3 h-3 animate-spin" />}
                                    Save secret
                                </button>
                            )}
                        </div>
                    </div>
                )}
            </div>
        </Card>
    );
}

function StatusPill({ tone, children }: { tone: "emerald" | "amber"; children: React.ReactNode }) {
    return (
        <span
            className={cn(
                "inline-flex items-center gap-1 h-5 px-2 rounded-md border text-[10px] uppercase tracking-[0.12em] font-medium",
                tone === "emerald" ? "bg-emerald-50 text-emerald-700 border-emerald-200" : "bg-amber-50 text-amber-700 border-amber-200",
            )}
        >
            <span className={cn("size-1.5 rounded-full", tone === "emerald" ? "bg-emerald-500" : "bg-amber-500")} />
            {children}
        </span>
    );
}
