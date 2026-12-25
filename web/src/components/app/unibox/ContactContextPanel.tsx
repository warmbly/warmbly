// ContactContextPanel : the CRM rail of the unibox thread reader.
//
// Given the sender address of the open thread, it resolves the contact and
// surfaces the customer-relationship context inline: who they are, which
// campaign(s) they came from, their engagement, and their deals / tasks /
// notes with one-click add. New deals stamp the originating campaign + the
// mailbox the thread is on, so a reply turns into attributed pipeline without
// leaving the inbox.

import React from "react";
import toast from "react-hot-toast/headless";
import {
    BanIcon,
    CalendarPlusIcon,
    CheckIcon,
    ChevronDownIcon,
    CircleDollarSignIcon,
    CornerDownRightIcon,
    ExternalLinkIcon,
    Loader2Icon,
    MailWarningIcon,
    MegaphoneIcon,
    PlusIcon,
    RefreshCwIcon,
    StickyNoteIcon,
    UserIcon,
    UserXIcon,
    CheckSquareIcon,
    XIcon,
} from "lucide-react";
import { Link } from "@tanstack/react-router";
import { TextInput } from "@/components/ui/field";
import NewMeetingDialog from "@/components/app/meetings/NewMeetingDialog";
import BookACallButton from "@/components/app/integrations/BookACallButton";
import SalesforceContactCard from "@/components/app/integrations/SalesforceContactCard";
import {
    PopoverMenu,
    PopoverMenuContent,
    PopoverMenuItem,
    PopoverMenuTrigger,
} from "@/components/ui/popover-menu";
import TaskTypePicker from "@/components/app/crm/TaskTypePicker";
import DueInDays from "@/components/app/crm/DueInDays";
import { dueInDaysToISO } from "@/lib/helper/dueDate";
import useContactByEmail from "@/lib/api/hooks/app/contacts/useContactByEmail";
import useContactCampaignStates from "@/lib/api/hooks/app/contacts/useContactCampaignStates";
import type ContactCampaignState from "@/lib/api/models/app/contacts/ContactCampaignState";
import type MiniCampaign from "@/lib/api/models/app/campaigns/MiniCampaign";
import { holdSummary } from "@/lib/api/models/app/contacts/Contact";
import { CC_RESUME_CONFIRM, leadCanBePaused } from "@/lib/leadHold";
import { useWriteGuard } from "@/hooks/usePermission";
import ExternalReplyButton from "@/components/app/contacts/ExternalReplyButton";
import { PauseLeadButton, ResumeLeadButton } from "@/components/app/contacts/LeadHoldButtons";
import LeadStatusPill from "@/components/app/contacts/LeadStatusPill";
import useContact from "@/lib/api/hooks/app/contacts/useContact";
import useContactDeals from "@/lib/api/hooks/app/contacts/useContactDeals";
import useContactNotes from "@/lib/api/hooks/app/contacts/useContactNotes";
import useCreateContactNote from "@/lib/api/hooks/app/contacts/useCreateContactNote";
import useAddContacts from "@/lib/api/hooks/app/contacts/useAddContacts";
import { useQueryClient } from "@tanstack/react-query";
import useCRMTasks from "@/lib/api/hooks/app/crm/tasks/useCRMTasks";
import useCreateCRMTask from "@/lib/api/hooks/app/crm/tasks/useCreateCRMTask";
import useCreateDeal from "@/lib/api/hooks/app/crm/deals/useCreateDeal";
import useUpdateDeal from "@/lib/api/hooks/app/crm/deals/useUpdateDeal";
import usePipelines from "@/lib/api/hooks/app/crm/pipelines/usePipelines";
import type { Stage } from "@/lib/api/models/app/crm/Pipeline";
import type Deal from "@/lib/api/models/app/crm/Deal";
import type { DealWrite } from "@/lib/api/models/app/crm/Deal";
import type CRMTask from "@/lib/api/models/app/crm/CRMTask";
import type { CRMTaskWrite } from "@/lib/api/models/app/crm/CRMTask";
import type { CRMExternalRef } from "@/lib/api/models/app/crm/CRMProvider";
import useCrmProvider from "@/hooks/useCrmProvider";
import CrmContactCard from "@/components/app/crm/CrmContactCard";
import { CrmBadge, OpenInCrm } from "@/components/app/crm/crmProviders";
import { crmErrorMessage } from "@/components/app/crm/crmModeUtils";

const DEAL_STATUS: Record<Deal["status"], { label: string; cls: string; dot: string }> = {
    open: { label: "Open", cls: "text-slate-600", dot: "bg-slate-400" },
    won: { label: "Won", cls: "text-emerald-700", dot: "bg-emerald-500" },
    lost: { label: "Lost", cls: "text-red-700", dot: "bg-red-500" },
};

const PRIORITY_DOT: Record<CRMTask["priority"], string> = {
    urgent: "bg-red-500",
    high: "bg-amber-500",
    medium: "bg-sky-500",
    low: "bg-slate-400",
};

const PRIORITY_OPTS: { id: CRMTask["priority"]; label: string }[] = [
    { id: "low", label: "Low" },
    { id: "medium", label: "Med" },
    { id: "high", label: "High" },
    { id: "urgent", label: "Urgent" },
];

