import React, { useState, useRef, useEffect, useCallback, useMemo } from "react";
import { Link, useNavigate, useLocation } from "@tanstack/react-router";
import { motion, AnimatePresence } from "motion/react";
import { useForm } from "react-hook-form";
import { useQueryClient } from "@tanstack/react-query";
import { zodResolver } from "@hookform/resolvers/zod";
import { z } from "zod";
import toast from "react-hot-toast/headless";
import { ArrowLeft, Pencil, LockIcon, Loader2Icon } from "lucide-react";
import { usePasswordStrength } from "@/hooks/usePasswordStrength";

import Turnstile, { type BoundTurnstileObject } from "react-turnstile";
import AuthButton from "@/components/auth/button";
import ExternalLogin from "@/components/auth/external";
import CaptchaFrame, { CaptchaUnavailable } from "@/components/captcha/CaptchaFrame";
import { captchaMode, currentPortal, mainHost, portalBrandName, portalHostParam } from "@/lib/portal";
import { goToPortal, rememberPortalHandoff, usePortalForSignIn } from "@/lib/portalHandoff";
import { InputOTP, InputOTPGroup, InputOTPSlot } from "@/components/ui/input-otp";

import useLogin from "@/lib/api/hooks/auth/useLogin";
import useLoginConfirm from "@/lib/api/hooks/auth/useLoginConfirm";
import { useTwoFactorVerify } from "@/lib/api/hooks/auth/useTwoFactor";
import useLinkSSO from "@/lib/api/hooks/auth/useLinkSSO";
import useSetInitialPassword from "@/lib/api/hooks/auth/useSetInitialPassword";
import useRegister from "@/lib/api/hooks/auth/useRegister";
import useRegisterConfirm from "@/lib/api/hooks/auth/useRegisterConfirm";
import { saveTokens, takeSessionEndedNotice, SESSION_ENDED_MESSAGE } from "@/lib/auth";
import getUser from "@/lib/api/client/auth/getUser";
import { TURNSTILE_KEY, API_URL } from "@/lib/information";
import useBrand from "@/hooks/useBrand";
import useAuthConfig from "@/lib/api/hooks/auth/useAuthConfig";
import type Session from "@/lib/api/models/auth/Session";
import type { SSOLinkChallenge } from "@/lib/api/models/auth/LoginResult";
import beginSSO from "@/lib/api/client/auth/beginSSO";
import type { AppError } from "@/lib/api/client/normalizeError";
import buildError from "@/lib/helper/buildError";
import { postAuthNext, rememberSSONext } from "@/lib/helper/safeNext";
import { hrefTarget } from "@/lib/routerSearch";
import { captureException } from "@/lib/observability";
import { isEmpty, readAcquisition } from "@/lib/acquisition";
import type Token from "@/lib/api/models/auth/Token";
import { getTrustedDevice, setTrustedDevice, forgetTrustedDevice } from "@/lib/trustedDevice";
import {
    beginPasskeyLogin,
    passkeyChallengeUnavailable,
    passkeyLogin,
    passkeySupported,
    passkeyAutofillSupported,
    finishPasskeyLogin,
    safariNeedsExplicitPasskeyGesture,
    cancelPasskeyCeremony,
    PasskeyCancelled,
    PasskeyAutofillUnavailable,
    SUGGEST_PASSKEY_FLAG,
    type PasskeyLoginChallenge,
} from "@/lib/passkey";

/* ── Schemas ─────────────────────── */

const emailSchema = z.object({
    email: z.string().email("Please enter a valid email address"),
});

const signInSchema = z.object({
    password: z.string().min(1, "Password is required"),
});

const signUpSchema = z.object({
    password: z.string()
        .min(8, "Password must be at least 8 characters"),
    confirmPassword: z.string(),
    acceptTerms: z.boolean(),
}).refine((d) => d.password === d.confirmPassword, {
    message: "Passwords don't match",
    path: ["confirmPassword"],
}).refine((d) => d.acceptTerms === true, {
    message: "You must accept the terms",
    path: ["acceptTerms"],
});

/* ── Animation ─────────────────────── */

const slideVariants = {
    enter: (dir: number) => ({ opacity: 0, y: dir > 0 ? 20 : -20 }),
    center: { opacity: 1, y: 0 },
    exit: (dir: number) => ({ opacity: 0, y: dir > 0 ? -20 : 20 }),
};

const slideTrans = {
    y: { type: "tween" as const, duration: 0.25, ease: "easeOut" as const },
    opacity: { duration: 0.18 },
};

/* ── Shared input class ─────────────────────── */

const INPUT = "w-full h-11 rounded-lg border border-slate-200 bg-white px-4 text-[15px] text-slate-900 placeholder:text-slate-400 outline-none transition-colors duration-200 focus:border-sky-400 focus:ring-4 focus:ring-sky-400/15";

/* ── Password strength ─────────────────────── */

const strengthConfig = [
    { label: "Weak", color: "bg-red-400", width: "25%" },
    { label: "Weak", color: "bg-red-400", width: "25%" },
    { label: "Fair", color: "bg-amber-400", width: "50%" },
    { label: "Good", color: "bg-sky-400", width: "75%" },
    { label: "Strong", color: "bg-emerald-400", width: "100%" },
] as const;

function PasswordStrength({ score, warning }: { score: 0 | 1 | 2 | 3 | 4; warning: string }) {
    const cfg = strengthConfig[score];

    return (
        <div className="space-y-1">
            <div className="h-1 w-full bg-slate-100 rounded-full overflow-hidden">
                <motion.div
                    className={`h-full rounded-full ${cfg.color}`}
                    initial={{ width: 0 }}
                    animate={{ width: cfg.width }}
                    transition={{ duration: 0.35, ease: "easeOut" }}
                />
            </div>
            <p className="text-xs text-slate-400">{cfg.label} password</p>
            {warning && <p className="text-xs text-rose-500">{warning}</p>}
        </div>
    );
}

/* ── Error fade ─────────────────────── */

function FieldError({ message }: { message?: string }) {
    return (
        <AnimatePresence>
            {message && (
                <motion.p
                    initial={{ opacity: 0, y: -4 }}
                    animate={{ opacity: 1, y: 0 }}
                    exit={{ opacity: 0, y: -4 }}
                    transition={{ duration: 0.2 }}
                    className="text-xs text-rose-500 mt-1 pl-0.5"
                >
                    {message}
                </motion.p>
            )}
        </AnimatePresence>
    );
}

/* ── Countdown hook ─────────────────────── */

function useCountdown(seconds: number) {
    const [count, setCount] = useState(seconds);
    const [active, setActive] = useState(true);
    useEffect(() => {
        if (!active || count <= 0) return;
        const id = setInterval(() => setCount((c) => c - 1), 1000);
        return () => clearInterval(id);
    }, [active, count]);
    const reset = useCallback(() => { setCount(seconds); setActive(true); }, [seconds]);
    return { count, expired: count <= 0, reset };
}

/* ═══════════════════════════════════════════
   Main multi-step auth page
   ═══════════════════════════════════════════ */

type Step = "email" | "signin" | "signup" | "verify" | "2fa" | "link" | "initial";
type PasskeyStatus = "preparing" | "ready" | "waiting" | "timeout" | "not-found" | "error";
// Why a signup cannot proceed. Either read off /auth/config before the form is
// shown, or returned by the API when the policy changed mid-session.
type SignupBlock = "invite_only" | "closed" | "invitation_invalid" | "portal_invite_only";

const REFUSAL_CODES: Record<string, SignupBlock> = {
    registration_invite_only: "invite_only",
    registration_closed: "closed",
    invitation_invalid: "invitation_invalid",
    portal_registration_closed: "portal_invite_only",
};

