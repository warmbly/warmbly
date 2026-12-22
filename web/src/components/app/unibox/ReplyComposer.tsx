// Reply composer.
//
// Mounted on demand by ThreadView when the user clicks "Reply" on a
// specific message. Not pinned to the bottom by default, and it does
// not pre-populate body text. The user only sees this when they have
// already committed to writing a reply to a particular message.
//
// Layout: a one-line target strip at the top (Reply/Forward to name and
// subject, plus dismiss), then plain header rows (To with Cc/Bcc toggles,
// From, unlabelled Subject), the body textarea, the optional signature
// preview, the forwarded message when forwarding, and the action bar
// (Send / Schedule / Pause follow-ups / Template / Discard).
//
// A forward sends only its message's id; the server attaches the message, so the note is optional.
//
// From defaults to the mailbox holding the message and can be switched to any
// active mailbox; the backend keeps the provider thread only for a mailbox
// that holds it, so a switched reply threads on its headers alone.
//
// With recovered history, the send shortcut focuses the explicit send action.

import React from "react";
import { AnimatePresence, motion } from "framer-motion";
import {
    CheckIcon,
    ChevronDownIcon,
    ClockIcon,
    CornerUpLeftIcon,
    FileTextIcon,
    InfoIcon,
    Loader2Icon,
    PenLineIcon,
    SendIcon,
    XIcon,
} from "lucide-react";
import toast from "react-hot-toast/headless";
import sendReply from "@/lib/api/client/app/unibox/sendReply";
import { DateTimePicker } from "@/components/ui/DateTimePicker";
import useTemplates from "@/lib/api/hooks/app/templates/useTemplates";
import TemplatePickerContent from "./TemplatePicker";
import InsertBookingLink from "./InsertBookingLink";
import ContactRecipientField from "./compose/ContactRecipientField";
import ForwardedMessage from "./ForwardedMessage";
import QuotedMessage from "./QuotedMessage";
import useCurrentOrganization from "@/lib/api/hooks/app/organizations/useCurrentOrganization";
import MailboxPicker from "./compose/MailboxPicker";
import useComposeCandidates from "@/lib/api/hooks/app/unibox/useComposeCandidates";
import usePauseFollowUps, { type FollowUpTargets } from "@/lib/api/hooks/app/campaigns/usePauseFollowUps";
import PauseFollowUpsMenu from "./PauseFollowUpsMenu";
import { followUpPauseUntil, tickedCampaigns, type FollowUpPause } from "@/lib/leadHold";
import useUniboxOverview from "@/lib/api/hooks/app/unibox/useUniboxOverview";
import { resolveSendAt, useOutboxStore } from "@/hooks/useOutboxStore";
import { useUserProfile } from "@/hooks/context/user";
import { useAppStore } from "@/stores";
import { useFitTextarea } from "@/hooks/useFitTextarea";
import useDraftReply from "@/lib/api/hooks/app/unibox/useDraftReply";
import AIDraftBar, { useAIDraft } from "@/components/app/ai/AIDraftBar";
import TextareaAIEdit from "@/components/app/ai/TextareaAIEdit";
import TextareaAICaret from "@/components/app/ai/TextareaAICaret";
import type UniboxEmail from "@/lib/api/models/app/unibox/UniboxEmail";
import {
    PopoverMenu,
    PopoverMenuContent,
    PopoverMenuItem,
    PopoverMenuLabel,
    PopoverMenuTrigger,
    PopoverMenuSeparator,
} from "@/components/ui/popover-menu";
import { cn } from "@/lib/utils";
import { useAccessRestricted } from "@/hooks/usePermission";
import {
    bodyHasContent,
    bodyTooLong,
    capPlain,
    htmlHasContent,
    outgoingParts,
    restoreBody,
    withTemplate,
    withText,
} from "@/lib/email/composerBody";
import { useComposerBody } from "@/lib/email/useComposerBody";
import { HtmlBody, HtmlModeToggle } from "./compose/HtmlBody";
import type Template from "@/lib/api/models/app/templates/Template";
import { bareEmail, nameFromAddr } from "@/lib/helper/emailAddress";
import {
    loadReplyDraft,
    replyDraftKey,
    type ReplyMode,
    type ReplySeed,
} from "@/lib/unibox/replyDraft";

import { useReplyDraft } from "@/lib/unibox/useReplyDraft";
import { mailboxAddresses, replyRecipients } from "@/lib/unibox/replyRecipients";
import { summarizeAddresses } from "@/lib/unibox/messageDetails";
import useUniboxEmail, { useReplyHistory } from "@/lib/api/hooks/app/unibox/useUniboxEmail";
import { answerAddress, replyInboxSender } from "@/lib/unibox/replyInbox";
import { errorMessage } from "@/lib/errors/message";
import { shortcutLabel } from "@/components/ui/shortcut-tooltip";

export type { ReplyMode, ReplySeed } from "@/lib/unibox/replyDraft";

interface ReplyComposerProps {
    threadId: string;
    replyTo: UniboxEmail;
    mode: ReplyMode;
    seed?: ReplySeed;
    /** Put the cursor in the body on open, as a mail client does when you ask to reply. */
    autoFocus?: boolean;
    onClose: () => void;
}

const SCHEDULE_PRESETS: { label: string; at: () => Date }[] = [
    { label: "In 1 hour", at: () => offsetHours(1) },
    { label: "In 3 hours", at: () => offsetHours(3) },
    { label: "Tomorrow 9:00", at: () => atHour(1, 9) },
    { label: "Tomorrow 17:00", at: () => atHour(1, 17) },
    { label: "Monday 9:00", at: () => nextMonday9() },
];

// Body length cap. Generous; real replies rarely come close.
const MAX_BODY_LEN = 4000;

// Server cap (GCP Cloud Tasks 30-day ceiling, minus a day of
// clock-skew headroom). Mirrored client-side so users get an inline
// error instead of a 400 from the API.
const MAX_SCHEDULE_MS = 29 * 24 * 60 * 60 * 1000;

function offsetHours(h: number): Date {
    const d = new Date();
    d.setHours(d.getHours() + h);
    return d;
}
function atHour(dayOffset: number, hour: number): Date {
    const d = new Date();
    d.setDate(d.getDate() + dayOffset);
    d.setHours(hour, 0, 0, 0);
    return d;
}
function nextMonday9(): Date {
    const d = new Date();
    const dow = d.getDay();
    const delta = ((1 - dow + 7) % 7) || 7;
    d.setDate(d.getDate() + delta);
    d.setHours(9, 0, 0, 0);
    return d;
}

function toLocalInput(d: Date): string {
    const pad = (n: number) => String(n).padStart(2, "0");
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
}
function defaultCustomScheduleValue(): string {
    return toLocalInput(offsetHours(2));
}

