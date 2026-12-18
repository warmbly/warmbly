import { useEffect, useState, type ReactNode } from "react";
import { Link } from "@tanstack/react-router";
import { Check, ChevronRight, Copy, Loader2 } from "lucide-react";
import toast from "react-hot-toast/headless";
import { PopoverMenu, PopoverMenuContent, PopoverMenuTrigger } from "@/components/ui/popover-menu";
import { AgentStack, AppMark } from "@/components/shared/AgentLogos";
import { useAuthorizedApps } from "@/lib/api/hooks/app/oauth/useAuthorizedApps";
import type { OAuthAuthorizedApp } from "@/lib/api/models/app/oauth/OAuthApp";
import { agentSetupPrompt, mcpServerUrl } from "@/lib/agentSetupPrompt";
import { API_URL } from "@/lib/information";
import timeAgo from "@/lib/helper/timeAgo";
import { useAppStore } from "@/stores";
import { cn } from "@/lib/utils";

/** How long after the prompt is copied the menu keeps looking for the agent it connects. */
const WAIT_MS = 10 * 60_000;

// MCP agents register themselves; an integration someone authorized is not one. An older backend sends no flag.
const isAgent = (a: OAuthAuthorizedApp) => a.self_registered !== false;

const byLastUsed = (apps: OAuthAuthorizedApp[]) =>
    apps.filter(isAgent).sort((a, b) => String(b.last_used_at ?? "").localeCompare(String(a.last_used_at ?? "")));

type CopyKind = "prompt" | "url";

/**
 * The member's AI agents in this workspace. With none, one click copies the setup prompt and opens
 * the three steps with the first done, then watches for the agent to sign in.
 */
export function AgentMenu() {
    const workspaceName = useAppStore((s) => s.currentOrganization?.name) ?? "my workspace";
    const url = mcpServerUrl(API_URL || window.location.origin);
    const prompt = agentSetupPrompt({ url, workspaceName });
    const [open, setOpen] = useState(false);
    // Set once the prompt is on the clipboard: when, and how many agents there were then.
    const [copied, setCopied] = useState<{ at: number; had: number; kind: CopyKind } | null>(null);
    // The button says "Copied" for a moment; the menu keeps waiting far longer.
    const [flash, setFlash] = useState<CopyKind | null>(null);
    const apps = useAuthorizedApps({ poll: copied?.kind === "prompt" || (open && copied?.kind === "url") });
    const mine = byLastUsed(apps.data?.authorized_apps ?? []);
    const count = mine.length;

    useEffect(() => {
        if (!copied) return;
        if (count > copied.had) {
            setCopied(null);
            toast.success("Your agent is connected.");
            return;
        }
        const t = setTimeout(() => setCopied(null), Math.max(0, copied.at + WAIT_MS - Date.now()));
        return () => clearTimeout(t);
    }, [copied, count]);

    useEffect(() => {
        if (!flash) return;
        const t = setTimeout(() => setFlash(null), 2000);
        return () => clearTimeout(t);
    }, [flash]);

    const copy = async (kind: CopyKind = "prompt") => {
        try {
            await navigator.clipboard.writeText(kind === "url" ? url : prompt);
            setCopied({ at: Date.now(), had: count, kind });
            setFlash(kind);
        } catch {
            toast.error(kind === "url" ? "Select the server URL and copy it by hand." : "Could not copy the setup prompt. You can copy the server URL instead.");
        }
    };

    const first = mine[0];
    const label = first ? (count > 1 ? `${first.name} +${count - 1}` : first.name) : "Copy setup prompt";

    return (
        <PopoverMenu
            open={open}
            align="end"
            onOpenChange={(next) => {
                setOpen(next);
                // Nothing connected yet: opening it is asking to connect, so the prompt is copied right away.
                if (next && apps.isSuccess && count === 0 && !copied) void copy();
            }}
        >
            <PopoverMenuTrigger asChild>
                {first ? (
                    <button
                        type="button"
                        aria-haspopup="dialog"
                        aria-label={`AI agents: ${label}`}
                        className="h-7 pl-1 pr-1 xl:pr-2 inline-flex items-center gap-1.5 rounded-md text-[12.5px] font-medium text-slate-700 hover:text-slate-900 hover:bg-slate-200/60 data-[state=open]:bg-slate-200/60 transition-colors"
                    >
                        <AppMark name={first.name} logoUrl={first.logo_url} size={20} />
                        <span className="hidden xl:inline max-w-32 truncate">{label}</span>
                    </button>
                ) : (
                    <button
                        type="button"
                        aria-haspopup="dialog"
                        aria-label={apps.isError ? "AI agent setup" : "Copy setup prompt for an AI agent"}
                        disabled={apps.isPending}
                        className="h-7 pl-2 xl:pl-2.5 pr-1 inline-flex items-center gap-2 rounded-md bg-sky-600 text-white text-[12.5px] font-medium shadow-sm shadow-sky-900/10 hover:bg-sky-700 data-[state=open]:bg-sky-700 transition-colors"
                    >
                        {apps.isPending ? <Loader2 className="size-3.5 animate-spin" /> : flash ? <Check className="size-3.5 shrink-0" /> : <Copy className="size-3.5 shrink-0" />}
                        <span className="hidden xl:inline whitespace-nowrap" aria-live="polite">{flash ? "Copied" : apps.isError ? "AI agent setup" : label}</span>
                        <AgentStack size={20} ring="ring-sky-600" />
                    </button>
                )}
            </PopoverMenuTrigger>
            <PopoverMenuContent role="dialog" aria-label="AI agents" minWidth={0} className="w-[360px] max-w-[calc(100vw-16px)] overflow-y-auto p-2">
                {apps.isError && (
                    <p role="alert" className="px-2 pt-2 text-[12px] text-slate-600">
                        Could not load connected agents.{" "}
                        <button type="button" className="text-sky-700 hover:underline" disabled={apps.isFetching} onClick={() => void apps.refetch()}>Try again</button>
                    </p>
                )}
                {count === 0 ? (
                    <Setup prompt={prompt} copied={copied?.kind} flash={flash === "prompt"} onCopy={() => void copy()} />
                ) : (
                    <Connected apps={mine} copied={copied?.kind} flash={flash === "prompt"} onCopy={() => void copy()} onNavigate={() => setOpen(false)} />
                )}
                <div className="mx-2 mt-1 grid min-w-0 gap-1.5 border-t border-slate-100 pt-3 pb-2">
                    <p className="text-[12px] text-slate-600">Server URL for GraphKit and MCP clients</p>
                    <div className="flex items-center gap-2">
                        <code className="min-w-0 flex-1 select-all text-[11.5px] break-all text-slate-700">{url}</code>
                        <button
                            type="button"
                            onClick={() => void copy("url")}
                            className="inline-flex h-7 shrink-0 items-center gap-1.5 rounded-md border border-slate-200 px-2.5 text-[12px] font-medium text-slate-700 hover:bg-slate-50"
                        >
                            {flash === "url" ? <Check className="size-3.5" /> : <Copy className="size-3.5" />}
                            <span aria-live="polite">{flash === "url" ? "Copied" : "Copy URL"}</span>
                        </button>
                    </div>
                    {!!apps.data?.authorized_apps?.length && (
                        <Link to="/app/settings/security" hash="authorized-apps" onClick={() => setOpen(false)} className="mt-1 text-[12px] text-sky-700 hover:underline">
                            Manage authorized apps
                        </Link>
                    )}
                </div>
            </PopoverMenuContent>
        </PopoverMenu>
    );
}

