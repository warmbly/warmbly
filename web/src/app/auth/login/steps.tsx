// The screens of the sign-in page. Each draws one step; page.tsx holds the state and talks to the API.

import React, { useEffect, useId, useRef, useState } from "react";
import { Link } from "@tanstack/react-router";
import { zodResolver } from "@hookform/resolvers/zod";
import { RiAppleFill } from "@remixicon/react";
import { Building2, KeyRound } from "lucide-react";
import { useForm } from "react-hook-form";
import { z } from "zod";

import AuthButton from "@/components/auth/button";
import { AuthField, AuthHeading, CodeField, FieldError, PasswordStrength } from "@/components/auth/fields";
import { AUTH_LINK, AUTH_QUIET } from "@/components/auth/styles";
import { Google } from "@/components/svg";
import { Checkbox } from "@/components/ui/checkbox";
import useBrand from "@/hooks/useBrand";
import { usePasswordStrength } from "@/hooks/usePasswordStrength";
import type { SignInMethod } from "@/lib/lastSignIn";
import type { PasskeySignIn } from "./usePasskeySignIn";

export type Mode = "signin" | "signup";

// Why a signup cannot proceed: read off /auth/config, or returned by the API when the policy changed meanwhile.
export type SignupBlock = "invite_only" | "closed" | "invitation_invalid" | "portal_invite_only";

const email = z.string().trim().email("Enter a valid email address.");
const newPassword = z.string().min(8, "Password must be at least 8 characters.").max(128, "Password must be at most 128 characters.");
const matches = { message: "Passwords don't match.", path: ["confirmPassword"] };

function Body({ children }: { children: React.ReactNode }) {
    return <div className="mt-[30px]">{children}</div>;
}

function Links({ children }: { children: React.ReactNode }) {
    return <div className="mt-5 flex flex-wrap gap-x-[22px] gap-y-2">{children}</div>;
}

function Quiet(props: React.ComponentProps<"button">) {
    return <button type="button" {...props} className={AUTH_QUIET} />;
}

function Note({ children }: { children: React.ReactNode }) {
    return children ? <p role="status" className="mt-3 text-[13.5px] leading-5 text-slate-500">{children}</p> : null;
}

/* ── Title with the sign-in ⇄ sign-up switch ─────────────────────── */

export function ModeHeading({
    mode,
    canSignUp,
    invited,
    name,
    onModeChange,
}: {
    mode: Mode;
    /** Only offered when a signup could succeed. */
    canSignUp: boolean;
    invited: boolean;
    name: string;
    onModeChange: (mode: Mode) => void;
}) {
    const signin = mode === "signin";
    return (
        <AuthHeading title={signin ? `Sign in to ${name}` : invited ? "Accept your invitation" : "Create your account"}>
            {signin && !canSignUp ? "Welcome back." : (
                <>
                    {signin ? "New here?" : "Already have an account?"}{" "}
                    <button type="button" className={AUTH_LINK} onClick={() => onModeChange(signin ? "signup" : "signin")}>
                        {signin ? "Create an account" : "Sign in"}
                    </button>
                </>
            )}
        </AuthHeading>
    );
}

export function TermsNote() {
    const brand = useBrand();
    if (!brand.terms_url && !brand.privacy_url) return null;
    const link = (href: string, label: string) => (
        <a href={href} target="_blank" rel="noopener noreferrer" className="text-slate-600 underline underline-offset-2 hover:text-slate-900">{label}</a>
    );
    return (
        <p className="mt-6 text-[13px] leading-5 text-slate-400">
            By continuing you agree to the{" "}
            {brand.terms_url && link(brand.terms_url, "Terms of Service")}
            {brand.terms_url && brand.privacy_url && " and "}
            {brand.privacy_url && link(brand.privacy_url, "Privacy Policy")}.
        </p>
    );
}

/* ── Buttons ─────────────────────── */

