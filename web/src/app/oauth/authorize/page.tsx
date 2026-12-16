// OAuth 2.1 consent screen. The third-party app redirects the user's browser
// here with the standard authorize params; we validate them via the API, show
// the app + the scopes the member's role lets it have, and on approval (after a
// recent sign-in) mint a code and bounce the browser back to the app's redirect URI.

"use client";

import { DashboardImage } from "@/components/ui/dashboard-image";
import React from "react";
import { useSearchParams } from "@/hooks/useSearchParams";
import { CheckIcon, ExternalLinkIcon, MinusIcon, ShieldAlertIcon, ShieldCheckIcon } from "lucide-react";
import { Checkbox } from "@/components/ui/checkbox";
import { SelectMenu } from "@/components/ui/select-menu";
import useOrganizations from "@/lib/api/hooks/app/organizations/useOrganizations";
import useSwitchOrganization from "@/lib/api/hooks/app/organizations/useSwitchOrganization";
import { useAppStore } from "@/stores";
import { cn } from "@/lib/utils";

import getAuthorizeDetails from "@/lib/api/client/app/oauth/getAuthorizeDetails";
import authorizeConsent from "@/lib/api/client/app/oauth/authorizeConsent";
import type { OAuthConsentInfo } from "@/lib/api/models/app/oauth/OAuthApp";

// Scopes whose name alone undersells what the member is agreeing to.
const SCOPE_NOTES: Record<string, string> = {
    connect_emails: "Add mailboxes to this workspace with their passwords or sign-ins, and import them in bulk. It can never read a password back.",
    bulk_contacts: "Import, update, export and remove contacts in bulk.",
    webhooks: "Manage endpoints for event notifications.",
};

const REVIEW_UNAVAILABLE = "Warmbly can’t confirm the workspace right now. Review the request again in a moment.";

function errText(e: unknown, fallback: string): string {
    const o = e as { error_description?: string; message?: string };
    return o?.error_description ?? o?.message ?? fallback;
}

// Executable/local pseudo-schemes must never be navigated to: the server already
// rejects them at client registration, this is the defense-in-depth backstop so a
// redirect can never run script in the dashboard origin.
const UNSAFE_REDIRECT_SCHEMES = new Set([
    "javascript:",
    "data:",
    "vbscript:",
    "file:",
    "blob:",
    "about:",
    "filesystem:",
]);

function isSafeRedirect(rawUrl: string): boolean {
    try {
        return !UNSAFE_REDIRECT_SCHEMES.has(new URL(rawUrl).protocol.toLowerCase());
    } catch {
        return false;
    }
}

// Where approving sends the code, phrased for a person: a loopback address is a
// program on this device, a private-use scheme names the app that claims it.
function redirectDestination(rawUrl: string): string {
    try {
        const u = new URL(rawUrl);
        if (u.protocol === "http:" || u.protocol === "https:") {
            const loopback = u.hostname === "localhost" || u.hostname === "127.0.0.1" || u.hostname === "[::1]";
            return loopback ? "an app on this device" : u.host;
        }
        return `the ${u.protocol.replace(/:$/, "")} app on this device`;
    } catch {
        return "the app";
    }
}

export default function OAuthConsentPage() {
    const [sp] = useSearchParams();
    const params = React.useMemo(() => Object.fromEntries(sp.entries()), [sp]);
    return <ConsentRequest key={sp.toString()} params={params} />;
}