function Setup({ prompt, copied, flash, onCopy }: { prompt: string; copied?: CopyKind; flash: boolean; onCopy: () => void }) {
    const [reading, setReading] = useState(false);
    return (
        <div className="grid gap-3.5 p-2">
            <div className="grid gap-1">
                <p className="text-[13px] font-medium text-slate-900">Connect your AI agent</p>
                <p className="text-[12px] leading-relaxed text-slate-500">
                    One prompt does it. Your agent adds Warmbly and signs in through your browser, with no API key to paste.
                </p>
            </div>
            <ol className="grid">
                <Step n={1} done={!!copied}>{copied === "url" ? "Server URL copied" : copied ? "Prompt copied" : "Copy the prompt or URL"}</Step>
                <Step n={2}>
                    <span className="min-w-0 flex-1">{copied === "url" ? "Paste it into GraphKit or your MCP client" : "Paste it into your agent"}</span>
                    <AgentStack size={20} ring="ring-slate-100" />
                </Step>
                <Step n={3}>Approve the sign-in page it opens</Step>
            </ol>
            {copied === "prompt" && (
                <p role="status" className="flex h-9 items-center gap-2 rounded-md bg-slate-50 px-3 text-[12px] text-slate-600">
                    <Loader2 className="w-3.5 h-3.5 shrink-0 animate-spin text-sky-600" />
                    Waiting for your agent to connect
                </p>
            )}
            <div className="grid grid-cols-2 gap-2">
                <button
                    type="button"
                    onClick={onCopy}
                    className={cn(
                        "h-8 inline-flex items-center justify-center gap-1.5 rounded-md text-[12.5px] font-medium transition-colors",
                        copied ? "border border-slate-200 bg-white text-slate-700 hover:bg-slate-50" : "bg-sky-600 text-white hover:bg-sky-700",
                    )}
                >
                    <CopyLabel copied={copied === "prompt"} flash={flash} />
                </button>
                <button
                    type="button"
                    aria-expanded={reading}
                    onClick={() => setReading((r) => !r)}
                    className="h-8 rounded-md border border-slate-200 bg-white text-[12.5px] font-medium text-slate-700 hover:bg-slate-50 transition-colors"
                >
                    {reading ? "Hide the prompt" : "Read the prompt"}
                </button>
            </div>
            {reading && (
                <pre className="max-h-48 overflow-auto rounded-md bg-slate-50 p-3 font-mono text-[11px] leading-5 whitespace-pre-wrap break-words text-slate-600">
                    {prompt}
                </pre>
            )}
            <a
                href="https://docs.warmbly.com/api/mcp/"
                target="_blank"
                rel="noreferrer"
                className="text-[11.5px] text-slate-500 hover:text-sky-700 transition-colors"
            >
                Read the MCP setup guide
            </a>
        </div>
    );
}