export function PasskeyButton({
    passkey,
    children = "Sign in with a passkey",
    ...rest
}: { passkey: PasskeySignIn; children?: React.ReactNode } & Pick<React.ComponentProps<typeof AuthButton>, "variant" | "badge" | "className">) {
    const ref = useRef<HTMLButtonElement>(null);
    const { start, prepare, pending, note } = passkey;

    // A native listener: Safari only allows the prompt inside the browser's own gesture path.
    useEffect(() => {
        const button = ref.current;
        if (!button) return;
        const onClick = (event: MouseEvent) => {
            event.preventDefault();
            start();
        };
        button.addEventListener("click", onClick);
        return () => button.removeEventListener("click", onClick);
    }, [start]);

    return (
        <>
            <AuthButton
                {...rest}
                ref={ref}
                type="button"
                loading={pending}
                icon={<KeyRound strokeWidth={1.75} />}
                onPointerEnter={() => prepare()}
                onPointerDown={() => prepare()}
                onFocus={() => prepare()}
            >
                {children}
            </AuthButton>
            <Note>{note}</Note>
        </>
    );
}

const PROVIDER_ICONS: Record<string, React.ReactNode> = {
    google: <Google className="w-[17px]" />,
    apple: <RiAppleFill />,
};

export type Choice = Exclude<SignInMethod, "password">;

/** Every way in as one list. The one used last comes first. */
export function Choices({
    choices,
    last,
    labels,
    passkey,
    onProvider,
    onEmail,
}: {
    choices: Choice[];
    last: Choice | null;
    labels: (provider: string) => string;
    passkey: PasskeySignIn;
    onProvider: (provider: string) => Promise<void>;
    onEmail: () => void;
}) {
    // The click ends in a full page navigation, so the button spins for the length of the round trip.
    const [busy, setBusy] = useState<string | null>(null);
    const start = async (provider: string) => {
        setBusy(provider);
        try {
            await onProvider(provider);
        } finally {
            setBusy(null);
        }
    };
    const ordered = last && choices.includes(last) ? [last, ...choices.filter((c) => c !== last)] : choices;

    return (
        <Body>
            <div className="space-y-2">
                {ordered.map((choice, i) => {
                    const look = { variant: i === 0 ? "primary" : "secondary", badge: choice === last ? "Last used" : undefined } as const;
                    if (choice === "passkey") return <PasskeyButton key={choice} passkey={passkey} {...look} />;
                    if (choice === "email") return <AuthButton key={choice} type="button" {...look} onClick={onEmail}>Continue with email</AuthButton>;
                    return (
                        <AuthButton
                            key={choice}
                            type="button"
                            {...look}
                            loading={busy === choice}
                            disabled={busy !== null}
                            icon={PROVIDER_ICONS[choice] ?? <Building2 strokeWidth={1.75} />}
                            onClick={() => void start(choice)}
                        >
                            Continue with {labels(choice)}
                        </AuthButton>
                    );
                })}
            </div>
        </Body>
    );
}

export function ChoicesSkeleton() {
    return (
        <Body>
            <div aria-hidden className="space-y-2">
                {[0, 1, 2].map((i) => <div key={i} className="h-12 animate-pulse rounded-3xl bg-slate-100" />)}
            </div>
        </Body>
    );
}

/* ── Email: a link and a code ─────────────────────── */

export function EmailForm({
    defaultEmail,
    pending,
    error,
    captcha,
    onSubmit,
    onBack,
    onPassword,
    passkey,
}: {
    defaultEmail: string;
    pending: boolean;
    error: string;
    captcha: React.ReactNode;
    onSubmit: (email: string) => void;
    onBack?: () => void;
    onPassword?: (email: string) => void;
    passkey?: PasskeySignIn;
}) {
    const { register, handleSubmit, getValues, formState: { errors } } = useForm<{ email: string }>({
        resolver: zodResolver(z.object({ email })),
        defaultValues: { email: defaultEmail },
    });
    return (
        <Body>
            <form noValidate onSubmit={handleSubmit((data) => onSubmit(data.email))}>
                <AuthField
                    label="Work email"
                    type="email"
                    placeholder="name@company.com"
                    autoComplete="username webauthn"
                    autoFocus
                    error={errors.email?.message ?? error}
                    {...register("email")}
                />
                <div className="mt-4 space-y-3">
                    {captcha}
                    <AuthButton loading={pending}>Continue</AuthButton>
                </div>
            </form>
            {passkey && <div className="mt-2"><PasskeyButton passkey={passkey} variant="secondary" /></div>}
            {(onBack || onPassword) && (
                <Links>
                    {onBack && <Quiet onClick={onBack}>Back</Quiet>}
                    {onPassword && <Quiet onClick={() => onPassword(getValues("email"))}>Use a password</Quiet>}
                </Links>
            )}
        </Body>
    );
}

/* ── Email and password ─────────────────────── */

