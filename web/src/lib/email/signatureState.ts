import type Inbox from "@/lib/api/models/app/emails/Inbox";

/** Whether a mailbox signs its mail: "off" is a saved signature that is not added to sends. */
export type SignatureState = "on" | "off" | "none";

type Signed = Pick<Inbox, "signature_html" | "signature_plain" | "signature_sync">;

// Either part counts: a signature that is only a logo has no plain text, and still goes out.
export function signatureState(mailbox: Partial<Signed> | undefined): SignatureState {
    if (!mailbox?.signature_html?.trim() && !mailbox?.signature_plain?.trim()) return "none";
    return mailbox.signature_sync ? "on" : "off";
}
