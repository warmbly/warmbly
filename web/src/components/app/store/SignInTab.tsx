// The mailbox drawer's Sign-in tab, for a mailbox bought through Warmbly: how it is connected, its sign-in with the live
// 2-Step Verification code, its servers and its billing. The sign-in is fetched fresh when the tab opens and lives only here.
import React from "react";
import toast from "react-hot-toast/headless";
import { ArrowUpRightIcon, DownloadIcon, EyeIcon, EyeOffIcon, Loader2Icon, RotateCcwIcon, ShieldCheckIcon } from "lucide-react";
import { usePermission } from "@/hooks/usePermission";
import { downloadBlob } from "@/lib/api/client/app/contacts/exportContacts";
import { signInStoreMailbox } from "@/lib/api/client/app/store/store";
import type { MailboxSignIn, MailServer, StoreMailbox } from "@/lib/api/models/app/store/Store";
import { PROVIDER_NAMES } from "@/lib/buy/cart";
import { storeErrorMessage } from "@/lib/buy/errors";
import { fmtMonthly } from "@/lib/buy/money";
import { shortDate as day, storeMailboxEnded } from "@/lib/buy/purchased";
import { signInCsv, spacedCode, totpAt } from "@/lib/buy/signIn";
import { cn } from "@/lib/utils";
import CopyButton from "./CopyButton";
import { MailboxRateNote } from "./MailboxRenewals";
import { PressButton } from "./Press";
import StorePaused from "./StorePaused";
import { useCancelAtPeriodEnd, usePurchasedMailbox, useStorePausedStatus } from "./usePurchasedMailbox";

/** For a mailbox whose read says purchased; a placeholder until its store row is found. */
export default function SignInTab({ emailAccountId }: { emailAccountId: string }) {
    const m = usePurchasedMailbox(emailAccountId);
    if (!m) {
        return (
            <div className="px-5 py-10 flex items-center justify-center gap-2 text-[12px] text-slate-400">
                <Loader2Icon className="w-3.5 h-3.5 animate-spin" /> Loading the mailbox
            </div>
        );
    }
    return <Tab m={m} />;
}

function Tab({ m }: { m: StoreMailbox }) {
    const paused = useStorePausedStatus();
    const ended = storeMailboxEnded(m.status);
    const live = !ended && !paused && (m.status === "active" || m.status === "cancelling");
    return (
        <div className="divide-y divide-slate-100">
            <Connection m={m} />
            <section className="px-5 py-5 space-y-3">
                <div className="flex items-center gap-2">
                    <Heading>Sign-in details</Heading>
                    {live && (
                        <span className="ml-auto inline-flex items-center gap-1 text-[11px] text-slate-400">
                            <ShieldCheckIcon className="w-3 h-3" /> Every view is in the audit log
                        </span>
                    )}
                </div>
                {live ? (
                    <Details m={m} />
                ) : paused && !ended ? (
                    <StorePaused status={paused} compact />
                ) : (
                    <p className="text-[12px] text-slate-500 leading-relaxed">
                        {ended
                            ? "The mailbox no longer exists, so it has no sign-in."
                            : "The sign-in shows here once the mailbox is created at the provider."}
                    </p>
                )}
            </section>
            {!ended && <Billing m={m} />}
        </div>
    );
}

function Heading({ children }: { children: React.ReactNode }) {
    return <div className="text-[10px] uppercase tracking-[0.14em] text-slate-400 font-medium">{children}</div>;
}

