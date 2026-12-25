import React, { useCallback, useEffect, useRef, useState } from "react";
import Turnstile, { type BoundTurnstileObject } from "react-turnstile";

import CaptchaFrame, { CaptchaUnavailable } from "@/components/captcha/CaptchaFrame";
import { TURNSTILE_KEY } from "@/lib/information";
import { captchaMode, currentPortal } from "@/lib/portal";

const BYPASS = import.meta.env.DEV ? (import.meta.env.VITE_TURNSTILE_BYPASS_TOKEN?.trim() || "") : "";

interface WidgetProps {
    onLoad: (bound: BoundTurnstileObject) => void;
    onUnmount: () => void;
    onVerify: (token: string, bound?: BoundTurnstileObject) => void;
    onError: (error?: unknown, bound?: BoundTurnstileObject) => void;
    onExpire: () => void;
    onBeforeInteractive: () => void;
}

/**
 * The invisible Turnstile behind a sign-in form. `run` gets a token and passes it on; with no captcha on this server
 * it passes an empty one straight away. Render `widget` inside the form that uses it, so a challenge that does ask for
 * interaction sits above the button.
 */
export function useCaptcha({ required, ready, onFail }: { required: boolean; ready: boolean; onFail: (message: string) => void }) {
    const waiting = useRef<((token: string) => void) | null>(null);
    const spare = useRef("");
    const bound = useRef<BoundTurnstileObject | null>(null);
    const timeout = useRef<ReturnType<typeof setTimeout> | null>(null);
    const [loading, setLoading] = useState(false);
    const failRef = useRef(onFail);
    failRef.current = onFail;

    const clearTimer = () => {
        if (timeout.current) clearTimeout(timeout.current);
        timeout.current = null;
    };

    const run = useCallback((fn: (token: string) => Promise<void>) => {
        if (ready && !required) {
            void fn("");
            return;
        }
        if (BYPASS) {
            void fn(BYPASS);
            return;
        }
        clearTimer();
        const use = (token: string) => {
            setLoading(false);
            void fn(token).finally(() => bound.current?.reset());
        };
        if (spare.current) {
            const token = spare.current;
            spare.current = "";
            use(token);
            return;
        }
        setLoading(true);
        waiting.current = use;
        timeout.current = setTimeout(() => {
            if (!waiting.current) return;
            waiting.current = null;
            setLoading(false);
            failRef.current("Verification timed out. Please try again.");
            bound.current?.reset();
        }, 10000);
        // Invisible Turnstile requires explicit execution per action.
        bound.current?.execute();
    }, [ready, required]);

    const widget = TURNSTILE_KEY && (!ready || required) && !BYPASS ? (
        <CaptchaWidget
            onLoad={(loaded) => {
                bound.current = loaded;
                if (waiting.current) loaded.execute();
            }}
            onUnmount={() => {
                bound.current = null;
                spare.current = "";
                // The form is gone, so its request must not run on the next one's widget.
                clearTimer();
                if (waiting.current) {
                    waiting.current = null;
                    setLoading(false);
                }
            }}
            onVerify={(token, from) => {
                if (from) bound.current = from;
                clearTimer();
                const fn = waiting.current;
                waiting.current = null;
                if (fn) fn(token);
                else spare.current = token;
            }}
            onError={(_error, from) => {
                if (from) bound.current = from;
                clearTimer();
                if (waiting.current) {
                    waiting.current = null;
                    setLoading(false);
                    failRef.current("Verification failed. Please try again.");
                }
                spare.current = "";
                bound.current?.reset();
            }}
            onExpire={() => {
                spare.current = "";
                bound.current?.reset();
            }}
            // A person is now solving a visible challenge; the timeout is for a widget that never answers.
            onBeforeInteractive={clearTimer}
        />
    ) : null;

    return { run, loading, widget };
}

function CaptchaWidget({ onLoad, onUnmount, onVerify, onError, onExpire, onBeforeInteractive }: WidgetProps): React.ReactNode {
    // A step change unmounts this widget; a stale handle would execute one Cloudflare has already removed.
    const unmount = useRef(onUnmount);
    unmount.current = onUnmount;
    const alive = useRef(true);
    useEffect(() => {
        alive.current = true;
        return () => {
            alive.current = false;
            unmount.current();
        };
    }, []);
    // A removed widget can still answer.
    const live = <A extends unknown[]>(fn: (...args: A) => void) => (...args: A) => { if (alive.current) fn(...args); };

    const mode = captchaMode(currentPortal());
    if (mode === "unavailable") return <CaptchaUnavailable />;
    if (mode === "frame") {
        return (
            <CaptchaFrame
                onLoad={live(onLoad)}
                onVerify={live(onVerify)}
                onError={live(onError)}
                onExpire={live(onExpire)}
                onBeforeInteractive={live(onBeforeInteractive)}
            />
        );
    }
    return (
        <Turnstile
            sitekey={TURNSTILE_KEY}
            execution="execute"
            appearance="interaction-only"
            // The auth screens are light-only; "auto" would follow the OS.
            theme="light"
            size="flexible"
            className="w-full empty:hidden"
            onLoad={live((_widgetId: string, loaded: BoundTurnstileObject) => onLoad(loaded))}
            onVerify={live(onVerify)}
            onError={live(onError)}
            onTimeout={live(onError)}
            onExpire={live(onExpire)}
            onBeforeInteractive={live(() => onBeforeInteractive())}
        />
    );
}
