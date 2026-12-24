// Email sign-ins this browser is waiting on. The emailed link finishes only here: it carries a secret, and the session
// it belongs to never leaves the browser that asked.

const KEY = "warmbly-email-sign-ins";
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

function read(): PendingEmailSignIn[] {
    try {
        const parsed: unknown = JSON.parse(localStorage.getItem(KEY) ?? "[]");
        if (!Array.isArray(parsed)) return [];
        return (parsed as PendingEmailSignIn[]).filter((p) => p && typeof p.id === "string" && p.expires > Date.now());
    } catch {
        return [];
    }
}

function write(list: PendingEmailSignIn[]) {
    try {
        if (list.length) localStorage.setItem(KEY, JSON.stringify(list.slice(-MAX)));
        else localStorage.removeItem(KEY);
    } catch {
        /* storage unavailable: the code still works, the link does not */
    }
}

export function rememberEmailSignIn(pending: PendingEmailSignIn) {
    write([...read().filter((p) => p.id !== pending.id), pending]);
}

export function findEmailSignIn(id: string): PendingEmailSignIn | undefined {
    return read().find((p) => p.id === id);
}

export function forgetEmailSignIn(id: string) {
    write(read().filter((p) => p.id !== id));
}

/** The emailed link's fragment, which never reaches a server. */
export function emailLinkParts(hash: string): { id: string; secret: string } | null {
    const params = new URLSearchParams(hash.replace(/^#/, ""));
    const id = params.get("id") ?? "";
    const secret = params.get("secret") ?? "";
    return id && secret ? { id, secret } : null;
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