export default function LoginPage() {
    const navigate = useNavigate();
    const location = useLocation();
    const queryClient = useQueryClient();
    // What this backend actually supports. Gating on import.meta.env.DEV meant
    // the widget mounted in every container build regardless of
    // CAPTCHA_PROVIDER, so login silently required reaching
    // challenges.cloudflare.com even on an air-gapped install.
    const { config: authConfig, ready: authConfigReady, unreachable: authConfigUnreachable } = useAuthConfig();
    const brand = useBrand();

    // A brand new instance has no account to sign in as. Send them to the
    // claim link rather than showing a form that cannot succeed.
    useEffect(() => {
        if (authConfigReady && authConfig.setup_required) navigate({ to: "/setup", replace: true });
    }, [authConfigReady, authConfig.setup_required, navigate]);

    // The SSO callback redirects here with a reason when the provider or the
    // exchange refused, so the failure is visible instead of silent.
    useEffect(() => {
        const reason = new URLSearchParams(location.searchStr).get("sso_error");
        if (reason) toast.error(reason);
    }, [location.searchStr]);
    // Landing here because the server ended the session gets one plain line.
    useEffect(() => {
        if (takeSessionEndedNotice()) toast(SESSION_ENDED_MESSAGE, { id: "session-ended" });
    }, []);
    const captchaRequired = authConfig.captcha;
    const turnstileBypassToken = import.meta.env.DEV
        ? (import.meta.env.VITE_TURNSTILE_BYPASS_TOKEN?.trim() || "")
        : "";

    // A social or single sign-on login that hits an enrolled TOTP comes back
    // here with its pending challenge rather than a session, because the 2FA
    // form lives on this screen. See the SSO landing page.
    const ssoTwoFA = location.state.two_fa_pending ?? "";
    // A federated sign-in whose address already belongs to an account with a
    // password comes back the same way: the identity is attached, and the
    // session issued, only once that password is entered here.
    const ssoLink = location.state.sso_link ?? null;
    // The pending token is single use, so it must not survive a reload of this
    // screen: history state does, and would leave a form that can only fail.
    useEffect(() => {
        if (ssoTwoFA || ssoLink) navigate({ ...hrefTarget(location.pathname + location.searchStr), replace: true, state: {} });
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, []);

    /* State */
    const [step, setStep] = useState<Step>(ssoTwoFA ? "2fa" : ssoLink ? "link" : "email");
    const [linkChallenge, setLinkChallenge] = useState<SSOLinkChallenge | null>(ssoLink);
    const [mode, setMode] = useState<"signin" | "signup">(() =>
        location.pathname.includes("/register") ||
        new URLSearchParams(location.searchStr).get("mode") === "signup"
            ? "signup"
            : "signin"
    );

    // The invitation token from /invite. It is the only thing that reopens
    // signup on an invite_only instance, so it drives the whole screen.
    const inviteToken = useMemo(
        () => new URLSearchParams(location.searchStr).get("invite") ?? "",
        [location.searchStr],
    );
    // Where this signup came from, read once from the URL so a re-render or a
    // history replace cannot lose it. Empty for a direct visit.
    const acquisition = useMemo(() => {
        const acq = readAcquisition();
        return isEmpty(acq) ? undefined : acq;
    }, []);

    // A portal domain creates accounts only from an agency's invitation.
    const onPortal = currentPortal().portal;
    const signupPossible = onPortal ? !!inviteToken : authConfig.registration === "false" || !!inviteToken;
    // Set when the API refuses a signup the screen believed was possible.
    const [refusal, setRefusal] = useState<SignupBlock | null>(null);
    const signupGate = mode === "signup" && !authConfigReady;
    const showSignupUnavailable = mode === "signup" && authConfigReady && (!signupPossible || !!refusal);
    const signupBlock: SignupBlock =
        refusal ?? (onPortal ? "portal_invite_only" : authConfig.registration === "invite_only" ? "invite_only" : "closed");
    // A passkey is bound to the main address, so a portal domain offers every other method.
    const passkeysEnabled = authConfig.passkeys && !onPortal;
    // Set when an agency portal sent the person here to sign in; the session then goes to that portal.
    const handoffHost = useMemo(
        () => (onPortal ? "" : portalHostParam(new URLSearchParams(location.searchStr).get("portal"))),
        [onPortal, location.searchStr],
    );
    const handoffPortal = usePortalForSignIn(handoffHost).data ?? null;
    const providers = authConfig.providers ?? [];

    /* Mode change — update URL without remounting */
    const invitationConsumed = useRef(false);
    const handleModeChange = (m: "signin" | "signup") => {
        setMode(m);
        setRefusal(null);
        // Keep the query string: dropping it is how ?invite= and ?next= were
        // silently lost on a toggle, turning an invited signup into a refused one.
        // The current state carries the router's entry key; null would wipe it.
        const params = new URLSearchParams(location.searchStr);
        if (invitationConsumed.current) {
            params.delete("invite");
            params.set("next", postAuthNext(params.get("next"), true));
        }
        window.history.replaceState(
            window.history.state,
            "",
            `${m === "signin" ? "/auth/login" : "/auth/register"}${params.size ? `?${params}` : ""}`,
        );
    };
    // /invite sends the invited address along, because the backend only accepts
    // a signup whose email matches the invitation exactly.
    const [email, setEmail] = useState(
        () => new URLSearchParams(location.searchStr).get("email")?.trim() ?? "",
    );
    const [password, setPassword] = useState("");
    const [session, setSession] = useState("");
    const [pendingToken, setPendingToken] = useState(ssoTwoFA);
    // The single-use challenge a sign-in with an issued initial password returns.
    const [initialToken, setInitialToken] = useState("");
    const [direction, setDirection] = useState(0);
    const pendingRef = useRef<((token: string) => void) | null>(null);
    const tokenRef = useRef<string>("");
    const turnstileRef = useRef<BoundTurnstileObject | null>(null);
    const [captchaLoading, setCaptchaLoading] = useState(false);
    const captchaTimeoutRef = useRef<ReturnType<typeof setTimeout> | null>(null);

    /* Mutations */
    const loginMutation = useLogin();
    const registerMutation = useRegister();
    const loginConfirmMutation = useLoginConfirm();
    const verify2FAMutation = useTwoFactorVerify();
    const linkMutation = useLinkSSO();
    const initialPasswordMutation = useSetInitialPassword();
    const registerConfirmMutation = useRegisterConfirm();

    const pending = captchaLoading ||
        loginMutation.isPending || registerMutation.isPending ||
        loginConfirmMutation.isPending || registerConfirmMutation.isPending;

    /* Step nav */
    const goTo = (s: Step, dir: 1 | -1 = 1) => { setDirection(dir); setStep(s); };

    /* ── Passkey sign-in (single step, no OTP) ─────────────────────── */
    const [passkeyPending, setPasskeyPending] = useState(false);
    // Shown when an explicit passkey attempt found nothing on this device.
    const [noPasskeyHere, setNoPasskeyHere] = useState(false);
    const [passkeyStatus, setPasskeyStatus] = useState<PasskeyStatus>("preparing");
    const explicitPasskeyChallengeRef = useRef<PasskeyLoginChallenge | null>(null);
    const explicitPasskeyChallengePendingRef = useRef(false);
    const passkeyAutofillUnavailableRef = useRef(false);

    const completeSession = useCallback(async (token: Token) => {
        // A sign-in made for a portal goes there and leaves no session on this address.
        if (handoffHost) {
            try {
                await goToPortal(handoffHost, token.access_token);
            } catch (err) {
                toast.error(buildError(err as AppError));
            }
            return;
        }
        saveTokens(token as unknown as Record<string, unknown>);
        // Drop any cache from the logged-out state. `useUser` is
        // `refetchOnMount: false`, so a stale/errored ["auth","me"] entry would
        // otherwise survive into the app shell. Mirrors useLogout().
        queryClient.clear();
        // Prime identity with the NEW token BEFORE entering the gated shell.
        // Navigating the instant tokens are saved raced UserProvider's mount:
        // with no cached profile and refetchOnMount:false, the loader could spin
        // until a manual reload / window refocus (the reported infinite load).
        // Fetching /auth/me here resolves it deterministically — the network and
        // token are known-good (login just succeeded) — and a genuine auth
        // failure surfaces as a redirect rather than a hang.
        try {
            await queryClient.fetchQuery({ queryKey: ["auth", "me"], queryFn: getUser });
        } catch {
            // UserProvider re-attempts and redirects to login on a real failure.
        }
        // Honor a post-auth ?next= (internal paths only), else the default
        // home. Powers the /invite link: sign in, then bounce back to accept.
        const params = new URLSearchParams(location.searchStr);
        const next = params.get("next");
        navigate(hrefTarget(postAuthNext(next, invitationConsumed.current)));
    }, [navigate, queryClient, location.searchStr, handoffHost]);

    // Conditional UI: surface passkeys inside the email field's native autofill
    // — no modal, no layout shift. Stays pending until the user picks a passkey
    // (or it's aborted). Cancellation is silent by design. Extracted so it can
    // be re-armed after an explicit-button ceremony settles.
    const runConditionalPasskey = useCallback(async (signal?: AbortSignal) => {
        if (passkeyAutofillUnavailableRef.current) return;
        if (safariNeedsExplicitPasskeyGesture()) return;
        if (!passkeySupported() || !(await passkeyAutofillSupported())) return;
        try {
            const token = await passkeyLogin({ conditional: true, signal });
            toast.success("Welcome back!");
            await completeSession(token);
        } catch (e) {
            if (e instanceof PasskeyAutofillUnavailable) {
                passkeyAutofillUnavailableRef.current = true;
                return;
            }
            // Cancel / no-passkey is expected here; report only real failures.
            if (e instanceof PasskeyCancelled || passkeyChallengeUnavailable(e)) return;
            captureException(e);
        }
    }, [completeSession]);

    const prepareExplicitPasskey = useCallback((preserveStatus = false, signal?: AbortSignal) => {
        if (!passkeySupported() || explicitPasskeyChallengeRef.current || explicitPasskeyChallengePendingRef.current) return;

        if (!preserveStatus) setPasskeyStatus("preparing");
        explicitPasskeyChallengePendingRef.current = true;
        beginPasskeyLogin(signal)
            .then((challenge) => {
                explicitPasskeyChallengeRef.current = challenge;
                if (!preserveStatus) setPasskeyStatus("ready");
            })
            .catch((e) => {
                // This one starts on mount, so leaving the page rejects it.
                // That is not a state the page still has an opinion about.
                if (e instanceof PasskeyCancelled) return;
                setPasskeyStatus("error");
                if (!passkeyChallengeUnavailable(e)) captureException(e);
            })
            .finally(() => {
                explicitPasskeyChallengePendingRef.current = false;
            });
    }, []);

    // Never start a WebAuthn ceremony a deployment cannot finish: without a
    // secure context (or with passkeys off) this only produced an opaque error.
    useEffect(() => {
        if (!passkeysEnabled) return;
        const challenges = new AbortController();
        prepareExplicitPasskey(false, challenges.signal);
        void runConditionalPasskey(challenges.signal);
        return () => {
            // A named reason keeps leaving the page recognisable as a cancellation wherever the rejection surfaces.
            challenges.abort(new PasskeyCancelled("aborted"));
            cancelPasskeyCeremony();
        };
    }, [passkeysEnabled, prepareExplicitPasskey, runConditionalPasskey]);

    // The "no passkey here" note is informational, not an error — auto-dismiss
    // it so it never lingers.
    useEffect(() => {
        if (!noPasskeyHere) return;
        const id = setTimeout(() => setNoPasskeyHere(false), 8000);
        return () => clearTimeout(id);
    }, [noPasskeyHere]);

    const handlePasskey = useCallback(async () => {
        setNoPasskeyHere(false);

        const challenge = explicitPasskeyChallengeRef.current;
        explicitPasskeyChallengeRef.current = null;
        if (!challenge) {
            setPasskeyStatus("preparing");
            toast.error("Passkey sign-in is getting ready. Please try again in a moment.");
            prepareExplicitPasskey(true);
            return;
        }

        // Release the background conditional request so the modal ceremony owns
        // the authenticator.
        cancelPasskeyCeremony();
        let signedIn = false;
        setPasskeyPending(true);
        setPasskeyStatus("waiting");
        try {
            const token = await finishPasskeyLogin(challenge);
            signedIn = true;
            toast.success("Welcome back!");
            await completeSession(token);
        } catch (e) {
            if (e instanceof PasskeyCancelled) {
                // WebAuthn can't distinguish "no passkey on this device" from
                // "user dismissed the sheet" — both are NotAllowedError, by
                // design (no credential enumeration). Since the user explicitly
                // asked for a passkey, surface a calm inline note pointing at
                // the still-visible password / Google / Apple options.
                if (e.reason === "not-allowed") {
                    setNoPasskeyHere(true);
                    setPasskeyStatus("not-found");
                } else if (e.reason === "timeout") {
                    setPasskeyStatus("timeout");
                    toast.error("Safari didn't show a passkey prompt. Try again, or use password sign-in.");
                } else {
                    // Aborted: nothing to explain, but the button has to be usable again.
                    setPasskeyStatus("ready");
                }
            } else {
                setPasskeyStatus("error");
                toast.error((e as Error)?.message || "Couldn't sign in with a passkey.");
            }
        } finally {
            setPasskeyPending(false);
            prepareExplicitPasskey(!signedIn);
            // Re-arm autofill (unless we're navigating away) so a synced/roaming
            // passkey keeps being offered on the email field.
            if (!signedIn) void runConditionalPasskey();
        }
    }, [completeSession, prepareExplicitPasskey, runConditionalPasskey]);

    /* Captcha helper — invisible Turnstile with loading + timeout */
    const withCaptcha = useCallback((fn: (token: string) => Promise<void>) => {
        // No captcha configured server-side means no token to obtain. Waiting
        // on a widget that will never load is how this used to hang for ten
        // seconds and then fail with "Verification timed out". The widget above
        // stays mounted until the config resolves, so this only skips it once
        // we know the backend does not verify a token.
        if (authConfigReady && !captchaRequired) {
            void fn("");
            return;
        }
        if (turnstileBypassToken) {
            void fn(turnstileBypassToken);
            return;
        }

        if (captchaTimeoutRef.current) {
            clearTimeout(captchaTimeoutRef.current);
            captchaTimeoutRef.current = null;
        }

        const execute = (token: string) => {
            setCaptchaLoading(false);
            fn(token).finally(() => turnstileRef.current?.reset());
        };

        if (tokenRef.current) {
            const t = tokenRef.current;
            tokenRef.current = "";
            execute(t);
        } else {
            setCaptchaLoading(true);
            pendingRef.current = execute;
            captchaTimeoutRef.current = setTimeout(() => {
                if (pendingRef.current) {
                    pendingRef.current = null;
                    setCaptchaLoading(false);
                    toast.error("Verification timed out. Please try again.");
                    turnstileRef.current?.reset();
                }
            }, 10000);
            // Invisible Turnstile requires explicit execution per action.
            turnstileRef.current?.execute();
        }
    }, [turnstileBypassToken, captchaRequired, authConfigReady]);

    const onTurnstileVerify = (token: string, bound?: BoundTurnstileObject) => {
        if (bound) turnstileRef.current = bound;
        if (captchaTimeoutRef.current) {
            clearTimeout(captchaTimeoutRef.current);
            captchaTimeoutRef.current = null;
        }
        if (pendingRef.current) {
            const fn = pendingRef.current;
            pendingRef.current = null;
            fn(token);
        } else {
            tokenRef.current = token;
        }
    };

    const onTurnstileError = (_error?: unknown, bound?: BoundTurnstileObject) => {
        if (bound) turnstileRef.current = bound;
        if (captchaTimeoutRef.current) {
            clearTimeout(captchaTimeoutRef.current);
            captchaTimeoutRef.current = null;
        }
        if (pendingRef.current) {
            pendingRef.current = null;
            setCaptchaLoading(false);
            toast.error("Verification failed. Please try again.");
        }
        tokenRef.current = "";
        turnstileRef.current?.reset();
    };

    /* Completes a login that needed no emailed code, honoring the 2FA gate. */
    const finishDirectLogin = useCallback(async (res: Session): Promise<boolean> => {
        if (res.two_fa_required) {
            if (!res.pending_token) {
                toast.error("Something went wrong, please try again.");
                return false;
            }
            setPendingToken(res.pending_token);
            goTo("2fa");
            return true;
        }
        if (!res.token?.access_token) {
            toast.error("Something went wrong, please try again.");
            return false;
        }
        toast.success("Welcome back!");
        try { sessionStorage.setItem(SUGGEST_PASSKEY_FLAG, "1"); } catch { /* storage unavailable */ }
        await completeSession(res.token);
        return true;
    }, [completeSession]);

    /* Browser sign-in with a provider: "oidc", "google" or "apple". The backend
       mints state, nonce and the PKCE verifier and stores them server-side, so
       the client only needs the URL. The whole page navigates rather than
       opening a popup, and the provider returns to /auth/sso. */
    const handleProvider = useCallback(async (provider: string) => {
        try {
            const { url } = await beginSSO(provider, acquisition);
            rememberSSONext(new URLSearchParams(window.location.search).get("next"));
            rememberPortalHandoff(handoffHost);
            window.location.href = url;
        } catch (e) {
            toast.error(buildError(e as AppError));
        }
    }, [handoffHost, acquisition]);
    const handleSSO = useCallback(() => handleProvider("oidc"), [handleProvider]);

    /* ── Step 1: Email ─────────────────────── */
    const handleEmailContinue = (data: z.infer<typeof emailSchema>) => {
        setEmail(data.email);
        goTo(mode === "signin" ? "signin" : "signup");
    };

    /* ── Step 2a: Sign in ─────────────────────── */
    const handleSignIn = (data: z.infer<typeof signInSchema>) => {
        setPassword(data.password);
        withCaptcha(async (token) => {
            try {
                const res = await loginMutation.mutateAsync({
                    email,
                    password: data.password,
                    turnstile: token,
                    device_token: getTrustedDevice(email),
                });
                // An issued initial password opens nothing until the holder
                // chooses their own; the sign-in continues from that step.
                if (res.password_change_required) {
                    if (!res.pending_token) {
                        toast.error("Something went wrong, please try again.");
                        return;
                    }
                    setInitialToken(res.pending_token);
                    goTo("initial");
                    return;
                }
                // A deployment with the login code turned off, or a device this
                // account has used before, completes here: there is nothing to
                // confirm and nothing was emailed.
                if (!res.code_required) {
                    if (await finishDirectLogin(res)) return;
                    return;
                }
                toast.success("Verification code sent!");
                setSession(res.session ?? "");
                goTo("verify");
            } catch (e) {
                toast.error(buildError(e as AppError));
            }
        });
    };

    /* ── Step 2b: Sign up ─────────────────────── */
    const handleSignUp = (data: z.infer<typeof signUpSchema>) => {
        setPassword(data.password);
        withCaptcha(async (token) => {
            try {
                const res = await registerMutation.mutateAsync({
                    email,
                    password: data.password,
                    turnstile: token,
                    invite: inviteToken || undefined,
                    acquisition,
                });
                // Email verification off means the account already exists and
                // is signed in: land in the dashboard.
                if (!res.code_required) {
                    invitationConsumed.current = !!inviteToken;
                    if (res.token) {
                        toast.success(`Welcome to ${portalBrandName(currentPortal(), brand.name)}!`);
                        await completeSession(res.token);
                        return;
                    }
                    toast.success("Account created. Sign in to continue.");
                    handleModeChange("signin");
                    goTo("signin");
                    return;
                }
                toast.success("Verification code sent!");
                setSession(res.session ?? "");
                goTo("verify");
            } catch (e) {
                const err = e as AppError;
                // A deployment policy refusal is not a transient error, so it
                // becomes a panel that explains the next step, not a toast.
                const blocked = err.code ? REFUSAL_CODES[err.code] : undefined;
                if (blocked) {
                    setRefusal(blocked);
                    return;
                }
                toast.error(buildError(err));
            }
        });
    };

    /* ── Step 3: OTP ─────────────────────── */
    // No captcha here: sign-in already spent one, and the signed, single-use
    // session it issued is the proof. A Turnstile token is single use, so the
    // old second challenge could only make people solve it twice.
    const handleVerify = (code: string, rememberDevice: boolean) => {
        if (code.length !== 6 || pending) return;
        void (async () => {
            try {
                if (mode === "signin") {
                    const res = await loginConfirmMutation.mutateAsync({ session, code, remember_device: rememberDevice });
                    if (res.device_token) setTrustedDevice(email, res.device_token);
                    else if (!rememberDevice) forgetTrustedDevice(email);
                    // 2FA gate: instead of a session we got a single-use pending
                    // token — collect the TOTP/recovery code in a dedicated step.
                    if (res.two_fa_required) {
                        if (!res.pending_token) {
                            toast.error("Something went wrong, please try again.");
                            return;
                        }
                        setPendingToken(res.pending_token);
                        goTo("2fa");
                        return;
                    }
                    if (!res.access_token) {
                        toast.error("Something went wrong, please try again.");
                        return;
                    }
                    toast.success("Welcome back!");
                    // Nudge passwordless enrollment once the dashboard loads.
                    try { sessionStorage.setItem(SUGGEST_PASSKEY_FLAG, "1"); } catch { /* storage unavailable */ }
                    // completeSession saves tokens, clears stale cache, primes the
                    // profile with the new token, then navigates — so the gated
                    // shell never mounts without identity (no infinite loader).
                    await completeSession(res as unknown as Token);
                } else {
                    const created = await registerConfirmMutation.mutateAsync({ session, code });
                    invitationConsumed.current = !!inviteToken;
                    if (created?.token) {
                        toast.success(`Welcome to ${portalBrandName(currentPortal(), brand.name)}!`);
                        await completeSession(created.token);
                        return;
                    }
                    toast.success("Account created! Please sign in.");
                    handleModeChange("signin");
                    goTo("email", -1);
                }
            } catch (e) {
                toast.error(buildError(e as AppError));
            }
        })();
    };

    /* ── Step 4: 2FA (TOTP / recovery) ───── */
    // No captcha here: captcha was already spent at sign-in and the verify
    // endpoint is rate-limited server-side.
    const handle2FA = async (code: string) => {
        try {
            const token = await verify2FAMutation.mutateAsync({ pending_token: pendingToken, code });
            toast.success("Welcome back!");
            try { sessionStorage.setItem(SUGGEST_PASSKEY_FLAG, "1"); } catch { /* storage unavailable */ }
            await completeSession(token);
        } catch (e) {
            toast.error(buildError(e as AppError));
        }
    };

    /* ── Initial password: replace an issued password, then continue ── */
    // No captcha: sign-in already spent one, and the single-use challenge it
    // returned is the proof. What follows is the normal sign-in.
    const handleInitialPassword = async (newPassword: string) => {
        if (!initialToken) return;
        try {
            const res = await initialPasswordMutation.mutateAsync({
                pending_token: initialToken,
                password: newPassword,
                device_token: getTrustedDevice(email) || undefined,
            });
            setInitialToken("");
            // A resent code signs in again, now with the chosen password.
            setPassword(newPassword);
            if (res.code_required) {
                toast.success("Password saved. Verification code sent!");
                setSession(res.session ?? "");
                goTo("verify");
                return;
            }
            await finishDirectLogin(res);
        } catch (e) {
            toast.error(buildError(e as AppError));
            // The challenge is spent or expired: only a new sign-in can continue.
            if ((e as AppError).code === "password_change_expired") {
                setInitialToken("");
                goTo("signin", -1);
            }
        }
    };

    /* ── Link step: a provider sign-in on an existing password account ── */
    // No captcha: the pending token is the proof of a completed provider
    // flow, and a wrong password is metered server-side like a sign-in.
    const handleLink = async (password: string) => {
        if (!linkChallenge) return;
        try {
            const res = await linkMutation.mutateAsync({ pending_token: linkChallenge.pending_token, password });
            if (res.two_fa_required) {
                if (!res.pending_token) {
                    toast.error("Something went wrong, please try again.");
                    return;
                }
                setPendingToken(res.pending_token);
                goTo("2fa");
                return;
            }
            if (!res.access_token) {
                toast.error("Something went wrong, please try again.");
                return;
            }
            toast.success(`${providerLabel(linkChallenge.provider)} sign-in added to your account`);
            await completeSession(res as unknown as Token);
        } catch (e) {
            toast.error(buildError(e as AppError));
            // The challenge is gone (expired or exhausted), so the form can
            // only fail from here: back to the start.
            if ((e as AppError).code === "sso_link_expired") {
                setLinkChallenge(null);
                goTo("email", -1);
            }
        }
    };

    /* What a provider is called on screen. Generic OIDC carries the name the
       operator configured, so a deployment behind Okta says Okta. */
    const providerLabel = (provider: string): string => {
        if (provider === "google") return "Google";
        if (provider === "apple") return "Apple";
        return authConfig.provider_labels?.oidc || "single sign-on";
    };

    /* ── Resend OTP ─────────────────────── */
    const handleResend = useCallback(() => {
        withCaptcha(async (token) => {
            try {
                const res = mode === "signin"
                    ? await loginMutation.mutateAsync({ email, password, turnstile: token })
                    : await registerMutation.mutateAsync({ email, password, turnstile: token, invite: inviteToken || undefined, acquisition });
                toast.success("Code resent!");
                setSession(res.session ?? "");
            } catch (e) {
                toast.error(buildError(e as AppError));
            }
        });
    }, [mode, email, password, inviteToken, acquisition, loginMutation, registerMutation, withCaptcha]);

    // Rendered inside the form that needs it, so a challenge that does ask for
    // interaction sits above the button at the inputs' width instead of
    // dangling under the card. One step shows at a time, so one widget exists.
    const captchaWidget = TURNSTILE_KEY && (!authConfigReady || captchaRequired) && !turnstileBypassToken ? (
        <CaptchaWidget
            onLoad={(bound) => {
                turnstileRef.current = bound;
                if (pendingRef.current) bound.execute();
            }}
            onUnmount={() => { turnstileRef.current = null; tokenRef.current = ""; }}
            onVerify={onTurnstileVerify}
            onError={onTurnstileError}
            onExpire={() => { tokenRef.current = ""; turnstileRef.current?.reset(); }}
            onBeforeInteractive={() => {
                // A person is now solving a visible challenge; the timeout is
                // for a widget that never answers, not for them.
                if (captchaTimeoutRef.current) {
                    clearTimeout(captchaTimeoutRef.current);
                    captchaTimeoutRef.current = null;
                }
            }}
        />
    ) : null;

    return (
        <div className="relative">
            {handoffPortal && (
                <div className="mb-5 rounded-md border border-slate-200 bg-slate-50 px-3 py-2 text-[12.5px] leading-relaxed text-slate-600">
                    Sign in to continue to <span className="font-medium text-slate-800">{handoffPortal.brand.name}</span> at{" "}
                    <span className="font-medium text-slate-800 break-all">{handoffPortal.host}</span>.
                </div>
            )}
            {authConfigUnreachable && (
                <div className="mb-5 rounded-md border border-amber-200 bg-amber-50 px-3 py-2 text-[12.5px] leading-relaxed text-amber-800">
                    Could not reach the API at <span className="font-mono break-all">{API_URL}</span>. The sign-in
                    options shown here may not match this server.
                </div>
            )}

            <AnimatePresence mode="wait" custom={direction} initial={false}>
                {/* Whether a signup can succeed is a server answer. Wait for it
                    rather than flashing a form this instance would refuse. */}
                {signupGate ? (
                    <MotionWrap key="signup-gate" direction={direction}>
                        <div className="py-20 grid place-items-center">
                            <Loader2Icon className="w-5 h-5 animate-spin text-slate-300" />
                        </div>
                    </MotionWrap>
                ) : null}
                {!signupGate && showSignupUnavailable ? (
                    <MotionWrap key="signup-unavailable" direction={direction}>
                        <SignupUnavailable
                            block={signupBlock}
                            docsUrl={onPortal ? "" : authConfig.docs_url}
                            onBack={() => {
                                handleModeChange("signin");
                                goTo("email", -1);
                            }}
                        />
                    </MotionWrap>
                ) : null}
                {!signupGate && !showSignupUnavailable && step === "email" && (
                    <MotionWrap key="email" direction={direction}>
                        <EmailStep
                            mode={mode}
                            canSignUp={signupPossible && authConfigReady}
                            invited={!!inviteToken}
                            providers={providers}
                            passkeysEnabled={passkeysEnabled}
                            portalNote={onPortal && authConfig.passkeys}
                            onProvider={handleProvider}
                            onModeChange={handleModeChange}
                            defaultEmail={email}
                            onContinue={handleEmailContinue}
                            onPasskey={handlePasskey}
                            onPasskeyPrepare={prepareExplicitPasskey}
                            passkeyPending={passkeyPending}
                            passkeyStatus={passkeyStatus}
                            noPasskey={noPasskeyHere}
                        />
                    </MotionWrap>
                )}
                {!signupGate && !showSignupUnavailable && step === "signin" && (
                    <MotionWrap key="signin" direction={direction}>
                        <SignInStep
                            email={email}
                            pending={pending}
                            ssoEnabled={providers.includes("oidc")}
                            ssoLabel={authConfig.provider_labels?.oidc}
                            onSSO={handleSSO}
                            onBack={() => goTo("email", -1)}
                            onSubmit={handleSignIn}
                            captcha={captchaWidget}
                        />
                    </MotionWrap>
                )}
                {!signupGate && !showSignupUnavailable && step === "signup" && (
                    <MotionWrap key="signup" direction={direction}>
                        <SignUpStep
                            email={email}
                            pending={pending}
                            onBack={() => goTo("email", -1)}
                            onSubmit={handleSignUp}
                            captcha={captchaWidget}
                        />
                    </MotionWrap>
                )}
                {!signupGate && !showSignupUnavailable && step === "verify" && (
                    <MotionWrap key="verify" direction={direction}>
                        <VerifyStep
                            mailDelivers={authConfig.mail_delivers}
                            email={email}
                            pending={pending}
                            onBack={() => goTo(mode === "signin" ? "signin" : "signup", -1)}
                            onSubmit={handleVerify}
                            onResend={handleResend}
                            canRemember={mode === "signin" && authConfig.login_code === "new_device"}
                            captcha={captchaWidget}
                        />
                    </MotionWrap>
                )}

                {!signupGate && !showSignupUnavailable && step === "initial" && (
                    <MotionWrap key="initial" direction={direction}>
                        <InitialPasswordStep
                            email={email}
                            pending={initialPasswordMutation.isPending}
                            onBack={() => {
                                setInitialToken("");
                                goTo("signin", -1);
                            }}
                            onSubmit={handleInitialPassword}
                        />
                    </MotionWrap>
                )}

                {!signupGate && !showSignupUnavailable && step === "link" && linkChallenge && (
                    <MotionWrap key="link" direction={direction}>
                        <LinkStep
                            email={linkChallenge.email}
                            providerLabel={providerLabel(linkChallenge.provider)}
                            pending={linkMutation.isPending}
                            onBack={() => {
                                setLinkChallenge(null);
                                goTo("email", -1);
                            }}
                            onSubmit={handleLink}
                        />
                    </MotionWrap>
                )}

                {!signupGate && !showSignupUnavailable && step === "2fa" && (
                    <MotionWrap key="2fa" direction={direction}>
                        <TwoFactorStep
                            pending={verify2FAMutation.isPending}
                            onBack={() => {
                                setPendingToken("");
                                // A challenge reached from a provider sign-in or
                                // the link step has no emailed code to return to.
                                goTo(session ? "verify" : "email", -1);
                            }}
                            onSubmit={handle2FA}
                        />
                    </MotionWrap>
                )}
            </AnimatePresence>

        </div>
    );
}

/* ── Motion wrapper ─────────────────────── */

function MotionWrap({ children, direction }: { children: React.ReactNode; direction: number }) {
    return (
        <motion.div
            custom={direction}
            variants={slideVariants}
            initial="enter"
            animate="center"
            exit="exit"
            transition={slideTrans}
        >
            {children}
        </motion.div>
    );
}

/* ── Captcha ─────────────────────── */

function CaptchaWidget({
    onLoad,
    onUnmount,
    onVerify,
    onError,
    onExpire,
    onBeforeInteractive,
}: {
    onLoad: (bound: BoundTurnstileObject) => void;
    onUnmount: () => void;
    onVerify: (token: string, bound?: BoundTurnstileObject) => void;
    onError: (error?: unknown, bound?: BoundTurnstileObject) => void;
    onExpire: () => void;
    onBeforeInteractive: () => void;
}) {
    // A step change unmounts this widget; a stale handle would execute a
    // widget Cloudflare has already removed.
    const unmountRef = useRef(onUnmount);
    unmountRef.current = onUnmount;
    useEffect(() => () => unmountRef.current(), []);

    const mode = captchaMode(currentPortal());
    if (mode === "unavailable") return <CaptchaUnavailable />;
    if (mode === "frame") {
        return (
            <CaptchaFrame
                onLoad={onLoad}
                onVerify={onVerify}
                onError={onError}
                onExpire={onExpire}
                onBeforeInteractive={onBeforeInteractive}
            />
        );
    }

    return (
        <Turnstile
            sitekey={TURNSTILE_KEY}
            execution="execute"
            appearance="interaction-only"
            // The auth screens are light-only. The default "auto" followed the
            // OS and drew a black widget on the white card.
            theme="light"
            size="flexible"
            className="w-full empty:hidden"
            onLoad={(_widgetId, bound) => onLoad(bound)}
            onVerify={onVerify}
            onError={onError}
            onTimeout={onError}
            onExpire={onExpire}
            onBeforeInteractive={() => onBeforeInteractive()}
        />
    );
}

/* ── Back button ─────────────────────── */

function BackButton({ onClick }: { onClick: () => void }) {
    return (
        <button
            type="button"
            onClick={onClick}
            className="inline-flex items-center gap-1 text-sm text-slate-400 hover:text-slate-600 transition-colors mb-5 cursor-pointer"
        >
            <ArrowLeft className="w-4 h-4" />
            Back
        </button>
    );
}

/* Editable email chip — shows the address entered in step 1 and goes back. */
function EmailPill({ email, onEdit }: { email: string; onEdit: () => void }) {
    return (
        <button
            type="button"
            onClick={onEdit}
            className="mx-auto mb-4 flex max-w-full items-center gap-1.5 rounded-full border border-slate-200 bg-slate-50 px-3 py-1.5 text-[13px] text-slate-600 hover:border-slate-300 hover:bg-slate-100 transition-colors cursor-pointer"
        >
            <span className="truncate">{email}</span>
            <Pencil className="w-3 h-3 shrink-0 text-slate-400" />
        </button>
    );
}

/* ═══════════════════════════════════════════
   Step components
   ═══════════════════════════════════════════ */

/* ── Email step ─────────────────────── */

function EmailStep({
    mode,
    canSignUp,
    invited,
    providers,
    passkeysEnabled,
    onProvider,
    onModeChange,
    defaultEmail,
    onContinue,
    onPasskey,
    onPasskeyPrepare,
    passkeyPending,
    passkeyStatus,
    noPasskey,
    portalNote,
}: {
    mode: "signin" | "signup";
    canSignUp: boolean;
    invited: boolean;
    providers: string[];
    passkeysEnabled: boolean;
    onProvider: (provider: string) => Promise<void> | void;
    onModeChange: (m: "signin" | "signup") => void;
    defaultEmail: string;
    onContinue: (data: z.infer<typeof emailSchema>) => void;
    onPasskey: () => void;
    onPasskeyPrepare: () => void;
    passkeyPending: boolean;
    passkeyStatus: PasskeyStatus;
    noPasskey: boolean;
    /** On a portal domain: passkeys live on the main address. */
    portalNote: boolean;
}) {
    const { register, handleSubmit, formState: { errors } } = useForm<z.infer<typeof emailSchema>>({
        resolver: zodResolver(emailSchema),
        defaultValues: { email: defaultEmail },
    });
    const passkeyLoading = passkeyPending || passkeyStatus === "preparing" || passkeyStatus === "waiting";
    const passkeyLocked = passkeyPending || passkeyStatus === "waiting";
    const passkeyLabel = passkeyStatus === "preparing" ? "Preparing" : passkeyStatus === "waiting" ? "Waiting" : "Passkey";
    const passkeyCell = mode === "signin" && passkeysEnabled && passkeySupported();
    const providersList = Array.isArray(providers) ? providers : [];
    const socialCell = providersList.includes("google") || providersList.includes("apple");

    return (
        <div className="space-y-6">
            <div className="text-center overflow-hidden">
                <AnimatePresence mode="wait" initial={false}>
                    <motion.div
                        key={mode}
                        initial={false}
                        animate={{}}
                        exit={{ opacity: 0, y: -6 }}
                        transition={{ duration: 0.15 }}
                    >
                        <h1 className="text-[28px] font-bold text-slate-900 tracking-tight leading-tight">
                            {(mode === "signin" ? ["Welcome", "back"] : ["Get", "started"]).map((word, i) => (
                                <motion.span
                                    key={word + i}
                                    className="inline-block"
                                    initial={{ opacity: 0, y: 20, filter: "blur(4px)" }}
                                    animate={{ opacity: 1, y: 0, filter: "blur(0px)" }}
                                    transition={{ delay: i * 0.1, duration: 0.3 }}
                                >
                                    {word}{i === 0 ? "\u00A0" : ""}
                                </motion.span>
                            ))}
                        </h1>
                        <motion.p
                            className="text-sm text-slate-400 mt-1.5"
                            initial={{ opacity: 0 }}
                            animate={{ opacity: 1 }}
                            transition={{ delay: 0.15, duration: 0.25 }}
                        >
                            {mode === "signin" ? "Sign in to your account" : "Create your free account"}
                        </motion.p>
                    </motion.div>
                </AnimatePresence>
            </div>

            {/* Mode toggle. Only rendered when a signup could actually succeed:
                a tab that always ends in a refusal is a dead end. */}
            {canSignUp && (
                <div className="relative flex rounded-lg bg-slate-100 p-1">
                    {(["signin", "signup"] as const).map((m) => (
                        <button
                            key={m}
                            type="button"
                            onClick={() => onModeChange(m)}
                            className={`flex-1 relative py-2 text-sm font-medium rounded-md cursor-pointer transition-colors duration-200 ${
                                mode === m ? "text-slate-800" : "text-slate-400 hover:text-slate-600"
                            }`}
                        >
                            {mode === m && (
                                <motion.span
                                    layoutId="auth-mode-pill"
                                    className="absolute inset-0 rounded-md bg-white shadow-sm"
                                    transition={{ type: "spring", stiffness: 500, damping: 35 }}
                                />
                            )}
                            <span className="relative z-10">
                                {m === "signin" ? "Sign in" : invited ? "Accept invitation" : "Create account"}
                            </span>
                        </button>
                    ))}
                </div>
            )}

            <form onSubmit={handleSubmit(onContinue)} className="space-y-4">
                <div>
                    <label className="text-sm font-medium text-slate-600 pl-0.5">Email address</label>
                    <input
                        type="email"
                        placeholder="name@company.com"
                        className={INPUT}
                        autoComplete="username webauthn"
                        autoFocus
                        {...register("email")}
                    />
                    <FieldError message={errors.email?.message} />
                </div>

                <AuthButton loading={false}>Continue</AuthButton>
            </form>

            {portalNote && mode === "signin" && <PortalSignInNote />}

            {/* Alternative sign-in: one balanced row under a single divider.
                Hidden entirely when this deployment offers neither. */}
            {(passkeyCell || socialCell) && (
            <div className="space-y-3">
                <div className="flex items-center gap-3">
                    <div className="flex-1 h-px bg-slate-200" />
                    <span className="text-[10.5px] uppercase tracking-[0.14em] text-slate-400 font-medium">or continue with</span>
                    <div className="flex-1 h-px bg-slate-200" />
                </div>

                <ExternalLogin
                    providers={providers}
                    onProvider={onProvider}
                    passkey={passkeyCell ? {
                        onClick: onPasskey,
                        onPrepare: onPasskeyPrepare,
                        loading: passkeyLoading,
                        disabled: passkeyLocked,
                        label: passkeyLabel,
                    } : undefined}
                />

                <AnimatePresence>
                    {passkeyCell && passkeyStatus !== "ready" && (
                        <motion.p
                            key={passkeyStatus}
                            initial={{ opacity: 0, y: -4 }}
                            animate={{ opacity: 1, y: 0 }}
                            exit={{ opacity: 0, y: -4 }}
                            transition={{ duration: 0.2 }}
                            className="text-center text-[12.5px] text-slate-500"
                        >
                            {passkeyStatus === "preparing" && "Preparing passkey sign-in..."}
                            {passkeyStatus === "waiting" && "Waiting for Safari to show the passkey prompt..."}
                            {passkeyStatus === "timeout" && "No passkey prompt appeared. Try again or use your password."}
                            {passkeyStatus === "not-found" && "No passkey was selected on this device."}
                            {passkeyStatus === "error" && "Passkey sign-in couldn't start. Try again or use your password."}
                        </motion.p>
                    )}
                </AnimatePresence>

                <AnimatePresence>
                    {mode === "signin" && noPasskey && (
                        <motion.div
                            key="no-passkey"
                            initial={{ opacity: 0, y: -4 }}
                            animate={{ opacity: 1, y: 0 }}
                            exit={{ opacity: 0, y: -4 }}
                            transition={{ duration: 0.2 }}
                            className="rounded-md border border-slate-200 bg-slate-50 px-3 py-2 text-[12.5px] leading-relaxed text-slate-600"
                        >
                            No passkey found on this device. Sign in with your password, or add one later in{" "}
                            <span className="font-medium text-slate-700">Settings → Security</span>.
                        </motion.div>
                    )}
                </AnimatePresence>
            </div>
            )}
        </div>
    );
}

/* ── Portal note ─────────────────────── */

function PortalSignInNote() {
    const portal = currentPortal();
    const url = portal.portal ? portal.main_url : "";
    return (
        <p className="text-center text-[12.5px] leading-relaxed text-slate-500">
            Passkeys work at{" "}
            {url ? <a href={url} className="font-medium text-slate-700 underline">{mainHost(portal)}</a> : mainHost(portal)}.
        </p>
    );
}

/* ── Signup unavailable ─────────────────────── */

// What /auth/register shows when this deployment will not accept the signup.
// The form used to render anyway and the refusal arrived as a 403 toast after
// the operator had filled in everything.
function SignupUnavailable({
    block,
    docsUrl,
    onBack,
}: {
    block: SignupBlock;
    docsUrl: string;
    onBack: () => void;
}) {
    const title =
        block === "invitation_invalid" ? "Invitation not valid"
            : block === "invite_only" || block === "portal_invite_only" ? "Invitations only"
                : "Signups are closed";
    const body =
        block === "invitation_invalid"
            ? "That invitation link is invalid, expired, or issued for a different email address. Ask whoever invited you for a fresh one."
            : block === "invite_only"
                ? "This server is invite only. Ask an administrator to invite you, then open the link in the invitation to create your account."
                : block === "portal_invite_only"
                    ? "Accounts here are set up from an invitation. Open the link in the invitation you received to create yours."
                    : "This server is not accepting new accounts.";

    return (
        <div>
            <div className="text-center mb-6">
                <div className="mx-auto w-14 h-14 rounded-2xl bg-slate-100 flex items-center justify-center mb-4">
                    <LockIcon className="w-6 h-6 text-slate-400" />
                </div>
                <h1 className="text-[28px] font-bold text-slate-900 tracking-tight leading-tight">{title}</h1>
                <p className="text-sm text-slate-500 mt-2 leading-relaxed">{body}</p>
            </div>

            <div className="space-y-2">
                <button
                    type="button"
                    onClick={onBack}
                    className="w-full h-11 rounded-lg bg-slate-900 text-white text-[13px] font-medium hover:bg-slate-800 transition-colors cursor-pointer"
                >
                    Back to sign in
                </button>
                {docsUrl && (
                    <a
                        href={docsUrl}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="w-full h-11 rounded-lg border border-slate-200 bg-white text-slate-700 text-[13px] font-medium inline-flex items-center justify-center hover:bg-slate-50 transition-colors"
                    >
                        Learn more
                    </a>
                )}
            </div>
        </div>
    );
}

/* ── Sign-in step ─────────────────────── */

function SignInStep({
    email,
    pending,
    ssoEnabled,
    ssoLabel,
    onSSO,
    onBack,
    onSubmit,
    captcha,
}: {
    email: string;
    pending: boolean;
    ssoEnabled: boolean;
    ssoLabel?: string;
    onSSO: () => void;
    onBack: () => void;
    onSubmit: (data: z.infer<typeof signInSchema>) => void;
    captcha: React.ReactNode;
}) {
    const { register, handleSubmit, formState: { errors } } = useForm<z.infer<typeof signInSchema>>({
        resolver: zodResolver(signInSchema),
    });

    return (
        <div>
            <div className="text-center mb-6">
                <EmailPill email={email} onEdit={onBack} />
                <h1 className="text-[28px] font-bold text-slate-900 tracking-tight leading-tight">Welcome back</h1>
                <p className="text-sm text-slate-400 mt-1.5">Enter your password to continue</p>
            </div>

            <form onSubmit={handleSubmit(onSubmit)} className="space-y-4">
                <div>
                    <div className="flex items-center justify-between mb-1">
                        <label className="text-sm font-medium text-slate-600 pl-0.5">Password</label>
                        <Link to="/auth/reset-password" className="text-xs text-sky-500 hover:text-sky-600 font-medium transition-colors">
                            Forgot password?
                        </Link>
                    </div>
                    <input
                        type="password"
                        placeholder="Enter your password"
                        className={INPUT}
                        autoComplete="current-password"
                        autoFocus
                        {...register("password")}
                    />
                    <FieldError message={errors.password?.message} />
                </div>

                {captcha}

                <div className="pt-1">
                    <AuthButton loading={pending}>Sign in</AuthButton>
                </div>
            </form>

            {ssoEnabled && (
                <>
                    <div className="flex items-center gap-3 my-4">
                        <div className="h-px flex-1 bg-slate-200" />
                        <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400">or</span>
                        <div className="h-px flex-1 bg-slate-200" />
                    </div>
                    <button
                        type="button"
                        onClick={onSSO}
                        disabled={pending}
                        className="w-full h-10 rounded-md border border-slate-200 text-[13px] font-medium text-slate-700 hover:bg-slate-50 focus:border-sky-400 focus:ring-2 focus:ring-sky-100 transition-colors disabled:opacity-50"
                    >
                        Continue with {ssoLabel || "single sign-on"}
                    </button>
                </>
            )}
        </div>
    );
}

/* ── Link step ─────────────────────────── */

// The provider verified the address, not the account. Asking for the password
// is what makes "sign in with Google" on an address that already has an
// account mean the account's owner chose it.
function LinkStep({
    email,
    providerLabel,
    pending,
    onBack,
    onSubmit,
}: {
    email: string;
    providerLabel: string;
    pending: boolean;
    onBack: () => void;
    onSubmit: (password: string) => void;
}) {
    const brand = useBrand();
    const { register, handleSubmit, formState: { errors } } = useForm<z.infer<typeof signInSchema>>({
        resolver: zodResolver(signInSchema),
    });

    return (
        <div>
            <div className="text-center mb-6">
                <EmailPill email={email} onEdit={onBack} />
                <h1 className="text-[28px] font-bold text-slate-900 tracking-tight leading-tight">Confirm it's you</h1>
                <p className="text-sm text-slate-400 mt-1.5">
                    This address already has a {brand.name} account. Enter its password to add {providerLabel} sign-in to it.
                </p>
            </div>

            <form onSubmit={handleSubmit((data) => onSubmit(data.password))} className="space-y-4">
                <div>
                    <div className="flex items-center justify-between mb-1">
                        <label className="text-sm font-medium text-slate-600 pl-0.5">Password</label>
                        <Link to="/auth/reset-password" className="text-xs text-sky-500 hover:text-sky-600 font-medium transition-colors">
                            Forgot password?
                        </Link>
                    </div>
                    <input
                        type="password"
                        placeholder="Enter your password"
                        className={INPUT}
                        autoComplete="current-password"
                        autoFocus
                        {...register("password")}
                    />
                    <FieldError message={errors.password?.message} />
                </div>

                <div className="pt-1">
                    <AuthButton loading={pending}>Link and sign in</AuthButton>
                </div>
            </form>

            <p className="text-xs text-slate-400 text-center mt-4">
                Not you? Go back and sign in with your password instead; nothing has been changed on the account.
            </p>
        </div>
    );
}

/* ── Initial password step ─────────────────────── */

const initialPasswordSchema = z.object({
    password: z.string().min(8, "Password must be at least 8 characters").max(128, "Password must be at most 128 characters"),
    confirmPassword: z.string(),
}).refine((d) => d.password === d.confirmPassword, {
    message: "Passwords don't match",
    path: ["confirmPassword"],
});

function InitialPasswordStep({
    email,
    pending,
    onBack,
    onSubmit,
}: {
    email: string;
    pending: boolean;
    onBack: () => void;
    onSubmit: (password: string) => void;
}) {
    const { register, handleSubmit, watch, setError, formState: { errors } } = useForm<z.infer<typeof initialPasswordSchema>>({
        resolver: zodResolver(initialPasswordSchema),
        defaultValues: { password: "", confirmPassword: "" },
    });
    const pw = watch("password");
    const { evaluate } = usePasswordStrength();
    const [strength, setStrength] = useState<{ score: 0 | 1 | 2 | 3 | 4; warning: string }>({ score: 0, warning: "" });

    useEffect(() => {
        if (!pw) { setStrength({ score: 0, warning: "" }); return; }
        let cancelled = false;
        evaluate(pw).then((r) => { if (!cancelled) setStrength({ score: r.score, warning: r.warning }); });
        return () => { cancelled = true; };
    }, [pw, evaluate]);

    const onFormSubmit = handleSubmit(async (data) => {
        const result = await evaluate(data.password);
        if (result.score < 2) {
            setError("password", { message: result.warning || "Please choose a stronger password." });
            return;
        }
        onSubmit(data.password);
    });

    return (
        <div>
            <div className="text-center mb-6">
                <EmailPill email={email} onEdit={onBack} />
                <h1 className="text-[28px] font-bold text-slate-900 tracking-tight leading-tight">Choose your password</h1>
                <p className="text-sm text-slate-400 mt-1.5">
                    The password you signed in with was issued to you and only works for a first sign-in.
                    Choose your own to continue; the issued one stops working once you do.
                </p>
            </div>

            <form onSubmit={onFormSubmit} className="space-y-4">
                <div>
                    <label className="text-sm font-medium text-slate-600 pl-0.5">New password</label>
                    <input type="password" placeholder="Choose a password" className={INPUT} autoComplete="new-password" autoFocus {...register("password")} />
                    <FieldError message={errors.password?.message} />
                    {pw && (
                        <div className="mt-2">
                            <PasswordStrength score={strength.score} warning={strength.warning} />
                        </div>
                    )}
                </div>

                <div>
                    <label className="text-sm font-medium text-slate-600 pl-0.5">Confirm password</label>
                    <input type="password" placeholder="Confirm your password" className={INPUT} autoComplete="new-password" {...register("confirmPassword")} />
                    <FieldError message={errors.confirmPassword?.message} />
                </div>

                <div className="pt-1">
                    <AuthButton loading={pending}>Save password and continue</AuthButton>
                </div>
            </form>

            <p className="text-xs text-slate-400 text-center mt-4">
                Every other session on this account is signed out when you save it.
            </p>
        </div>
    );
}

/* ── Sign-up step ─────────────────────── */

function SignUpStep({
    email,
    pending,
    onBack,
    onSubmit,
    captcha,
}: {
    email: string;
    pending: boolean;
    onBack: () => void;
    onSubmit: (data: z.infer<typeof signUpSchema>) => void;
    captcha: React.ReactNode;
}) {
    const { register, handleSubmit, watch, setError, formState: { errors } } = useForm<z.infer<typeof signUpSchema>>({
        resolver: zodResolver(signUpSchema),
        defaultValues: { password: "", confirmPassword: "", acceptTerms: false },
    });
    const pw = watch("password");
    const termsChecked = watch("acceptTerms");
    const brand = useBrand();

    const { evaluate } = usePasswordStrength();
    const [strength, setStrength] = useState<{ score: 0 | 1 | 2 | 3 | 4; warning: string }>({ score: 0, warning: "" });

    useEffect(() => {
        if (!pw) { setStrength({ score: 0, warning: "" }); return; }
        let cancelled = false;
        evaluate(pw).then((r) => { if (!cancelled) setStrength({ score: r.score, warning: r.warning }); });
        return () => { cancelled = true; };
    }, [pw, evaluate]);

    const onFormSubmit = handleSubmit(async (data) => {
        const result = await evaluate(data.password);
        if (result.score < 2) {
            setError("password", { message: result.warning || "Please choose a stronger password." });
            return;
        }
        onSubmit(data);
    });

    return (
        <div>
            <div className="text-center mb-6">
                <EmailPill email={email} onEdit={onBack} />
                <h1 className="text-[28px] font-bold text-slate-900 tracking-tight leading-tight">Create your account</h1>
                <p className="text-sm text-slate-400 mt-1.5">Choose a password to finish up</p>
            </div>

            <form onSubmit={onFormSubmit} className="space-y-4">
                <div>
                    <label className="text-sm font-medium text-slate-600 pl-0.5">Password</label>
                    <input type="password" placeholder="Create a password" className={INPUT} autoComplete="new-password" autoFocus {...register("password")} />
                    <FieldError message={errors.password?.message} />
                    {pw && (
                        <div className="mt-2">
                            <PasswordStrength score={strength.score} warning={strength.warning} />
                        </div>
                    )}
                </div>

                <div>
                    <label className="text-sm font-medium text-slate-600 pl-0.5">Confirm password</label>
                    <input type="password" placeholder="Confirm your password" className={INPUT} autoComplete="new-password" {...register("confirmPassword")} />
                    <FieldError message={errors.confirmPassword?.message} />
                </div>

                {/* Terms */}
                <label className="flex items-start gap-3 pt-0.5 cursor-pointer">
                    <div className="relative mt-0.5 shrink-0">
                        <input type="checkbox" className="peer sr-only" {...register("acceptTerms")} />
                        <div className={`size-[18px] rounded-md border-2 transition-all duration-200 flex items-center justify-center ${termsChecked ? "bg-sky-500 border-sky-500" : "border-slate-300 bg-white"}`}>
                            {termsChecked && (
                                <svg className="size-3 text-white" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={3}>
                                    <path strokeLinecap="round" strokeLinejoin="round" d="M5 13l4 4L19 7" />
                                </svg>
                            )}
                        </div>
                    </div>
                    <span className="text-[13px] text-slate-400 leading-relaxed">
                        I agree to the{" "}
                        {brand.terms_url ? (
                            <a href={brand.terms_url} target="_blank" rel="noopener noreferrer" className="text-sky-500 hover:text-sky-600 font-medium transition-colors">
                                Terms of Service
                            </a>
                        ) : (
                            "Terms of Service"
                        )}
                        {" "}and{" "}
                        {brand.privacy_url ? (
                            <a href={brand.privacy_url} target="_blank" rel="noopener noreferrer" className="text-sky-500 hover:text-sky-600 font-medium transition-colors">
                                Privacy Policy
                            </a>
                        ) : (
                            "Privacy Policy"
                        )}
                    </span>
                </label>
                <FieldError message={errors.acceptTerms?.message} />

                {captcha}

                <div className="pt-1">
                    <AuthButton loading={pending}>Create account</AuthButton>
                </div>
            </form>
        </div>
    );
}

/* ── Verify step ─────────────────────── */

function VerifyStep({
    email,
    pending,
    mailDelivers,
    onBack,
    onSubmit,
    onResend,
    canRemember,
    captcha,
}: {
    email: string;
    pending: boolean;
    mailDelivers: boolean;
    onBack: () => void;
    onSubmit: (code: string, rememberDevice: boolean) => void;
    onResend: () => void;
    canRemember: boolean;
    captcha: React.ReactNode;
}) {
    const [otp, setOtp] = useState("");
    const [remember, setRemember] = useState(false);
    const { count, expired, reset } = useCountdown(60);

    const handleResend = () => {
        onResend();
        reset();
    };

    return (
        <div>
            <BackButton onClick={onBack} />
            <div className="text-center mb-6">
                <div className="mx-auto w-14 h-14 rounded-2xl bg-sky-50 flex items-center justify-center mb-4">
                    <svg className="w-7 h-7 text-sky-500" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={1.5}>
                        <path strokeLinecap="round" strokeLinejoin="round" d="M21.75 6.75v10.5a2.25 2.25 0 01-2.25 2.25h-15a2.25 2.25 0 01-2.25-2.25V6.75m19.5 0A2.25 2.25 0 0019.5 4.5h-15a2.25 2.25 0 00-2.25 2.25m19.5 0v.243a2.25 2.25 0 01-1.07 1.916l-7.5 4.615a2.25 2.25 0 01-2.36 0L3.32 8.91a2.25 2.25 0 01-1.07-1.916V6.75" />
                    </svg>
                </div>
                <h1 className="text-[28px] font-bold text-slate-900 tracking-tight leading-tight">Check your email</h1>
                <p className="text-sm text-slate-400 mt-1.5">
                    We sent a 6-digit code to <span className="text-slate-600 font-medium break-all">{email}</span>
                </p>
                {!mailDelivers && (
                    <p className="mt-3 mx-auto max-w-sm rounded-md border border-amber-200 bg-amber-50 px-3 py-2 text-[12.5px] leading-relaxed text-amber-800">
                        This server has no mail transport configured, so the code was written to the backend logs instead of being sent. Run <span className="font-mono">docker compose logs backend</span> to read it.
                    </p>
                )}
            </div>

            <div className="space-y-5">
                {/* OTP Input */}
                <div className="flex justify-center">
                    <InputOTP
                        maxLength={6}
                        value={otp}
                        onChange={(v) => setOtp(v)}
                        containerClassName="gap-1.5 lg:gap-2.5"
                    >
                        <InputOTPGroup className="gap-1.5 lg:gap-2.5">
                            {[0, 1, 2, 3, 4, 5].map((i) => (
                                <InputOTPSlot
                                    key={i}
                                    index={i}
                                    className="!w-10 !h-12 lg:!w-12 lg:!h-14 !rounded-lg !border-slate-200 text-lg font-semibold data-[active=true]:!border-sky-400 data-[active=true]:!ring-sky-400/15 !shadow-none first:!rounded-lg last:!rounded-lg !border"
                                />
                            ))}
                        </InputOTPGroup>
                    </InputOTP>
                </div>

                {canRemember && (
                    <label className="flex items-start gap-3 cursor-pointer select-none">
                        <div className="relative mt-0.5 shrink-0">
                            <input
                                type="checkbox"
                                className="peer sr-only"
                                checked={remember}
                                onChange={(e) => setRemember(e.target.checked)}
                            />
                            <div className={`size-[18px] rounded-md border-2 transition-all duration-200 flex items-center justify-center peer-focus-visible:ring-4 peer-focus-visible:ring-sky-400/15 ${remember ? "bg-sky-500 border-sky-500" : "border-slate-300 bg-white"}`}>
                                {remember && (
                                    <svg className="size-3 text-white" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={3}>
                                        <path strokeLinecap="round" strokeLinejoin="round" d="M5 13l4 4L19 7" />
                                    </svg>
                                )}
                            </div>
                        </div>
                        <span className="text-[13px] leading-relaxed">
                            <span className="text-slate-600 font-medium">Remember this device for 30 days</span>
                            <span className="block text-slate-400">Skip the email code when you sign in here. Don't use on a shared computer.</span>
                        </span>
                    </label>
                )}

                {/* Timer & resend */}
                <div className="text-center">
                    {expired ? (
                        <button
                            type="button"
                            onClick={handleResend}
                            className="text-sm text-sky-500 hover:text-sky-600 font-medium transition-colors cursor-pointer"
                        >
                            Resend code
                        </button>
                    ) : (
                        <p className="text-sm text-slate-400">
                            Resend code in <span className="font-medium text-slate-500">{count}s</span>
                        </p>
                    )}
                </div>

                {/* Only a resend needs a captcha on this step: it starts the
                    sign-in again. Verifying the code does not. */}
                {captcha}

                <div onClick={() => !pending && onSubmit(otp, remember)}>
                    <AuthButton loading={pending}>Verify</AuthButton>
                </div>
            </div>
        </div>
    );
}

/* ── 2FA step ────────────────────────── */

function TwoFactorStep({
    pending,
    onBack,
    onSubmit,
}: {
    pending: boolean;
    onBack: () => void;
    onSubmit: (code: string) => void;
}) {
    const [otp, setOtp] = useState("");
    const [useRecovery, setUseRecovery] = useState(false);
    const [recovery, setRecovery] = useState("");

    // Auto-submit a complete 6-digit TOTP code.
    useEffect(() => {
        if (!useRecovery && otp.length === 6 && !pending) onSubmit(otp);
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [otp]);

    return (
        <div>
            <BackButton onClick={onBack} />
            <div className="text-center mb-6">
                <div className="mx-auto w-14 h-14 rounded-2xl bg-sky-50 flex items-center justify-center mb-4">
                    <svg className="w-7 h-7 text-sky-500" fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={1.5}>
                        <path strokeLinecap="round" strokeLinejoin="round" d="M16.5 10.5V6.75a4.5 4.5 0 10-9 0v3.75m-.75 11.25h10.5a2.25 2.25 0 002.25-2.25v-6.75a2.25 2.25 0 00-2.25-2.25H6.75a2.25 2.25 0 00-2.25 2.25v6.75a2.25 2.25 0 002.25 2.25z" />
                    </svg>
                </div>
                <h1 className="text-[28px] font-bold text-slate-900 tracking-tight leading-tight">Two-factor authentication</h1>
                <p className="text-sm text-slate-400 mt-1.5">
                    {useRecovery ? "Enter one of your recovery codes." : "Enter the 6-digit code from your authenticator app."}
                </p>
            </div>

            <div className="space-y-5">
                {useRecovery ? (
                    <form
                        onSubmit={(e) => {
                            e.preventDefault();
                            if (recovery.trim()) onSubmit(recovery.trim());
                        }}
                        className="space-y-4"
                    >
                        <input
                            value={recovery}
                            onChange={(e) => setRecovery(e.target.value)}
                            placeholder="xxxxx-xxxxx"
                            autoFocus
                            autoComplete="off"
                            className="w-full h-12 px-3 rounded-lg border border-slate-200 text-center font-mono tracking-wider text-slate-900 outline-none focus:border-sky-400 focus:ring-2 focus:ring-sky-400/15"
                        />
                        <AuthButton loading={pending}>Verify</AuthButton>
                    </form>
                ) : (
                    <div className="flex justify-center">
                        <InputOTP maxLength={6} value={otp} onChange={(v) => setOtp(v)} containerClassName="gap-1.5 lg:gap-2.5">
                            <InputOTPGroup className="gap-1.5 lg:gap-2.5">
                                {[0, 1, 2, 3, 4, 5].map((i) => (
                                    <InputOTPSlot
                                        key={i}
                                        index={i}
                                        className="!w-10 !h-12 lg:!w-12 lg:!h-14 !rounded-lg !border-slate-200 text-lg font-semibold data-[active=true]:!border-sky-400 data-[active=true]:!ring-sky-400/15 !shadow-none first:!rounded-lg last:!rounded-lg !border"
                                    />
                                ))}
                            </InputOTPGroup>
                        </InputOTP>
                    </div>
                )}

                <div className="text-center">
                    <button
                        type="button"
                        onClick={() => {
                            setUseRecovery((v) => !v);
                            setOtp("");
                            setRecovery("");
                        }}
                        className="text-sm text-sky-500 hover:text-sky-600 font-medium transition-colors"
                    >
                        {useRecovery ? "Use your authenticator app" : "Use a recovery code"}
                    </button>
                </div>
            </div>
        </div>
    );
}
