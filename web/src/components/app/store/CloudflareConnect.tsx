// The workspace's Cloudflare accounts: pick one, or connect one by signing in or with a scoped API token.
// Warmbly then writes a connected domain's records there itself, so nothing is added by hand.
import React from "react";
import { CheckIcon, ExternalLinkIcon, KeyRoundIcon, Loader2Icon, PlusIcon } from "lucide-react";
import { FieldError, TextInput } from "@/components/ui/field";
import { useSearchParams } from "@/hooks/useSearchParams";
import { useCloudflareAccounts, useConnectCloudflareAccount, useStartCloudflareSignIn } from "@/lib/api/hooks/app/store/useStore";
import type { AppError } from "@/lib/api/client/normalizeError";
import type { CloudflareAccount } from "@/lib/api/models/app/store/Store";
import { storeErrorCode, storeErrorMessage } from "@/lib/buy/errors";
import { cn } from "@/lib/utils";
import { PressButton } from "./Press";

const TOKENS_URL = "https://dash.cloudflare.com/profile/api-tokens";

const SIGN_IN_ERRORS: Record<string, string> = {
    access_denied: "Cloudflare access was not granted. Try again, or connect with an API token.",
    authorization_failed: "Cloudflare did not finish the sign-in. Try again, or connect with an API token.",
    unavailable: "Signing in with Cloudflare is not available right now. Connect with an API token instead.",
};

export default function CloudflareConnect({
    domain,
    value,
    onChange,
    returnTo,
}: {
    domain: string;
    value: string | null;
    onChange: (id: string | null) => void;
    /** Where Cloudflare's sign-in comes back to; omit to offer API tokens only. */
    returnTo?: string;
}) {
    const accounts = useCloudflareAccounts();
    const [params, setParams] = useSearchParams();
    const [adding, setAdding] = React.useState(false);
    const [returnError, setReturnError] = React.useState<string | null>(null);
    const [pickNewest, setPickNewest] = React.useState(false);
    const usable = (accounts.data?.data ?? []).filter((a) => a.status === "active");

    // Back from Cloudflare's sign-in: pick the account it added, or say why it did not.
    React.useEffect(() => {
        const ok = params.get("dns_connection");
        const failed = params.get("dns_connection_error");
        if (!ok && !failed) return;
        if (failed) setReturnError(SIGN_IN_ERRORS[failed] ?? SIGN_IN_ERRORS.authorization_failed);
        if (ok) {
            setPickNewest(true);
            void accounts.refetch();
        }
        setParams(
            (prev) => {
                const next = new URLSearchParams(prev);
                next.delete("dns_connection");
                next.delete("dns_connection_error");
                return next;
            },
            { replace: true },
        );
    }, [params, setParams, accounts]);

    React.useEffect(() => {
        if (accounts.isLoading) return;
        if (pickNewest && usable.length > 0) {
            const newest = [...usable].sort((a, b) => new Date(b.created_at).getTime() - new Date(a.created_at).getTime())[0];
            onChange(newest.id);
            setPickNewest(false);
            setAdding(false);
            return;
        }
        if (value && !usable.some((a) => a.id === value)) onChange(null);
        else if (!value && usable.length > 0 && !adding) onChange(usable[0].id);
    }, [accounts.isLoading, usable, value, onChange, pickNewest, adding]);

    if (accounts.isLoading) {
        return (
            <div className="space-y-1.5" aria-busy="true">
                <div className="h-9 rounded skeleton-shimmer" />
            </div>
        );
    }

    const showForm = adding || usable.length === 0;
    return (
        <div className="space-y-2.5">
            {returnError && <p className="text-[11.5px] text-amber-800">{returnError}</p>}
            {usable.length > 0 && (
                <div role="radiogroup" aria-label="Cloudflare account" className="rounded-md border border-slate-200 divide-y divide-slate-100 bg-white">
                    {usable.map((a) => (
                        <AccountRow
                            key={a.id}
                            a={a}
                            on={value === a.id && !adding}
                            onPick={() => {
                                setAdding(false);
                                onChange(a.id);
                            }}
                        />
                    ))}
                    {!adding && (
                        <button
                            type="button"
                            onClick={() => {
                                setAdding(true);
                                onChange(null);
                            }}
                            className="w-full px-2.5 h-8 flex items-center gap-1.5 text-[11.5px] text-slate-500 hover:text-slate-900 transition-colors"
                        >
                            <PlusIcon className="w-3 h-3" /> Connect another Cloudflare account
                        </button>
                    )}
                </div>
            )}
            {showForm && (
                <ConnectForm
                    domain={domain}
                    returnTo={returnTo}
                    onConnected={(a) => {
                        setAdding(false);
                        onChange(a.id);
                    }}
                    onCancel={usable.length > 0 ? () => setAdding(false) : undefined}
                />
            )}
        </div>
    );
}

