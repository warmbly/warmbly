// app.warmbly.com/cli?code=XXXX-XXXX: a signed-in member approves the CLI or an AI agent. Approving mints an ordinary
// API key in the workspace they pick, which whoever asked collects on its next poll.

import React from "react";
import { Link, Navigate } from "@tanstack/react-router";
import { REGEXP_ONLY_DIGITS_AND_CHARS } from "input-otp";
import toast from "react-hot-toast/headless";
import { BotIcon, CircleCheckIcon, CircleXIcon, MailMinusIcon, ShieldAlertIcon, TerminalIcon } from "lucide-react";
import { ConsentActions, ConsentCard, ConsentIdentity, ConsentLoading, ConsentPage, ConsentStatus, ConsentWarning, WorkspacePicker } from "@/components/consent/ConsentScreen";
import { PermissionList, RequestedAccessHeading, WithheldPermissions } from "@/components/consent/Permissions";
import { InputOTP, InputOTPGroup, InputOTPSlot } from "@/components/ui/input-otp";
import { useSearchParams } from "@/hooks/useSearchParams";
import type { AppError } from "@/lib/api/client/normalizeError";
import { useApproveCLIAuthCode, useCLIAuthCode, useCLIAuthGrant, useDenyCLIAuthCode } from "@/lib/api/hooks/app/cliauth/useCLIAuth";
import useOrganizations from "@/lib/api/hooks/app/organizations/useOrganizations";
import type { CLIAuthAccess, CLIAuthCode } from "@/lib/api/models/app/cliauth/CLIAuth";
import buildError from "@/lib/helper/buildError";
import getToken from "@/lib/helper/getToken";
import { accessRows, accessSummary, fullAccessText, staysInside } from "./access";

const CODE_LENGTH = 8;
const STATUS_BUTTON = "mt-5 inline-flex min-h-10 items-center rounded-lg border border-slate-300 px-4 text-sm font-medium hover:bg-slate-50 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-sky-600";

function clean(raw: string): string {
    return raw.toUpperCase().replace(/[^A-Z0-9]/g, "").slice(0, CODE_LENGTH);
}

function dashed(code: string): string {
    return code.length > 4 ? `${code.slice(0, 4)}-${code.slice(4)}` : code;
}

function lookupError(e: AppError): string {
    return e.status === 404 ? "This code is unknown or has expired. Start the sign-in again to get a new one." : buildError(e);
}

export default function CLIAuthPage() {
    if (!getToken()) {
        const next = window.location.pathname + window.location.search;
        return <Navigate to="/auth/login" search={{ next }} replace />;
    }
    return <ConsentPage><CodeRequest /></ConsentPage>;
}

function CodeRequest() {
    const [params] = useSearchParams();
    const [code, setCode] = React.useState(() => clean(params.get("code") ?? ""));
    // A code typed here reports back under the boxes; one from a link has no boxes to report under.
    const [typing, setTyping] = React.useState(code.length !== CODE_LENGTH);
    const lookup = useCLIAuthCode(dashed(code));
    const complete = code.length === CODE_LENGTH;

    if (complete && lookup.data) return <Request key={code} info={lookup.data} />;
    if (typing) {
        return (
            <EnterCode
                code={code}
                onChange={setCode}
                loading={complete && lookup.isLoading}
                error={complete && lookup.isError ? lookupError(lookup.error as unknown as AppError) : null}
            />
        );
    }
    if (!lookup.isError) return <ConsentLoading />;
    return (
        <Status icon={ShieldAlertIcon} title="This code doesn’t work" text={lookupError(lookup.error as unknown as AppError)}>
            <button type="button" className={STATUS_BUTTON} onClick={() => { setCode(""); setTyping(true); }}>Enter another code</button>
        </Status>
    );
}