function connection(m: StoreMailbox): { dot: string; title: string; detail: string } {
    const provider = PROVIDER_NAMES[m.provider] ?? "the provider";
    if (m.action_required === "microsoft_consent" && m.connect_state === "waiting") {
        return { dot: "bg-sky-500", title: "Waiting for approval", detail: "The Microsoft 365 administrator approves Warmbly, then it connects by itself." };
    }
    switch (m.connect_state) {
        case "connected":
            return { dot: "bg-emerald-500", title: "Connected to Warmbly", detail: `Sends and warms up from this workspace. Warmbly signed it in at ${provider} for you.` };
        case "failed":
            return { dot: "bg-amber-500", title: "Needs attention", detail: "Connecting it to Warmbly did not work. The sign-in below still opens the mailbox." };
        default:
            return { dot: "bg-sky-500 animate-pulse", title: "Connecting", detail: `Warmbly is signing it in at ${provider}. It usually takes a few minutes.` };
    }
}

function Connection({ m }: { m: StoreMailbox }) {
    const c = connection(m);
    return (
        <section className="px-5 py-5 space-y-2.5">
            <Heading>Connection</Heading>
            <div className="flex items-start gap-2.5">
                <span className={cn("mt-[5px] size-2 rounded-full shrink-0", c.dot)} />
                <div className="min-w-0">
                    <div className="text-[12.5px] font-medium text-slate-900">{c.title}</div>
                    <div className="text-[11.5px] text-slate-500 leading-relaxed">{c.detail}</div>
                </div>
            </div>
        </section>
    );
}

type Load = { kind: "loading" } | { kind: "error"; message: string } | { kind: "ready"; signIn: MailboxSignIn };

/** Fetches the sign-in once per mount; it is never put in the query cache. */
function Details({ m }: { m: StoreMailbox }) {
    const [load, setLoad] = React.useState<Load>({ kind: "loading" });
    const [attempt, setAttempt] = React.useState(0);
    React.useEffect(() => {
        let gone = false;
        setLoad({ kind: "loading" });
        signInStoreMailbox(m.id).then(
            (signIn) => !gone && setLoad({ kind: "ready", signIn }),
            (e) => !gone && setLoad({ kind: "error", message: storeErrorMessage(e) }),
        );
        return () => {
            gone = true;
        };
    }, [m.id, attempt]);

    if (load.kind === "loading") {
        return (
            <div className="grid gap-2.5 sm:grid-cols-2" aria-busy="true">
                {[0, 1, 2, 3].map((i) => (
                    <div key={i} className={cn("h-[52px] rounded-lg bg-slate-100 animate-pulse", i === 2 && "sm:col-span-2 h-[68px]")} />
                ))}
            </div>
        );
    }
    if (load.kind === "error") {
        return (
            <div className="rounded-md border border-amber-200 bg-amber-50/60 px-3 py-2.5 flex flex-wrap items-center gap-2">
                <span className="min-w-0 flex-1 text-[11.5px] text-amber-900">{load.message}</span>
                <PressButton tone="secondary" onClick={() => setAttempt((a) => a + 1)}>
                    <RotateCcwIcon className="w-3 h-3" /> Try again
                </PressButton>
            </div>
        );
    }
    return <Ready m={m} s={load.signIn} />;
}

function Ready({ m, s }: { m: StoreMailbox; s: MailboxSignIn }) {
    const google = m.provider === "google";
    const download = () => {
        downloadBlob(new Blob([signInCsv(s)], { type: "text/csv;charset=utf-8" }), `${s.email}-sign-in.csv`);
        toast.success("Sign-in downloaded");
    };
    return (
        <div className="space-y-4">
            <div className="grid gap-2.5 sm:grid-cols-2">
                <Field label="Email" value={s.email} />
                <Field label="Password" value={s.password} secret />
                {s.username && s.username !== s.email && <Field label="Username" value={s.username} />}
                {s.totp_secret && <LiveCode secret={s.totp_secret} />}
                {s.totp_secret && <Field label="Authenticator key" value={s.totp_secret} secret hint="Add it to any authenticator app for the same codes." />}
                {s.app_password && <Field label="App password" value={s.app_password} secret hint="For IMAP and SMTP." />}
            </div>
            <div className="flex flex-wrap items-center gap-2">
                {s.login_url && (
                    <a
                        href={s.login_url}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="h-8 px-3 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[12px] font-semibold inline-flex items-center gap-1.5 transition-colors"
                    >
                        {google ? "Open Gmail" : "Open Outlook"} <ArrowUpRightIcon className="w-3.5 h-3.5" />
                    </a>
                )}
                {s.admin_console_url && (
                    <a
                        href={s.admin_console_url}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="h-8 px-3 rounded-md border border-slate-200 hover:border-slate-300 text-slate-800 text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors"
                    >
                        {google ? "Google Admin console" : "Microsoft 365 admin center"} <ArrowUpRightIcon className="w-3.5 h-3.5" />
                    </a>
                )}
                <button
                    type="button"
                    onClick={download}
                    className="h-8 px-3 rounded-md border border-slate-200 hover:border-slate-300 text-slate-800 text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors"
                >
                    <DownloadIcon className="w-3.5 h-3.5" /> Download as CSV
                </button>
            </div>
            {(s.imap || s.smtp) && <Servers imap={s.imap} smtp={s.smtp} username={s.username || s.email} />}
        </div>
    );
}

