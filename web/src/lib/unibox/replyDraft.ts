export type ReplyMode = "reply" | "reply_all" | "forward";

export interface ReplySeed {
    to: string[];
    cc: string[];
    bcc: string[];
    subject: string;
    body: string;
    /** Present only while the reply is in HTML mode. */
    body_html?: string;
    /** The sending mailbox when the draft chose one; absent means the thread's own. */
    email_account_id?: string;
    /** Set only when the reply leaves out the quoted message. */
    quote_off?: true;
    /** Undo pins the queued parents. An empty list means the selected message only. */
    quote_history_ids?: string[];
    /** Set while To and Cc are still the guess made before the message's envelope loaded. */
    recipients_unresolved?: true;
}

export function replyDraftKey(userId: string, orgId: string, threadId: string, messageId: string, mode: ReplyMode): string {
    return `warmbly-reply-draft:${JSON.stringify([userId, orgId, threadId, messageId, mode])}`;
}

function stringList(value: unknown): string[] {
    return Array.isArray(value) ? value.filter((item): item is string => typeof item === "string") : [];
}

export function loadReplyDraft(key: string): ReplySeed | null {
    try {
        const raw = localStorage.getItem(key);
        if (!raw) return null;
        const d = JSON.parse(raw) as Partial<ReplySeed>;
        if (typeof d?.body !== "string") return null;
        return {
            to: stringList(d.to),
            cc: stringList(d.cc),
            bcc: stringList(d.bcc),
            subject: typeof d.subject === "string" ? d.subject : "",
            body: d.body,
            ...(typeof d.body_html === "string" && d.body_html ? { body_html: d.body_html } : {}),
            ...(typeof d.email_account_id === "string" && d.email_account_id
                ? { email_account_id: d.email_account_id }
                : {}),
            ...(d.quote_off === true ? { quote_off: true as const } : {}),
            ...(Array.isArray(d.quote_history_ids) ? { quote_history_ids: stringList(d.quote_history_ids) } : {}),
            ...(d.recipients_unresolved === true ? { recipients_unresolved: true as const } : {}),
        };
    } catch {
        return null;
    }
}

// Compare against composer defaults; empty recipients and subjects can be intentional.
export function saveReplyDraft(key: string, draft: ReplySeed): boolean {
    try {
        localStorage.setItem(key, JSON.stringify(draft));
        return true;
    } catch {
        return false;
    }
}

export function clearReplyDraft(key: string, expected?: ReplySeed): boolean {
    try {
        if (expected && localStorage.getItem(key) !== JSON.stringify(expected)) return true;
        localStorage.removeItem(key);
        return true;
    } catch {
        return false;
    }
}
