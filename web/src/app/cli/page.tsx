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
import type { CLIAuthCode } from "@/lib/api/models/app/cliauth/CLIAuth";
import buildError from "@/lib/helper/buildError";
import getToken from "@/lib/helper/getToken";
import { accessRows, accessSummary, staysInside } from "./access";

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
    const [outcome, setOutcome] = React.useState<"approved" | "denied" | null>(null);

    const workspaces = orgs.data ?? [];
    // Held from the first load, so a list that refreshes never moves the request to another workspace.
    const [first, setFirst] = React.useState("");
    if (!first && workspaces[0]) setFirst(workspaces[0].id);
    const org = workspaces.find((o) => o.id === (picked || first));
    const pending = info.status === "pending";
    const grant = useCLIAuthGrant(info.user_code, org?.id ?? "", pending && !outcome);
    const name = info.client_name || "Warmbly CLI";
    const busy = approve.isPending || deny.isPending;

    const decide = async (decision: "approved" | "denied") => {
        if (busy || !org) return;
        try {
            if (decision === "approved") await approve.mutateAsync({ code: info.user_code, organizationId: org.id });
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
        const text = orgs.isError
            ? "Your workspaces could not be loaded. Reload the page to try again."
            : workspaces.length ? "You no longer have access to that workspace. Reload the page to pick another." : "You are not a member of any workspace yet.";
        return <Status icon={ShieldAlertIcon} title="This request can’t be completed" text={text} />;
    }

    const several = workspaces.length > 1;
    const scopes = (grant.data?.granted_scope_names ?? []).map((s) => s.toLowerCase());
    const withheld = grant.data ? info.scope_names.map((s) => s.toLowerCase()).filter((s) => !scopes.includes(s)) : [];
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
                    picker={several && <WorkspacePicker label="Workspace" value={org.id} workspaces={workspaces} onChange={setPicked} disabled={busy} />}
                />
            }
        >
            <ConsentWarning>
                {claimsCLI
                    ? <>It says it’s the Warmbly CLI, but could be made by someone else. Authorize it only if you just ran <span className="font-mono text-[12.5px]">warmbly auth</span> yourself.</>
                    : "It chose its own name and could be made by someone else. Authorize it only if you trust it and started this yourself."}
            </ConsentWarning>
            <section aria-labelledby="requested-access">
                <RequestedAccessHeading count={info.scope_names.length} footer="You can revoke access in API keys at any time.">
                    <PermissionList rows={accessRows(scopes)} detailed />
                    <WithheldPermissions scopes={withheld} detailed />
                </RequestedAccessHeading>
                {grant.isLoading && <p role="status" className="py-3.5 text-[13.5px] text-slate-600">Checking what your role allows…</p>}
                {grant.isError && <p role="alert" className="py-3.5 text-[13.5px] text-slate-600">{buildError(grant.error as unknown as AppError)}</p>}
                <PermissionList rows={accessSummary(scopes)} />
                {scopes.length > 0 && staysInside(scopes) && (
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