function Request({ info }: { info: CLIAuthCode }) {
    const orgs = useOrganizations();
    const approve = useApproveCLIAuthCode();
    const deny = useDenyCLIAuthCode();
    const [picked, setPicked] = React.useState("");
    // Full access is always the member's own choice, and picking another workspace asks again.
    const [access, setAccess] = React.useState<CLIAuthAccess>("requested");
    const [outcome, setOutcome] = React.useState<"approved" | "denied" | null>(null);

    const workspaces = orgs.data ?? [];
    const org = workspaces.find((o) => o.id === picked) ?? workspaces[0];
    const pending = info.status === "pending";
    const grant = useCLIAuthGrant(info.user_code, org?.id ?? "", pending && !outcome);
    const name = info.client_name || "Warmbly CLI";
    const busy = approve.isPending || deny.isPending;
    const fullScopes = grant.data?.full_scope_names?.map((s) => s.toLowerCase());
    const full = access === "full" && !!fullScopes;

    const decide = async (decision: "approved" | "denied") => {
        if (busy || !org) return;
        try {
            if (decision === "approved") await approve.mutateAsync({ code: info.user_code, organizationId: org.id, access: full ? "full" : "requested" });
            else await deny.mutateAsync(info.user_code);
            setOutcome(decision);
        } catch (e) {
            // Closing the "confirm it is you" prompt is a choice, not a failure.
            if (e instanceof Error && e.message === "cancelled") return;
            toast.error(buildError(e as AppError));
        }
    };

    if (outcome === "approved") {
        return (
            <Status icon={CircleCheckIcon} tone="text-emerald-600" title={<><bdi>{name}</bdi> is connected</>} text={<>It can now work in <bdi className="font-medium text-slate-800">{org?.name}</bdi>. You can close this tab.</>}>
                <Link to="/app/api-keys" className={STATUS_BUTTON}>Manage access</Link>
            </Status>
        );
    }
    if (outcome === "denied" || info.status === "denied") {
        return <Status icon={CircleXIcon} title="Request denied" text="Nothing was shared. You can close this tab." />;
    }
    if (!pending) {
        return (
            <Status icon={CircleCheckIcon} title="This code was already used" text="If you’re still being asked for one, start the sign-in again to get a new code.">
                <Link to="/app/api-keys" className={STATUS_BUTTON}>Manage access</Link>
            </Status>
        );
    }
    if (orgs.isLoading || (!picked && grant.isLoading)) return <ConsentLoading />;
    if (!org) {
        return <Status icon={ShieldAlertIcon} title="This request can’t be completed" text={orgs.isError ? "Your workspaces could not be loaded. Reload the page to try again." : "You are not a member of any workspace yet."} />;
    }

    const several = workspaces.length > 1;
    const requested = (grant.data?.granted_scope_names ?? []).map((s) => s.toLowerCase());
    const scopes = full ? fullScopes : requested;
    const withheld = grant.data && !full ? info.scope_names.map((s) => s.toLowerCase()).filter((s) => !scopes.includes(s)) : [];
    // The name is only a claim, so even the CLI's own is never presented as confirmed.
    const claimsCLI = /\bCLI\b/.test(name);

    return (
        <ConsentCard
            identity={
                <ConsentIdentity
                    mark={<IconMark icon={claimsCLI ? TerminalIcon : BotIcon} />}
                    title={<><bdi>{name}</bdi> wants access to {several ? "your workspace" : <bdi className="inline-block max-w-full">{org.name}</bdi>}</>}
                    meta={info.hostname && (
                        <p className="mt-1.5 text-[13px] leading-normal text-[#254750] min-[42rem]:mt-3.5 min-[42rem]:text-sm dark:text-[#e0ecef]">
                            Says it’s on <bdi className="font-medium">{info.hostname}</bdi>
                        </p>
                    )}
                    picker={several && <WorkspacePicker label="Workspace" value={org.id} workspaces={workspaces} onChange={(id) => { setPicked(id); setAccess("requested"); }} disabled={busy} />}
                />
            }
        >
            {claimsCLI ? (
                <ConsentWarning title="Warmbly can’t confirm who is asking">
                    It says it’s the Warmbly CLI. Authorize it only if you just ran <span className="font-mono text-[12.5px]">warmbly auth</span> yourself.
                </ConsentWarning>
            ) : (
                <ConsentWarning>This agent chose its own name, so Warmbly cannot say who made it. Authorize it only if you trust it and started this yourself.</ConsentWarning>
            )}
            <section aria-labelledby="requested-access">
                <RequestedAccessHeading title={fullScopes ? "Choose its access" : undefined} count={full ? scopes.length : info.scope_names.length} footer="You can revoke access in API keys at any time.">
                    <PermissionList rows={accessRows(scopes)} detailed />
                    <WithheldPermissions scopes={withheld} detailed />
                </RequestedAccessHeading>
                {grant.isLoading && <p role="status" className="py-3.5 text-[13.5px] text-slate-600">Checking what your role allows…</p>}
                {grant.isError && <p role="alert" className="py-3.5 text-[13.5px] text-slate-600">{buildError(grant.error as unknown as AppError)}</p>}
                {fullScopes ? (
                    <fieldset className="mt-2 space-y-2" disabled={busy}>
                        <legend className="sr-only">How much it can do</legend>
                        {requested.length > 0 && (
                            <AccessChoice checked={!full} onSelect={() => setAccess("requested")} title={staysInside(requested) && requested.some((s) => /^(write|manage)_/.test(s)) ? "Set up and manage" : "What it asked for"}>
                                {accessSummary(requested).map((row) => row.description ?? row.title).join(" ")}
                                {staysInside(requested) && " It can’t launch campaigns, send messages or buy anything."}
                                {staysInside(requested) && requested.includes("write_emails") && " Warmup can still send email."}
                            </AccessChoice>
                        )}
                        <AccessChoice checked={full} onSelect={() => setAccess("full")} title="Full access">{fullAccessText(fullScopes)}</AccessChoice>
                    </fieldset>
                ) : <PermissionList rows={accessSummary(scopes)} />}
                {!fullScopes && scopes.length > 0 && staysInside(scopes) && (
                    <div className="flex items-start gap-3 border-t border-slate-200 pt-4 text-[13px] leading-normal text-pretty text-slate-600 sm:gap-3.5">
                        <MailMinusIcon aria-hidden className="mt-px h-[17px] w-[19px] shrink-0" strokeWidth={1.75} />
                        <p>It can’t launch campaigns, send messages or buy anything.{scopes.includes("write_emails") && " Warmup can still send email."}</p>
                    </div>
                )}
                {withheld.length > 0 && (
                    <p className="mt-4 text-[13px] leading-normal text-slate-600">
                        {scopes.length ? `Your role leaves out ${withheld.length} of the permissions it asked for.` : "Your role in this workspace allows none of what it asked for."}
                    </p>
                )}
            </section>
            <ConsentActions
                onDeny={() => void decide("denied")}
                onApprove={() => void decide("approved")}
                submitting={busy}
                disabled={!scopes.length}
                note={<>Check that the code you were shown is <span className="font-mono font-medium whitespace-nowrap text-slate-700" data-ph-mask="">{info.user_code}</span>.</>}
            />
        </ConsentCard>
    );
}