function Connected({ apps, copied, flash, onCopy, onNavigate }: { apps: OAuthAuthorizedApp[]; copied?: CopyKind; flash: boolean; onCopy: () => void; onNavigate: () => void }) {
    return (
        <div className="grid gap-1">
            <p className="px-2 pt-1.5 pb-1 text-[10px] uppercase tracking-[0.14em] text-slate-400">Connected agents</p>
            <ul aria-label="Connected agents" className="grid">
                {apps.map((a) => (
                    <li key={a.application_id}>
                        <Link
                            to="/app/settings/security"
                            hash="authorized-apps"
                            onClick={onNavigate}
                            className="flex h-11 items-center gap-2.5 rounded-md px-2 hover:bg-slate-50 transition-colors"
                        >
                            <AppMark name={a.name} logoUrl={a.logo_url} size={28} />
                            <span className="min-w-0 flex-1 truncate text-[12.5px] font-medium text-slate-900">{a.name}</span>
                            {a.launch_campaigns && (
                                <span
                                    title="Can launch and pause campaigns"
                                    className="shrink-0 rounded bg-amber-50 px-1.5 py-0.5 text-[10.5px] font-medium text-amber-700 ring-1 ring-amber-200"
                                >
                                    Launches
                                </span>
                            )}
                            <span className="shrink-0 text-[11.5px] text-slate-400">
                                {a.last_used_at ? `Used ${timeAgo(a.last_used_at)}` : "Not used yet"}
                            </span>
                            <ChevronRight className="w-3.5 h-3.5 shrink-0 text-slate-300" />
                        </Link>
                    </li>
                ))}
            </ul>
            <div className="mt-1 flex h-11 items-center gap-2.5 border-t border-slate-100 pt-1 pl-2 pr-1">
                {copied ? (
                    <>
                        {copied === "url" ? <Check className="size-3.5 shrink-0 text-emerald-600" /> : <Loader2 className="size-3.5 shrink-0 animate-spin text-sky-600" />}
                        <span role="status" className="min-w-0 flex-1 text-[12px] text-slate-500">{copied === "url" ? "Add the URL to your app." : "Paste the prompt into your agent."}</span>
                    </>
                ) : (
                    <span className="min-w-0 flex-1 truncate text-[12px] text-slate-500">Connect another agent</span>
                )}
                <button
                    type="button"
                    onClick={onCopy}
                    className="h-7 px-2.5 inline-flex items-center gap-1.5 rounded-md border border-slate-200 bg-white text-[12px] font-medium text-slate-700 hover:bg-slate-50 transition-colors"
                >
                    <CopyLabel copied={copied === "prompt"} flash={flash} />
                </button>
            </div>
        </div>
    );
}

function Step({ n, done, children }: { n: number; done?: boolean; children: ReactNode }) {
    return (
        <li className="flex h-8 items-center gap-2.5 text-[12.5px] text-slate-700">
            <span
                className={cn(
                    "grid size-5 shrink-0 place-items-center rounded-full text-[11px] font-medium tabular-nums",
                    done ? "bg-sky-600 text-white" : "bg-slate-100 text-slate-500",
                )}
            >
                {done ? <Check className="w-3 h-3" strokeWidth={2.5} /> : n}
            </span>
            <span className={cn("flex min-w-0 flex-1 items-center gap-2", done && "text-slate-400")}>{children}</span>
        </li>
    );
}

function CopyLabel({ copied, flash }: { copied: boolean; flash: boolean }) {
    const Icon = flash ? Check : Copy;
    return (
        <>
            <Icon className="w-3.5 h-3.5" />
            <span aria-live="polite">{flash ? "Copied" : copied ? "Copy again" : "Copy prompt"}</span>
        </>
    );
}