const passwordSchema = z.object({ email, password: z.string().min(1, "Enter your password.") });

export function PasswordForm({
    defaultEmail,
    pending,
    error,
    captcha,
    onSubmit,
    onBack,
    onEmailLink,
    passkey,
}: {
    defaultEmail: string;
    pending: boolean;
    error: string;
    captcha: React.ReactNode;
    onSubmit: (data: z.infer<typeof passwordSchema>) => void;
    onBack?: () => void;
    onEmailLink?: (email: string) => void;
    passkey?: PasskeySignIn;
}) {
    const { register, handleSubmit, getValues, formState: { errors } } = useForm<z.infer<typeof passwordSchema>>({
        resolver: zodResolver(passwordSchema),
        defaultValues: { email: defaultEmail, password: "" },
    });
    return (
        <Body>
            <form noValidate onSubmit={handleSubmit(onSubmit)}>
                <div className="space-y-[18px]">
                    <AuthField
                        label="Work email"
                        type="email"
                        placeholder="name@company.com"
                        autoComplete="username webauthn"
                        autoFocus={!defaultEmail}
                        error={errors.email?.message}
                        {...register("email")}
                    />
                    <AuthField
                        label="Password"
                        type="password"
                        placeholder="Enter your password"
                        autoComplete="current-password"
                        autoFocus={!!defaultEmail}
                        error={errors.password?.message ?? error}
                        aside={<Link to="/auth/reset-password" className={AUTH_QUIET}>Forgot password?</Link>}
                        {...register("password")}
                    />
                </div>
                <div className="mt-4 space-y-3">
                    {captcha}
                    <AuthButton loading={pending}>Sign in</AuthButton>
                </div>
            </form>
            {passkey && <div className="mt-2"><PasskeyButton passkey={passkey} variant="secondary" /></div>}
            {(onBack || onEmailLink) && (
                <Links>
                    {onBack && <Quiet onClick={onBack}>Back</Quiet>}
                    {onEmailLink && <Quiet onClick={() => onEmailLink(getValues("email"))}>Email me a link instead</Quiet>}
                </Links>
            )}
        </Body>
    );
}

/* ── New account with a password ─────────────────────── */

const signUpSchema = z.object({ email, password: newPassword, confirmPassword: z.string(), acceptTerms: z.boolean() })
    .refine((d) => d.password === d.confirmPassword, matches)
    .refine((d) => d.acceptTerms, { message: "Accept the terms to create your account.", path: ["acceptTerms"] });

export function SignUpForm({
    defaultEmail,
    pending,
    error,
    captcha,
    onSubmit,
    onBack,
    onEmailLink,
}: {
    defaultEmail: string;
    pending: boolean;
    error: string;
    captcha: React.ReactNode;
    onSubmit: (data: { email: string; password: string }) => void;
    onBack?: () => void;
    onEmailLink?: (email: string) => void;
}) {
    const brand = useBrand();
    const termsError = useId();
    const { evaluate } = usePasswordStrength();
    const { register, handleSubmit, watch, setValue, setError, getValues, formState: { errors } } = useForm<z.infer<typeof signUpSchema>>({
        resolver: zodResolver(signUpSchema),
        defaultValues: { email: defaultEmail, password: "", confirmPassword: "", acceptTerms: false },
    });
    const submit = handleSubmit(async (data) => {
        const { score, warning } = await evaluate(data.password);
        if (score < 2) {
            setError("password", { message: warning || "Choose a stronger password." });
            return;
        }
        onSubmit(data);
    });
    const legal = (href: string | undefined, label: string) => href ? (
        <a href={href} target="_blank" rel="noopener noreferrer" className={AUTH_LINK}>{label}</a>
    ) : label;

    return (
        <Body>
            <form noValidate onSubmit={submit}>
                <div className="space-y-[18px]">
                    <AuthField
                        label="Work email"
                        type="email"
                        placeholder="name@company.com"
                        autoComplete="username"
                        autoFocus={!defaultEmail}
                        error={errors.email?.message}
                        {...register("email")}
                    />
                    <AuthField
                        label="Password"
                        type="password"
                        placeholder="Create a password"
                        autoComplete="new-password"
                        autoFocus={!!defaultEmail}
                        error={errors.password?.message}
                        {...register("password")}
                    >
                        <PasswordStrength password={watch("password")} />
                    </AuthField>
                    <AuthField
                        label="Confirm password"
                        type="password"
                        placeholder="Confirm your password"
                        autoComplete="new-password"
                        error={errors.confirmPassword?.message}
                        {...register("confirmPassword")}
                    />
                    <div>
                        <label className="flex cursor-pointer items-start gap-2.5 text-[13.5px] leading-5 text-slate-500">
                            <Checkbox
                                className="mt-[3px]"
                                checked={watch("acceptTerms")}
                                aria-invalid={!!errors.acceptTerms}
                                aria-describedby={errors.acceptTerms ? termsError : undefined}
                                onChange={(e) => setValue("acceptTerms", e.target.checked, { shouldValidate: !!errors.acceptTerms })}
                            />
                            <span>
                                I agree to the {legal(brand.terms_url, "Terms of Service")} and {legal(brand.privacy_url, "Privacy Policy")}.
                            </span>
                        </label>
                        <FieldError id={termsError} message={errors.acceptTerms?.message ?? error} />
                    </div>
                </div>
                <div className="mt-4 space-y-3">
                    {captcha}
                    <AuthButton loading={pending}>Create account</AuthButton>
                </div>
            </form>
            {(onBack || onEmailLink) && (
                <Links>
                    {onBack && <Quiet onClick={onBack}>Back</Quiet>}
                    {onEmailLink && <Quiet onClick={() => onEmailLink(getValues("email"))}>Email me a link instead</Quiet>}
                </Links>
            )}
        </Body>
    );
}

