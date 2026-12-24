// The way this browser signed in last, so the sign-in page can offer it first. A convenience only.
const KEY = "warmbly-last-sign-in";

export type SignInMethod = "google" | "apple" | "oidc" | "email" | "password" | "passkey";

export function lastSignIn(): SignInMethod | null {
    try {
        return localStorage.getItem(KEY) as SignInMethod | null;
    } catch {
        return null;
    }
}

export function rememberSignIn(method: SignInMethod) {
    try {
        localStorage.setItem(KEY, method);
    } catch {
        /* storage unavailable: the default order shows */
    }
}