function Field({ label, value, secret = false, hint }: { label: string; value: string; secret?: boolean; hint?: string }) {
    const [reveal, setReveal] = React.useState(false);
    const shown = !secret || reveal;
    return (
        <div className="rounded-lg border border-slate-200 pl-3 pr-1.5 py-2 min-w-0">
            <div className="text-[10.5px] uppercase tracking-[0.08em] text-slate-500 font-medium">{label}</div>
            <div className="flex items-center gap-1">
                <span className={cn("flex-1 min-w-0 font-mono text-[12.5px] text-slate-900 truncate", shown && "select-all")}>
                    {shown ? value : "•".repeat(Math.min(16, value.length || 12))}
                </span>
                {secret && (
                    <button
                        type="button"
                        onClick={() => setReveal((r) => !r)}
                        aria-label={reveal ? `Hide ${label.toLowerCase()}` : `Show ${label.toLowerCase()}`}
                        className="size-6 shrink-0 inline-flex items-center justify-center rounded-md text-slate-400 hover:text-slate-800 hover:bg-slate-100 transition-colors"
                    >
                        {reveal ? <EyeOffIcon className="w-3 h-3" /> : <EyeIcon className="w-3 h-3" />}
                    </button>
                )}
                <CopyButton value={value} label={label.toLowerCase()} />
            </div>
            {hint && <div className="text-[11px] text-slate-400">{hint}</div>}
        </div>
    );
}

/** The current 2-Step Verification code, recomputed every second from the key. */
function LiveCode({ secret }: { secret: string }) {
    const [now, setNow] = React.useState(() => Math.floor(Date.now() / 1000));
    const [code, setCode] = React.useState<{ code: string; expiresAt: number } | null>(null);
    React.useEffect(() => {
        const t = window.setInterval(() => setNow(Math.floor(Date.now() / 1000)), 1000);
        return () => window.clearInterval(t);
    }, []);
    const step = Math.floor(now / 30);
    React.useEffect(() => {
        let gone = false;
        totpAt(secret, step * 30).then((c) => !gone && setCode(c), () => !gone && setCode(null));
        return () => {
            gone = true;
        };
    }, [secret, step]);
    if (!code) return null;
    const left = Math.max(0, code.expiresAt - now);
    const r = 13;
    const around = 2 * Math.PI * r;
    return (
        <div className="sm:col-span-2 rounded-lg border border-sky-200 bg-sky-50/70 px-3 py-2.5 flex items-center gap-3">
            <div className="min-w-0 flex-1">
                <div className="text-[10.5px] uppercase tracking-[0.08em] text-sky-800/80 font-medium">2-Step Verification code</div>
                <div data-testid="totp-code" className="font-mono text-[22px] font-semibold tracking-[0.08em] text-slate-900 tabular-nums">
                    {spacedCode(code.code)}
                </div>
                <div className="text-[11px] text-sky-900/60">A new code every 30 seconds, the same one an authenticator app shows.</div>
            </div>
            <div className="relative size-9 shrink-0" title={`${left} seconds left`}>
                <svg viewBox="0 0 32 32" className="size-9 -rotate-90">
                    <circle cx="16" cy="16" r={r} fill="none" strokeWidth="3" className="stroke-sky-100" />
                    <circle
                        cx="16"
                        cy="16"
                        r={r}
                        fill="none"
                        strokeWidth="3"
                        strokeLinecap="round"
                        strokeDasharray={around}
                        strokeDashoffset={around * (1 - left / 30)}
                        className={cn("transition-[stroke-dashoffset] duration-1000 ease-linear", left <= 5 ? "stroke-amber-500" : "stroke-sky-600")}
                    />
                </svg>
                <span className="absolute inset-0 flex items-center justify-center text-[10.5px] font-semibold text-slate-700 tabular-nums">{left}</span>
            </div>
            <CopyButton value={code.code} label="code" text />
        </div>
    );
}

