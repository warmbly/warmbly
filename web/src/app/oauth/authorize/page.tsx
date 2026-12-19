// OAuth 2.1 consent screen. The third-party app redirects the user's browser
// here with the standard authorize params; we validate them via the API, show
// the app + the scopes the member's role lets it have, and on approval (after a
// recent sign-in) mint a code and bounce the browser back to the app's redirect URI.

"use client";

import React from "react";
import { useSearchParams } from "@/hooks/useSearchParams";
import { Building2Icon, LoaderCircleIcon, ShieldAlertIcon } from "lucide-react";
import { SelectMenu } from "@/components/ui/select-menu";
import useOrganizations from "@/lib/api/hooks/app/organizations/useOrganizations";
import useSwitchOrganization from "@/lib/api/hooks/app/organizations/useSwitchOrganization";
import { useAppStore } from "@/stores";

import getAuthorizeDetails from "@/lib/api/client/app/oauth/getAuthorizeDetails";
import authorizeConsent from "@/lib/api/client/app/oauth/authorizeConsent";
import type { OAuthConsentInfo } from "@/lib/api/models/app/oauth/OAuthApp";

import AppIdentity from "./AppIdentity";
import RequestedAccess from "./RequestedAccess";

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
    const expected = info?.verified && info.client_id === "wmcid_graphkit_workspace" ? params.warmbly_organization_id : undefined;
    const wrongWorkspace = !!expected && info?.organization_id !== expected;

    const approve = async () => {
        if (!info || submitting || nothingToGrant || missingPermissions || wrongWorkspace) return;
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

    const statusCard = "w-full min-w-0 max-w-md rounded-2xl border border-slate-200 bg-white p-7 text-center shadow-sm [overflow-wrap:anywhere]";

    if (loading || onlyWorkspace || (needsWorkspace && organizations.isPending)) {
        return (
            <div className={statusCard} role="status">
                <LoaderCircleIcon aria-hidden className="mx-auto mb-3 size-5 text-slate-500 motion-safe:animate-spin" />
                <p className="text-sm text-slate-600">Checking the request…</p>
            </div>
        );
    }

    const selected = info?.organization_id ?? review.workspace;
    const picker = workspaces.length > 1 || (!info && workspaces.length > 0) ? (
        <div className="w-full text-left">
            <p className="mb-1.5 text-[12px] font-medium">Warmbly workspace</p>
            <SelectMenu
                fullWidth
                aria-label="Warmbly workspace"
                placeholder={info?.organization_name ?? "Choose a workspace"}
                value={selected}
                options={workspaces.map((org) => ({ value: org.id, label: org.name }))}
                onChange={(id) => void selectWorkspace(id)}
                disabled={submitting || switchOrg.isPending}
                className="min-h-10 h-auto py-2 text-[13px] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-sky-600 [&>span]:whitespace-normal"
            />
        </div>
    ) : null;

    if (error || !info) {
        const canChoose = needsWorkspace && workspaces.length > 0;
        const StatusIcon = canChoose ? Building2Icon : ShieldAlertIcon;
        return (
            <div className={statusCard}>
                <StatusIcon aria-hidden className="mx-auto mb-3 size-6 text-slate-600" />
                <h1 className="text-lg font-semibold tracking-tight">{canChoose ? "Choose where to connect" : "This request can’t be completed"}</h1>
                {!canChoose && <p role="alert" className="mt-2 text-sm text-slate-600">{error ?? "Invalid authorization request."}</p>}
                {picker && <div className="mt-5">{picker}</div>}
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
                        className="mt-5 min-h-10 rounded-lg border border-slate-300 px-4 text-sm font-medium hover:bg-slate-50"
                    >
                        Review again
                    </button>
                )}
            </div>
        );
    }

    const graphKit = info.verified && !info.self_registered && (info.client_id === "wmcid_graphkit" || info.client_id === "wmcid_graphkit_mailboxes" || info.client_id === "wmcid_graphkit_workspace");

    return (
        <article className="grid w-full min-w-0 max-w-[464px] overflow-clip rounded-[18px] border border-slate-900/10 bg-white shadow-[0_12px_32px_-10px_rgba(32,55,72,0.14),0_2px_6px_-2px_rgba(32,55,72,0.06)] [overflow-wrap:anywhere] min-[42rem]:max-w-[858px] min-[42rem]:grid-cols-[39%_minmax(0,1fr)] dark:border-slate-300 dark:bg-[#1a1e25]">
            <AppIdentity info={info} graphKit={graphKit} picker={picker} />
            <div className="flex min-w-0 flex-col px-5 pt-4 pb-6 sm:px-7 sm:py-7 md:px-9 md:py-[34px]">
                {!info.verified && (
                    <div className="mb-4 flex gap-2.5 rounded-lg border border-amber-200 bg-amber-50 p-3 text-[13px] leading-normal text-amber-800">
                        <ShieldAlertIcon aria-hidden className="mt-0.5 size-4 shrink-0" />
                        <div>
                            <p className="mb-1 font-semibold text-amber-900">Not affiliated with Warmbly</p>
                            <p>
                                {info.self_registered
                                    ? "This app registered itself and chose its own name, so Warmbly cannot say who made it."
                                    : "Someone outside Warmbly made this app, and Warmbly has not reviewed it."}{" "}
                                Approve only if you started this connection yourself.
                            </p>
                        </div>
                    </div>
                )}

                {wrongWorkspace && (
                    <div className="mb-4 grid gap-2 rounded-lg border border-amber-200 bg-amber-50 p-3 text-[13px] text-amber-900" role="alert">
                        {workspaces.some((org) => org.id === expected) ? (
                            <>
                                <p>This link is for another Warmbly workspace.</p>
                                <button type="button" className="min-h-9 rounded-md border border-amber-300 px-3 text-left font-semibold hover:bg-amber-100" onClick={() => void selectWorkspace(expected)} disabled={submitting}>
                                    Switch to {workspaces.find((org) => org.id === expected)?.name}
                                </button>
                            </>
                        ) : "Sign in with access to the Warmbly workspace where you started this connection."}
                    </div>
                )}
                <RequestedAccess info={info} graphKit={graphKit} launch={grantLaunch} onLaunchChange={setLaunch} submitting={submitting} />

                {nothingToGrant && !missingPermissions && (
                    <p role="status" className="mt-4 text-[13px] text-slate-600">There are no permissions to authorize without launch access.</p>
                )}
                {missingPermissions && (
                    <p role="alert" className="mt-4 text-[13px] text-amber-800">{info.client_id === "wmcid_graphkit_workspace"
                        ? "Choose an unrestricted workspace administrator who can manage billing and the listed services, or connect campaigns only in GraphKit."
                        : <><bdi>{info.name}</bdi> needs all the listed permissions. Choose another workspace or ask a workspace admin to connect it.</>}</p>
                )}
                <footer className="mt-auto pt-6">
                    <div className="flex gap-2.5 text-sm font-semibold">
                        <button
                            type="button"
                            onClick={deny}
                            disabled={submitting}
                            className="min-h-11 flex-1 rounded-[9px] border border-slate-300 px-3 py-2 text-slate-800 shadow-xs hover:bg-slate-50 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-sky-600 disabled:opacity-60"
                        >
                            Deny
                        </button>
                        <button
                            type="button"
                            onClick={approve}
                            disabled={submitting || nothingToGrant || missingPermissions || wrongWorkspace}
                            className="min-h-11 flex-[1.3] rounded-[9px] bg-[#123d47] px-3 py-2 text-white shadow-xs enabled:hover:bg-[#0b3038] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-sky-600 disabled:cursor-not-allowed disabled:opacity-60 dark:bg-[#afdad5] dark:text-[#10363a] dark:enabled:hover:bg-[#c7e9e5]"
                        >
                            {submitting ? "Authorizing…" : "Authorize"}
                        </button>
                    </div>
                    <p className="mt-3.5 text-center text-[12.5px] text-balance text-slate-500">
                        You’ll return to <bdi className="font-medium text-slate-700">{redirectDestination(info.redirect_uri)}</bdi> after approval.
                    </p>
                </footer>
            </div>
        </article>
    );
}