export default function ContactContextPanel({
    email,
    name: fromName,
    mailboxId,
    threadId,
    threadMailboxId,
    wroteBack,
    onClose,
}: {
    email?: string;
    // Display name from the message's From header, used when adding the
    // sender as a contact.
    name?: string;
    mailboxId?: string;
    // The conversation, so a reply from an alias still finds the campaign's lead.
    threadId?: string;
    // Set only when the thread itself is scoped to one mailbox.
    threadMailboxId?: string;
    // The email is a sender in the thread, not only a recipient.
    wroteBack?: boolean;
    onClose?: () => void;
}) {
    const lookup = useContactByEmail(email, true, { threadId, mailboxId: threadMailboxId });
    const contact = lookup.data?.contact ?? null;
    const repliedFromOther = !!wroteBack && lookup.data?.match === "thread";
    const contactId = contact?.id;
    const [meetingOpen, setMeetingOpen] = React.useState(false);

    const detailQ = useContact(contactId ?? "", !!contactId);
    const detail = detailQ.data;
    const dealsQ = useContactDeals(contactId ?? "");
    const deals = Array.isArray(dealsQ.data) ? dealsQ.data : [];
    const tasksQ = useCRMTasks({ contact_id: contactId, limit: 50 }, !!contactId);
    const notesQ = useContactNotes(contactId ?? "");
    const dealDefault = usePipelinesDefault();
    const { isExternal } = useCrmProvider();

    const campaigns = detail?.campaigns ?? contact?.campaigns ?? [];
    const eng = detail?.engagement;
    const supp = detail?.suppression;

    const name =
        [contact?.first_name, contact?.last_name].filter(Boolean).join(" ").trim() ||
        contact?.email ||
        email ||
        "";

    return (
        <>
            {/* Below lg the panel renders as a right-side overlay drawer; this
                backdrop dims the thread behind it and closes on tap. */}
            <div
                className="lg:hidden fixed inset-0 z-[55] bg-slate-900/30"
                onClick={onClose}
                aria-hidden
            />
            <aside className="fixed inset-y-0 right-0 z-[60] flex w-[min(20rem,90vw)] shrink-0 flex-col border-l border-slate-200 bg-white min-h-0 shadow-xl lg:static lg:z-auto lg:w-80 lg:shadow-none">
            <div className="h-12 px-4 border-b border-slate-200 flex items-center gap-2 shrink-0 bg-white">
                <span className="text-[12.5px] font-semibold text-slate-900">Contact</span>
                {onClose && (
                    <button
                        type="button"
                        onClick={onClose}
                        aria-label="Close contact panel"
                        className="ml-auto size-7 rounded-md text-slate-400 hover:text-slate-900 hover:bg-slate-100 inline-flex items-center justify-center transition-colors"
                    >
                        <XIcon className="w-3.5 h-3.5" />
                    </button>
                )}
            </div>

            <div className="flex-1 overflow-y-auto">
                {lookup.isPending ? (
                    <div className="flex items-center justify-center gap-2 py-10 text-[12px] text-slate-400">
                        <Loader2Icon className="w-3.5 h-3.5 animate-spin" />
                        Resolving contact…
                    </div>
                ) : lookup.isError && !lookup.data ? (
                    <div className="px-4 py-8 text-center">
                        <p className="text-[12px] font-medium text-slate-700 mb-0.5">Couldn't load this contact</p>
                        {email && <p className="text-[11px] text-slate-400 break-all mb-3">{email}</p>}
                        <button
                            type="button"
                            onClick={() => void lookup.refetch()}
                            disabled={lookup.isFetching}
                            className="inline-flex items-center gap-1.5 h-7 px-2.5 rounded-md border border-slate-200 hover:border-slate-300 text-[11.5px] text-slate-700 hover:text-slate-900 transition-colors disabled:opacity-60"
                        >
                            <RefreshCwIcon className={`w-3 h-3 ${lookup.isFetching ? "animate-spin" : ""}`} />
                            Try again
                        </button>
                    </div>
                ) : !contact ? (
                    <NotAContact email={email} name={fromName} />
                ) : (
                    <div className="divide-y divide-slate-200/70">
                        {/* Identity */}
                        <div className="px-4 py-3">
                            <div className="flex items-start gap-2.5">
                                <div className="size-8 rounded-full bg-sky-100 text-sky-700 flex items-center justify-center text-[12px] font-semibold shrink-0">
                                    {initials(name)}
                                </div>
                                <div className="min-w-0 flex-1">
                                    <div className="text-[13px] font-semibold text-slate-900 truncate">{name}</div>
                                    <div className="text-[11.5px] text-slate-500 truncate">{contact.email}</div>
                                    {contact.company && (
                                        <div className="text-[11px] text-slate-400 truncate mt-0.5">{contact.company}</div>
                                    )}
                                </div>
                            </div>
                            {repliedFromOther && email && (
                                <div
                                    className="mt-2 flex items-start gap-1.5 text-[10.5px] text-slate-500 leading-snug"
                                    title="The reply came from another address than the one this campaign emailed."
                                >
                                    <CornerDownRightIcon className="w-3 h-3 text-slate-400 mt-px shrink-0" />
                                    <span className="min-w-0 break-all">
                                        Replied from {email}
                                    </span>
                                </div>
                            )}
                            <div className="mt-2.5 flex flex-wrap items-center gap-1.5">
                                {contact.subscribed ? (
                                    <Badge tone="emerald" icon={<CheckIcon className="w-2.5 h-2.5" />}>Subscribed</Badge>
                                ) : (
                                    <Badge tone="slate" icon={<UserXIcon className="w-2.5 h-2.5" />}>Unsubscribed</Badge>
                                )}
                                {supp && (
                                    <Badge tone="red" icon={<BanIcon className="w-2.5 h-2.5" />}>
                                        Suppressed
                                    </Badge>
                                )}
                                <Link
                                    to="/app/contacts"
                                    search={{ contact: contact.id }}
                                    className="ml-auto inline-flex items-center gap-1 text-[10.5px] text-slate-400 hover:text-sky-700 transition-colors"
                                >
                                    Open contact
                                    <ExternalLinkIcon className="w-2.5 h-2.5" />
                                </Link>
                            </div>
                            {/* Meeting actions: schedule a call right here (native,
                                no calendar needed), plus a self-serve booking link
                                when a Calendly / Cal.com calendar is connected. */}
                            <div className="mt-2.5 flex items-center gap-1.5">
                                <button
                                    type="button"
                                    onClick={() => setMeetingOpen(true)}
                                    className="h-7 px-2 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[11.5px] font-medium inline-flex items-center gap-1.5 transition-colors"
                                >
                                    <CalendarPlusIcon className="w-3 h-3" />
                                    Schedule call
                                </button>
                                <BookACallButton email={contact.email} name={name} contactId={contact.id} />
                            </div>
                            {supp && (
                                <div className="mt-2 rounded-md border border-red-200 bg-red-50/60 px-2 py-1.5 flex items-start gap-1.5">
                                    <MailWarningIcon className="w-3 h-3 text-red-600 mt-px shrink-0" />
                                    <span className="text-[10.5px] text-red-700/90 leading-snug">
                                        {supp.reason || "Suppressed"} ({supp.source})
                                    </span>
                                </div>
                            )}
                        </div>

                        {/* Provider mode: the contact's sales context, edited in place. */}
                        {isExternal && (
                            <div className="px-4 py-3">
                                <CrmContactCard contactId={contact.id} density="panel" />
                            </div>
                        )}
                        {/* The linked Salesforce record, when the workspace syncs with Salesforce. */}
                        <SalesforceContactCard contactId={contact.id} variant="compact" />

                        {/* Campaigns, with pause / resume so a reply can hold follow-ups in place. */}
                        <CampaignsSection contactId={contact.id} contactName={name} fallback={campaigns} />

                        {/* Engagement */}
                        {eng && (
                            <Section label="Engagement">
                                <div className="grid grid-cols-4 gap-1.5">
                                    <Metric label="Sent" value={eng.total_sent} />
                                    <Metric label="Open" value={eng.total_opened} />
                                    <Metric label="Click" value={eng.total_clicked} />
                                    <Metric label="Reply" value={eng.total_replied} accent />
                                </div>
                            </Section>
                        )}

                        {/* Deals */}
                        <DealsSection
                            contactId={contact.id}
                            deals={deals}
                            loading={dealsQ.isPending}
                            defaultName={contact.company || name}
                            campaignId={campaigns[0]?.id}
                            mailboxId={mailboxId}
                            pipelineId={dealDefault.pipelineId}
                            stages={dealDefault.stages}
                            external={isExternal}
                        />

                        {/* Tasks */}
                        <TasksSection
                            contactId={contact.id}
                            tasks={(tasksQ.data?.data ?? []).filter((t) => t.status !== "completed" && t.status !== "cancelled")}
                            loading={tasksQ.isPending}
                            defaultTitle={`Follow up with ${name}`}
                            contactName={name}
                            company={contact.company}
                            dealId={deals.find((d) => d.status === "open")?.id}
                            external={isExternal}
                        />

                        {/* Notes */}
                        <NotesSection
                            contactId={contact.id}
                            notes={asNoteList(notesQ.data)}
                            loading={notesQ.isPending}
                            external={isExternal}
                        />
                    </div>
                )}
            </div>
            {contact && (
                <NewMeetingDialog
                    open={meetingOpen}
                    onClose={() => setMeetingOpen(false)}
                    prefill={{
                        title: name ? `Call with ${name}` : "Call",
                        name,
                        email: contact.email,
                        contactId: contact.id,
                    }}
                />
            )}
            </aside>
        </>
    );
}

