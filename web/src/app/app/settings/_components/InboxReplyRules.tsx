import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import toast from "react-hot-toast/headless";
import { Button } from "@/components/ui/button";
import { TextInput } from "@/components/ui/field";
import { SelectMenu } from "@/components/ui/select-menu";
import { Textarea } from "@/components/ui/textarea";
import { usePermission } from "@/hooks/usePermission";
import { useAutosave } from "@/hooks/useAutosave";
import { useRegisterUnsaved } from "@/hooks/context/unsaved";
import { pipelinesQuery } from "@/lib/api/hooks/app/crm/pipelines/usePipelines";
import type { AutomaticReplies } from "@/lib/api/models/app/organizations/Organization";
import { ToggleRow } from "./SectionShell";

const replies = [
    { field: "interested", title: "Interested", hint: "They agree to take the next step." },
    { field: "details", title: "More information", hint: "They ask for details before deciding." },
    { field: "meeting", title: "Meeting request", hint: "They ask for a call or demo. Your booking link follows this text." },
] as const;

function invalidLink(value: string) {
    try {
        const url = new URL(value);
        return url.protocol !== "https:" || !url.hostname || !!url.username || !!url.password || /[\s\\]/.test(value);
    } catch {
        return true;
    }
}

export default function InboxReplyRules({ saved, allReplies, disabled, save }: {
    saved: AutomaticReplies;
    allReplies: boolean;
    disabled: boolean;
    save: (rules: AutomaticReplies) => Promise<void>;
}) {
    const [rules, setRules] = useState(saved);
    const [open, setOpen] = useState(false);
    const canInbox = usePermission("ACCESS_UNIBOX");
    const canAI = usePermission("USE_AI");
    const canManageContacts = usePermission("MANAGE_CONTACTS");
    const canViewContacts = usePermission("VIEW_CONTACTS");
    const canAdvance = canViewContacts && canManageContacts;
    const pipelines = useQuery({ ...pipelinesQuery, enabled: open && canAdvance && canInbox && canAI });
    const options = (pipelines.data ?? []).filter((p) => !p.external).flatMap((p) =>
        (p.stages ?? []).filter((s) => !s.closed).map((s) => ({ value: s.id, label: s.name, group: p.name, pipeline: p.id })),
    );
    const count = replies.filter(({ field }) => saved[field]).length;
    const active = replies.some(({ field }) => rules[field]?.trim());
    const link = rules.booking_url?.trim() ?? "";
    const meeting = !!rules.meeting?.trim();
    const error = meeting && !link ? "Add a booking link to send this reply."
        : link && !meeting ? "Add a meeting reply or remove the link."
        : link && invalidLink(link) ? "Use a public HTTPS link without spaces or credentials."
        : rules.stage_id && !canAdvance && active ? "You need contact access to save a deal stage." : "";
    const edits = useAutosave({
        value: rules,
        enabled: false,
        save: async (value) => {
            if (error || disabled) throw new Error(error || "Cannot save while another change is pending.");
            await save(active ? value : {});
            toast.success(active ? "Reply rules saved" : "Automatic replies turned off");
        },
    });
    useRegisterUnsaved(edits, () => setRules(edits.savedValue));
    const busy = disabled || edits.status === "saving";

    return (
        <div className="space-y-3 border-t border-slate-200 pt-3">
            <div className="flex flex-wrap items-center gap-2">
                <h4 className="text-[12.5px] font-medium text-slate-900">Automatic replies</h4>
                <span className="text-[11.5px] text-slate-500">
                    {count === 0 ? "Off" : count === 1 ? "1 rule saved" : count + " rules saved"}
                </span>
                {canInbox && canAI && (
                    <Button type="button" size="sm" variant="outline" aria-expanded={open} className="ml-auto h-7 text-xs"
                        onClick={() => setOpen(!open)}>
                        {open ? "Hide rules" : count ? "Edit rules" : "Set up rules"}
                    </Button>
                )}
            </div>
            <p className="text-[11.5px] leading-relaxed text-slate-500">
                {canInbox && canAI
                    ? "The inbox agent needs automatic access to Reply to threads under Agents & automation. Inbox tagging must identify a confident match."
                    : "You need access to the unified inbox and AI to configure automatic replies."}
                {" "}Manage return dates, campaign stops and follow-up tasks in{" "}
                <Link to="/app/settings/sending" className="text-sky-700 hover:underline">Sending</Link>.
            </p>
            {open && canInbox && canAI && (
                <div className="space-y-3 rounded-md border border-slate-200 p-3">
                    <p className="text-[12px] leading-relaxed text-slate-700">
                        Write the exact text to send without review. Leave a field blank to keep that category in review.
                        Pricing, complaints and uncertain replies always stay with your team.
                    </p>
                    {replies.map(({ field, title, hint }) => (
                        <label key={field} className="block space-y-1">
                            <span className="block text-[12.5px] font-medium text-slate-900">{title}</span>
                            <span className="block text-[11.5px] text-slate-500">{hint}</span>
                            <Textarea maxLength={2000} value={rules[field] ?? ""} rows={2} placeholder="Review manually"
                                onChange={(e) => setRules({ ...rules, [field]: e.target.value })}
                                disabled={busy} className="min-h-12 rounded-md border-slate-200 md:text-[12.5px]" />
                        </label>
                    ))}
                    <TextInput value={rules.booking_url ?? ""} type="url" aria-label="Booking link"
                        placeholder="https://example.com/book" className="w-full" disabled={busy}
                        onChange={(booking_url) => setRules({ ...rules, booking_url })} invalid={!!error}
                        maxLength={2048} />
                    {error && <p role="alert" className="text-xs text-rose-700">{error}</p>}
                    {allReplies && (
                        <ToggleRow label="Use these rules outside campaigns"
                            description="Include direct conversations a workspace mailbox started with a contact."
                            checked={!!rules.other_conversations}
                            onChange={(other_conversations) => setRules({ ...rules, other_conversations })}
                            disabled={busy || !active} />
                    )}
                    {canAdvance && (
                        <div className="space-y-1">
                            <p className="text-[12.5px] font-medium text-slate-900">Advance an open deal</p>
                            <p className="text-[11.5px] text-slate-500">
                                After queueing a reply, move the newest open deal forward in this pipeline. Requires automatic record updates.
                            </p>
                            <SelectMenu aria-label="Deal stage" fullWidth disabled={busy || !active}
                                placeholder="Stage unavailable" value={rules.stage_id ?? ""}
                                options={[{ value: "", label: "Leave deals unchanged" }, ...options]}
                                onChange={(stage) => setRules({ ...rules, stage_id: stage || undefined,
                                    pipeline_id: options.find((option) => option.value === stage)?.pipeline })} />
                            {pipelines.isError && <p role="alert" className="text-xs text-rose-700">Could not load pipeline stages.</p>}
                        </div>
                    )}
                </div>
            )}
            {(open || edits.dirty) && (
                <div className="flex flex-wrap items-center justify-end gap-2">
                    {edits.status === "error" && (
                        <p role="alert" className="mr-auto text-xs text-rose-700">Could not save your reply rules. Check your settings and try again.</p>
                    )}
                    {count > 0 && !edits.dirty && (
                        <Button size="sm" variant="ghost" type="button" className="h-7 text-xs" disabled={busy}
                            onClick={() => setRules({})}>Clear rules</Button>
                    )}
                    {edits.dirty && (
                        <Button size="sm" variant="ghost" type="button" className="h-7 text-xs" disabled={busy}
                            onClick={() => setRules(saved)}>Cancel changes</Button>
                    )}
                    <Button size="sm" type="button" className="h-7 bg-sky-600 text-xs text-white hover:bg-sky-700"
                        disabled={busy || !edits.dirty || !!error} onClick={() => edits.retry()}>
                        {edits.status === "saving" ? "Saving…" : active ? "Save automatic replies" : count ? "Turn off automatic replies" : "Save rules"}
                    </Button>
                </div>
            )}
        </div>
    );
}
