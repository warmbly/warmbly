// Integrations tab of Setup and health: the GraphKit connection behind the domain and mailbox store.

import { useEffect, useRef, useState, type FormEvent } from "react";
import { useSearchParams } from "react-router-dom";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";
import { AlertTriangle, Check, ChevronDown, ChevronRight, Copy, FlaskConical, Info, Link2, Save, Unplug } from "lucide-react";
import { useConfirm } from "@/components/ConfirmDialog";
import { ErrorState } from "@/components/ErrorState";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Callout, Panel, StatusBadge } from "@/components/ui/kit";
import { Skeleton } from "@/components/ui/skeleton";
import { INSTANCE_HEALTH_KEY } from "@/hooks/useInstanceHealth";
import { APIError, ReauthCancelledError } from "@/lib/api/client";
import {
    completeStoreConnect,
    deleteStoreConnection,
    getStoreConnection,
    saveStoreConnection,
    startStoreConnect,
    STORE_CONNECTION_KEY,
    testStoreConnection,
    type StoreConnection,
    type StoreConnectionInput,
    type StoreConnectionTest,
    type StoreWebhookRegistration,
} from "@/lib/api/client/admin/store";
import { MODE_TONE } from "../store/format";

export function IntegrationsTab() {
    return (
        <div className="mt-4 space-y-4">
            <StoreConnectionCard />
        </div>
    );
}

const ERROR_TEXT: Record<string, string> = {
    store_configured_by_environment: "GRAPHKIT_* environment variables configure the store, so it cannot be changed here.",
    store_sealing_unavailable: "Set CREDENTIALS_ENCRYPTION_KEY before saving a GraphKit API key here.",
    graphkit_url_invalid: "The API URL is not a valid GraphKit URL.",
    graphkit_key_required: "Enter an API key. None is stored yet.",
    graphkit_key_reentry_required: "Enter the API key again to use a different API URL.",
    graphkit_key_rejected: "GraphKit rejected this API key.",
    graphkit_unreachable: "GraphKit could not be reached at this URL.",
    graphkit_return_url_invalid: "This admin panel's address cannot be used as the return address for GraphKit.",
    graphkit_connect_not_found: "This connection was started by another admin or on another instance. Connect again.",
    graphkit_connect_closed: "This connection expired or was already used. Connect again.",
    graphkit_connect_not_approved: "GraphKit has not approved this connection yet. Connect again.",
    graphkit_connect_rejected: "GraphKit did not accept the approval. Connect again.",
};

// GraphKit's return to the Integrations page: ?graphkit_connect=pcs_…&status=approved&code=…
const RETURN_PARAMS = ["graphkit_connect", "status", "code"] as const;

type Outcome =
    | { kind: "saved"; conn: StoreConnection; connected: boolean }
    | { kind: "cancelled" }
    | { kind: "error"; message: string };

function errorText(e: unknown): string {
    if (e instanceof APIError && e.code && ERROR_TEXT[e.code]) return ERROR_TEXT[e.code];
    return e instanceof Error && e.message ? e.message : "The request failed";
}

function trimSlash(u: string): string {
    return u.replace(/\/+$/, "");
}

function money(micros: number, currency: string): string {
    try {
        return new Intl.NumberFormat("en-US", { style: "currency", currency: currency || "USD" }).format(micros / 1_000_000);
    } catch {
        return `${(micros / 1_000_000).toFixed(2)} ${currency}`;
    }
}

const MODE_LABEL: Record<StoreConnection["mode"], string> = {
    live: "Live",
    sandbox: "Sandbox",
    simulator: "Simulator",
    off: "Off",
};