// One row per campaign: the lead's state, what happens next, and pause / resume.
function CampaignsSection({
    contactId,
    contactName,
    fallback,
}: {
    contactId: string;
    contactName: string;
    fallback: MiniCampaign[];
}) {
    const statesQ = useContactCampaignStates(contactId);
    const canWrite = useWriteGuard("MANAGE_CAMPAIGNS").allowed;
    const states = statesQ.data?.data;

    // The contact's own campaign list stands in until the per-campaign state loads.
    if (!states) {
        return (
            <Section label="Campaigns" hint={fallback.length || statesQ.isPending ? undefined : "Not in any campaign"}>
                {fallback.length > 0 && (
                    <div className="flex flex-wrap gap-1.5">
                        {fallback.map((c) => (
                            <Link
                                key={c.id}
                                to="/app/campaigns/$id/leads"
                                params={{ id: c.id }}
                                className="inline-flex items-center gap-1 h-5 px-1.5 rounded bg-white border border-slate-200 hover:border-sky-300 text-[10.5px] text-slate-600 hover:text-sky-700 transition-colors"
                            >
                                <MegaphoneIcon className="w-2.5 h-2.5 text-slate-400" />
                                <span className="truncate max-w-[140px]">{c.name}</span>
                            </Link>
                        ))}
                    </div>
                )}
            </Section>
        );
    }

    return (
        <Section label="Campaigns" hint={states.length ? undefined : "Not in any campaign"}>
            <div className="space-y-1.5">
                {states.map((s) => {
                    const line = campaignLine(s);
                    return (
                        <div key={s.campaign_id} className="rounded-md border border-slate-200 px-2.5 py-2">
                            <div className="flex items-center gap-1.5 min-w-0">
                                <MegaphoneIcon className="w-3 h-3 text-slate-400 shrink-0" />
                                <Link
                                    to="/app/campaigns/$id/leads"
                                    params={{ id: s.campaign_id }}
                                    title={s.campaign_name}
                                    className="min-w-0 flex-1 truncate text-[12px] font-medium text-slate-800 hover:text-sky-700 transition-colors"
                                >
                                    {s.campaign_name}
                                </Link>
                                <LeadStatusPill status={s.lead_status} />
                            </div>
                            <div className="mt-1 flex items-center gap-2 min-w-0">
                                <span
                                    title={line.title}
                                    className={`min-w-0 flex-1 truncate text-[11px] ${s.hold ? "text-violet-700" : "text-slate-500"}`}
                                >
                                    {line.text}
                                </span>
                                {canWrite && s.hold && s.hold.source !== "sender_verification" ? (
                                    <ResumeLeadButton
                                        campaignId={s.campaign_id}
                                        contactId={contactId}
                                        confirmText={s.hold.source === "cc" ? CC_RESUME_CONFIRM : undefined}
                                    />
                                ) : canWrite && !s.hold && leadCanBePaused(s) ? (
                                    <PauseLeadButton
                                        campaign={{ id: s.campaign_id, name: s.campaign_name }}
                                        lead={{ id: contactId, name: contactName }}
                                    />
                                ) : null}
                            </div>
                            {(canWrite || s.external_reply) && (
                                <div className="mt-2">
                                    <ExternalReplyButton campaign={{ id: s.campaign_id, name: s.campaign_name }}
                                        ids={[contactId]} name={contactName} reply={s.external_reply} readOnly={!canWrite} />
                                </div>
                            )}
                        </div>
                    );
                })}
            </div>
        </Section>
    );
}

