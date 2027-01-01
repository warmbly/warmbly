import { useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { CheckIcon, Loader2Icon, MessageSquareReplyIcon, Undo2Icon } from "lucide-react";
import toast from "react-hot-toast/headless";
import { Dialog, DialogContent, DialogDescription, DialogTitle, DialogTrigger } from "@/components/ui/dialog";
import { useAccessRestricted, useScopeReadOnly } from "@/hooks/usePermission";
import { markExternalReply, undoExternalReply } from "@/lib/api/client/app/campaigns/externalReply";
import type { AppError } from "@/lib/api/client/normalizeError";
import { replyChannels, type ExternalReply } from "@/lib/api/models/app/contacts/Contact";
import type MiniCampaign from "@/lib/api/models/app/campaigns/MiniCampaign";
import buildError from "@/lib/helper/buildError";

type Props = {
    campaign: MiniCampaign;
    ids: string[];
    name: string;
    reply?: ExternalReply;
    compact?: boolean;
    readOnly?: boolean;
    onDone?: () => void;
};

const badge = "inline-flex max-w-full items-center gap-1 rounded-md bg-teal-50 px-2 py-1 min-h-6 wrap-anywhere text-[11px] font-medium text-teal-800";
const scopeLabels = {
    campaign: "Stop in this campaign",
    all_active: "Stop here and in all active campaigns",
    none: "Keep follow-ups as scheduled",
};

export default function ExternalReplyButton(props: Props) {
    const { reply, compact } = props;
    const scopeReadOnly = useScopeReadOnly("MANAGE_CAMPAIGNS");
    const readOnly = props.readOnly || scopeReadOnly;
    // Keep an open action tied to the selection and reply the customer saw.
    const [target, setTarget] = useState<Props | null>(null);
    const label = reply ? `Replied · ${replyChannels[reply.source]}` : "Mark as replied";
    if (readOnly && !reply) return null;
    const action = readOnly ? "View details" : "View or undo";
    return (
        <Dialog open={!!target} onOpenChange={(open) => setTarget(open ? props : null)}>
            <DialogTrigger asChild>
                <button
                    type="button"
                    title={reply ? `${label} · ${action}` : label}
                    aria-label={reply ? `${label}. ${action}` : label}
                    className={reply ? `${badge} hover:bg-teal-100` : compact
                        ? "size-6 inline-flex items-center justify-center rounded text-slate-500 hover:bg-teal-50 hover:text-teal-700"
                        : "inline-flex shrink-0 items-center gap-1 h-6 px-2 rounded-md border border-slate-200 bg-white hover:border-slate-300 text-[11px] font-medium text-slate-700 hover:text-slate-900"}
                >
                    {reply ? <CheckIcon className="size-3 shrink-0" /> : <MessageSquareReplyIcon className="size-3.5" />}
                    {(reply || !compact) && <span>{label}</span>}
                </button>
            </DialogTrigger>
            {target && <ReplyDialog {...target} readOnly={readOnly} close={() => setTarget(null)} />}
        </Dialog>
    );
}

function ReplyDialog({ campaign, ids, name, reply, close, onDone, readOnly }: Props & { close: () => void }) {
    const [source, setSource] = useState<ExternalReply["source"]>();
    const [scope, setScope] = useState<ExternalReply["stop_scope"]>("campaign");
    const [note, setNote] = useState("");
    const restricted = useAccessRestricted();
    const client = useQueryClient();
    const mutation = useMutation<{ changed: number }, AppError>({
        mutationFn: async () => {
            if (reply) return undoExternalReply(campaign.id, ids[0], reply.id);
            if (!source) throw new Error("Choose a channel.");
            return markExternalReply(campaign.id, ids, { source, stop_scope: scope, note: note.trim() });
        },
        onSuccess: ({ changed }) => {
            void client.invalidateQueries({ queryKey: ["contacts"] });
            void client.invalidateQueries({ queryKey: ["analytics", "campaigns", campaign.id] });
            const skipped = ids.length - changed;
            if (reply) toast.success(changed ? "Reply removed" : "This reply was already removed");
            else if (!changed) toast.success("Already marked as replied");
            else toast.success(`${changed === 1 ? "Reply recorded" : `${changed} replies recorded`}${skipped ? ` · ${skipped} already marked` : ""}`);
            close();
            onDone?.();
        },
    });
    const blocked = restricted && reply?.stop_scope === "all_active";
    return (
        <DialogContent
            aria-modal="true"
            overlayClassName="z-[129] bg-slate-900/30"
            onEscapeKeyDown={(event) => { if (mutation.isPending) event.preventDefault(); }}
            onInteractOutside={(event) => { if (mutation.isPending) event.preventDefault(); }}
            className="z-[130] sm:max-w-[430px] grid-cols-1 gap-4 p-5 text-slate-900 bg-white"
            showCloseButton={!mutation.isPending}
        >
            <div className="space-y-1.5 pr-5">
                <DialogTitle className="text-[15px]">{reply ? `Replied · ${replyChannels[reply.source]}` : "Mark as replied"}</DialogTitle>
                <DialogDescription className="text-xs text-slate-500 break-words">{name} · {campaign.name}</DialogDescription>
            </div>
            {reply ? (
                <div className="space-y-2 text-[13px] text-slate-700">
                    <p className="wrap-anywhere">Recorded by {reply.recorded_by} on {new Date(reply.recorded_at).toLocaleString()}.</p>
                    {reply.note && <p className="whitespace-pre-wrap break-words rounded-md bg-slate-50 p-3">{reply.note}</p>}
                    {!readOnly && <p>{blocked ? "Ask a workspace manager to undo this reply across campaigns." :
                        reply.stop_scope === "none" ? "Undo removes this response from reporting. Follow-ups stay as scheduled." :
                        `Undo removes this response from reporting and can resume follow-ups ${reply.stop_scope === "all_active" ? "in every campaign paused by this reply" : "in this campaign"}. Other pauses stay in place.`}</p>}
                </div>
            ) : (
                <>
                    <fieldset className="min-w-0" disabled={mutation.isPending}>
                        <legend className="text-xs font-medium mb-2">How did they respond?</legend>
                        <div className="flex flex-wrap gap-1.5">
                            {(Object.keys(replyChannels) as ExternalReply["source"][]).map((key) => (
                                <button
                                    type="button" key={key} aria-pressed={key === source} onClick={() => setSource(key)}
                                    className={`rounded-md px-3 h-8 border text-xs font-medium transition-colors ${key === source ? "bg-slate-900 border-slate-900 text-white" : "border-slate-200 hover:bg-slate-50"}`}
                                >{replyChannels[key]}</button>
                            ))}
                        </div>
                    </fieldset>
                    <label className="grid gap-1.5 text-xs font-medium">
                        Follow-ups
                        <select disabled={mutation.isPending} value={scope} onChange={(e) => setScope(e.target.value as ExternalReply["stop_scope"])}
                            className="min-w-0 w-full h-9 rounded-md border border-slate-200 bg-white px-2 font-normal">
                            <option value="campaign">{scopeLabels.campaign}</option>
                            {!restricted && <option value="all_active">{scopeLabels.all_active}</option>}
                            <option value="none">{scopeLabels.none}</option>
                        </select>
                    </label>
                    <label className="grid gap-1.5 text-xs font-medium">
                        Note (optional)
                        <textarea disabled={mutation.isPending} value={note} onChange={(e) => setNote(e.target.value)} maxLength={500}
                            placeholder="What did they say?" rows={2}
                            className="w-full resize-y rounded-md border border-slate-200 p-2 text-[13px] font-normal" />
                    </label>
                    <p className="text-xs leading-relaxed text-slate-500">
                        Counts as an external reply in this campaign. Your email reply rate stays the same.
                        {ids.length > 1 && " Leads already marked manually will be skipped."}
                    </p>
                </>
            )}
            {mutation.isError && <p role="alert" className="text-xs text-red-700">{buildError(mutation.error)}</p>}
            <div className="flex items-center justify-end gap-2">
                <button type="button" onClick={close} disabled={mutation.isPending} className="h-8 px-3 rounded-md text-xs text-slate-600 hover:bg-slate-50">
                    {reply ? "Close" : "Cancel"}
                </button>
                {!readOnly && !blocked && (
                    <button type="button" disabled={mutation.isPending || (!reply && !source)} onClick={() => mutation.mutate()}
                        className="inline-flex items-center gap-1.5 h-8 rounded-md bg-slate-900 px-3 text-xs font-medium text-white hover:bg-slate-800 disabled:opacity-50">
                        {mutation.isPending ? <Loader2Icon className="size-3 animate-spin" /> : reply ? <Undo2Icon className="size-3" /> : <CheckIcon className="size-3" />}
                        {reply ? "Undo reply" : "Mark as replied"}
                    </button>
                )}
            </div>
        </DialogContent>
    );
}
