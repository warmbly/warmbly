// Sign-in and sign-up, one page mounted at both addresses. This file holds the state and the API calls; the screens are
// in steps.tsx.

import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useLocation, useNavigate } from "@tanstack/react-router";
import { useQueryClient } from "@tanstack/react-query";
import { Loader2Icon } from "lucide-react";
import { motion } from "motion/react";
import toast from "react-hot-toast/headless";

import { AuthHeading, FieldError } from "@/components/auth/fields";
import useBrand from "@/hooks/useBrand";
import { isEmpty, readAcquisition } from "@/lib/acquisition";
import beginSSO from "@/lib/api/client/auth/beginSSO";
import getUser from "@/lib/api/client/auth/getUser";
import type { AppError } from "@/lib/api/client/normalizeError";
import useAuthConfig from "@/lib/api/hooks/auth/useAuthConfig";
import { useStartEmailSignIn, useVerifyEmailSignIn } from "@/lib/api/hooks/auth/useEmailSignIn";
import useLinkSSO from "@/lib/api/hooks/auth/useLinkSSO";
import useLogin from "@/lib/api/hooks/auth/useLogin";
import useLoginConfirm from "@/lib/api/hooks/auth/useLoginConfirm";
import useRegister from "@/lib/api/hooks/auth/useRegister";
import useRegisterConfirm from "@/lib/api/hooks/auth/useRegisterConfirm";
import useSetInitialPassword from "@/lib/api/hooks/auth/useSetInitialPassword";
import { useTwoFactorVerify } from "@/lib/api/hooks/auth/useTwoFactor";
import type { EmailSignInProof } from "@/lib/api/models/auth/EmailSignIn";
import type { LoginResult, SSOLinkChallenge } from "@/lib/api/models/auth/LoginResult";
import type Session from "@/lib/api/models/auth/Session";
import type Token from "@/lib/api/models/auth/Token";
import { saveTokens, SESSION_ENDED_MESSAGE, takeSessionEndedNotice } from "@/lib/auth";
import { announceEmailSignIn, findEmailSignIn, forgetEmailSignIn, onEmailSignInFinished, rememberEmailSignIn } from "@/lib/emailSignIn";
import buildError from "@/lib/helper/buildError";
import safeNext, { postAuthNext, rememberSSONext } from "@/lib/helper/safeNext";
import { API_URL } from "@/lib/information";
import { lastSignIn, rememberSignIn, type SignInMethod } from "@/lib/lastSignIn";
import { SUGGEST_PASSKEY_FLAG } from "@/lib/passkey";
import { currentPortal, mainHost, portalHostParam } from "@/lib/portal";
import { goToPortal, rememberPortalHandoff, usePortalForSignIn } from "@/lib/portalHandoff";
import { hrefTarget } from "@/lib/routerSearch";
import { forgetTrustedDevice, getTrustedDevice, setTrustedDevice } from "@/lib/trustedDevice";
import {
    Choices,
    ChoicesSkeleton,
    CodeStep,
    EmailForm,
    InitialPasswordStep,
    LinkStep,
    ModeHeading,
    NoAccountStep,
    PasswordForm,
    SignUpForm,
    SignupUnavailable,
    TermsNote,
    TwoFactorStep,
    type Choice,
    type Mode,
    type SignupBlock,
} from "./steps";
import { useCaptcha } from "./useCaptcha";
import { usePasskeySignIn } from "./usePasskeySignIn";

// "start" is the list of ways in, or the first form when email is the only one.
type Step = "start" | "email" | "password" | "code" | "no-account" | "2fa" | "link" | "initial" | "opening" | "elsewhere";

/** An emailed code waiting to be typed, and which call it completes. */
interface Challenge {
    kind: "email" | "login" | "register";
    session: string;
    id?: string;
    devCode?: string;
    devLink?: string;
}

const REFUSAL_CODES: Record<string, SignupBlock> = {
    registration_invite_only: "invite_only",
    registration_closed: "closed",
    invitation_invalid: "invitation_invalid",
    portal_registration_closed: "portal_invite_only",
};

/** What to print under a form: a refusal's own sentence, or the full detail when the server is at fault. */
function messageOf(e: unknown): string {
    const err = e as AppError;
    return err.message && err.status && err.status < 500 ? err.message : buildError(err);
}

