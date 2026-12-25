// Imported first in main.tsx: takes the secret of an emailed sign-in link out of the address before the router,
// analytics or error reporting can read it.

export interface EmailLink {
    id: string;
    secret: string;
}

function take(): EmailLink | null {
    if (typeof window === "undefined" || window.location.pathname.replace(/\/$/, "") !== "/auth/email") return null;
    const params = new URLSearchParams(window.location.hash.slice(1));
    if (!window.location.hash) return null;
    window.history.replaceState(window.history.state, "", window.location.pathname);
    const id = params.get("id") ?? "";
    const secret = params.get("secret") ?? "";
    return id && secret ? { id, secret } : null;
}

let link = take();

/** The link this page was opened with, once. */
export function takeEmailLink(): EmailLink | null {
    const taken = link;
    link = null;
    return taken;
}
