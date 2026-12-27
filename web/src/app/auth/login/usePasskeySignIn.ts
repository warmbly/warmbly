import { useCallback, useEffect, useRef, useState } from "react";

import type Token from "@/lib/api/models/auth/Token";
import { captureException } from "@/lib/observability";
import {
    beginPasskeyLogin,
    cancelPasskeyCeremony,
    finishPasskeyLogin,
    passkeyAutofillSupported,
    passkeyChallengeUnavailable,
    passkeyLogin,
    passkeySupported,
    PasskeyAutofillUnavailable,
    PasskeyCancelled,
    safariNeedsExplicitPasskeyGesture,
    type PasskeyLoginChallenge,
} from "@/lib/passkey";

export interface PasskeySignIn {
    available: boolean;
    pending: boolean;
    /** What happened to the last attempt, for the line under the button. */
    note: string;
    start: () => void;
    /** Has a challenge ready before the click, because Safari only allows the prompt inside the gesture itself. */
    prepare: () => void;
}

/** `autofill` is whether an email field that can offer passkeys is on screen. */
export function usePasskeySignIn(enabled: boolean, autofill: boolean, onToken: (token: Token) => Promise<void>): PasskeySignIn {
    const [pending, setPending] = useState(false);
    const [note, setNote] = useState("");
    const challenge = useRef<PasskeyLoginChallenge | null>(null);
    const fetching = useRef(false);
    const autofillUnavailable = useRef(false);

    const prepare = useCallback((signal?: AbortSignal) => {
        if (!enabled || !passkeySupported() || challenge.current || fetching.current) return;
        fetching.current = true;
        beginPasskeyLogin(signal)
            .then((begun) => { challenge.current = begun; })
            .catch((e) => {
                // Started on mount, so leaving the page rejects it; that is not a failure.
                if (e instanceof PasskeyCancelled || passkeyChallengeUnavailable(e)) return;
                captureException(e);
            })
            .finally(() => { fetching.current = false; });
    }, [enabled]);

    // Conditional UI: passkeys inside the email field's own autofill. Pending until one is picked or it is aborted.
    const offerInAutofill = useCallback(async (signal?: AbortSignal) => {
        if (autofillUnavailable.current || safariNeedsExplicitPasskeyGesture()) return;
        if (!passkeySupported() || !(await passkeyAutofillSupported())) return;
        try {
            await onToken(await passkeyLogin({ conditional: true, signal }));
        } catch (e) {
            if (e instanceof PasskeyAutofillUnavailable) {
                autofillUnavailable.current = true;
                return;
            }
            if (e instanceof PasskeyCancelled || passkeyChallengeUnavailable(e)) return;
            captureException(e);
        }
    }, [onToken]);

    // Never start a ceremony this deployment cannot finish.
    useEffect(() => {
        if (!enabled) return;
        const challenges = new AbortController();
        prepare(challenges.signal);
        // A named reason keeps leaving the page recognisable as a cancellation wherever the rejection surfaces.
        return () => challenges.abort(new PasskeyCancelled("aborted"));
    }, [enabled, prepare]);

    // The browser attaches the offer to a field, so it starts when one appears and ends when it goes.
    useEffect(() => {
        if (!enabled || !autofill) return;
        const offer = new AbortController();
        void offerInAutofill(offer.signal);
        return () => {
            offer.abort(new PasskeyCancelled("aborted"));
            cancelPasskeyCeremony();
        };
    }, [enabled, autofill, offerInAutofill]);

    // A prompt from the button must not outlive the page either.
    useEffect(() => () => cancelPasskeyCeremony(), []);

    const start = useCallback(() => {
        const begun = challenge.current;
        challenge.current = null;
        if (!begun) {
            setNote("Passkey sign-in is getting ready. Try again in a moment.");
            prepare();
            return;
        }
        void (async () => {
            // The background autofill request gives way, so the prompt owns the authenticator.
            cancelPasskeyCeremony();
            let signedIn = false;
            setNote("");
            setPending(true);
            try {
                const token = await finishPasskeyLogin(begun);
                signedIn = true;
                await onToken(token);
            } catch (e) {
                if (!(e instanceof PasskeyCancelled)) setNote((e as Error)?.message || "Couldn't sign in with a passkey.");
                // "No passkey here" and "dismissed" are the same error by design.
                else if (e.reason === "not-allowed") setNote("No passkey was used. Sign in another way, or add one later in Settings, under Security.");
                else if (e.reason === "timeout") setNote("No passkey prompt appeared. Try again, or sign in another way.");
            } finally {
                setPending(false);
                prepare();
                if (!signedIn && autofill) void offerInAutofill();
            }
        })();
    }, [autofill, offerInAutofill, onToken, prepare]);

    return { available: enabled && passkeySupported(), pending, note, start, prepare };
}