function EnterCode({ code, onChange, loading, error }: { code: string; onChange: (code: string) => void; loading: boolean; error: string | null }) {
    return (
        <ConsentStatus className="px-5 sm:px-7">
            <h1 id="enter-code" className="text-lg font-semibold tracking-tight">Enter your code</h1>
            <p className="mt-2 text-sm text-balance text-slate-600">It’s the eight characters your terminal or AI agent is showing.</p>
            <InputOTP
                aria-labelledby="enter-code"
                aria-invalid={!!error}
                maxLength={CODE_LENGTH}
                value={code}
                onChange={(v) => onChange(clean(v))}
                pattern={REGEXP_ONLY_DIGITS_AND_CHARS}
                pasteTransformer={clean}
                inputMode="text"
                pushPasswordManagerStrategy="none"
                autoFocus
                disabled={loading}
                containerClassName="mt-6 w-full gap-2"
            >
                <Slots from={0} invalid={!!error} />
                <span aria-hidden className="h-px w-2 shrink-0 bg-slate-300" />
                <Slots from={4} invalid={!!error} />
            </InputOTP>
            {error
                ? <p role="alert" className="mt-3 text-[13px] leading-normal text-balance text-red-700">{error}</p>
                : <p role="status" className="mt-3 text-[13px] leading-normal text-slate-500">{loading ? "Checking the code…" : "Codes last ten minutes."}</p>}
        </ConsentStatus>
    );
}