export function StoreConnectionCard() {
    const q = useQuery({ queryKey: STORE_CONNECTION_KEY, queryFn: getStoreConnection, retry: false });
    const qc = useQueryClient();
    const [params, setParams] = useSearchParams();
    const [outcome, setOutcome] = useState<Outcome | null>(null);
    const finishing = useRef(false);

    async function refresh(next: StoreConnection) {
        qc.setQueryData(STORE_CONNECTION_KEY, next);
        await Promise.all([
            qc.invalidateQueries({ queryKey: ["admin", "store"] }),
            qc.invalidateQueries({ queryKey: INSTANCE_HEALTH_KEY }),
        ]);
    }

    const completeMut = useMutation({
        mutationFn: completeStoreConnect,
        onSuccess: async (next) => {
            setOutcome({ kind: "saved", conn: next, connected: true });
            await refresh(next);
        },
        onError: (e) => {
            setOutcome(
                e instanceof ReauthCancelledError
                    ? { kind: "error", message: "Confirm your sign-in to finish connecting GraphKit. Connect again." }
                    : { kind: "error", message: errorText(e) },
            );
        },
    });

    // The approval code works once, so the return is read once and taken off the address.
    const session = params.get("graphkit_connect");
    const status = params.get("status");
    const code = params.get("code");
    useEffect(() => {
        if (!session || finishing.current) return;
        finishing.current = true;
        setParams(
            (prev) => {
                const p = new URLSearchParams(prev);
                for (const k of RETURN_PARAMS) p.delete(k);
                return p;
            },
            { replace: true },
        );
        if (status === "approved" && code) completeMut.mutate({ connect_session: session, code });
        else if (status === "cancelled") setOutcome({ kind: "cancelled" });
        else setOutcome({ kind: "error", message: "The connection expired before it was approved. Connect again." });
    }, [session, status, code, setParams, completeMut]);

    return (
        <Panel
            title="Domains and mailboxes (GraphKit)"
            description="Domains, mailboxes and social accounts are bought through a GraphKit organization and paid from its prepaid balance."
            actions={q.data && <StatusBadge tone={MODE_TONE[q.data.mode] ?? "neutral"} dot>{MODE_LABEL[q.data.mode] ?? q.data.mode}</StatusBadge>}
        >
            {completeMut.isPending && (
                <Callout tone="info" icon={Link2} title="Finishing the GraphKit connection" className="mb-4">
                    Saving the API key GraphKit issued and registering the webhook.
                </Callout>
            )}
            {outcome && <OutcomeCallout outcome={outcome} />}
            {q.isLoading ? (
                <div className="space-y-3">
                    <Skeleton className="h-8 w-full" />
                    <Skeleton className="h-8 w-full" />
                    <Skeleton className="h-8 w-2/3" />
                </div>
            ) : q.isError || !q.data ? (
                <ErrorState error={q.error} title="Couldn’t load the GraphKit connection" onRetry={() => void q.refetch()} />
            ) : (
                // Remount on every server change so the form starts from what is stored.
                <ConnectionForm
                    key={`${q.data.source}:${q.data.updated_at ?? ""}`}
                    conn={q.data}
                    busy={completeMut.isPending}
                    refresh={refresh}
                    onSaved={(next) => setOutcome({ kind: "saved", conn: next, connected: false })}
                    onCleared={() => setOutcome(null)}
                />
            )}
        </Panel>
    );
}

function SecretStatus({ set }: { set: boolean }) {
    return <StatusBadge tone={set ? "success" : "neutral"}>{set ? "Set" : "Not set"}</StatusBadge>;
}

function OutcomeCallout({ outcome }: { outcome: Outcome }) {
    if (outcome.kind === "cancelled") {
        return (
            <Callout tone="neutral" icon={Info} title="Connection cancelled" className="mb-4">
                GraphKit was not connected and nothing was changed.
            </Callout>
        );
    }
    if (outcome.kind === "error") {
        return (
            <Callout tone="danger" icon={AlertTriangle} title="GraphKit was not connected" className="mb-4">
                {outcome.message}
            </Callout>
        );
    }
    const { conn, connected } = outcome;
    const key = conn.mode === "live" ? "a live key" : "a test key";
    return (
        <Callout tone="success" icon={Check} title={connected ? "GraphKit connected" : "GraphKit API key saved"} className="mb-4">
            {connected && (
                <>
                    {conn.organization ? <>Connected to the GraphKit organization {conn.organization} with {key}. </> : <>Connected with {key}. </>}
                    The store is on.{" "}
                </>
            )}
            {conn.webhook && <WebhookText hook={conn.webhook} />}
        </Callout>
    );
}