export default function LoginPage() {
    const navigate = useNavigate();
    const location = useLocation();
    const queryClient = useQueryClient();
    const brand = useBrand();
    const { config, ready, unreachable } = useAuthConfig();
    const params = useMemo(() => new URLSearchParams(location.searchStr), [location.searchStr]);

    // A brand new instance has no account to sign in as: send them to the claim link.
    useEffect(() => {
        if (ready && config.setup_required) navigate({ to: "/setup", replace: true });
    }, [ready, config.setup_required, navigate]);
    // The SSO callback redirects here with a reason when the provider or the exchange refused.
    useEffect(() => {
        const reason = params.get("sso_error");
        if (reason) toast.error(reason);
    }, [params]);
    useEffect(() => {
        if (takeSessionEndedNotice()) toast(SESSION_ENDED_MESSAGE, { id: "session-ended" });
    }, []);

    // Challenges other pages hand over: a provider sign-in that met 2FA or an existing password account, and an
    // emailed link. Each is single use, so none may survive a reload in history state.
    const { two_fa_pending: ssoTwoFA, sso_link: ssoLink, email_link: emailLink } = location.state;
    useEffect(() => {
        if (ssoTwoFA || ssoLink || emailLink) navigate({ ...hrefTarget(location.pathname + location.searchStr), replace: true, state: {} });
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, []);

    const [step, setStep] = useState<Step>(ssoTwoFA ? "2fa" : ssoLink ? "link" : emailLink ? "opening" : "start");
    const [direction, setDirection] = useState(1);
    const [error, setError] = useState("");
    const goTo = useCallback((next: Step, back = false, reason = "") => {
        setDirection(back ? -1 : 1);
        setStep(next);
        setError(reason);
    }, []);

    const [mode, setMode] = useState<Mode>(() =>
        location.pathname.includes("/register") || params.get("mode") === "signup" ? "signup" : "signin");
    // The invitation token from /invite: the only thing that reopens signup on an invite_only instance.
    const inviteToken = params.get("invite") ?? "";
    // Read once from the URL, so a history replace cannot lose where this signup came from.
    const acquisition = useMemo(() => {
        const found = readAcquisition();
        return isEmpty(found) ? undefined : found;
    }, []);
    const [lastUsed] = useState(lastSignIn);

    // /invite sends the invited address along: the backend only accepts a signup that matches the invitation.
    const [email, setEmail] = useState(() => params.get("email")?.trim() ?? "");
    // Kept for a resend, which starts the sign-in over.
    const [password, setPassword] = useState("");
    const [challenge, setChallenge] = useState<Challenge | null>(null);
    // Kept while the person decides whether to open an account with the address it proved.
    const [proof, setProof] = useState<EmailSignInProof | null>(null);
    const [pendingToken, setPendingToken] = useState(ssoTwoFA ?? "");
    const [initialToken, setInitialToken] = useState("");
    const [linkChallenge] = useState<SSOLinkChallenge | null>(ssoLink ?? null);
    // Set when the API refuses a signup this page believed was possible.
    const [refusal, setRefusal] = useState<SignupBlock | null>(null);

    const loginMutation = useLogin();
    const loginConfirmMutation = useLoginConfirm();
    const registerMutation = useRegister();
    const registerConfirmMutation = useRegisterConfirm();
    const emailStartMutation = useStartEmailSignIn();
    const emailVerifyMutation = useVerifyEmailSignIn();
    const verify2FAMutation = useTwoFactorVerify();
    const linkMutation = useLinkSSO();
    const initialPasswordMutation = useSetInitialPassword();
    const captcha = useCaptcha({ required: config.captcha, ready, onFail: setError });

    const sending = captcha.loading || loginMutation.isPending || registerMutation.isPending || emailStartMutation.isPending;
    const checking = loginConfirmMutation.isPending || registerConfirmMutation.isPending || emailVerifyMutation.isPending;

    const portal = currentPortal();
    const onPortal = portal.portal;
    // A portal domain creates accounts only from an agency's invitation.
    const signupPossible = onPortal ? !!inviteToken : config.registration === "false" || !!inviteToken;
    const signupBlock: SignupBlock =
        refusal ?? (onPortal ? "portal_invite_only" : config.registration === "invite_only" ? "invite_only" : "closed");
    // Set when an agency portal sent the person here to sign in; the session then goes to that portal.
    const handoffHost = onPortal ? "" : portalHostParam(params.get("portal"));
    const handoffPortal = usePortalForSignIn(handoffHost).data ?? null;

    // Keeps the query string: ?invite= and ?next= have to survive the switch.
    const invitationConsumed = useRef(false);
    const changeMode = (next: Mode) => {
        setMode(next);
        setRefusal(null);
        setError("");
        const query = new URLSearchParams(location.searchStr);
        if (invitationConsumed.current) {
            query.delete("invite");
            query.set("next", postAuthNext(query.get("next"), true));
        }
        const path = next === "signin" ? "/auth/login" : "/auth/register";
        // The current state carries the router's entry key; null would wipe it.
        window.history.replaceState(window.history.state, "", query.size ? `${path}?${query}` : path);
    };

    /* ── Finishing ─────────────────────── */

    // The emailed link this tab opened, so the tab that asked for it can follow.
    const openedLink = useRef("");

    const completeSession = useCallback(async (token: Token) => {
        // A sign-in made for a portal goes there and leaves no session on this address.
        if (handoffHost) {
            try {
                await goToPortal(handoffHost, token.access_token);
                if (openedLink.current) announceEmailSignIn(openedLink.current, null);
            } catch (err) {
                goTo("start", true, messageOf(err));
            }
            return;
        }
        saveTokens(token as unknown as Record<string, unknown>);
        // Prime the profile with the new token before the gated shell mounts, over a cache left from being signed out.
        queryClient.clear();
        try {
            await queryClient.fetchQuery({ queryKey: ["auth", "me"], queryFn: getUser });
        } catch {
            // UserProvider retries, and redirects here on a real failure.
        }
        const next = postAuthNext(new URLSearchParams(location.searchStr).get("next"), invitationConsumed.current);
        if (openedLink.current) announceEmailSignIn(openedLink.current, next);
        navigate(hrefTarget(next));
    }, [goTo, handoffHost, location.searchStr, navigate, queryClient]);

    /** Any answer that is either a session or a 2FA challenge. */
    const finish = async (res: Pick<Session, "token" | "two_fa_required" | "pending_token">, method?: SignInMethod, created = false) => {
        if (method) rememberSignIn(method);
        if (res.two_fa_required && res.pending_token) {
            setPendingToken(res.pending_token);
            goTo("2fa");
            return;
        }
        if (!res.token?.access_token) {
            setError("Something went wrong. Please try again.");
            return;
        }
        toast.success(created ? `Welcome to ${brand.name}!` : "Welcome back!");
        if (!created) {
            // Nudges passkey enrolment once the dashboard loads.
            try { sessionStorage.setItem(SUGGEST_PASSKEY_FLAG, "1"); } catch { /* storage unavailable */ }
        }
        await completeSession(res.token);
    };
    // The confirm endpoints answer with the token's fields at the top level.
    const finishLogin = (res: LoginResult, method: SignInMethod) =>
        finish({ ...res, token: res.access_token ? (res as Token) : undefined }, method);

    const signin = mode === "signin";
    const emailSignIn = config.email_sign_in === true;
    const passwordSignIn = config.password_login !== false;
    const providers = (["google", "apple", "oidc"] as const).filter((p) => config.providers.includes(p));
    const last = signin ? lastUsed : null;
    const listed = providers.length > 0 || !(emailSignIn || passwordSignIn);
    const emailStep: Step = emailSignIn && !(passwordSignIn && last === "password") ? "email" : "password";
    // "start" with nothing to choose from is the form itself.
    const shown: Step = step === "start" && !listed ? emailStep : step;

    // A passkey is bound to the main address, so a portal domain offers every other method.
    const autofill = ready && signin && (shown === "email" || shown === "password");
    const passkey = usePasskeySignIn(config.passkeys && !onPortal, autofill, useCallback(async (token: Token) => {
        rememberSignIn("passkey");
        toast.success("Welcome back!");
        await completeSession(token);
    }, [completeSession]));

    /* ── Provider: the whole page navigates and returns to /auth/sso ─────────────────────── */

    const signInWithProvider = async (provider: string) => {
        setError("");
        try {
            const { url } = await beginSSO(provider, acquisition);
            rememberSSONext(params.get("next"));
            rememberPortalHandoff(handoffHost);
            rememberSignIn(provider as SignInMethod);
            window.location.href = url;
        } catch (e) {
            setError(messageOf(e));
        }
    };
    const providerLabel = (provider: string): string => {
        if (provider === "google") return "Google";
        if (provider === "apple") return "Apple";
        return config.provider_labels?.oidc || "single sign-on";
    };

    /* ── Email: a link and a code ─────────────────────── */

    const startEmail = (address: string) => {
        setEmail(address);
        setError("");
        captcha.run(async (turnstile) => {
            try {
                const res = await emailStartMutation.mutateAsync({ email: address, turnstile, invite: inviteToken || undefined, acquisition });
                rememberEmailSignIn({
                    id: res.id,
                    session: res.session,
                    email: address,
                    create: mode === "signup",
                    search: window.location.search,
                    expires: Date.parse(res.expires_at),
                });
                setChallenge({ kind: "email", session: res.session, id: res.id, devCode: res.dev_code, devLink: res.dev_link });
                goTo("code");
            } catch (e) {
                setError(messageOf(e));
            }
        });
    };

    const verifyEmail = async (session: string, id: string | undefined, given: EmailSignInProof, create: boolean) => {
        setError("");
        try {
            const res = await emailVerifyMutation.mutateAsync({ ...given, session, create });
            if (id) forgetEmailSignIn(id);
            if (res.created) invitationConsumed.current = !!inviteToken;
            // The account exists, but its first session could not be opened.
            if (res.created && !res.token) {
                toast.success("Account created. Sign in to continue.");
                changeMode("signin");
                goTo("email", true);
                return;
            }
            await finish(res, "email", res.created);
        } catch (e) {
            const err = e as AppError;
            const blocked = REFUSAL_CODES[err.code ?? ""];
            if (err.code === "no_account" || blocked) {
                setProof(given);
                setRefusal(blocked ?? null);
                goTo("no-account");
            } else if (err.code === "password_change_required") {
                changeMode("signin");
                goTo("password", false, err.message);
            } else if ("secret" in given) {
                goTo("email", true, err.status && err.status < 500 ? "That link has expired or was already used. Send yourself a new one." : messageOf(err));
            } else {
                setError(messageOf(err));
            }
        }
    };

    // Arriving from /auth/email with the link's secret; the session it belongs to is in this browser.
    const linkHandled = useRef(false);
    useEffect(() => {
        if (!emailLink || linkHandled.current) return;
        linkHandled.current = true;
        const started = findEmailSignIn(emailLink.id);
        if (!started) {
            goTo("email", true, "That link has expired. Send yourself a new one.");
            return;
        }
        openedLink.current = started.id;
        setEmail(started.email);
        setChallenge({ kind: "email", session: started.session, id: started.id });
        void verifyEmail(started.session, started.id, { secret: emailLink.secret }, started.create);
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, []);

    // The link was opened in another tab: this one follows it in, also while it offers to create the account.
    const watching = (step === "code" || step === "no-account") && challenge?.kind === "email" ? challenge.id : undefined;
    useEffect(() => {
        if (!watching || watching === openedLink.current) return;
        return onEmailSignInFinished(watching, (href) => {
            if (href) window.location.assign(safeNext(href, "/app/emails"));
            else goTo("elsewhere");
        });
    }, [watching, goTo]);

    /* ── Password ─────────────────────── */

    const afterPassword = async (res: Session, kind: "login" | "register") => {
        if (!res.code_required) {
            await finish(res, "password");
            return;
        }
        setChallenge({ kind, session: res.session ?? "", devCode: res.dev_code });
        goTo("code");
    };

    const registered = async (res: Session) => {
        invitationConsumed.current = !!inviteToken;
        if (res.token) {
            await finish(res, "password", true);
            return;
        }
        toast.success("Account created. Sign in to continue.");
        changeMode("signin");
        goTo("password");
    };

    const signIn = (data: { email: string; password: string }) => {
        setEmail(data.email);
        setPassword(data.password);
        setError("");
        captcha.run(async (turnstile) => {
            try {
                const res = await loginMutation.mutateAsync({ ...data, turnstile, device_token: getTrustedDevice(data.email) });
                // An issued initial password opens nothing until its holder chooses their own.
                if (res.password_change_required && res.pending_token) {
                    setInitialToken(res.pending_token);
                    goTo("initial");
                    return;
                }
                await afterPassword(res, "login");
            } catch (e) {
                setError(messageOf(e));
            }
        });
    };

    const signUp = (data: { email: string; password: string }) => {
        setEmail(data.email);
        setPassword(data.password);
        setError("");
        captcha.run(async (turnstile) => {
            try {
                const res = await registerMutation.mutateAsync({
                    email: data.email,
                    password: data.password,
                    turnstile,
                    invite: inviteToken || undefined,
                    acquisition,
                });
                if (res.code_required) await afterPassword(res, "register");
                else await registered(res);
            } catch (e) {
                const blocked = REFUSAL_CODES[(e as AppError).code ?? ""];
                if (blocked) setRefusal(blocked);
                else setError(messageOf(e));
            }
        });
    };

    /* ── The emailed code, whichever call asked for it ─────────────────────── */

    // No captcha: starting already spent one, and the signed, single-use session it returned is the proof.
    const submitCode = async (code: string, remember: boolean) => {
        if (!challenge || checking) return;
        if (challenge.kind === "email") {
            await verifyEmail(challenge.session, challenge.id, { code }, mode === "signup");
            return;
        }
        setError("");
        try {
            if (challenge.kind === "register") {
                await registered(await registerConfirmMutation.mutateAsync({ session: challenge.session, code }));
                return;
            }
            const res = await loginConfirmMutation.mutateAsync({ session: challenge.session, code, remember_device: remember });
            if (res.device_token) setTrustedDevice(email, res.device_token);
            else if (!remember) forgetTrustedDevice(email);
            await finishLogin(res, "password");
        } catch (e) {
            setError(messageOf(e));
        }
    };

    const resend = () => {
        if (challenge?.kind === "login") signIn({ email, password });
        else if (challenge?.kind === "register") signUp({ email, password });
        else startEmail(email);
    };

    /* ── Challenges after the first factor ─────────────────────── */

    const submit2FA = async (code: string) => {
        setError("");
        try {
            await finish({ token: await verify2FAMutation.mutateAsync({ pending_token: pendingToken, code }) });
        } catch (e) {
            setError(messageOf(e));
        }
    };

    const chooseInitialPassword = async (chosen: string) => {
        setError("");
        try {
            const res = await initialPasswordMutation.mutateAsync({
                pending_token: initialToken,
                password: chosen,
                device_token: getTrustedDevice(email) || undefined,
            });
            setInitialToken("");
            // A resent code signs in again, now with the chosen password.
            setPassword(chosen);
            await afterPassword(res, "login");
        } catch (e) {
            // The challenge is spent or expired: only a new sign-in can continue.
            if ((e as AppError).code === "password_change_expired") goTo("password", true, messageOf(e));
            else setError(messageOf(e));
        }
    };

    const linkProvider = async (accountPassword: string) => {
        if (!linkChallenge) return;
        setError("");
        try {
            const res = await linkMutation.mutateAsync({ pending_token: linkChallenge.pending_token, password: accountPassword });
            await finishLogin(res, linkChallenge.provider as SignInMethod);
        } catch (e) {
            if ((e as AppError).code === "sso_link_expired") goTo("start", true, messageOf(e));
            else setError(messageOf(e));
        }
    };

    /* ── Drawing ─────────────────────── */

    const choices: Choice[] = [
        ...providers,
        ...(emailSignIn || passwordSignIn ? ["email" as const] : []),
        ...(signin && passkey.available ? ["passkey" as const] : []),
    ];

    const toForm = (next: "email" | "password") => (address: string) => {
        setEmail(address);
        goTo(next);
    };
    const heading = (
        <ModeHeading
            mode={mode}
            canSignUp={ready && signupPossible}
            invited={!!inviteToken}
            name={handoffPortal?.brand.name || brand.name}
            onModeChange={changeMode}
        />
    );

    const screen = (): React.ReactNode => {
        if (shown === "opening") {
            return (
                <>
                    <AuthHeading title="Signing you in">One moment, we're checking your link.</AuthHeading>
                    <Loader2Icon className="mt-[30px] size-5 animate-spin text-slate-400" />
                </>
            );
        }
        if (shown === "elsewhere") return <AuthHeading title="You're signed in">It opened in your other tab. You can close this one.</AuthHeading>;
        if (shown === "2fa") {
            return (
                <TwoFactorStep
                    pending={verify2FAMutation.isPending}
                    error={error}
                    passkey={passkey.available ? passkey : undefined}
                    onSubmit={(code) => void submit2FA(code)}
                    onRestart={() => goTo("start", true)}
                />
            );
        }
        if (shown === "link" && linkChallenge) {
            return (
                <LinkStep
                    email={linkChallenge.email}
                    providerLabel={providerLabel(linkChallenge.provider)}
                    pending={linkMutation.isPending}
                    error={error}
                    onBack={() => goTo("start", true)}
                    onSubmit={(chosen) => void linkProvider(chosen)}
                />
            );
        }
        if (shown === "initial") {
            return (
                <InitialPasswordStep
                    pending={initialPasswordMutation.isPending}
                    error={error}
                    onBack={() => goTo("password", true)}
                    onSubmit={(chosen) => void chooseInitialPassword(chosen)}
                />
            );
        }
        if (shown === "no-account") {
            return (
                <NoAccountStep
                    email={email}
                    block={refusal ?? (signupPossible ? null : signupBlock)}
                    pending={checking}
                    error={error}
                    onCreate={() => challenge && proof && void verifyEmail(challenge.session, challenge.id, proof, true)}
                    onOther={() => {
                        setRefusal(null);
                        goTo("email", true);
                    }}
                />
            );
        }
        // Whether a signup can succeed is a server answer, so wait for it rather than flash a form it would refuse.
        if (!ready) return <>{heading}<ChoicesSkeleton /></>;
        if (!signin && (!signupPossible || refusal)) {
            return (
                <SignupUnavailable
                    block={signupBlock}
                    docsUrl={onPortal ? "" : config.docs_url}
                    onBack={() => {
                        changeMode("signin");
                        goTo("start", true);
                    }}
                />
            );
        }
        if (shown === "code" && challenge) {
            return (
                <CodeStep
                    key={challenge.session}
                    email={email}
                    hasLink={challenge.kind === "email"}
                    pending={checking || sending}
                    error={error}
                    mailDelivers={config.mail_delivers}
                    devCode={challenge.devCode}
                    devLink={challenge.devLink}
                    canRemember={challenge.kind === "login" && config.login_code === "new_device"}
                    captcha={captcha.widget}
                    onSubmit={(code, remember) => void submitCode(code, remember)}
                    onResend={resend}
                    onChangeEmail={() => goTo(challenge.kind === "email" ? "email" : "password", true)}
                />
            );
        }
        if (shown === "start") {
            return (
                <>
                    {heading}
                    <Choices
                        choices={choices}
                        last={last === "password" ? "email" : last}
                        labels={providerLabel}
                        passkey={passkey}
                        onProvider={signInWithProvider}
                        onEmail={() => goTo(emailStep)}
                    />
                    <FieldError message={error} />
                    {!signin && <TermsNote />}
                </>
            );
        }

        const form = {
            defaultEmail: email,
            pending: sending,
            error,
            captcha: captcha.widget,
            onBack: listed ? () => goTo("start", true) : undefined,
        };
        // On a form reached without the list, a passkey has no other button.
        const formPasskey = signin && !listed && passkey.available ? passkey : undefined;
        if (shown === "email" && emailSignIn) {
            return (
                <>
                    {heading}
                    <EmailForm {...form} onSubmit={startEmail} onPassword={passwordSignIn ? toForm("password") : undefined} passkey={formPasskey} />
                    {!signin && <TermsNote />}
                </>
            );
        }
        const onEmailLink = emailSignIn ? toForm("email") : undefined;
        return (
            <>
                {heading}
                {signin
                    ? <PasswordForm {...form} onSubmit={signIn} onEmailLink={onEmailLink} passkey={formPasskey} />
                    : <SignUpForm {...form} onSubmit={signUp} onEmailLink={onEmailLink} />}
            </>
        );
    };

    return (
        <>
            {handoffPortal && (
                <p className="mb-6 text-[13.5px] leading-5 text-slate-500">
                    You'll continue to <span className="break-all font-medium text-slate-900">{handoffPortal.host}</span> once you're signed in.
                </p>
            )}
            {unreachable && (
                <p className="mb-6 rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-[13px] leading-5 text-amber-800">
                    Could not reach the API at <span className="break-all font-mono">{API_URL}</span>. The sign-in options shown here may not
                    match this server.
                </p>
            )}
            <motion.div
                key={`${mode}-${shown}`}
                initial={{ opacity: 0, x: direction * 14 }}
                animate={{ opacity: 1, x: 0 }}
                transition={{ duration: 0.32, ease: [0.16, 1, 0.3, 1] }}
            >
                {screen()}
            </motion.div>
            {portal.portal && config.passkeys && signin && (
                <p className="mt-6 text-[13px] leading-5 text-slate-500">
                    Passkeys work at{" "}
                    {portal.main_url ? <a href={portal.main_url} className="font-medium text-slate-700 underline">{mainHost(portal)}</a> : mainHost(portal)}.
                </p>
            )}
        </>
    );
}