function ConsentRequest({ params }: { params: Record<string, string> }) {
    const organizations = useOrganizations();
    const switchOrg = useSwitchOrganization();
    const [review, setReview] = React.useState({ workspace: "", attempt: 0 });
    const [info, setInfo] = React.useState<OAuthConsentInfo | null>(null);
    const [error, setError] = React.useState<string | null>(null);
    const [loading, setLoading] = React.useState(true);
    const [submitting, setSubmitting] = React.useState(false);
    const choosing = React.useRef(false);
    // Launching sends real mail: unticked for a self-registered agent, ticked when a registered app asked for it.
    const [launch, setLaunch] = React.useState(false);

    React.useEffect(() => {
        let cancelled = false;
        getAuthorizeDetails(params)
            .then((i) => {
                if (!cancelled) {
                    if (!i.organization_id || !i.issuer) throw new Error(REVIEW_UNAVAILABLE);
                    if (review.workspace && i.organization_id !== review.workspace) {
                        throw new Error("Your workspace changed. Review the request again.");
                    }
                    setInfo(i);
                    setLaunch(i.launch_campaigns?.default ?? false);
                    setLoading(false);
                }
            })
            .catch((e) => {
                if (!cancelled) {
                    setError(errText(e, "This authorization request is invalid."));
                    setLoading(false);
                }
            });
        return () => {
            cancelled = true;
        };
    }, [params, review]);

    const selectWorkspace = React.useCallback(async (id: string) => {
        const next = organizations.data?.find((org) => org.id === id);
        if (!next || choosing.current || submitting) return;
        choosing.current = true;
        setLoading(true);
        setError(null);
        setInfo(null);
        try {
            await switchOrg.mutateAsync(id);
            useAppStore.getState().setCurrentOrganization(next);
            setReview((prev) => ({ workspace: id, attempt: prev.attempt + 1 }));
        } catch (e) {
            setLoading(false);
            setError(errText(e, "Could not switch workspaces."));
        } finally {
            choosing.current = false;
        }
    }, [organizations.data, submitting, switchOrg]);

    const workspaces = organizations.data ?? [];
    const needsWorkspace = error === "no organization selected";
    const onlyWorkspace = needsWorkspace && !review.attempt && workspaces.length === 1 ? workspaces[0].id : null;
    React.useEffect(() => {
        if (onlyWorkspace) void selectWorkspace(onlyWorkspace);
    }, [onlyWorkspace, selectWorkspace]);

    const grantLaunch = !!info?.launch_campaigns?.allowed && launch;
    const nothingToGrant = !grantLaunch && !info?.scopes.length;
    const missingPermissions = info?.requires_all_scopes && info.withheld_scopes.length > 0;

    const approve = async () => {
        if (!info || submitting || nothingToGrant || missingPermissions) return;
        setSubmitting(true);
        try {
            // Name a launch-only approval explicitly.
            const scopes = grantLaunch && (!info.self_registered || !info.scopes.length)
                ? [...info.scopes, "send_campaigns"]
                : info.scopes;
            const { redirect_url } = await authorizeConsent({
                organization_id: info.organization_id,
                issuer: info.issuer,
                response_type: params.response_type ?? "code",
                client_id: params.client_id ?? "",
                redirect_uri: params.redirect_uri ?? "",
                scope: scopes.join(" "),
                state: params.state ?? "",
                code_challenge: params.code_challenge ?? "",
                code_challenge_method: params.code_challenge_method ?? "",
                ...(info.launch_campaigns ? { launch_campaigns: grantLaunch } : {}),
            });
            if (!isSafeRedirect(redirect_url)) {
                setError("This app's redirect URL is not allowed.");
                setSubmitting(false);
                return;
            }
            if (new URL(redirect_url).searchParams.get("iss") !== info.issuer) {
                setError(REVIEW_UNAVAILABLE);
                setSubmitting(false);
                return;
            }
            window.location.href = redirect_url;
        } catch (e) {
            setSubmitting(false);
            if (e instanceof Error && e.message === "cancelled") return;
            const message = errText(e, "Could not complete authorization.");
            setError(message === "response_type must be 'code'" ? REVIEW_UNAVAILABLE : message);
        }
    };

    const deny = () => {
        if (info?.redirect_uri && isSafeRedirect(info.redirect_uri)) {
            const u = new URL(info.redirect_uri);
            u.searchParams.set("error", "access_denied");
            u.searchParams.set("iss", info.issuer);
            if (info.state) u.searchParams.set("state", info.state);
            window.location.href = u.toString();
        } else {
            window.history.back();
        }
    };

    const card = "w-full min-w-0 max-w-md rounded-2xl bg-white shadow-xl ring-1 ring-slate-200 overflow-hidden [overflow-wrap:anywhere]";

    if (loading || onlyWorkspace || (needsWorkspace && organizations.isPending)) {
        return (
            <div className={card}>
                <div className="p-8 text-center text-[13px] text-slate-400">Checking the request…</div>
            </div>
        );
    }

    const selected = info?.organization_id ?? review.workspace;
    const selectedVisible = !!selected && workspaces.some((org) => org.id === selected);
    const picker = workspaces.length > 1 || (!info && workspaces.length > 0) ? (
        <div className="w-full text-left">
            <p className="mb-1.5 text-[12px] font-medium text-slate-600">Warmbly workspace</p>
            <SelectMenu
                fullWidth
                aria-label="Warmbly workspace"
                placeholder="Choose a workspace"
                value={selectedVisible ? selected : ""}
                options={workspaces.map((org) => ({ value: org.id, label: org.name }))}
                onChange={(id) => void selectWorkspace(id)}
                disabled={submitting || switchOrg.isPending}
                className="h-9 text-[13px]"
            />
        </div>
    ) : null;

    if (error || !info) {
        const canChoose = needsWorkspace && workspaces.length > 0;
        return (
            <div className={card}>
                <div className="p-6 text-center">
                    <div className="mx-auto mb-3 flex h-10 w-10 items-center justify-center rounded-full bg-rose-50 text-rose-600">
                        <ShieldCheckIcon className="h-5 w-5" />
                    </div>
                    <p className="text-[14px] font-semibold text-slate-800">{canChoose ? "Choose where to connect" : "This request can't be completed"}</p>
                    {!canChoose && <p role="alert" className="mt-1 text-[12.5px] text-slate-500">{error ?? "Invalid authorization request."}</p>}
                    {picker && <div className="mt-4">{picker}</div>}
                    {!canChoose && (
                        <button
                            type="button"
                            onClick={() => {
                                setInfo(null);
                                setLoading(true);
                                setError(null);
                                if (organizations.isError) void organizations.refetch();
                                setReview((prev) => ({ workspace: "", attempt: prev.attempt + 1 }));
                            }}
                            className="mt-4 rounded-md border border-slate-200 px-3 py-1.5 text-[13px] text-slate-700 hover:bg-slate-50"
                        >
                            Review again
                        </button>
                    )}
                </div>
            </div>
        );
    }

    return (
        <div className={card}>
            <div className="flex flex-col items-center gap-2 border-b border-slate-100 px-6 pt-7 pb-5">
                {info.logo_url ? (
                    <DashboardImage src={info.logo_url} alt={info.name} className="h-12 w-12 rounded-xl object-cover ring-1 ring-slate-200" />
                ) : (
                    <div className="flex h-12 w-12 items-center justify-center rounded-xl bg-sky-50 text-[18px] font-semibold uppercase text-sky-700 ring-1 ring-sky-100">
                        {info.name.charAt(0)}
                    </div>
                )}
                <div className="flex max-w-full flex-wrap items-center justify-center gap-1.5">
                    <h1 className="text-[15px] font-semibold text-slate-900">{info.name}</h1>
                    {!info.verified && (
                        <span
                            className="inline-flex items-center gap-1 rounded-md bg-amber-50 px-1.5 py-0.5 text-[10.5px] font-medium text-amber-700 ring-1 ring-amber-200"
                        >
                            <ShieldAlertIcon className="h-3 w-3" />
                            Unverified app
                        </span>
                    )}
                </div>
                <p className="text-center text-[12.5px] text-slate-500">
                    {picker && selectedVisible ? "wants access to your Warmbly workspace" : <>wants to access the <span className="font-medium text-slate-700">{info.organization_name}</span> workspace</>}
                </p>
                {picker}
                {info.website_url && (
                    <a
                        href={info.website_url}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="inline-flex items-center gap-1 text-[11.5px] text-sky-700 hover:underline"
                    >
                        <ExternalLinkIcon className="h-3 w-3" />
                        {info.website_url.replace(/^https?:\/\//, "")}
                    </a>
                )}
            </div>

            {!info.verified && (
                <div className="mx-6 mt-5 flex gap-2.5 rounded-lg bg-amber-50 px-3 py-2.5 ring-1 ring-amber-200">
                    <ShieldAlertIcon className="mt-0.5 h-4 w-4 shrink-0 text-amber-600" />
                    <div className="text-[12px] leading-relaxed text-amber-800">
                        <p className="font-medium text-amber-900">Not affiliated with Warmbly</p>
                        <p>
                            {info.self_registered
                                ? "This app registered itself and chose its own name, so Warmbly cannot say who made it."
                                : "Someone outside Warmbly made this app, and Warmbly has not reviewed it."}{" "}
                            Approve only if you started this connection yourself.
                        </p>
                    </div>
                </div>
            )}

            <div className="px-6 py-5">
                <div className="text-[10px] uppercase tracking-[0.14em] text-slate-400 mb-2">It will be able to</div>
                <ul className="space-y-1.5">
                    {info.scopes.map((s) => (
                        <li key={s} className="flex items-start gap-2 text-[12.5px] text-slate-700">
                            <CheckIcon className="mt-0.5 h-3.5 w-3.5 shrink-0 text-emerald-500" />
                            <span className="min-w-0">
                                <span className="block capitalize">{s.replace(/_/g, " ")}</span>
                                {SCOPE_NOTES[s] && (
                                    <span className="block text-[11.5px] leading-relaxed text-slate-500">
                                        {s === "webhooks" && info.client_id === "wmcid_graphkit"
                                            ? "Receive replies, bounces and unsubscribes through this connection’s webhook."
                                            : SCOPE_NOTES[s]}
                                    </span>
                                )}
                            </span>
                        </li>
                    ))}
                </ul>
                {info.launch_campaigns && (
                    <label
                        className={cn(
                            "mt-4 flex items-start gap-2.5 rounded-lg border border-slate-200 px-3 py-2.5",
                            info.launch_campaigns.allowed ? "cursor-pointer hover:bg-slate-50" : "cursor-not-allowed",
                        )}
                    >
                        <Checkbox
                            tone="slate"
                            className="mt-0.5"
                            checked={launch && info.launch_campaigns.allowed}
                            disabled={!info.launch_campaigns.allowed || submitting}
                            onChange={(e) => setLaunch(e.target.checked)}
                        />
                        <span className="min-w-0">
                            <span className={cn("block text-[12.5px] font-medium", info.launch_campaigns.allowed ? "text-slate-800" : "text-slate-400")}>
                                Launch and pause campaigns
                            </span>
                            <span className="block text-[11.5px] leading-relaxed text-slate-500">
                                {info.launch_campaigns.allowed
                                    ? "Lets it start and pause campaigns and send email from your mailboxes, which reaches real people. Leave this off to keep sending in your hands. You can withdraw it later."
                                    : "Your role in this workspace cannot launch campaigns, so this app cannot either."}
                            </span>
                        </span>
                    </label>
                )}
                {info.withheld_scopes.length > 0 && (
                    <div className="mt-4">
                        <div className="text-[10px] uppercase tracking-[0.14em] text-slate-400 mb-2">Not included</div>
                        <p className="mb-1.5 text-[11.5px] leading-relaxed text-slate-500">
                            The app also asked for these, but your role in this workspace does not include them, so it will not get them.
                        </p>
                        <ul className="space-y-1.5">
                            {info.withheld_scopes.map((s) => (
                                <li key={s} className="flex items-start gap-2 text-[12.5px] text-slate-400">
                                    <MinusIcon className="mt-0.5 h-3.5 w-3.5 shrink-0" />
                                    <span className="capitalize">{s.replace(/_/g, " ")}</span>
                                </li>
                            ))}
                        </ul>
                    </div>
                )}
            </div>

            {nothingToGrant && !missingPermissions && (
                <p className="px-6 pb-1 text-[12px] text-slate-500">There are no permissions to authorize without launch access.</p>
            )}
            {missingPermissions && (
                <p role="alert" className="px-6 pb-3 text-[12.5px] text-amber-800">{info.name} needs all the listed permissions. Choose another workspace or ask a workspace admin to connect it.</p>
            )}
            <div className="flex items-center gap-2 border-t border-slate-100 px-6 py-4">
                <button
                    onClick={deny}
                    disabled={submitting}
                    className="h-9 flex-1 rounded-lg border border-slate-200 text-[13px] font-medium text-slate-600 hover:bg-slate-50 disabled:opacity-60"
                >
                    Deny
                </button>
                <button
                    onClick={approve}
                    disabled={submitting || nothingToGrant || missingPermissions}
                    className="h-9 flex-1 rounded-lg bg-sky-600 text-[13px] font-medium text-white hover:bg-sky-700 disabled:opacity-60"
                >
                    {submitting ? "Authorizing…" : "Authorize"}
                </button>
            </div>
            <p className="px-6 pb-5 text-center text-[11px] text-slate-400 leading-relaxed">
                Authorizing sends access to <span className="font-medium text-slate-600">{redirectDestination(info.redirect_uri)}</span>. Only
                authorize apps you trust.
            </p>
        </div>
    );
}
