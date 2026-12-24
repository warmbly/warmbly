// Where the Add account dialog should open, for a caller that knows what the person came to do:
// the start screen opens one provider, the agency's mailbox page the vendor or file import of a client.

export interface AddEmailIntent {
    view: "pick" | "google" | "microsoft" | "smtp_imap" | "bulk" | "vendor";
    /** The vendor account the import starts on. */
    vendorConnectionId?: string;
    /** Open on that account's mailboxes rather than the account step. */
    startOnPick?: boolean;
}

let pending: AddEmailIntent | null = null;

/** Set before opening the dialog; it is used once. */
export function setAddEmailIntent(intent: AddEmailIntent) {
    pending = intent;
}

export function takeAddEmailIntent(): AddEmailIntent | null {
    const intent = pending;
    pending = null;
    return intent;
}
