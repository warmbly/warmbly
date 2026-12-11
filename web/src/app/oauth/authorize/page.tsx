// OAuth 2.1 consent screen. The third-party app redirects the user's browser
// here with the standard authorize params; we validate them via the API, show
// the app + the scopes the member's role lets it have, and on approval (after a
// recent sign-in) mint a code and bounce the browser back to the app's redirect URI.

"use client";

import { DashboardImage } from "@/components/ui/dashboard-image";
import React from "react";
import { useSearchParams } from "@/hooks/useSearchParams";
import { ExternalLinkIcon, ShieldAlertIcon, ShieldCheckIcon } from "lucide-react";
import { Checkbox } from "@/components/ui/checkbox";
import { cn } from "@/lib/utils";
import { groupScopes } from "@/lib/oauthScopes";

import getAuthorizeDetails from "@/lib/api/client/app/oauth/getAuthorizeDetails";
import authorizeConsent from "@/lib/api/client/app/oauth/authorizeConsent";
import type { OAuthConsentInfo } from "@/lib/api/models/app/oauth/OAuthApp";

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

function ScopeAreas({ scopes, muted = false }: { scopes: string[]; muted?: boolean }) {
    const areas = groupScopes(scopes);
    return (
        <ul className="divide-y divide-slate-100 rounded-lg border border-slate-200">
            {areas.map((a) => (
                <li key={a.key} className="flex items-start gap-2.5 px-3 py-2">
                    <span
                        className={cn(
                            "mt-px flex h-6 w-6 shrink-0 items-center justify-center rounded-md",
                            muted ? "bg-slate-50 text-slate-300" : "bg-sky-50 text-sky-600",
                        )}
                    >
                        <a.icon className="h-3.5 w-3.5" />
                    </span>
                    <div className="min-w-0 flex-1">
                        <div className={cn("text-[12.5px] font-medium leading-6", muted ? "text-slate-400" : "text-slate-800")}>{a.title}</div>
                        <div className="flex flex-wrap gap-1 pb-0.5">
                            {a.abilities.map((ab) => (
                                <span
                                    key={ab.label}
                                    className={cn(
                                        "rounded px-1.5 py-0.5 text-[11px] leading-none",
                                        muted
                                            ? "bg-slate-50 text-slate-400"
                                            : ab.sensitive
                                              ? "bg-amber-50 text-amber-700 ring-1 ring-amber-200"
                                              : "bg-slate-100 text-slate-600",
                                    )}
                                >
                                    {ab.label}
                                </span>
                            ))}
                        </div>
                    </div>
                </li>
            ))}
        </ul>
    );
}

export default function OAuthConsentPage() {
    const [sp] = useSearchParams();
    const params = React.useMemo(() => Object.fromEntries(sp.entries()), [sp]);
    const [info, setInfo] = React.useState<OAuthConsentInfo | null>(null);
    const [error, setError] = React.useState<string | null>(null);
    const [loading, setLoading] = React.useState(true);
    const [submitting, setSubmitting] = React.useState(false);
    // Launching sends real mail: unticked for a self-registered agent, ticked when a registered app asked for it.
    const [launch, setLaunch] = React.useState(false);

    React.useEffect(() => {
        let cancelled = false;
        getAuthorizeDetails(params)
            .then((i) => {
                if (!cancelled) {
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
    }, [params]);

    const launchDeclined = !!info?.launch_campaigns && !(info.launch_campaigns.allowed && launch);
    // An app that asked only to launch gets nothing when launch is declined.
    const nothingToGrant = launchDeclined && (info?.scopes.length ?? 0) === 0;

    const approve = async () => {
        if (!info) return;
        setSubmitting(true);
        try {
            const { redirect_url } = await authorizeConsent({
                response_type: params.response_type ?? "code",
                client_id: params.client_id ?? "",
                redirect_uri: params.redirect_uri ?? "",
                // Declining launch names the other scopes outright, so a server that predates the option cannot grant it.
                scope: launchDeclined ? info.scopes.join(" ") : (params.scope ?? ""),
                state: params.state ?? "",
                code_challenge: params.code_challenge ?? "",
                code_challenge_method: params.code_challenge_method ?? "",
                ...(info.launch_campaigns ? { launch_campaigns: info.launch_campaigns.allowed && launch } : {}),
            });
            if (!isSafeRedirect(redirect_url)) {
                setError("This app's redirect URL is not allowed.");
                setSubmitting(false);
                return;
            }
            window.location.href = redirect_url;
        } catch (e) {
            setError(errText(e, "Could not complete authorization."));
            setSubmitting(false);
        }
    };

    const deny = () => {
        if (info?.redirect_uri && isSafeRedirect(info.redirect_uri)) {
            const u = new URL(info.redirect_uri);
            u.searchParams.set("error", "access_denied");
            if (info.state) u.searchParams.set("state", info.state);
            window.location.href = u.toString();
        } else {
            window.history.back();
        }
    };

    const card = "w-full max-w-md rounded-2xl bg-white shadow-xl ring-1 ring-slate-200 overflow-hidden";

    if (loading) {
        return (
            <div className={card}>
                <div className="p-8 text-center text-[13px] text-slate-400">Checking the request…</div>
            </div>
        );
    }

    if (error || !info) {
        return (
            <div className={card}>
                <div className="p-6 text-center">
                    <div className="mx-auto mb-3 flex h-10 w-10 items-center justify-center rounded-full bg-rose-50 text-rose-600">
                        <ShieldCheckIcon className="h-5 w-5" />
                    </div>
                    <p className="text-[14px] font-semibold text-slate-800">This request can't be completed</p>
                    <p className="mt-1 text-[12.5px] text-slate-500">{error ?? "Invalid authorization request."}</p>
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
                <div className="flex items-center gap-1.5">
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
                    wants to access the <span className="font-medium text-slate-700">{info.organization_name}</span> workspace
                </p>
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
                <ScopeAreas scopes={info.scopes} />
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
                        <p className="mb-2 text-[11.5px] leading-relaxed text-slate-500">
                            The app also asked for these, but your role in this workspace does not include them, so it will not get them.
                        </p>
                        <ScopeAreas scopes={info.withheld_scopes} muted />
                    </div>
                )}
            </div>

            {nothingToGrant && (
                <p className="px-6 pb-1 text-[12px] text-slate-500">This app asked only to launch campaigns, so there is nothing to authorize without it.</p>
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
                    disabled={submitting || nothingToGrant}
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