// A row's second line: the hold, else the next step and its timing, else why it ended.
function campaignLine(s: ContactCampaignState): { text: string; title?: string } {
    if (s.hold) {
        const text = holdSummary(s.hold);
        return { text, title: text };
    }
    const next = s.next;
    if (next) {
        let when = "";
        if (next.state === "due") when = "due";
        else if (next.state === "paused" || next.state === "blocked") when = next.constraint || next.state;
        else if (next.not_before) when = shortDate(next.not_before);
        else if (next.constraint) when = next.constraint;
        const text = `Next: ${next.step_label}${when ? ` · ${when}` : ""}`;
        return { text, title: next.constraint ? `${text}. ${next.constraint}` : text };
    }
    const text = s.ended_reason || "Nothing scheduled";
    return { text, title: text };
}

function shortDate(iso: string | Date): string {
    return new Date(iso).toLocaleString(undefined, {
        month: "short",
        day: "numeric",
        hour: "numeric",
        minute: "2-digit",
    });
}

// Resolve the org's first pipeline + its first stage, used as the default
// target when creating a deal from the panel. Kept as a tiny hook so the deal
// section stays declarative.
function usePipelinesDefault() {
    const pipelines = usePipelines();
    const first = pipelines.data?.[0];
    const stages: Stage[] = first ? [...(first.stages ?? [])].sort((a, b) => a.position - b.position) : [];
    return { pipelineId: first?.id, stageId: stages[0]?.id, stages };
}