function Servers({ imap, smtp, username }: { imap?: MailServer | null; smtp?: MailServer | null; username: string }) {
    const rows = [
        ["IMAP", imap],
        ["SMTP", smtp],
    ] as const;
    return (
        <div className="rounded-lg border border-slate-200 overflow-hidden">
            <table className="w-full text-[12px]">
                <thead className="bg-slate-50 text-[10.5px] uppercase tracking-[0.08em] text-slate-500">
                    <tr>
                        <th className="text-left font-medium px-3 py-1.5">Server</th>
                        <th className="text-left font-medium px-3 py-1.5">Host</th>
                        <th className="text-left font-medium px-3 py-1.5">Port</th>
                        <th className="text-left font-medium px-3 py-1.5">Security</th>
                    </tr>
                </thead>
                <tbody className="divide-y divide-slate-100">
                    {rows.map(([name, s]) =>
                        s ? (
                            <tr key={name}>
                                <td className="px-3 py-1.5 font-medium text-slate-700">{name}</td>
                                <td className="px-3 py-1.5 font-mono text-slate-900">{s.host}</td>
                                <td className="px-3 py-1.5 font-mono text-slate-900 tabular-nums">{s.port}</td>
                                <td className="px-3 py-1.5 text-slate-600">{s.security === "starttls" ? "STARTTLS" : s.security.toUpperCase()}</td>
                            </tr>
                        ) : null,
                    )}
                </tbody>
            </table>
            <div className="px-3 py-1.5 border-t border-slate-100 text-[11px] text-slate-400 truncate">
                Username <span className="font-mono text-slate-600">{username}</span>
            </div>
        </div>
    );
}

function Billing({ m }: { m: StoreMailbox }) {
    const canBill = usePermission("MANAGE_BILLING");
    const cancel = useCancelAtPeriodEnd();
    const paused = useStorePausedStatus();
    const paid = day(m.paid_through);
    const ends = day(m.cancels_at);
    return (
        <section className="px-5 py-5 space-y-2.5">
            <Heading>Billing</Heading>
            <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
                <div className="text-[12.5px] text-slate-900">
                    <span className="font-medium">{fmtMonthly(m.monthly_micros)}</span>
                    <span className="text-slate-500">{ends ? ` · Ends ${ends}` : paid ? ` · Paid through ${paid}` : ""}</span>
                    <MailboxRateNote mailbox={m} />
                </div>
                {!ends && !paused && (
                    <PressButton
                        tone="secondary"
                        disabled={!canBill || cancel.pending}
                        onClick={() => cancel.ask(m)}
                        className="ml-auto text-red-700 hover:text-red-800"
                    >
                        Cancel at period end…
                    </PressButton>
                )}
            </div>
            {ends && <p className="text-[11px] text-slate-500">It keeps working until then. Keep it from Settings, under Subscription.</p>}
        </section>
    );
}