function WebhookText({ hook }: { hook: StoreWebhookRegistration }) {
    switch (hook.status) {
        case "registered":
            return <>GraphKit sends webhooks to {hook.url}.</>;
        case "manual":
            return <>The webhook secret you entered is used; nothing was registered with GraphKit.</>;
        case "registered_elsewhere":
            return (
                <>
                    Your GraphKit organization already sends webhooks to {hook.existing_url}, so it was left unchanged. Updates arrive by
                    polling every minute.
                </>
            );
        case "no_public_url":
            return (
                <>
                    No webhook was registered because the backend has no public https address (BACKEND_PUBLIC_URL or API_PUBLIC_URL).
                    Updates arrive by polling every minute.
                </>
            );
        default:
            return <>GraphKit did not register the webhook. Updates arrive by polling every minute; save again to retry.</>;
    }
}

function ConnectionForm({
    conn,
    busy: finishing,
    refresh,
    onSaved,
    onCleared,
}: {
    conn: StoreConnection;
    busy: boolean;
    refresh: (next: StoreConnection) => Promise<void>;
    onSaved: (next: StoreConnection) => void;
    onCleared: () => void;
}) {
    const confirm = useConfirm();
    const fromEnv = conn.source === "environment";
    const [apiUrl, setApiUrl] = useState(conn.api_url);
    const [apiKey, setApiKey] = useState("");
    const [secret, setSecret] = useState("");
    const [result, setResult] = useState<{ ok: StoreConnectionTest } | { error: string } | null>(null);
    const [sandbox, setSandbox] = useState(false);
    const connected = conn.source !== "none";
    const [manual, setManual] = useState(connected);

    const input = (): StoreConnectionInput => ({
        api_url: apiUrl.trim() || conn.default_api_url,
        api_key: apiKey.trim() || undefined,
        webhook_secret: secret.trim() || undefined,
    });

    const testMut = useMutation({
        mutationFn: testStoreConnection,
        onSuccess: (ok) => setResult({ ok }),
        onError: (e) => {
            if (!(e instanceof ReauthCancelledError)) setResult({ error: errorText(e) });
        },
    });
    const saveMut = useMutation({
        mutationFn: saveStoreConnection,
        onSuccess: async (next) => {
            toast.success("GraphKit API key saved");
            onSaved(next);
            await refresh(next);
        },
        onError: (e) => {
            if (!(e instanceof ReauthCancelledError)) toast.error(errorText(e));
        },
    });
    const deleteMut = useMutation({
        mutationFn: deleteStoreConnection,
        onSuccess: async (next) => {
            toast.success("GraphKit disconnected");
            onCleared();
            await refresh(next);
        },
        onError: (e) => {
            if (!(e instanceof ReauthCancelledError)) toast.error(errorText(e));
        },
    });

    const connectMut = useMutation({
        mutationFn: startStoreConnect,
        onSuccess: (out) => window.location.assign(out.url),
        onError: (e) => {
            if (!(e instanceof ReauthCancelledError)) toast.error(errorText(e));
        },
    });

    function connect() {
        const back = new URL(window.location.href);
        back.search = "";
        back.hash = "";
        back.searchParams.set("tab", "integrations");
        connectMut.mutate({
            return_url: back.toString(),
            mode: sandbox ? "test" : "live",
            api_url: apiUrl.trim() || undefined,
        });
    }

    const busy = testMut.isPending || saveMut.isPending || deleteMut.isPending || connectMut.isPending || finishing;
    // The stored key is only sent to the URL it was saved with.
    const urlChanged = conn.api_key_set && trimSlash(apiUrl.trim() || conn.default_api_url) !== trimSlash(conn.api_url);
    const keyMissing = (!conn.api_key_set || urlChanged) && !apiKey.trim();
    const saveBlocked = !conn.sealing_available
        ? "Set CREDENTIALS_ENCRYPTION_KEY to save a GraphKit API key here."
        : keyMissing
            ? urlChanged
                ? "Enter the API key again to use a different API URL."
                : "Enter an API key to save. None is stored yet."
            : null;

    function edit(set: (v: string) => void) {
        return (v: string) => {
            set(v);
            setResult(null);
        };
    }

    function onSubmit(e: FormEvent) {
        e.preventDefault();
        if (fromEnv || saveBlocked || busy) return;
        saveMut.mutate(input());
    }

    async function disconnect() {
        const ok = await confirm({
            title: "Disconnect GraphKit?",
            description:
                "The store stops now. New purchases, renewals, monthly billing and Google mailbox connections pause until an API key is added again. The stored API key and webhook secret are deleted.",
            confirmLabel: "Disconnect",
            destructive: true,
        });
        if (ok) deleteMut.mutate();
    }

    const pending = conn.purchases_without_connection;

    return (
        <form className="space-y-4" onSubmit={onSubmit}>
            {pending && (
                <Callout tone="danger" icon={AlertTriangle} title="Store purchases have no GraphKit API key">
                    {pending.mailboxes} {pending.mailboxes === 1 ? "mailbox" : "mailboxes"} and {pending.domains}{" "}
                    {pending.domains === 1 ? "domain" : "domains"} were bought here. Renewals, monthly billing and Google
                    mailbox connections are paused until GraphKit is configured.
                </Callout>
            )}

            {fromEnv ? (
                <div className="flex flex-wrap items-center gap-2 text-[12.5px] text-muted-foreground">
                    <StatusBadge tone="info">Configured by the environment</StatusBadge>
                    <span>GRAPHKIT_* environment variables win over these settings.</span>
                </div>
            ) : (
                !conn.sealing_available && (
                    <Callout tone="warning" icon={AlertTriangle} title="Encryption key required">
                        CREDENTIALS_ENCRYPTION_KEY must be set before GraphKit can be saved here, because the API key and
                        webhook secret are stored encrypted with it.
                    </Callout>
                )
            )}

            {!fromEnv && !connected && (
                <div className="space-y-3">
                    <p className="text-[13px] text-muted-foreground">
                        Sign in to GraphKit, or create a free account, and allow access for an organization you administer. The API key
                        and webhook are set up for you.
                    </p>
                    <div className="flex flex-wrap items-center gap-4">
                        <Button type="button" size="sm" disabled={busy || !conn.sealing_available} onClick={connect}>
                            <Link2 />
                            {connectMut.isPending ? "Opening GraphKit…" : "Connect GraphKit"}
                        </Button>
                        <label className="flex items-center gap-2 text-[12.5px] text-muted-foreground">
                            <Checkbox id="graphkit-sandbox" checked={sandbox} onCheckedChange={(v) => setSandbox(v === true)} disabled={busy} />
                            Sandbox (test key)
                        </label>
                    </div>
                    <button
                        type="button"
                        className="flex items-center gap-1 text-[12.5px] text-muted-foreground hover:text-foreground"
                        aria-expanded={manual}
                        onClick={() => setManual((v) => !v)}
                    >
                        {manual ? <ChevronDown className="size-3.5" /> : <ChevronRight className="size-3.5" />}
                        Paste an API key instead
                    </button>
                </div>
            )}

            {(fromEnv || manual) && (
                <>
                    <div className="grid gap-4 md:grid-cols-3">
                        <div className="space-y-1.5">
                            <Label htmlFor="graphkit-url">API URL</Label>
                            {fromEnv ? (
                                <div className="break-all font-mono text-[12.5px] text-foreground">{conn.api_url}</div>
                            ) : (
                                <Input
                                    id="graphkit-url"
                                    value={apiUrl}
                                    placeholder={conn.default_api_url}
                                    onChange={(e) => edit(setApiUrl)(e.target.value)}
                                    autoComplete="off"
                                    spellCheck={false}
                                />
                            )}
                        </div>
                        <div className="space-y-1.5">
                            <Label htmlFor="graphkit-key">
                                API key <SecretStatus set={conn.api_key_set} />
                            </Label>
                            {!fromEnv && (
                                <Input
                                    id="graphkit-key"
                                    type="password"
                                    value={apiKey}
                                    onChange={(e) => edit(setApiKey)(e.target.value)}
                                    autoComplete="new-password"
                                    placeholder={conn.api_key_set && !urlChanged ? "Leave blank to keep the stored key" : "Required"}
                                />
                            )}
                        </div>
                        <div className="space-y-1.5">
                            <Label htmlFor="graphkit-secret">
                                Webhook secret <SecretStatus set={conn.webhook_secret_set} />
                            </Label>
                            {!fromEnv && (
                                <Input
                                    id="graphkit-secret"
                                    type="password"
                                    value={secret}
                                    onChange={(e) => edit(setSecret)(e.target.value)}
                                    autoComplete="new-password"
                                    placeholder={conn.webhook_secret_set ? "Leave blank to keep the stored secret" : "From GraphKit"}
                                />
                            )}
                        </div>
                    </div>
                    {!fromEnv && (
                        <p className="text-xs text-muted-foreground">
                            Secrets are never shown again once saved. Leave a field blank to keep the stored value.
                        </p>
                    )}

                    <div className="space-y-1.5">
                        <Label htmlFor="graphkit-webhook">Warmbly webhook URL</Label>
                        <div className="flex items-center gap-2">
                            <Input id="graphkit-webhook" value={conn.webhook_url} readOnly className="font-mono text-[12.5px]" onFocus={(e) => e.target.select()} />
                            <CopyButton value={conn.webhook_url} />
                        </div>
                        <p className="text-xs text-muted-foreground">
                            {fromEnv
                                ? "In GraphKit, register this URL as your webhook endpoint and set GRAPHKIT_WEBHOOK_SECRET to the signing secret it gives you."
                                : "Saving registers this URL with GraphKit when the backend has a public https address. To use a secret of your own, register the URL in GraphKit and paste its signing secret above."}
                        </p>
                    </div>

                    {result && <TestResult result={result} />}

                    {!fromEnv && (
                        <div className="flex flex-wrap items-center gap-2 border-t border-border pt-4">
                            <Button type="submit" size="sm" disabled={!!saveBlocked || busy}>
                                <Save />
                                {saveMut.isPending ? "Saving…" : "Save"}
                            </Button>
                            <Button type="button" size="sm" variant="outline" disabled={busy} onClick={() => testMut.mutate(input())}>
                                <FlaskConical />
                                {testMut.isPending ? "Testing…" : "Test connection"}
                            </Button>
                            {conn.source === "settings" && (
                                <Button type="button" size="sm" variant="ghost" className="text-destructive hover:text-destructive" disabled={busy} onClick={() => void disconnect()}>
                                    <Unplug />
                                    Disconnect
                                </Button>
                            )}
                            {saveBlocked && <span className="text-xs text-muted-foreground">{saveBlocked}</span>}
                            {!saveBlocked && conn.updated_at && (
                                <span className="ml-auto text-xs text-muted-foreground">Saved {new Date(conn.updated_at).toLocaleString()}</span>
                            )}
                        </div>
                    )}
                </>
            )}
        </form>
    );
}