function AccountRow({ a, on, onPick }: { a: CloudflareAccount; on: boolean; onPick: () => void }) {
    return (
        <button
            type="button"
            role="radio"
            aria-checked={on}
            onClick={onPick}
            className="w-full px-2.5 h-9 flex items-center gap-2 text-left hover:bg-slate-50/70 transition-colors"
        >
            <span
                className={cn(
                    "size-4 rounded-full border inline-flex items-center justify-center shrink-0 transition-colors",
                    on ? "border-sky-600 bg-sky-600" : "border-slate-300 bg-white",
                )}
            >
                {on && <span className="size-1.5 rounded-full bg-white" />}
            </span>
            <span className="min-w-0 flex-1 text-[12px] text-slate-900 truncate">{a.account_name || "Cloudflare account"}</span>
            <span className="text-[10.5px] text-slate-400 shrink-0">{a.kind === "oauth" ? "Signed in" : "API token"}</span>
        </button>
    );
}

function ConnectForm({
    domain,
    returnTo,
    onConnected,
    onCancel,
}: {
    domain: string;
    returnTo?: string;
    onConnected: (a: CloudflareAccount) => void;
    onCancel?: () => void;
}) {
    const connect = useConnectCloudflareAccount();
    const signIn = useStartCloudflareSignIn();
    const [token, setToken] = React.useState("");
    const [error, setError] = React.useState<string | null>(null);
    const [signInOff, setSignInOff] = React.useState(false);
    // A token check that finishes after the form closed (another account was picked) must not take the selection.
    const alive = React.useRef(true);
    React.useEffect(() => {
        alive.current = true;
        return () => {
            alive.current = false;
        };
    }, []);

    const submit = async () => {
        const t = token.trim();
        if (!t || connect.isPending) return;
        setError(null);
        try {
            const a = await connect.mutateAsync(t);
            if (!alive.current) return;
            setToken("");
            onConnected(a);
        } catch (e) {
            if (alive.current) setError(storeErrorMessage(e as AppError));
        }
    };

    const startSignIn = async () => {
        if (!returnTo || signIn.isPending) return;
        setError(null);
        try {
            const s = await signIn.mutateAsync(returnTo);
            window.location.assign(s.authorize_url);
        } catch (e) {
            if (storeErrorCode(e) === "cloudflare_sign_in_unavailable") setSignInOff(true);
            else setError(storeErrorMessage(e as AppError));
        }
    };

    return (
        <div className="rounded-md border border-slate-200 bg-white p-3 space-y-3">
            {returnTo && !signInOff && (
                <div className="flex flex-wrap items-center gap-2">
                    <PressButton onClick={() => void startSignIn()} disabled={signIn.isPending}>
                        {signIn.isPending ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <ExternalLinkIcon className="w-3 h-3" />} Sign in with Cloudflare
                    </PressButton>
                    <span className="text-[11px] text-slate-400">or paste an API token below</span>
                </div>
            )}
            <ol className="space-y-1.5 text-[11.5px] text-slate-600 leading-relaxed list-decimal pl-4">
                <li>
                    Open{" "}
                    <a href={TOKENS_URL} target="_blank" rel="noreferrer" className="text-sky-700 hover:underline">
                        API tokens in Cloudflare
                    </a>{" "}
                    and choose <span className="font-medium text-slate-800">Create Token</span>.
                </li>
                <li>
                    Use the <span className="font-medium text-slate-800">Edit zone DNS</span> template. Under Zone Resources, pick{" "}
                    <span className="font-mono text-slate-800">{domain || "your domain"}</span> or All zones.
                </li>
                <li>Create the token, copy it, and paste it here. Warmbly only uses it to add and update this domain's records.</li>
            </ol>
            <div>
                <label htmlFor="cf-token" className="text-[10px] uppercase tracking-[0.14em] text-slate-400 font-medium">
                    API token
                </label>
                <div className="mt-1.5 flex flex-wrap gap-2">
                    <TextInput
                        id="cf-token"
                        type="password"
                        value={token}
                        onChange={(v) => {
                            setToken(v);
                            setError(null);
                        }}
                        onKeyDown={(e) => {
                            if (e.key === "Enter") void submit();
                        }}
                        autoComplete="off"
                        invalid={!!error}
                        className="h-8 flex-1 min-w-[12rem]"
                    />
                    <PressButton onClick={() => void submit()} disabled={!token.trim() || connect.isPending} className="h-8 px-3">
                        {connect.isPending ? <Loader2Icon className="w-3.5 h-3.5 animate-spin" /> : <KeyRoundIcon className="w-3.5 h-3.5" />}
                        {connect.isPending ? "Checking…" : "Connect"}
                    </PressButton>
                </div>
                <FieldError message={error} />
            </div>
            {onCancel && (
                <button
                    type="button"
                    onClick={onCancel}
                    className="inline-flex items-center gap-1 text-[11.5px] text-slate-500 hover:text-slate-900 transition-colors"
                >
                    <CheckIcon className="w-3 h-3" /> Use a connected account instead
                </button>
            )}
        </div>
    );
}