function DealsSection({
    contactId,
    deals,
    loading,
    defaultName,
    campaignId,
    mailboxId,
    pipelineId,
    stages,
    external,
}: {
    contactId: string;
    deals: Deal[];
    loading: boolean;
    defaultName: string;
    campaignId?: string;
    mailboxId?: string;
    pipelineId?: string;
    stages: Stage[];
    external: boolean;
}) {
    const { crm } = useCrmProvider();
    const create = useCreateDeal();
    const updateDeal = useUpdateDeal();
    const [open, setOpen] = React.useState(false);
    const [name, setName] = React.useState(defaultName);
    const [value, setValue] = React.useState("");
    const [stageId, setStageId] = React.useState<string | undefined>(stages[0]?.id);

    React.useEffect(() => setName(defaultName), [defaultName]);
    React.useEffect(() => setStageId((s) => s ?? stages[0]?.id), [stages]);

    const canAdd = !!pipelineId && stages.length > 0;

    async function submit() {
        if (!name.trim()) {
            toast.error("Deal name required");
            return;
        }
        const data: DealWrite = {
            pipeline_id: pipelineId,
            stage_id: stageId,
            name: name.trim(),
            contact_id: contactId,
            currency: "USD",
        };
        if (value.trim()) {
            const n = Number(value);
            if (Number.isFinite(n)) data.value = n;
        }
        if (campaignId) data.campaign_id = campaignId;
        if (mailboxId) data.source_mailbox_id = mailboxId;
        try {
            await toast.promise(create.mutateAsync(data), {
                loading: "Creating deal…",
                success: "Deal created",
                error: (e: unknown) => crmErrorMessage(e),
            });
            setOpen(false);
            setValue("");
        } catch {
            /* surfaced */
        }
    }

    async function moveDeal(dealId: string, newStageId: string) {
        try {
            await toast.promise(
                updateDeal.mutateAsync({ id: dealId, data: { stage_id: newStageId } as DealWrite }),
                { loading: "Moving…", success: "Moved", error: (e: unknown) => crmErrorMessage(e) },
            );
        } catch {
            /* surfaced */
        }
    }

    return (
        <Section
            label="Deals"
            badge={external ? <CrmBadge provider={crm.id} /> : undefined}
            action={
                canAdd ? (
                    <AddButton open={open} onClick={() => setOpen((o) => !o)} />
                ) : external ? (
                    <Link to={crm.settingsPath} className="text-[10.5px] text-slate-400 hover:text-sky-700">
                        Choose pipelines
                    </Link>
                ) : (
                    <Link to="/app/crm/pipelines" className="text-[10.5px] text-slate-400 hover:text-sky-700">
                        Add a pipeline
                    </Link>
                )
            }
        >
            {open && canAdd && (
                <div className="mb-2 rounded-md border border-slate-200 bg-white p-2 space-y-1.5">
                    <TextInput value={name} onChange={setName} placeholder="Deal name" className="w-full" autoFocus />
                    <div className="flex items-center gap-1.5">
                        <StagePicker stages={stages} value={stageId} onChange={setStageId} className="flex-1" />
                        <TextInput value={value} onChange={setValue} placeholder="Value" className="w-[88px]" />
                    </div>
                    {(campaignId || mailboxId) && (
                        <p className="text-[10px] text-slate-400 leading-snug">
                            Attributed to this {campaignId ? "campaign" : ""}
                            {campaignId && mailboxId ? " + " : ""}
                            {mailboxId ? "mailbox" : ""}.{external ? ` Created in ${crm.name}.` : ""}
                        </p>
                    )}
                    <button
                        type="button"
                        onClick={submit}
                        disabled={create.isPending}
                        className="w-full h-7 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[11.5px] font-medium inline-flex items-center justify-center gap-1 transition-colors disabled:opacity-60"
                    >
                        {create.isPending ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <CheckIcon className="w-3 h-3" />}
                        Create deal
                    </button>
                </div>
            )}
            {loading ? (
                <RowSkeleton />
            ) : deals.length === 0 ? (
                <Empty icon={<CircleDollarSignIcon className="w-3.5 h-3.5" />} text="No deals yet" />
            ) : (
                <div className="space-y-1">
                    {deals.map((d) => {
                        const st = DEAL_STATUS[d.status];
                        const canMove = d.status === "open" && stages.length > 0 && d.pipeline_id === pipelineId;
                        return (
                            <div
                                key={d.id}
                                className="rounded-md border border-slate-200 bg-white px-2 py-1.5 flex items-center gap-2"
                            >
                                <div className="min-w-0 flex-1">
                                    <div className="text-[11.5px] font-medium text-slate-900 truncate">{d.name}</div>
                                    <div className="flex items-center gap-1.5 mt-0.5">
                                        <span className={`inline-flex items-center gap-1 text-[10px] ${st.cls}`}>
                                            <span className={`size-1.5 rounded-full ${st.dot}`} />
                                            {st.label}
                                        </span>
                                        {canMove ? (
                                            <StagePicker
                                                stages={stages}
                                                value={d.stage_id}
                                                onChange={(s) => moveDeal(d.id, s)}
                                                compact
                                            />
                                        ) : d.stage?.name ? (
                                            <span className="text-[10px] text-slate-400 truncate">· {d.stage.name}</span>
                                        ) : null}
                                    </div>
                                </div>
                                {d.value != null && (
                                    <span className="font-mono text-[10.5px] text-emerald-700 tabular-nums shrink-0">
                                        {money(d.value, d.currency)}
                                    </span>
                                )}
                                {external && <OpenInCrm external={d.external} compact label={`Open deal in ${crm.name}`} />}
                            </div>
                        );
                    })}
                </div>
            )}
        </Section>
    );
}