/* ── The emailed code ─────────────────────── */

const RESEND_SECONDS = 30;

export function CodeStep({
    email: address,
    hasLink,
    pending,
    error,
    mailDelivers,
    devCode,
    devLink,
    canRemember,
    captcha,
    onSubmit,
    onResend,
    onChangeEmail,
}: {
    email: string;
    /** The email also carries a link. */
    hasLink: boolean;
    pending: boolean;
    error: string;
    mailDelivers: boolean;
    devCode?: string;
    devLink?: string;
    canRemember: boolean;
    captcha: React.ReactNode;
    onSubmit: (code: string, remember: boolean) => void;
    onResend: () => void;
    onChangeEmail: () => void;
}) {
    const [code, setCode] = useState("");
    const [remember, setRemember] = useState(false);
    const [left, setLeft] = useState(RESEND_SECONDS);
    useEffect(() => {
        if (left <= 0) return;
        const id = setTimeout(() => setLeft((n) => n - 1), 1000);
        return () => clearTimeout(id);
    }, [left]);

    // With a choice still to make on this screen, a full code waits for the button.
    const submit = (value: string) => { if (value.length === 6 && !pending) onSubmit(value, remember); };

    return (
        <>
            <AuthHeading title="Check your email">
                {hasLink ? "Tap the link we sent to " : "Enter the 6-digit code we sent to "}
                <span className="font-medium text-slate-900 [overflow-wrap:anywhere]">{address}</span>
                {hasLink ? ", or enter the code here." : "."}
            </AuthHeading>
            <Body>
                <form noValidate onSubmit={(e) => { e.preventDefault(); submit(code); }}>
                    <CodeField
                        label="Verification code"
                        value={code}
                        onChange={setCode}
                        onComplete={canRemember ? undefined : submit}
                        disabled={pending}
                        error={error}
                    />
                    {canRemember && (
                        <>
                            <label className="mt-5 flex cursor-pointer items-start gap-2.5 text-[13.5px] leading-5">
                                <Checkbox className="mt-[3px]" checked={remember} onChange={(e) => setRemember(e.target.checked)} />
                                <span>
                                    <span className="font-medium text-slate-900">Remember this device for 30 days</span>
                                    <span className="block text-slate-500">Skips the email code here. Don't use it on a shared computer.</span>
                                </span>
                            </label>
                            <div className="mt-4"><AuthButton loading={pending} disabled={code.length !== 6}>Continue</AuthButton></div>
                        </>
                    )}
                    {/* Only a resend needs a captcha here: it starts over. Checking the code does not. */}
                    {captcha && <div className="mt-3">{captcha}</div>}
                </form>
                {devCode ? (
                    <div className="mt-5 flex flex-wrap items-center gap-x-4 gap-y-1.5 rounded-xl border border-dashed border-slate-300 px-4 py-3 text-[13px] text-slate-500">
                        <span className="mr-auto">Local development</span>
                        <button type="button" className={AUTH_LINK} disabled={pending} onClick={() => { setCode(devCode); onSubmit(devCode, remember); }}>
                            Use {devCode}
                        </button>
                        {devLink && <a href={devLink} target="_blank" className={AUTH_LINK}>Open the link</a>}
                    </div>
                ) : !mailDelivers && (
                    <p className="mt-5 rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-[13px] leading-5 text-amber-800">
                        This server has no mail transport configured, so the code was written to the backend logs instead of being sent. Run{" "}
                        <span className="font-mono">docker compose logs backend</span> to read it.
                    </p>
                )}
                <Links>
                    <Quiet disabled={left > 0 || pending} onClick={() => { setLeft(RESEND_SECONDS); onResend(); }}>
                        {left > 0 ? <>Send again in <span className="tabular-nums">{left}s</span></> : "Send again"}
                    </Quiet>
                    <Quiet onClick={onChangeEmail}>Change email</Quiet>
                </Links>
            </Body>
        </>
    );
}

