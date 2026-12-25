// Email sign-ins this browser is waiting on. The emailed link finishes only here: it carries a secret, and the session
// it belongs to never leaves the browser that asked.

// One key per sign-in, so two tabs starting at once cannot overwrite each other.
const PREFIX = "warmbly-email-sign-in:";
const CHANNEL = "warmbly-email-sign-in";
const MAX = 5;

export interface PendingEmailSignIn {
    id: string;
    session: string;
    email: string;
    /** Started on the sign-up page, so an unknown address opens an account. */
    create: boolean;
    /** The query string of the page it was started on: ?next=, ?invite=, ?portal=. */
    search: string;
    expires: number;
}

function parse(raw: string | null): PendingEmailSignIn | undefined {
    try {
        const p = JSON.parse(raw ?? "null") as PendingEmailSignIn | null;
        return p && typeof p.id === "string" && p.expires > Date.now() ? p : undefined;
    } catch {
        return undefined;
    }
}

/** Drops what expired or cannot be read, and the oldest past MAX. */
function sweep() {
    const keys = Object.keys(localStorage).filter((key) => key.startsWith(PREFIX));
    const live = keys.flatMap((key) => {
        const pending = parse(localStorage.getItem(key));
        if (!pending) localStorage.removeItem(key);
        return pending ? [{ key, expires: pending.expires }] : [];
    });
    live.sort((a, b) => b.expires - a.expires);
    for (const { key } of live.slice(MAX)) localStorage.removeItem(key);
}

export function rememberEmailSignIn(pending: PendingEmailSignIn) {
    try {
        localStorage.setItem(PREFIX + pending.id, JSON.stringify(pending));
        sweep();
    } catch {
        /* storage unavailable: the code still works, the link does not */
    }
}

export function findEmailSignIn(id: string): PendingEmailSignIn | undefined {
    try {
        return parse(localStorage.getItem(PREFIX + id));
    } catch {
        return undefined;
    }
}

export function forgetEmailSignIn(id: string) {
    try {
        localStorage.removeItem(PREFIX + id);
    } catch {
        /* storage unavailable: nothing was kept */
    }
}

interface Finished {
    id: string;
    /** Where the signed-in tab went, or null when it left for an agency portal. */
    href: string | null;
}

/** Tells the tab that started this sign-in that another one finished it. */
export function announceEmailSignIn(id: string, href: string | null) {
    forgetEmailSignIn(id);
    if (typeof BroadcastChannel === "undefined") return;
    const channel = new BroadcastChannel(CHANNEL);
    channel.postMessage({ id, href } satisfies Finished);
    channel.close();
}

export function onEmailSignInFinished(id: string, done: (href: string | null) => void): () => void {
    if (typeof BroadcastChannel === "undefined") return () => {};
    const channel = new BroadcastChannel(CHANNEL);
    channel.onmessage = (event: MessageEvent<Finished>) => {
        if (event.data?.id === id) done(event.data.href);
    };
    return () => channel.close();
}