function formatFriendly(d: Date): string {
    const now = new Date();
    const sameDay =
        d.getFullYear() === now.getFullYear() &&
        d.getMonth() === now.getMonth() &&
        d.getDate() === now.getDate();
    const time = d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });
    if (sameDay) return `today, ${time}`;
    return d.toLocaleString(undefined, {
        month: "short",
        day: "numeric",
        hour: "2-digit",
        minute: "2-digit",
    });
}

function looksLikeEmail(s: string): boolean {
    return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(s.trim());
}

// The subject a reply or forward starts with, prefixed once like mail clients do.
function replySubject(replyTo: UniboxEmail, mode: ReplyMode): string {
    const subjectBase = replyTo.subject?.trim() || "";
    if (mode === "forward") {
        return /^fwd?:/i.test(subjectBase) ? subjectBase : `Fwd: ${subjectBase || "(no subject)"}`;
    }
    return /^re:/i.test(subjectBase) ? subjectBase : `Re: ${subjectBase || "(no subject)"}`;
}

export function ReplyComposer({ threadId, replyTo, mode, seed, autoFocus, onClose }: ReplyComposerProps) {
    const accounts = useAppStore((s) => s.emails);
    const { user } = useUserProfile();
    const orgId = useAppStore((s) => s.currentOrganization?.id);
    const orgTimezone = useCurrentOrganization().data?.timezone;
    const addOutbox = useOutboxStore((s) => s.add);

    const isReply = mode !== "forward";
    const initialSubject = replySubject(replyTo, mode);
    // Addressed from the full envelope (Reply-To, Cc), which is usually cached
    // because the thread opened the message; until it loads, From stands in.
    const ownAddresses = React.useMemo(() => mailboxAddresses(accounts), [accounts]);
    const replyDetail = useUniboxEmail(replyTo.id, isReply);
    const addressed = replyRecipients(replyTo, replyDetail.data, mode, ownAddresses);
    const addressedKey = JSON.stringify(addressed);

    const draftKey = orgId ? replyDraftKey(user.id, orgId, threadId, replyTo.id, mode) : null;
    // A cancelled undo-send seed wins over a stored draft.
    const [restored] = React.useState<ReplySeed | null>(
        () => seed ?? (draftKey ? loadReplyDraft(draftKey) : null),
    );

    const bodyState = useComposerBody(restored?.body ?? "", restored?.body_html);
    const { body, setBody, html } = bodyState;
    const setBodyValue = bodyState.setValue;
    const [subject, setSubject] = React.useState(restored?.subject ?? initialSubject);
    // A draft saved before the envelope loaded holds only a guess, so it is addressed afresh.
    const kept = restored?.recipients_unresolved ? null : restored;
    const [to, setTo] = React.useState<string[]>(kept?.to ?? addressed.to);
    const [cc, setCc] = React.useState<string[]>(kept?.cc ?? addressed.cc);
    const [bcc, setBcc] = React.useState<string[]>(restored?.bcc ?? []);
    const [showCc, setShowCc] = React.useState((kept?.cc ?? addressed.cc).length > 0);
    // Recipients follow the envelope as it loads until the sender changes them; a restored draft keeps its own unless they were saved as a guess.
    const autoAddressed = React.useRef<string | null>(kept ? null : addressedKey);
    const recipientsNow = React.useRef({ to, cc });
    recipientsNow.current = { to, cc };
    React.useEffect(() => {
        const last = autoAddressed.current;
        if (last === null || last === addressedKey) return;
        const prev = JSON.parse(last) as { to: string[]; cc: string[] };
        if (JSON.stringify(recipientsNow.current) !== JSON.stringify({ to: prev.to, cc: prev.cc })) {
            autoAddressed.current = null;
            return;
        }
        const next = JSON.parse(addressedKey) as { to: string[]; cc: string[] };
        autoAddressed.current = addressedKey;
        setTo(next.to);
        setCc(next.cc);
        if (next.cc.length > 0) setShowCc(true);
    }, [addressedKey]);
    const [showBcc, setShowBcc] = React.useState((restored?.bcc.length ?? 0) > 0);
    // A reply quotes the message it answers, like every mail client, unless switched off.
    const [quoteOn, setQuoteOn] = React.useState(!restored?.quote_off);
    const [savedParents, setSavedParents] = React.useState(restored?.quote_history_ids);
    const wantHistory = isReply && quoteOn && !replyDetail.data?.body_truncated &&
        (!!savedParents?.length || !!replyTo.reply_parent_id || !!replyDetail.data?.in_reply_to?.some((id) => id.trim()));
    const historyDetail = useReplyHistory(replyTo.id, wantHistory);
    const loadingHistory = wantHistory && (historyDetail.isPending || historyDetail.isFetching);
    const available = wantHistory && !historyDetail.isError ? historyDetail.data : undefined;
    const parentIds = available?.messages.map((m) => m.id) ?? [];
    // Undo must not change the quoted chain, even if more mail has since synced.
    const historyChanged = isReply && quoteOn && !loadingHistory && !!savedParents?.length &&
        (savedParents.length !== parentIds.length || savedParents.some((id, i) => parentIds[i] !== id));
    const history = historyChanged || savedParents?.length === 0 ? undefined : available;
    const withHistory = !!history?.messages.length;
    // The mailbox holding the message is the default sender, unless it is a
    // shared reply inbox: then the mailbox that emailed them answers, so they
    // keep hearing from one address. Picking another is a per-draft override.
    const threadAccountId = replyTo.account_id ?? "";
    const answersMailboxId = isReply ? replyTo.answers_mailbox_id : undefined;
    const defaultAccountId = React.useMemo(
        () => replyInboxSender(accounts, threadAccountId, answersMailboxId) ?? threadAccountId,
        [accounts, threadAccountId, answersMailboxId],
    );
    // A saved pick whose mailbox has since gone falls back to the default.
    const accountsRef = React.useRef(accounts);
    accountsRef.current = accounts;
    const resolveSender = React.useCallback(
        (id: string | undefined) =>
            id && (accountsRef.current.length === 0 || accountsRef.current.some((a) => a.id === id)) ? id : null,
        [],
    );
    // Until someone chooses, From is the default, so it follows the mailbox list as it loads.
    const [chosenSender, chooseSender] = React.useState<string | null>(() => resolveSender(restored?.email_account_id));
    const accountId = chosenSender ?? defaultAccountId;
    const [isSending, setIsSending] = React.useState(false);
    const sending = React.useRef(false);
    const sendButton = React.useRef<HTMLButtonElement>(null);
    // Recipients still equal to a guess made without the envelope stay marked, so a restored draft re-addresses them.
    const guessedRecipients =
        isReply && autoAddressed.current !== null && !replyDetail.data && JSON.stringify({ to, cc }) === addressedKey;
    // body_html only when there is HTML, so a plain or empty draft serializes as it always has.
    const draftValue: ReplySeed = {
        to,
        cc,
        bcc,
        subject,
        body,
        ...(html ? { body_html: html } : {}),
        email_account_id: accountId,
        ...(quoteOn ? { quote_history_ids: savedParents } : { quote_off: true as const }),
        ...(guessedRecipients ? { recipients_unresolved: true as const } : {}),
    };
    // The quote choice alone is not a draft: removing it from an empty reply saves nothing.
    const draft = useReplyDraft(draftKey, draftValue, {
        to: addressed.to, cc: addressed.cc, bcc: [], subject: initialSubject, body: "", email_account_id: defaultAccountId,
        ...(quoteOn ? { quote_history_ids: savedParents } : { quote_off: true as const }),
        ...(guessedRecipients ? { recipients_unresolved: true as const } : {}),
    });
    const closeKeepingDraft = () => {
        if (!draft.flush()) {
            toast.error("Could not save this draft in your browser. Keep a copy before leaving.");
            return;
        }
        onClose();
    };

    const [scheduleOpen, setScheduleOpen] = React.useState(false);
    const [customMode, setCustomMode] = React.useState(false);
    const [customValue, setCustomValue] = React.useState(defaultCustomScheduleValue);
    const [templateOpen, setTemplateOpen] = React.useState(false);

    // Context-grounded AI reply draft. Types itself into the composer through
    // the draft bar (Keep / Adjust / Retry / Discard); the human sends.
    const draftReplyMut = useDraftReply();
    const bodyRef = React.useRef<HTMLTextAreaElement>(null);
    const bodyBoxRef = React.useRef<HTMLDivElement>(null);
    // Typing straight after Reply goes into the reply, never to the reader's shortcuts.
    React.useEffect(() => {
        if (!autoFocus) return;
        const field = bodyRef.current ?? bodyBoxRef.current?.querySelector<HTMLElement>("textarea, [contenteditable='true']");
        field?.focus({ preventScroll: true });
        // Also when Reply is pressed on a draft that was restored without focus.
    }, [autoFocus]);
    useFitTextarea(bodyRef, html === null ? body : undefined);
    const generateDraft = React.useCallback(
        (instruction?: string) =>
            draftReplyMut.mutateAsync({
                thread_id: threadId,
                instruction,
                idempotency_key: crypto.randomUUID(),
            }),
        [draftReplyMut, threadId],
    );
    const aiDraft = useAIDraft({
        value: body,
        onChange: setBody,
        generate: generateDraft,
        maxLen: MAX_BODY_LEN,
    });

    // A different target message or mode is a different compose session, and
    // the thread keys this component on both, so one arrives as a fresh mount
    // with fresh initial state. The only thing that changes in place is `seed`:
    // a cancelled undo-send puts the draft back while the composer stays open.
    //
    // Nothing derived from `replyTo` belongs in these dependencies. The thread
    // rebuilds its message objects on every render, so `initial` is a new value
    // each time, and the thread re-renders constantly while it is open (a
    // teammate's presence diff, an arriving mail, a mark-seen, any realtime
    // invalidation). Depending on it cleared the body between keystrokes, which
    // made a reply impossible to type.
    const resumeDraft = draft.resume;
    React.useEffect(() => {
        if (!seed) return;
        resumeDraft();
        autoAddressed.current = null;
        setSubject(seed.subject);
        setTo(seed.to);
        setCc(seed.cc);
        setBcc(seed.bcc);
        setShowCc(seed.cc.length > 0);
        setShowBcc(seed.bcc.length > 0);
        setBodyValue(restoreBody(seed.body, seed.body_html));
        chooseSender(resolveSender(seed.email_account_id));
        setQuoteOn(!seed.quote_off);
        setSavedParents(seed.quote_history_ids);
    }, [seed, resumeDraft, resolveSender, setBodyValue]);

    // The full Inbox record (signature_html, signature_plain, etc) of the
    // chosen sender, from the global emails store.
    const mailbox = accounts.find((a) => a.id === accountId);
    const switchedMailbox = !!defaultAccountId && accountId !== defaultAccountId;
    // From is the mailbox that emailed them rather than the reply inbox holding the message.
    const answeringFromSender = !switchedMailbox && defaultAccountId !== threadAccountId;
    // A queued send from an inactive or removed mailbox cannot leave, so Send
    // waits for a sender that can.
    const senderProblem = !accountId
        ? null
        : mailbox
          ? mailbox.status !== "active"
              ? `${mailbox.email} is not active, so it cannot send. Pick another mailbox in From, or reconnect it under Emails.`
              : null
          : accounts.length > 0
            ? "This mailbox is no longer connected. Pick another mailbox in From."
            : null;
    const threadMailbox = accounts.find((a) => a.id === threadAccountId);
    const defaultMailbox = accounts.find((a) => a.id === defaultAccountId);

    // Scored like compose (history with the recipient, today's budget, auth),
    // fetched once From is opened: most replies keep the default mailbox.
    const [wantCandidates, setWantCandidates] = React.useState(false);
    const primary = to.length > 0 ? bareEmail(to[0]) : "";
    const candidatesQ = useComposeCandidates(primary, wantCandidates);

    // Holds the recipient's follow-ups once a reply is accepted; a forward goes to someone else.
    // The thread's lead stands in only for the person who wrote the message being answered.
    const answered = [replyTo.from ?? "", ...(replyDetail.data?.ReplyTo ?? [])].map((a) => bareEmail(a).toLowerCase());
    const answeringSender = !!primary && answered.includes(primary.toLowerCase());
    const followUps = usePauseFollowUps(
        isReply && primary ? primary : undefined,
        answeringSender ? { threadId } : undefined,
    );
    const [followUpPause, setFollowUpPause] = React.useState<FollowUpPause | null>(null);
    // Unticked rather than ticked, so a campaign that appears later is included.
    const [followUpSkip, setFollowUpSkip] = React.useState<string[]>([]);
    const { pauseAll } = followUps;
    const applyFollowUpPause = async (p: FollowUpPause, t: FollowUpTargets, sendsAt?: Date) => {
        const { paused, failed } = await pauseAll(t, followUpPauseUntil(p, sendsAt));
        if (failed > 0) {
            toast.error(
                paused > 0
                    ? `Follow-ups paused in ${paused} of ${t.campaigns.length} campaigns. Check the contact panel.`
                    : "Reply queued, but its follow-ups could not be paused. Check the contact panel.",
            );
        } else if (paused === 0) {
            toast.success("Their follow-ups were already on hold");
        } else {
            toast.success(p.days == null ? "Follow-ups paused until you resume them" : `Follow-ups paused ${p.label.toLowerCase()}`);
        }
    };

    const templatesQuery = useTemplates();
    // Templates and booking links are workspace registries a restricted member does not reach.
    const restricted = useAccessRestricted();

    // Scheduled-sends pending cap. Disable the Schedule button at 100%
    // so users cannot queue a send that would 429 server-side. Cached
    // read; the page already mounts useUniboxOverview.
    const overview = useUniboxOverview();
    const scheduledUsed = overview.data?.scheduled_pending ?? 0;
    const scheduledCap = overview.data?.scheduled_pending_max ?? 0;
    const scheduleAtCap = scheduledCap > 0 && scheduledUsed >= scheduledCap;

    const htmlTooLong = React.useMemo(() => bodyTooLong(bodyState.value), [bodyState.value]);
    // A forward's note is optional: the forwarded message is the content.
    const hasBody = React.useMemo(() => bodyHasContent(bodyState.value), [bodyState.value]);
    const hasContent = hasBody || mode === "forward";
    // Recipients come from the full envelope (Reply-To, Cc), restored drafts included.
    const awaitingEnvelope = isReply && replyDetail.isPending;
    // A failed load leaves From-based guesses; they send only once the sender retries or edits them.
    const envelopeFailed =
        isReply && replyDetail.isError && autoAddressed.current !== null && JSON.stringify({ to, cc }) === addressedKey;
    const canSend =
        hasContent &&
        !awaitingEnvelope &&
        !loadingHistory &&
        !historyChanged &&
        !envelopeFailed &&
        !htmlTooLong &&
        to.length > 0 &&
        to.every(looksLikeEmail) &&
        !!accountId &&
        !senderProblem &&
        !isSending;

    const send = async (scheduledAt?: Date) => {
        // One reply at a time: the fields stay editable, but another submission waits for this one.
        if (sending.current) return;
        if (!canSend) {
            if (awaitingEnvelope) {
                toast.error("Still loading who the message went to");
                return;
            }
            if (loadingHistory) {
                toast.error("Still loading the quoted history");
                return;
            }
            if (historyChanged) {
                toast.error("Choose which messages to quote before sending");
                return;
            }
            if (envelopeFailed) {
                toast.error("Couldn't load who the message went to. Retry, or check the recipients");
                return;
            }
            if (!hasContent) {
                toast.error("Body is empty");
                return;
            }
            if (to.length === 0) {
                toast.error("Add at least one recipient");
                return;
            }
            if (!to.every(looksLikeEmail)) {
                toast.error("Recipient email looks invalid");
                return;
            }
            if (!accountId) {
                toast.error("Couldn't resolve the sending mailbox");
                return;
            }
            if (senderProblem) {
                toast.error(senderProblem);
                return;
            }
            if (htmlTooLong) {
                toast.error("This email's HTML is too long to send");
                return;
            }
        }

        const submittedDraft = draftValue;
        const quoteMessage = isReply && quoteOn && !replyDetail.data?.body_truncated;
        const parts = outgoingParts(bodyState.value);
        const pauseWith = isReply ? followUpPause : null;
        const pauseTargets = {
            ...followUps.targets,
            campaigns: tickedCampaigns(followUps.targets.campaigns, followUpSkip),
        };
        draft.flush();
        sending.current = true;
        setIsSending(true);
        const sentSubject = subject.trim() || (mode === "forward" ? "Fwd:" : "Re:");
        try {
            const res = await sendReply({
                email_account_id: accountId,
                to,
                cc: cc.length ? cc : undefined,
                bcc: bcc.length ? bcc : undefined,
                subject: sentSubject,
                ...parts,
                thread_id: isReply ? threadId : undefined,
                in_reply_to: isReply && replyTo.message_id ? [replyTo.message_id] : undefined,
                forward_message_id: mode === "forward" ? replyTo.id : undefined,
                quote_message_id: quoteMessage ? replyTo.id : undefined,
                quote_history_ids: withHistory ? parentIds : undefined,
                ...(scheduledAt
                    ? {
                          send_mode: "scheduled" as const,
                          scheduled_at: scheduledAt.toISOString(),
                      }
                    : { send_mode: "instant" as const }),
            });
            if (!scheduledAt && res.send_mode === "instant") {
                // Undo window: no "queued" toast; the header pill counts
                // down and can cancel, reopening this composer via the
                // reply payload.
                addOutbox({
                    taskId: res.task_id,
                    scheduledAt: resolveSendAt(res.scheduled_at, user.undo_send_seconds || 30),
                    kind: "reply",
                    to,
                    subject: sentSubject,
                    threadId,
                    reply: {
                        threadId,
                        messageId: replyTo.id,
                        mode,
                        draftKey,
                        draft: {
                            ...submittedDraft,
                            subject: sentSubject,
                            body: html === null ? parts.body_plain : body,
                            ...(quoteMessage ? { quote_history_ids: withHistory ? parentIds : [] } : isReply ? { quote_off: true as const } : {}),
                        },
                    },
                });
            } else {
                toast.success(
                    scheduledAt
                        ? `Scheduled for ${formatFriendly(scheduledAt)}`
                        : mode === "forward"
                          ? "Forward queued"
                          : "Reply queued",
                );
            }
            setScheduleOpen(false);
            setCustomMode(false);
            if (pauseWith && pauseTargets.campaigns.length > 0) {
                void applyFollowUpPause(pauseWith, pauseTargets, scheduledAt);
                setFollowUpPause(null);
                setFollowUpSkip([]);
            }
            const completed = draft.complete(submittedDraft);
            if (!completed.cleared) toast.error("Reply queued, but the saved draft could not be removed. Discard it before sending again.");
            if (completed.close) onClose();
        } catch (err) {
            toast.error(errorMessage(err, mode === "forward" ? "Failed to forward" : "Failed to send reply"));
        } finally {
            sending.current = false;
            setIsSending(false);
        }
    };

    const handleInstant = () => send();
    const sendShortcut = () => {
        if (canSend && withHistory) {
            sendButton.current?.focus();
            toast("Press Enter to send with quoted history to all recipients.");
        } else if (canSend || awaitingEnvelope || loadingHistory || historyChanged || envelopeFailed) {
            void handleInstant();
        }
    };
    const handleSchedule = (d: Date) => {
        if (!Number.isFinite(d.getTime()) || d.getTime() <= Date.now() + 5_000) {
            toast.error("Pick a future time (a few seconds out, please)");
            return;
        }
        if (d.getTime() - Date.now() > MAX_SCHEDULE_MS) {
            toast.error("Scheduled send can't be more than 29 days out");
            return;
        }
        send(d);
    };
    const handleCustom = () => {
        if (!customValue) {
            toast.error("Pick a time first");
            return;
        }
        handleSchedule(new Date(customValue));
    };

    const applyTemplate = (t: Template) => {
        // Replace body if empty; otherwise append under a separator so the
        // user keeps whatever they already typed. An HTML body switches the
        // composer to HTML.
        if (aiDraft.phase !== "idle" && htmlHasContent(t.body_html ?? "")) {
            toast.error("Keep or discard the AI draft before adding an HTML template");
            return;
        }
        const next = capPlain(withTemplate(bodyState.value, t));
        if (bodyTooLong(next)) {
            toast.error(`"${t.name}" is too long to add to this email`);
            return;
        }
        setBodyValue(next);
        // Only overwrite subject when the user hasn't customised it
        // past the default "Re:" / "Fwd:" prefix.
        const subj0 = subject.trim();
        if (t.subject && (/^re:\s*$/i.test(subj0) || /^fwd:\s*$/i.test(subj0))) {
            setSubject(t.subject);
        }
        setTemplateOpen(false);
        toast.success(`Inserted "${t.name}"`);
    };

    // Three signature states the user might be in. Surfacing all
    // three (not just the "on" case) so it's never a surprise when a
    // signature shows up at send-time, AND never a surprise when it
    // doesn't because sync is disabled in mailbox settings.
    //
    //   on   : signature_sync is true AND a signature is configured.
    //          We'll append it on send, so we render the preview and
    //          a confirming pill in the action bar.
    //   off  : a signature exists but sync is off in settings. We
    //          tell the user so they don't assume it'll be sent.
    //   none : no signature configured for this mailbox.
    type SignatureState =
        | { kind: "on"; preview: string }
        | { kind: "off"; preview: string }
        | { kind: "none" };
    const signatureState: SignatureState = React.useMemo(() => {
        const plain = (mailbox?.signature_plain ?? "").trim();
        if (!plain) return { kind: "none" };
        if (mailbox?.signature_sync) return { kind: "on", preview: plain };
        return { kind: "off", preview: plain };
    }, [mailbox?.signature_plain, mailbox?.signature_sync]);

    const replyToName = replyTo.from ? nameFromAddr(replyTo.from) : "(unknown sender)";
    const replyToAddr = replyTo.from ? bareEmail(replyTo.from) : "";
    const replyTargetSubject = replyTo.subject?.trim() || "(no subject)";

    const scheduleTooltip = scheduleAtCap
        ? `Schedule queue full (${scheduledUsed}/${scheduledCap}). Cancel some from the Scheduled view.`
        : "Send later, up to 29 days out";

    return (
        <motion.div
            initial={{ opacity: 0, y: 12 }}
            animate={{ opacity: 1, y: 0 }}
            exit={{ opacity: 0, y: 8 }}
            transition={{ duration: 0.2, ease: [0.16, 1, 0.3, 1] }}
            className="border-t border-slate-200 bg-white min-h-0 overflow-y-auto flex flex-col shadow-[0_-6px_24px_-12px_rgba(15,23,42,0.10)]"
        >
            {/* Target strip: one quiet line naming what this composer is
                doing (same visual language as the compose window's header),
                plus the close handle. */}
            <div className="sticky top-0 z-10 shrink-0 h-8 pl-4 pr-1.5 flex items-center gap-2 bg-slate-50 border-b border-slate-200 select-none">
                <CornerUpLeftIcon
                    className={cn(
                        "w-3.5 h-3.5 shrink-0",
                        mode === "forward" ? "rotate-180 text-violet-500" : "text-slate-500",
                    )}
                    aria-hidden
                />
                <span
                    className="min-w-0 flex-1 text-[11.5px] text-slate-500 truncate"
                    title={replyToAddr ? `${replyToName} <${replyToAddr}>` : replyToName}
                >
                    <span className="font-semibold text-slate-800">
                        {mode === "forward" ? "Forward" : mode === "reply_all" ? "Reply all" : "Reply"}
                    </span>{" "}
                    {mode === "forward" ? `message from ${replyToName}` : `to ${summarizeAddresses(to) || replyToName}`}
                    <span className="text-slate-400"> · {replyTargetSubject}</span>
                </span>
                {draft.saved && (
                    <span className="hidden sm:inline text-[10.5px] text-slate-400 shrink-0">
                        Draft saved
                    </span>
                )}
                {draft.failed && (
                    <span role="status" className="text-[10.5px] text-amber-700 shrink-0">
                        Draft not saved
                    </span>
                )}
                {draft.hasDraft && (
                    <button
                        type="button"
                        onClick={() => {
                            if (draft.discard()) onClose();
                            else toast.error("Could not remove the saved draft. Browser storage is unavailable.");
                        }}
                        title="Discard this draft"
                        className="h-6 px-1.5 rounded-md text-[10.5px] text-slate-500 hover:text-rose-700 hover:bg-rose-50 transition-colors shrink-0"
                    >
                        Discard
                    </button>
                )}
                <button
                    type="button"
                    onClick={closeKeepingDraft}
                    aria-label="Close composer, keeping the draft"
                    title="Close, keeping the draft"
                    className="size-6 inline-flex items-center justify-center rounded-md text-slate-400 hover:text-slate-700 hover:bg-slate-200/60 transition-colors shrink-0"
                >
                    <XIcon className="w-3.5 h-3.5" />
                </button>
            </div>

            {/* Header rows. Plain labelled lines matching the compose window:
                quiet inline label, hairline between rows, no label lane or
                divider column. */}
            <div className="shrink-0 bg-white">
                <HeaderRow label="To">
                    <ContactRecipientField browseKey="reply.to" value={to} onChange={setTo} placeholder="name@example.com" />
                    {(!showCc || !showBcc) && (
                        <div className="ml-auto flex items-center gap-0.5 shrink-0 self-start pt-px">
                            {!showCc && (
                                <button
                                    type="button"
                                    onClick={() => setShowCc(true)}
                                    className="h-5 px-1 rounded text-[11px] text-slate-400 hover:text-slate-700 transition-colors"
                                >
                                    Cc
                                </button>
                            )}
                            {!showBcc && (
                                <button
                                    type="button"
                                    onClick={() => setShowBcc(true)}
                                    className="h-5 px-1 rounded text-[11px] text-slate-400 hover:text-slate-700 transition-colors"
                                >
                                    Bcc
                                </button>
                            )}
                        </div>
                    )}
                </HeaderRow>

                {showCc && (
                    <HeaderRow
                        label="Cc"
                        onRemove={() => {
                            setCc([]);
                            setShowCc(false);
                        }}
                    >
                        <ContactRecipientField browseKey="reply.cc" value={cc} onChange={setCc} placeholder="Add Cc recipients" />
                    </HeaderRow>
                )}
                {showBcc && (
                    <HeaderRow
                        label="Bcc"
                        onRemove={() => {
                            setBcc([]);
                            setShowBcc(false);
                        }}
                    >
                        <ContactRecipientField browseKey="reply.bcc" value={bcc} onChange={setBcc} placeholder="Add Bcc recipients" />
                    </HeaderRow>
                )}

                <HeaderRow label="From">
                    {accountId ? (
                        <MailboxPicker
                            browseKey="reply"
                            value={accountId}
                            autoTag={null}
                            allowAuto={false}
                            onChange={chooseSender}
                            onOpen={() => setWantCandidates(true)}
                            candidates={candidatesQ.data}
                            loading={candidatesQ.isPending}
                        />
                    ) : (
                        <span className="text-[12px] text-amber-700">
                            No sending mailbox resolved
                        </span>
                    )}
                </HeaderRow>
                <AnimatePresence initial={false}>
                    {envelopeFailed && (
                        <motion.div
                            key="envelope"
                            initial={{ height: 0, opacity: 0 }}
                            animate={{ height: "auto", opacity: 1 }}
                            exit={{ height: 0, opacity: 0 }}
                            transition={{ duration: 0.16, ease: [0.16, 1, 0.3, 1] }}
                            className="overflow-hidden"
                        >
                            <div
                                role="status"
                                className="px-4 py-1.5 flex items-start gap-1.5 border-b border-amber-100 bg-amber-50/60 text-[11px] text-amber-800"
                            >
                                <InfoIcon className="w-3 h-3 mt-px shrink-0 text-amber-600" />
                                <span className="min-w-0 flex-1 leading-snug">
                                    Couldn't load who the message went to, so Reply-To and Cc may be missing. Retry, or edit the recipients to send as they are.
                                </span>
                                <button
                                    type="button"
                                    onClick={() => void replyDetail.refetch()}
                                    className="shrink-0 font-medium text-amber-900 underline underline-offset-2 hover:text-amber-950"
                                >
                                    Retry
                                </button>
                            </div>
                        </motion.div>
                    )}
                    {senderProblem && (
                        <motion.div
                            key="inactive"
                            initial={{ height: 0, opacity: 0 }}
                            animate={{ height: "auto", opacity: 1 }}
                            exit={{ height: 0, opacity: 0 }}
                            transition={{ duration: 0.16, ease: [0.16, 1, 0.3, 1] }}
                            className="overflow-hidden"
                        >
                            <div
                                role="status"
                                className="px-4 py-1.5 flex items-start gap-1.5 border-b border-amber-100 bg-amber-50/60 text-[11px] text-amber-800"
                            >
                                <InfoIcon className="w-3 h-3 mt-px shrink-0 text-amber-600" />
                                <span className="min-w-0 flex-1 leading-snug">{senderProblem}</span>
                            </div>
                        </motion.div>
                    )}
                    {!senderProblem && switchedMailbox && isReply && (
                        <motion.div
                            key="switched"
                            initial={{ height: 0, opacity: 0 }}
                            animate={{ height: "auto", opacity: 1 }}
                            exit={{ height: 0, opacity: 0 }}
                            transition={{ duration: 0.16, ease: [0.16, 1, 0.3, 1] }}
                            className="overflow-hidden"
                        >
                            <div className="px-4 py-1.5 flex items-start gap-1.5 border-b border-slate-100 bg-slate-50/60 text-[11px] text-slate-500">
                                <InfoIcon className="w-3 h-3 mt-px shrink-0 text-slate-400" />
                                <span className="min-w-0 flex-1 leading-snug">
                                    Replying from another mailbox. It stays in the same conversation for the
                                    recipient, and their answer comes back to {mailbox ? answerAddress(mailbox) : "this mailbox"}.
                                </span>
                                <button
                                    type="button"
                                    onClick={() => chooseSender(defaultAccountId)}
                                    title={defaultMailbox ? `Reply from ${defaultMailbox.email}` : "Reply from the original mailbox"}
                                    className="shrink-0 text-[11px] font-medium text-sky-700 hover:text-sky-800 transition-colors"
                                >
                                    Switch back
                                </button>
                            </div>
                        </motion.div>
                    )}
                    {!senderProblem && answeringFromSender && isReply && (
                        <motion.div
                            key="reply-inbox"
                            initial={{ height: 0, opacity: 0 }}
                            animate={{ height: "auto", opacity: 1 }}
                            exit={{ height: 0, opacity: 0 }}
                            transition={{ duration: 0.16, ease: [0.16, 1, 0.3, 1] }}
                            className="overflow-hidden"
                        >
                            <div className="px-4 py-1.5 flex items-start gap-1.5 border-b border-slate-100 bg-slate-50/60 text-[11px] text-slate-500">
                                <InfoIcon className="w-3 h-3 mt-px shrink-0 text-slate-400" />
                                <span className="min-w-0 flex-1 leading-snug">
                                    Replying from {mailbox?.email ?? "the mailbox"}, which sent the email they answered, so
                                    they keep hearing from one address. Their answer comes back to {mailbox ? answerAddress(mailbox) : "this inbox"}.
                                </span>
                                {threadMailbox && (
                                    <button
                                        type="button"
                                        onClick={() => chooseSender(threadAccountId)}
                                        title={`Reply from ${threadMailbox.email}`}
                                        className="shrink-0 max-w-[40%] truncate text-[11px] font-medium text-sky-700 hover:text-sky-800 transition-colors"
                                    >
                                        Use {threadMailbox.email}
                                    </button>
                                )}
                            </div>
                        </motion.div>
                    )}
                </AnimatePresence>

                <div className="flex items-center gap-2 px-4 border-b border-slate-100">
                    <input
                        type="text"
                        value={subject}
                        onChange={(e) => setSubject(e.target.value)}
                        placeholder="Subject"
                        className="flex-1 min-w-0 h-9 bg-transparent text-[13px] font-medium text-slate-900 placeholder:text-slate-400 placeholder:font-normal outline-none"
                    />
                </div>
            </div>

            {/* Body. AI drafting overlays it instead of pushing layout: a
                light sheen sweeps the textarea while generating and the
                status/review card floats over the bottom edge. */}
            <div ref={bodyBoxRef} className="relative flex min-h-[120px] flex-col">
            {html !== null ? (
                <HtmlBody
                    id="reply-body"
                    state={bodyState}
                    onSend={sendShortcut}
                    onEscape={closeKeepingDraft}
                    className="px-4 py-2.5"
                />
            ) : (
            <textarea
                ref={bodyRef}
                aria-label={mode === "forward" ? "Forwarding note" : "Reply"}
                value={body}
                onChange={(e) => setBody(e.target.value.slice(0, MAX_BODY_LEN))}
                placeholder={
                    mode === "forward"
                        ? `Add a note (optional). ${shortcutLabel("mod+J")} for AI, ${shortcutLabel("mod+Enter")} to send.`
                        : `Write your reply. ${shortcutLabel("mod+J")} for AI, ${shortcutLabel("mod+Enter")} to send.`
                }
                onKeyDown={(e) => {
                    if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
                        e.preventDefault();
                        sendShortcut();
                    } else if (e.key === "Escape") {
                        e.preventDefault();
                        e.stopPropagation();
                        closeKeepingDraft();
                    }
                }}
                className="w-full min-h-[120px] field-sizing-content px-4 py-3 text-[13px] text-slate-800 placeholder:text-slate-400 bg-transparent resize-none focus:outline-none"
            />
            )}
            {aiDraft.phase === "busy" && (
                <div className="ai-sheen pointer-events-none absolute inset-0" aria-hidden />
            )}
            <AIDraftBar
                ctrl={aiDraft}
                busyLabels={[
                    "Reading the thread…",
                    mode === "forward" ? "Writing your note…" : "Writing your reply…",
                    "Polishing…",
                ]}
            />
            </div>

            {/* Inline AI, where you type: select text and an "Edit with AI"
                pill floats over the selection; with just a caret, a faint
                sparkle rides the current line (or ⌘J) and opens the write
                menu at the cursor — ask AI to write, draft a full reply from
                the thread, or continue the draft. */}
            {html === null && (
            <>
            <TextareaAIEdit
                textareaRef={bodyRef}
                value={body}
                onChange={(next) => setBody(next.slice(0, MAX_BODY_LEN))}
                getContext={() => `Subject: ${subject}\n\n${body}`}
                maxLen={MAX_BODY_LEN}
            />
            <TextareaAICaret
                textareaRef={bodyRef}
                value={body}
                onChange={(next) => setBody(next.slice(0, MAX_BODY_LEN))}
                onDraftReply={aiDraft.phase === "idle" ? () => aiDraft.start() : undefined}
                draftOnEmpty={isReply && user.draft_on_empty_reply}
                contextHint={`It is a ${mode === "forward" ? "forward note" : "reply"} with the subject "${subject}".`}
                maxLen={MAX_BODY_LEN}
            />
            </>
            )}

            {/* Signature preview / status. Three branches so the user
                always knows what will (or will not) appear at the
                bottom of their reply on send. */}
            {signatureState.kind === "on" && (
                <div className="shrink-0 mx-4 mb-2 rounded-md border border-emerald-200/60 bg-emerald-50/40 overflow-hidden">
                    <div className="px-3 py-1.5 flex items-center gap-1.5 border-b border-emerald-200/40 bg-emerald-50/60">
                        <PenLineIcon className="w-3 h-3 text-emerald-700" />
                        <span className="text-[10px] uppercase tracking-[0.14em] text-emerald-800 font-semibold">
                            Signature appended on send
                        </span>
                        <span
                            className="ml-auto inline-flex items-center gap-1 text-[10px] text-emerald-700/80"
                            title="Manage this in mailbox settings"
                        >
                            <InfoIcon className="w-2.5 h-2.5" />
                            from {mailbox?.email ?? "this mailbox"}
                        </span>
                    </div>
                    <pre className="px-3 py-2 m-0 font-sans text-[11.5px] text-slate-700 whitespace-pre-wrap leading-relaxed max-h-28 overflow-y-auto">
                        {signatureState.preview}
                    </pre>
                </div>
            )}
            {signatureState.kind === "off" && (
                <div className="shrink-0 mx-4 mb-2 px-3 py-2 rounded-md border border-amber-200/60 bg-amber-50/50 flex items-start gap-2 text-[11.5px] text-amber-900">
                    <InfoIcon className="w-3 h-3 mt-0.5 shrink-0 text-amber-700" />
                    <span className="leading-snug">
                        A signature is saved for this mailbox but signature
                        sync is off, so it will <strong>not</strong> be
                        appended on send. Turn sync on in mailbox settings
                        to include it automatically.
                    </span>
                </div>
            )}
            {signatureState.kind === "none" && (
                <div className="shrink-0 mx-4 mb-2 px-3 py-1.5 rounded-md border border-dashed border-slate-200 text-[11px] text-slate-400 flex items-center gap-1.5">
                    <PenLineIcon className="w-3 h-3" />
                    No signature on this mailbox. Type one inline or set
                    one in mailbox settings.
                </div>
            )}

            {mode === "forward" && <ForwardedMessage email={replyTo} />}
            {isReply && (
                <QuotedMessage
                    email={replyTo}
                    detail={replyDetail}
                    history={history}
                    loadingHistory={loadingHistory}
                    historyUnavailable={wantHistory && !loadingHistory && !available}
                    retryHistory={() => void historyDetail.refetch()}
                    included={quoteOn}
                    onIncludedChange={(included) => {
                        setQuoteOn(included);
                        setSavedParents(undefined);
                    }}
                    timeZone={mailbox?.timezone || orgTimezone || "UTC"}
                />
            )}
            {quoteOn && !loadingHistory && (historyChanged || parentIds.length > 0) && (
                <div className="shrink-0 mx-4 mb-2 flex flex-wrap items-center gap-x-3 gap-y-1 text-[12px]">
                    {historyChanged && (
                        <span role="alert" className="text-amber-800">The saved history has changed. Choose what to quote.</span>
                    )}
                    {(withHistory || historyChanged) && (
                        <button type="button" onClick={() => setSavedParents([])} className="min-h-7 text-sky-700 hover:underline">
                            Quote only this message
                        </button>
                    )}
                    {!withHistory && parentIds.length > 0 && (
                        <button type="button" onClick={() => setSavedParents(parentIds)} className="min-h-7 text-sky-700 hover:underline">
                            Include {parentIds.length} earlier {parentIds.length === 1 ? "message" : "messages"}
                        </button>
                    )}
                </div>
            )}

            {/* Action bar. flex-wrap so the Send + Schedule + Template
                + Discard chain doesn't overflow on a 360px-wide phone;
                the counter (ml-auto) keeps the right edge whether it
                wraps to a second line or stays on the first. */}
            <div className="sticky bottom-0 z-10 shrink-0 bg-white px-3 py-2 border-t border-slate-200/60 flex flex-wrap items-center gap-1.5">
                <button
                    ref={sendButton}
                    type="button"
                    onClick={handleInstant}
                    disabled={!canSend}
                    title={awaitingEnvelope ? "Loading who the message went to" : loadingHistory ? "Loading the quoted history" : historyChanged ? "Choose what to quote" : envelopeFailed ? "Couldn't load who the message went to" : undefined}
                    className="h-7 px-2.5 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-50 disabled:cursor-not-allowed"
                >
                    {isSending || awaitingEnvelope || loadingHistory ? (
                        <Loader2Icon className="w-3 h-3 animate-spin" />
                    ) : (
                        <SendIcon className="w-3 h-3" />
                    )}
                    {isSending ? "Sending" : withHistory ? "Send with history" : "Send"}
                </button>

                {/* Schedule picker. Direct button trigger (no Tooltip
                    wrapper) so PopoverMenuTrigger's asChild ref cloning
                    actually attaches to a real DOM element. */}
                <PopoverMenu
                    align="start"
                    side="top"
                    open={scheduleOpen}
                    onOpenChange={(o) => {
                        setScheduleOpen(o);
                        if (!o) setCustomMode(false);
                    }}
                >
                    <PopoverMenuTrigger asChild>
                        <button
                            type="button"
                            disabled={!canSend || scheduleAtCap}
                            title={scheduleTooltip}
                            className="h-7 px-2 rounded-md border border-slate-200 hover:border-slate-300 text-slate-700 hover:text-slate-900 text-[12px] inline-flex items-center gap-1 transition-colors disabled:opacity-50 disabled:cursor-not-allowed"
                        >
                            <ClockIcon className="w-3 h-3" />
                            {withHistory ? "Schedule with history" : "Schedule"}
                            <ChevronDownIcon className="w-3 h-3 text-slate-400" />
                        </button>
                    </PopoverMenuTrigger>
                    <PopoverMenuContent minWidth={240}>
                        <AnimatePresence mode="wait" initial={false}>
                            {customMode ? (
                                <motion.div
                                    key="custom"
                                    initial={{ opacity: 0 }}
                                    animate={{ opacity: 1 }}
                                    exit={{ opacity: 0 }}
                                    transition={{ duration: 0.12, ease: [0.16, 1, 0.3, 1] }}
                                    className="px-1 py-1 w-[260px]"
                                >
                                    <PopoverMenuLabel>Send at</PopoverMenuLabel>
                                    <div className="mt-1">
                                        <DateTimePicker value={customValue} onChange={setCustomValue} stepMinutes={15} />
                                    </div>
                                    <div className="mt-2 flex items-center gap-1.5">
                                        <button
                                            type="button"
                                            onClick={handleCustom}
                                            disabled={isSending}
                                            className="h-7 px-2.5 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[12px] font-medium inline-flex items-center gap-1 transition-colors disabled:opacity-50"
                                        >
                                            <CheckIcon className="w-3 h-3" />
                                            {withHistory ? "Schedule with history" : "Schedule"}
                                        </button>
                                        <button
                                            type="button"
                                            onClick={() => setCustomMode(false)}
                                            className="h-7 px-2 rounded-md text-slate-500 hover:text-slate-900 hover:bg-slate-100 text-[12px] transition-colors"
                                        >
                                            Back
                                        </button>
                                    </div>
                                </motion.div>
                            ) : (
                                <motion.div
                                    key="presets"
                                    initial={{ opacity: 0 }}
                                    animate={{ opacity: 1 }}
                                    exit={{ opacity: 0 }}
                                    transition={{ duration: 0.12, ease: [0.16, 1, 0.3, 1] }}
                                >
                                    <PopoverMenuLabel>{withHistory ? "Send with history at" : "Send at"}</PopoverMenuLabel>
                                    {SCHEDULE_PRESETS.map((p) => (
                                        <PopoverMenuItem
                                            key={p.label}
                                            onSelect={() => handleSchedule(p.at())}
                                        >
                                            {p.label}
                                        </PopoverMenuItem>
                                    ))}
                                    <PopoverMenuSeparator />
                                    <PopoverMenuItem
                                        onSelect={() => setCustomMode(true)}
                                        closeOnSelect={false}
                                    >
                                        Pick a time
                                    </PopoverMenuItem>
                                </motion.div>
                            )}
                        </AnimatePresence>
                    </PopoverMenuContent>
                </PopoverMenu>

                {isReply && followUps.targets.campaigns.length > 0 && (
                    <PauseFollowUpsMenu
                        campaigns={followUps.targets.campaigns.map((c) => ({ id: c.campaign_id, name: c.campaign_name }))}
                        skipped={followUpSkip}
                        onToggleCampaign={(id) =>
                            setFollowUpSkip((s) => (s.includes(id) ? s.filter((x) => x !== id) : [...s, id]))
                        }
                        value={followUpPause}
                        onChange={setFollowUpPause}
                        disabled={isSending}
                    />
                )}

                {/* Template picker. Custom rich rows (not
                    PopoverMenuItem) so each row can run two lines
                    without the wrapper truncating them. */}
                {!restricted && (
                <PopoverMenu
                    align="start"
                    side="top"
                    open={templateOpen}
                    onOpenChange={setTemplateOpen}
                >
                    <PopoverMenuTrigger asChild>
                        <button
                            type="button"
                            title="Drop a saved reply into the body"
                            className="h-7 px-2 rounded-md border border-slate-200 hover:border-slate-300 text-slate-700 hover:text-slate-900 text-[12px] inline-flex items-center gap-1 transition-colors"
                        >
                            <FileTextIcon className="w-3 h-3" />
                            Template
                            <ChevronDownIcon className="w-3 h-3 text-slate-400" />
                        </button>
                    </PopoverMenuTrigger>
                    <PopoverMenuContent minWidth={340} className="max-w-[92vw]">
                        <TemplatePickerContent
                            browseKey="reply"
                            query={templatesQuery}
                            onPick={applyTemplate}
                            onClose={() => setTemplateOpen(false)}
                        />
                    </PopoverMenuContent>
                </PopoverMenu>
                )}

                <HtmlModeToggle state={bodyState} disabled={aiDraft.phase !== "idle"} />

                {!restricted && (
                    <InsertBookingLink
                        email={to[0]}
                        onInsert={(text) => setBodyValue((b) => capPlain(withText(b, text)))}
                    />
                )}

                <span
                    className={cn(
                        "ml-auto inline-flex items-center gap-1 h-5 px-1.5 rounded text-[10px] font-medium",
                        signatureState.kind === "on" &&
                            "bg-emerald-50 text-emerald-700",
                        signatureState.kind === "off" &&
                            "bg-amber-50 text-amber-800",
                        signatureState.kind === "none" &&
                            "bg-slate-100 text-slate-500",
                    )}
                    title={
                        signatureState.kind === "on"
                            ? "Your mailbox signature will be appended to this reply on send."
                            : signatureState.kind === "off"
                              ? "A signature exists but sync is off, so it will not be appended."
                              : "No signature configured for this mailbox."
                    }
                >
                    <PenLineIcon className="w-2.5 h-2.5" />
                    {signatureState.kind === "on" && "Signature on"}
                    {signatureState.kind === "off" && "Signature off"}
                    {signatureState.kind === "none" && "No signature"}
                </span>

                {html === null && (
                    <span className="font-mono text-[10px] text-slate-400 tabular-nums">
                        {body.length}/{MAX_BODY_LEN}
                    </span>
                )}
            </div>
        </motion.div>
    );
}

// HeaderRow : one plain labelled line in the composer header, matching the
// compose window: quiet inline label, hairline underneath, nothing else.
function HeaderRow({
    label,
    onRemove,
    children,
}: {
    label: string;
    onRemove?: () => void;
    children: React.ReactNode;
}) {
    return (
        <div className="flex items-start gap-2 px-4 py-[7px] border-b border-slate-100">
            <span className="w-9 shrink-0 pt-[3px] text-[11px] text-slate-400">{label}</span>
            <div className="flex-1 min-w-0 flex flex-wrap items-center gap-1.5">{children}</div>
            {onRemove && (
                <button
                    type="button"
                    onClick={onRemove}
                    aria-label={`Remove ${label}`}
                    className="size-5 inline-flex items-center justify-center rounded text-slate-300 hover:text-slate-600 hover:bg-slate-100 transition-colors shrink-0"
                >
                    <XIcon className="w-3 h-3" />
                </button>
            )}
        </div>
    );
}