/* ── A proven address with no account ─────────────────────── */

export function NoAccountStep({
    email: address,
    block,
    pending,
    error,
    onCreate,
    onOther,
}: {
    email: string;
    block: SignupBlock | null;
    pending: boolean;
    error: string;
    onCreate: () => void;
    onOther: () => void;
}) {
    return (
        <>
            <AuthHeading title="No account yet">
                Nobody has signed up with <span className="font-medium text-slate-900 [overflow-wrap:anywhere]">{address}</span>.{" "}
                {block ? BLOCKS[block].body : "Create an account with it, or use the address you signed up with."}
            </AuthHeading>
            <Body>
                {!block && <AuthButton type="button" loading={pending} onClick={onCreate}>Create account</AuthButton>}
                <AuthButton type="button" className="mt-2" variant={block ? "primary" : "secondary"} disabled={pending} onClick={onOther}>
                    Use another email
                </AuthButton>
                <FieldError message={error} />
                {!block && <TermsNote />}
            </Body>
        </>
    );
}

/* ── Two-factor ─────────────────────── */

export function TwoFactorStep({
    pending,
    error,
    passkey,
    onSubmit,
    onRestart,
}: {
    pending: boolean;
    error: string;
    passkey?: PasskeySignIn;
    onSubmit: (code: string) => void;
    onRestart: () => void;
}) {
    const [code, setCode] = useState("");
    const [recovery, setRecovery] = useState<string | null>(null);

    return (
        <>
            <AuthHeading title="One more check">
                {recovery === null ? "Enter the code from your authenticator app." : "Enter one of your recovery codes."}
            </AuthHeading>
            <Body>
                <form noValidate onSubmit={(e) => { e.preventDefault(); if (recovery?.trim()) onSubmit(recovery.trim()); }}>
                    {recovery === null ? (
                        <CodeField label="Authenticator code" value={code} onChange={setCode} onComplete={onSubmit} disabled={pending} error={error} />
                    ) : (
                        <>
                            <AuthField
                                label="Recovery code"
                                value={recovery}
                                onChange={(e) => setRecovery(e.target.value)}
                                placeholder="xxxxx-xxxxx"
                                autoFocus
                                autoComplete="off"
                                className="font-mono tracking-wider"
                                error={error}
                            />
                            <div className="mt-4"><AuthButton loading={pending}>Continue</AuthButton></div>
                        </>
                    )}
                </form>
                {passkey && <div className="mt-4"><PasskeyButton passkey={passkey} variant="secondary">Use a passkey instead</PasskeyButton></div>}
                <Links>
                    <Quiet onClick={() => { setCode(""); setRecovery((r) => (r === null ? "" : null)); }}>
                        {recovery === null ? "Use a recovery code" : "Use your authenticator app"}
                    </Quiet>
                    <Quiet onClick={onRestart}>Start again</Quiet>
                </Links>
            </Body>
        </>
    );
}

/* ── Link a provider to an existing password account ─────────────────────── */