function TestResult({ result }: { result: { ok: StoreConnectionTest } | { error: string } }) {
    if ("error" in result) {
        return <Callout tone="danger" icon={AlertTriangle} title="Connection test failed">{result.error}</Callout>;
    }
    const t = result.ok;
    const com =
        t.com_register_micros != null
            ? `.com ${money(t.com_register_micros, t.currency)} to register${t.com_renew_micros != null ? `, ${money(t.com_renew_micros, t.currency)} to renew` : ""}`
            : null;
    return (
        <Callout tone="success" icon={Check} title={t.mode === "live" ? "Connected to a live GraphKit account" : "Connected to a GraphKit test account"}>
            Balance {money(t.balance_micros, t.currency)}
            {com && `. ${com}`}
        </Callout>
    );
}

function CopyButton({ value }: { value: string }) {
    const [copied, setCopied] = useState(false);
    return (
        <Button
            type="button"
            size="sm"
            variant="outline"
            onClick={async () => {
                try {
                    await navigator.clipboard.writeText(value);
                    setCopied(true);
                    toast.success("Webhook URL copied");
                    window.setTimeout(() => setCopied(false), 1500);
                } catch {
                    toast.error("Could not copy. Select the URL and copy it instead.");
                }
            }}
        >
            {copied ? <Check /> : <Copy />}
            {copied ? "Copied" : "Copy"}
        </Button>
    );
}