function Slots({ from, invalid }: { from: number; invalid: boolean }) {
    return (
        <InputOTPGroup className="min-w-0 flex-1 gap-1.5">
            {[0, 1, 2, 3].map((i) => (
                <InputOTPSlot
                    key={i}
                    index={from + i}
                    aria-invalid={invalid}
                    className="h-12 w-auto min-w-0 flex-1 rounded-[9px] border border-slate-300 font-mono text-[18px] font-semibold text-slate-900 first:rounded-[9px] last:rounded-[9px] data-[active=true]:border-sky-500 data-[active=true]:ring-sky-500/20"
                />
            ))}
        </InputOTPGroup>
    );
}

function IconMark({ icon: Icon }: { icon: typeof BotIcon }) {
    return (
        <span aria-hidden className="mt-0.5 grid size-11 place-items-center rounded-xl bg-white text-slate-700 min-[42rem]:mt-0 min-[42rem]:size-[50px]">
            <Icon className="size-[22px] min-[42rem]:size-6" strokeWidth={1.75} />
        </span>
    );
}

function AccessChoice({ checked, onSelect, title, children }: { checked: boolean; onSelect: () => void; title: string; children: React.ReactNode }) {
    return (
        <label className="relative flex cursor-pointer items-start gap-3 rounded-lg border border-slate-200 px-3.5 py-3 hover:bg-slate-50 has-checked:border-[#123d47] has-checked:bg-slate-50 has-focus-visible:outline-2 has-focus-visible:outline-offset-2 has-focus-visible:outline-sky-600 has-disabled:cursor-not-allowed dark:has-checked:border-[#afdad5]">
            <input type="radio" name="access" checked={checked} onChange={onSelect} className="peer sr-only" />
            <span aria-hidden className="mt-0.5 grid size-4 shrink-0 place-items-center rounded-full border border-slate-300 text-transparent peer-checked:border-[#123d47] peer-checked:text-[#123d47] dark:peer-checked:border-[#afdad5] dark:peer-checked:text-[#afdad5]">
                <span className="size-2 rounded-full bg-current" />
            </span>
            <span className="min-w-0">
                <span className="block text-sm font-semibold text-slate-800">{title}</span>
                <span className="mt-0.5 block text-[13px] leading-normal text-pretty text-slate-600">{children}</span>
            </span>
        </label>
    );
}

interface StatusProps {
    icon: typeof BotIcon;
    tone?: string;
    title: React.ReactNode;
    text: React.ReactNode;
    children?: React.ReactNode;
}

function Status({ icon: Icon, tone = "text-slate-600", title, text, children }: StatusProps) {
    return (
        <ConsentStatus>
            <Icon aria-hidden className={`mx-auto mb-3 size-6 ${tone}`} />
            <h1 className="text-lg font-semibold tracking-tight">{title}</h1>
            <p className="mt-2 text-sm text-balance text-slate-600">{text}</p>
            {children}
        </ConsentStatus>
    );
}