// The provider proved the address, not the account, so the account's own password is what links them.
export function LinkStep({
    email: address,
    providerLabel,
    pending,
    error,
    onBack,
    onSubmit,
}: {
    email: string;
    providerLabel: string;
    pending: boolean;
    error: string;
    onBack: () => void;
    onSubmit: (password: string) => void;
}) {
    const { register, handleSubmit, formState: { errors } } = useForm<{ password: string }>({
        resolver: zodResolver(passwordSchema.pick({ password: true })),
        defaultValues: { password: "" },
    });
    return (
        <>
            <AuthHeading title="Confirm it's you">
                <span className="font-medium text-slate-900 [overflow-wrap:anywhere]">{address}</span> already has an account. Enter its password to
                add {providerLabel} sign-in to it.
            </AuthHeading>
            <Body>
                <form noValidate onSubmit={handleSubmit((data) => onSubmit(data.password))}>
                    <AuthField
                        label="Password"
                        type="password"
                        placeholder="Enter your password"
                        autoComplete="current-password"
                        autoFocus
                        error={errors.password?.message ?? error}
                        aside={<Link to="/auth/reset-password" className={AUTH_QUIET}>Forgot password?</Link>}
                        {...register("password")}
                    />
                    <div className="mt-4"><AuthButton loading={pending}>Link and sign in</AuthButton></div>
                </form>
                <Note>Not you? Go back and sign in another way. Nothing has changed on the account.</Note>
                <Links><Quiet onClick={onBack}>Back</Quiet></Links>
            </Body>
        </>
    );
}

/* ── Replace an issued password ─────────────────────── */

const initialSchema = z.object({ password: newPassword, confirmPassword: z.string() }).refine((d) => d.password === d.confirmPassword, matches);

export function InitialPasswordStep({
    pending,
    error,
    onBack,
    onSubmit,
}: {
    pending: boolean;
    error: string;
    onBack: () => void;
    onSubmit: (password: string) => void;
}) {
    const { evaluate } = usePasswordStrength();
    const { register, handleSubmit, watch, setError, formState: { errors } } = useForm<z.infer<typeof initialSchema>>({
        resolver: zodResolver(initialSchema),
        defaultValues: { password: "", confirmPassword: "" },
    });
    const submit = handleSubmit(async (data) => {
        const { score, warning } = await evaluate(data.password);
        if (score < 2) {
            setError("password", { message: warning || "Choose a stronger password." });
            return;
        }
        onSubmit(data.password);
    });
    return (
        <>
            <AuthHeading title="Choose your password">
                The one you signed in with was issued to you and stops working once you save your own.
            </AuthHeading>
            <Body>
                <form noValidate onSubmit={submit}>
                    <div className="space-y-[18px]">
                        <AuthField
                            label="New password"
                            type="password"
                            placeholder="Choose a password"
                            autoComplete="new-password"
                            autoFocus
                            error={errors.password?.message}
                            {...register("password")}
                        >
                            <PasswordStrength password={watch("password")} />
                        </AuthField>
                        <AuthField
                            label="Confirm password"
                            type="password"
                            placeholder="Confirm your password"
                            autoComplete="new-password"
                            error={errors.confirmPassword?.message ?? error}
                            {...register("confirmPassword")}
                        />
                    </div>
                    <div className="mt-4"><AuthButton loading={pending}>Save password and continue</AuthButton></div>
                </form>
                <Note>Every other session on this account is signed out when you save it.</Note>
                <Links><Quiet onClick={onBack}>Back</Quiet></Links>
            </Body>
        </>
    );
}

/* ── Signup refused ─────────────────────── */

const BLOCKS: Record<SignupBlock, { title: string; body: string }> = {
    invitation_invalid: {
        title: "Invitation not valid",
        body: "That invitation link is invalid, expired, or issued for a different email address. Ask whoever invited you for a fresh one.",
    },
    invite_only: {
        title: "Invitations only",
        body: "This server is invite only. Ask an administrator to invite you, then open the link in the invitation to create your account.",
    },
    portal_invite_only: {
        title: "Invitations only",
        body: "Accounts here are set up from an invitation. Open the link in the invitation you received to create yours.",
    },
    closed: { title: "Signups are closed", body: "This server is not accepting new accounts." },
};

export function SignupUnavailable({ block, docsUrl, onBack }: { block: SignupBlock; docsUrl: string; onBack: () => void }) {
    return (
        <>
            <AuthHeading title={BLOCKS[block].title}>{BLOCKS[block].body}</AuthHeading>
            <Body>
                <AuthButton type="button" onClick={onBack}>Back to sign in</AuthButton>
                {docsUrl && (
                    <Links>
                        <a href={docsUrl} target="_blank" rel="noopener noreferrer" className={AUTH_QUIET}>Learn more</a>
                    </Links>
                )}
            </Body>
        </>
    );
}
