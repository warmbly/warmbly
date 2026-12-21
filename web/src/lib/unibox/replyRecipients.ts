// Who a reply goes to, the way mail clients address one.
//
// Reply answers Reply-To when the message names one, else From. Reply all adds
// the message's other To addresses to To and keeps its Cc. Answering a message
// one of your own mailboxes sent goes back to the people it was sent to. Your
// own mailboxes are never added as recipients.

import type UniboxEmail from "@/lib/api/models/app/unibox/UniboxEmail";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import type { UniboxEmailDetail } from "@/lib/api/models/app/unibox/UniboxEmail";
import { bareEmail } from "@/lib/helper/emailAddress";
import type { ReplyMode } from "./replyDraft";

export interface ReplyRecipients {
    to: string[];
    cc: string[];
}

export function mailboxAddresses(accounts: readonly Pick<Inbox, "email" | "send_as_email">[]): Set<string> {
    const addresses = new Set<string>();
    for (const account of accounts) {
        for (const address of [account.email, account.send_as_email]) {
            if (address?.trim()) addresses.add(address.trim().toLowerCase());
        }
    }
    return addresses;
}

function addresses(list: readonly string[] | undefined): string[] {
    return (list ?? []).map((a) => bareEmail(a)).filter(Boolean);
}

function uniqueExcept(list: string[], skip: Set<string>): string[] {
    const seen = new Set(skip);
    const out: string[] = [];
    for (const a of list) {
        const key = a.toLowerCase();
        if (seen.has(key)) continue;
        seen.add(key);
        out.push(a);
    }
    return out;
}

/** `own` holds the workspace's mailbox addresses, lowercased. */
export function replyRecipients(
    email: UniboxEmail,
    detail: UniboxEmailDetail | undefined,
    mode: ReplyMode,
    own: ReadonlySet<string>,
): ReplyRecipients {
    if (mode === "forward") return { to: [], cc: [] };

    const from = addresses(detail?.from?.length ? detail.from : email.from ? [email.from] : []);
    const replyTo = addresses(detail?.ReplyTo ?? email.reply_to);
    const originalTo = addresses(detail?.to?.length ? detail.to : email.recipients?.length ? email.recipients : email.to ? [email.to] : []);
    const originalCc = addresses(detail?.cc ?? email.cc);
    const skip = new Set(own);
    const fromSelf = from.length > 0 && from.every((a) => own.has(a.toLowerCase()));

    let to: string[];
    if (fromSelf) {
        // A follow-up to your own message: back to whoever it went to.
        to = uniqueExcept(originalTo, skip);
        // Anyone else copied moves into To; only a note that reached nobody else goes back to you.
        const copied = uniqueExcept(originalCc, skip);
        if (to.length === 0) to = copied.length ? copied : uniqueExcept(originalTo.length ? originalTo : from, new Set());
    } else {
        const answerTo = uniqueExcept(replyTo, skip);
        const sender = answerTo.length ? answerTo : from;
        to = uniqueExcept(mode === "reply_all" ? [...sender, ...originalTo] : sender, mode === "reply_all" ? skip : new Set());
    }
    if (mode !== "reply_all") return { to, cc: [] };

    const cc = uniqueExcept(originalCc, new Set([...skip, ...to.map((a) => a.toLowerCase())]));
    return { to, cc };
}

/** True when Reply all would reach anyone Reply does not. */
export function canReplyAll(email: UniboxEmail, detail: UniboxEmailDetail | undefined, own: ReadonlySet<string>): boolean {
    const one = replyRecipients(email, detail, "reply", own);
    const all = replyRecipients(email, detail, "reply_all", own);
    const reached = new Set(one.to.map((a) => a.toLowerCase()));
    return [...all.to, ...all.cc].some((a) => !reached.has(a.toLowerCase()));
}