// Compact stage selector used both to place a new deal and to move an existing
// open deal through the pipeline without leaving the inbox. `compact` renders
// the inline text trigger used inside a deal row.
function StagePicker({
    stages,
    value,
    onChange,
    className,
    compact,
}: {
    stages: Stage[];
    value?: string;
    onChange: (stageId: string) => void;
    className?: string;
    compact?: boolean;
}) {
    const [open, setOpen] = React.useState(false);
    const cur = stages.find((s) => s.id === value);

    return (
        <PopoverMenu open={open} onOpenChange={setOpen} align="start">
            <PopoverMenuTrigger asChild>
                <button
                    type="button"
                    className={
                        compact
                            ? "inline-flex items-center gap-1 min-w-0 max-w-[110px] text-[10px] text-slate-500 hover:text-slate-900 transition-colors"
                            : `h-7 px-2 rounded-md border border-slate-200 hover:border-slate-300 bg-white text-[12px] text-slate-700 inline-flex items-center gap-1.5 transition-colors ${className ?? ""}`
                    }
                >
                    <span
                        className="size-1.5 rounded-full shrink-0"
                        style={{ backgroundColor: cur?.color || "#94a3b8" }}
                    />
                    <span className={compact ? "truncate" : "truncate flex-1 text-left"}>
                        {cur?.name ?? "Stage"}
                    </span>
                    <ChevronDownIcon className="w-3 h-3 text-slate-400 shrink-0" />
                </button>
            </PopoverMenuTrigger>
            <PopoverMenuContent minWidth={170} className="max-h-56 overflow-y-auto">
                {stages.map((s) => (
                    <PopoverMenuItem
                        key={s.id}
                        onSelect={() => onChange(s.id)}
                        selected={s.id === value}
                        icon={
                            <span
                                className="size-2 rounded-full block"
                                style={{ backgroundColor: s.color || "#94a3b8" }}
                            />
                        }
                    >
                        {s.name}
                    </PopoverMenuItem>
                ))}
            </PopoverMenuContent>
        </PopoverMenu>
    );
}

function TasksSection({
    contactId,
    tasks,
    loading,
    defaultTitle,
    contactName,
    company,
    dealId,
    external,
}: {
    contactId: string;
    tasks: CRMTask[];
    loading: boolean;
    defaultTitle: string;
    contactName: string;
    company?: string;
    dealId?: string;
    external: boolean;
}) {
    const { crm } = useCrmProvider();
    const create = useCreateCRMTask();
    const [open, setOpen] = React.useState(false);
    const [title, setTitle] = React.useState(defaultTitle);
    const [type, setType] = React.useState("");
    const [priority, setPriority] = React.useState<CRMTask["priority"]>("medium");
    const [dueDays, setDueDays] = React.useState<number | null>(3);
    const [desc, setDesc] = React.useState("");

    React.useEffect(() => setTitle(defaultTitle), [defaultTitle]);

    async function submit() {
        if (!title.trim()) {
            toast.error("Task title required");
            return;
        }
        const data: CRMTaskWrite = {
            title: title.trim(),
            contact_id: contactId,
            priority,
        };
        if (type) data.type = type;
        if (dueDays !== null) data.due_date = dueInDaysToISO(dueDays);
        if (desc.trim()) data.description = desc.trim();
        if (dealId) data.deal_id = dealId;
        try {
            await toast.promise(create.mutateAsync(data), {
                loading: "Adding task…",
                success: "Task added",
                error: (e: unknown) => crmErrorMessage(e),
            });
            setOpen(false);
            setType("");
            setPriority("medium");
            setDueDays(3);
            setDesc("");
        } catch {
            /* surfaced */
        }
    }

    return (
        <Section
            label="Tasks"
            badge={external ? <CrmBadge provider={crm.id} /> : undefined}
            action={<AddButton open={open} onClick={() => setOpen((o) => !o)} />}
        >
            {open && (
                <div className="mb-2 rounded-md border border-slate-200 bg-white p-2 space-y-1.5">
                    <TextInput
                        value={title}
                        onChange={setTitle}
                        placeholder={`Follow up with ${contactName}…`}
                        className="w-full"
                        autoFocus
                    />
                    <TaskTypePicker value={type} onChange={setType} className="w-full" />
                    <DueInDays value={dueDays} onChange={setDueDays} />
                    <div className="flex items-center gap-0.5">
                        {PRIORITY_OPTS.map((p) => (
                            <button
                                key={p.id}
                                type="button"
                                onClick={() => setPriority(p.id)}
                                className={`h-6 px-2 rounded text-[10.5px] font-medium inline-flex items-center gap-1 transition-colors ${
                                    priority === p.id
                                        ? "bg-slate-100 text-slate-900 ring-1 ring-slate-300"
                                        : "text-slate-500 hover:text-slate-900"
                                }`}
                            >
                                <span className={`size-1.5 rounded-full ${PRIORITY_DOT[p.id]}`} />
                                {p.label}
                            </button>
                        ))}
                    </div>
                    <textarea
                        value={desc}
                        onChange={(e) => setDesc(e.target.value)}
                        placeholder="Details (optional)"
                        rows={2}
                        className="w-full rounded-md border border-slate-200 px-2 py-1.5 text-[12px] text-slate-700 placeholder:text-slate-400 outline-none focus:border-sky-400 focus:ring-2 focus:ring-sky-100 resize-none"
                    />
                    <p className="text-[10px] text-slate-400 leading-snug">
                        Linked to {contactName}
                        {company ? ` · ${company}` : ""}
                        {dealId ? " · open deal" : ""}.{external ? ` Created in ${crm.name}.` : ""}
                    </p>
                    <button
                        type="button"
                        onClick={submit}
                        disabled={create.isPending}
                        className="w-full h-7 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[11.5px] font-medium inline-flex items-center justify-center gap-1 transition-colors disabled:opacity-60"
                    >
                        {create.isPending ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <CheckIcon className="w-3 h-3" />}
                        Create task
                    </button>
                </div>
            )}
            {loading ? (
                <RowSkeleton />
            ) : tasks.length === 0 ? (
                <Empty icon={<CheckSquareIcon className="w-3.5 h-3.5" />} text="No open tasks" />
            ) : (
                <div className="space-y-1">
                    {tasks.map((t) => (
                        <div key={t.id} className="rounded-md border border-slate-200 bg-white px-2 py-1.5 flex items-center gap-2">
                            <span className={`size-1.5 rounded-full shrink-0 ${PRIORITY_DOT[t.priority]}`} />
                            <span className="text-[11.5px] text-slate-800 truncate flex-1">{t.title}</span>
                            {t.due_date && (
                                <span className="font-mono text-[10px] text-slate-400 tabular-nums shrink-0">
                                    {fmtDate(t.due_date)}
                                </span>
                            )}
                            {external && <OpenInCrm external={t.external} compact label={`Open task in ${crm.name}`} />}
                        </div>
                    ))}
                </div>
            )}
        </Section>
    );
}

function NotesSection({
    contactId,
    notes,
    loading,
    external,
}: {
    contactId: string;
    notes: PanelNote[];
    loading: boolean;
    external: boolean;
}) {
    const { crm } = useCrmProvider();
    const create = useCreateContactNote();
    const [draft, setDraft] = React.useState("");

    async function submit() {
        if (!draft.trim()) return;
        try {
            await create.mutateAsync({ contactId, data: { content: draft.trim() } });
            setDraft("");
        } catch (e) {
            toast.error(crmErrorMessage(e));
        }
    }

    return (
        <Section label="Notes" badge={external ? <CrmBadge provider={crm.id} /> : undefined}>
            <div className="mb-2 rounded-md border border-slate-200 bg-white p-2">
                <textarea
                    value={draft}
                    onChange={(e) => setDraft(e.target.value)}
                    placeholder={external ? `Add a note to ${crm.name}…` : "Add a note…"}
                    rows={2}
                    className="w-full bg-transparent text-[11.5px] text-slate-900 placeholder:text-slate-400 outline-none resize-none"
                />
                <div className="flex justify-end">
                    <button
                        type="button"
                        onClick={submit}
                        disabled={create.isPending || !draft.trim()}
                        className="h-6 px-2 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[11px] font-medium inline-flex items-center gap-1 transition-colors disabled:opacity-50"
                    >
                        {create.isPending ? <Loader2Icon className="w-2.5 h-2.5 animate-spin" /> : <PlusIcon className="w-2.5 h-2.5" />}
                        Note
                    </button>
                </div>
            </div>
            {loading ? (
                <RowSkeleton />
            ) : notes.length === 0 ? (
                <Empty icon={<StickyNoteIcon className="w-3.5 h-3.5" />} text="No notes yet" />
            ) : (
                <div className="space-y-1.5">
                    {notes.slice(0, 5).map((n) => (
                        <div key={n.id} className="rounded-md border border-slate-200 bg-white px-2 py-1.5">
                            <p className="text-[11.5px] text-slate-700 leading-snug whitespace-pre-wrap break-words">{n.content}</p>
                            <div className="mt-1 flex items-center gap-1">
                                <p className="text-[10px] text-slate-400 font-mono">{fmtDate(n.created_at)}</p>
                                {external && (
                                    <OpenInCrm
                                        external={n.external}
                                        compact
                                        label={`Open note in ${crm.name}`}
                                        className="ml-auto h-5 w-5"
                                    />
                                )}
                            </div>
                        </div>
                    ))}
                </div>
            )}
        </Section>
    );
}

// ── small presentational helpers ───────────────────────────────────

function Section({
    label,
    hint,
    badge,
    action,
    children,
}: {
    label: string;
    hint?: string;
    badge?: React.ReactNode;
    action?: React.ReactNode;
    children?: React.ReactNode;
}) {
    return (
        <div className="px-4 py-3">
            <div className="flex items-center gap-2 mb-2">
                <span className="text-[10.5px] uppercase tracking-[0.12em] text-slate-400 font-medium">{label}</span>
                {badge}
                {action && <span className="ml-auto">{action}</span>}
            </div>
            {hint ? <p className="text-[11px] text-slate-400">{hint}</p> : children}
        </div>
    );
}

function AddButton({ open, onClick }: { open: boolean; onClick: () => void }) {
    return (
        <button
            type="button"
            onClick={onClick}
            className="h-6 px-1.5 rounded-md border border-slate-200 hover:border-slate-300 text-[10.5px] text-slate-600 hover:text-slate-900 inline-flex items-center gap-1 transition-colors"
        >
            {open ? <XIcon className="w-2.5 h-2.5" /> : <PlusIcon className="w-2.5 h-2.5" />}
            {open ? "Cancel" : "Add"}
        </button>
    );
}

function Badge({
    tone,
    icon,
    children,
}: {
    tone: "emerald" | "slate" | "red";
    icon?: React.ReactNode;
    children: React.ReactNode;
}) {
    const cls = {
        emerald: "bg-emerald-50 text-emerald-700 border-emerald-100",
        slate: "bg-slate-100 text-slate-600 border-slate-200",
        red: "bg-red-50 text-red-700 border-red-100",
    }[tone];
    return (
        <span className={`inline-flex items-center gap-1 h-5 px-1.5 rounded border text-[10px] font-medium ${cls}`}>
            {icon}
            {children}
        </span>
    );
}

function Metric({ label, value, accent }: { label: string; value: number; accent?: boolean }) {
    return (
        <div className="rounded-md border border-slate-200 bg-white px-1.5 py-1.5 text-center">
            <div className={`text-[14px] font-light tabular-nums leading-none ${accent ? "text-sky-700" : "text-slate-900"}`}>
                {value}
            </div>
            <div className="text-[9px] uppercase tracking-[0.08em] text-slate-400 mt-1">{label}</div>
        </div>
    );
}

function Empty({ icon, text }: { icon: React.ReactNode; text: string }) {
    return (
        <div className="flex items-center gap-1.5 text-[11px] text-slate-400 py-1">
            <span className="text-slate-300">{icon}</span>
            {text}
        </div>
    );
}

function RowSkeleton() {
    return (
        <div className="space-y-1">
            {[0, 1].map((i) => (
                <div key={i} className="h-8 rounded-md bg-slate-100 animate-pulse" />
            ))}
        </div>
    );
}

// A reply from someone outside the CRM. One click creates the contact from
// the From header; the by-email lookup is invalidated so this panel flips to
// the full contact view where the rest can be edited.
function NotAContact({ email, name }: { email?: string; name?: string }) {
    const add = useAddContacts();
    const queryClient = useQueryClient();

    async function onAdd() {
        if (!email) return;
        const parts = (name ?? "").trim().split(/\s+/).filter(Boolean);
        const first_name = parts[0] ?? "";
        const last_name = parts.slice(1).join(" ");
        try {
            await toast.promise(
                add.mutateAsync([{ first_name, last_name, email, company: "", phone: "", campaigns: [], custom_fields: {}, source: "manual" }]),
                { loading: "Adding contact…", success: "Contact added", error: "Couldn't add contact" },
            );
            await queryClient.invalidateQueries({ queryKey: ["contacts", "by-email", email] });
        } catch {
            /* surfaced */
        }
    }

    return (
        <div className="px-4 py-8 text-center">
            <UserIcon className="w-5 h-5 text-slate-300 mx-auto mb-2.5" strokeWidth={1.5} />
            <p className="text-[12px] font-medium text-slate-700 mb-0.5">Not a known contact</p>
            {email && <p className="text-[11px] text-slate-400 break-all mb-3">{email}</p>}
            <div className="flex items-center justify-center gap-1.5">
                {email && (
                    <button
                        type="button"
                        onClick={onAdd}
                        disabled={add.isPending}
                        className="inline-flex items-center gap-1.5 h-7 px-2.5 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[11.5px] font-medium transition-colors disabled:opacity-60"
                    >
                        {add.isPending ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <PlusIcon className="w-3 h-3" />}
                        Add as contact
                    </button>
                )}
                <Link
                    to="/app/contacts"
                    className="inline-flex items-center gap-1.5 h-7 px-2.5 rounded-md border border-slate-200 hover:border-slate-300 text-[11.5px] text-slate-700 hover:text-slate-900 transition-colors"
                >
                    Manage contacts
                </Link>
            </div>
        </div>
    );
}

// The notes endpoint returns either a bare array or a { data, pagination }
// envelope depending on the path; normalise to a plain list (mirrors the
// contacts NotesTab helper) so .slice/.map never blow up.
type PanelNote = { id: string; content: string; created_at: Date | string; external?: CRMExternalRef };

function asNoteList(raw: unknown): PanelNote[] {
    const arr = Array.isArray(raw) ? raw : ((raw as { data?: unknown } | null | undefined)?.data ?? []);
    return Array.isArray(arr) ? (arr as PanelNote[]) : [];
}

function initials(name: string): string {
    const parts = name.trim().split(/\s+/).filter(Boolean);
    if (parts.length === 0) return "?";
    if (parts.length === 1) return parts[0].slice(0, 2).toUpperCase();
    return (parts[0][0] + parts[parts.length - 1][0]).toUpperCase();
}

function money(n: number, currency = "USD") {
    try {
        return new Intl.NumberFormat("en-US", { style: "currency", currency: currency || "USD", maximumFractionDigits: 0 }).format(n);
    } catch {
        return `$${Math.round(n).toLocaleString()}`;
    }
}

function fmtDate(d: string | Date) {
    try {
        return new Date(d).toLocaleDateString("en-US", { month: "short", day: "numeric" });
    } catch {
        return "";
    }
}
