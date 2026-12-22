import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { Button } from "@/components/ui/button";
import { NumberInput } from "@/components/ui/field";
import { SelectMenu } from "@/components/ui/select-menu";
import { useRegisterUnsaved } from "@/hooks/context/unsaved";
import { useAppStore } from "@/stores";
import Request from "@/lib/api/client/Request";
import type { AppError } from "@/lib/api/client/normalizeError";
import buildError from "@/lib/helper/buildError";
import { Row, Section, ToggleRow } from "./SectionShell";

const actions = {
    contacts: ["Import and edit contacts", "Includes tags and segments. Changes can enroll contacts in active campaigns."],
    records: ["Organize inbox and CRM", "Save drafts, label conversations and update deals and tasks."],
    campaigns: ["Create and edit campaigns", "Change steps, schedules and senders, including on active campaigns."],
    launch: ["Enroll, launch and pause", "Start real outreach, change enrollment and release holds."],
    replies: ["Reply to threads", "Send email in existing conversations. Configure the inbox agent below."],
    compose: ["Send new messages", "Start conversations from connected mailboxes."],
    warmup: ["Manage sending and warmup", "Change mailbox limits, enable warmup or lift sending holds."],
    placement: ["Run placement tests", "Send to seed inboxes within the mailbox and spending limits."],
    automations: ["Manage automations", "Create and enable workflows that act on future events."],
    optimization: ["Optimize delivery", "Apply Advisor fixes, adjust sender limits and promote winning A/B variants."],
    purchase: ["Buy domains and mailboxes", "Get free quotes. Orders require a budget, can charge a saved card and may renew."],
    graphkit: ["Use connected GraphKit tools", "Includes spending, sending and deleting in GraphKit under its own permissions and budget."],
} as const;
type Action = keyof typeof actions;
const all = Object.keys(actions) as Action[];
const modes = [
    { value: "legacy", label: "Existing permissions" },
    { value: "assistant", label: "Assistant" },
    { value: "autonomous", label: "Autonomous" },
    { value: "custom", label: "Custom" },
];
interface Policy {
    mode: string;
    revision: number;
    paused: boolean;
    monthly_micros: number;
    actions: Action[] | null;
    agents: Record<string, Action[]> | null;
}
interface Settings {
    org_id: string;
    policy: Policy;
    identities: { id: string; name: string }[];
    recent: { id: string; tool: string; agent: string; state: string; created_at: string; reserved_micros: number }[];
    reserved_micros: number;
}
const localAgents = [
    { id: "remie", name: "Remie" }, { id: "inbox", name: "Inbox agent" },
    { id: "advisor", name: "Advisor" }, { id: "dashboard", name: "Dashboard REST tools" },
    { id: "slack", name: "Slack" },
];

function usd(micros: number) {
    return (micros / 1e6).toLocaleString("en-US", { style: "currency", currency: "USD", maximumFractionDigits: 6 });
}

export default function AgentControls({ orgID }: { orgID: string }) {
    const qc = useQueryClient();
    const key = ["ai", "autonomy", orgID];
    const query = useQuery({
        queryKey: key,
        queryFn: async ({ signal }) => (await Request<{ data: Settings }>({
            method: "GET", url: "/ai/autonomy", authorization: true, signal,
        })).data,
        refetchInterval: 60_000,
    });
    const [draft, setDraft] = useState<Policy>();
    const [agent, setAgent] = useState("workspace");
    const [status, setStatus] = useState("");
    const save = useMutation<Policy, AppError, Policy>({
        mutationFn: async (policy: Policy) => {
            if (useAppStore.getState().currentOrganization?.id !== orgID) throw new Error("Workspace changed");
            return (await Request<{ data: Policy }>({
                method: "PUT", url: "/ai/autonomy", authorization: true, data: { org_id: orgID, policy },
            })).data;
        },
        onSuccess: async (policy) => {
            await qc.cancelQueries({ queryKey: key });
            qc.setQueryData<Settings>(key, (old) => old && { ...old, policy });
            setDraft((pending) => pending && policy.paused && !pending.paused && pending.revision + 1 === policy.revision
                ? { ...pending, paused: true, revision: policy.revision }
                : undefined);
            setStatus(policy.paused ? "Agent actions paused" : "Agent settings saved");
            void query.refetch();
        },
    });
    const data = query.data;
    const saved = data?.policy;
    function discard() {
        setDraft(undefined);
        setAgent("workspace");
        save.reset();
        void query.refetch();
    }
    useRegisterUnsaved({
        dirty: Boolean(draft),
        flush: async () => {
            if (!draft) return;
            if (save.isPending || draft.revision !== saved?.revision) throw new Error("Review the current agent settings before saving.");
            await save.mutateAsync(draft);
        },
    }, discard);
    if (!data || !saved || data.org_id !== orgID) return (
        <Section eyebrow="Agents & automation">
            {query.isPending ? <p role="status">Loading permissions…</p> : (
                <div role="alert">Couldn’t load the agent settings. <Button type="button" size="sm" onClick={() => void query.refetch()}>Retry</Button></div>
            )}
        </Section>
    );
    const p = draft ?? saved;
    const dirty = Boolean(draft);
    const stale = saved.revision !== p.revision;
    const base = p.mode === "autonomous" ? all : p.actions ?? [];
    const scope = agent === "workspace" ? base : p.agents?.[agent] ?? base;
    const agents = [...localAgents, ...data.identities];
    const busy = save.isPending;
    function change(next: Partial<Policy>) {
        setStatus("");
        save.reset();
        setDraft({ ...p, ...next });
    }
    function toggle(action: Action, on: boolean) {
        const updated = on ? [...scope, action] : scope.filter((a) => a !== action);
        if (agent === "workspace") change({ mode: "custom", actions: updated });
        else change({ agents: { ...p.agents, [agent]: updated } });
    }
    const label = (id: string) => agents.find((a) => a.id === id)?.name ?? id;
    return (
        <Section eyebrow="Agents & automation" description="Choose what agents can do without asking. Roles, credential scopes, suppression and provider limits still apply.">
            <Row label={saved.paused ? "Agent actions are paused" : "Emergency stop"} description="Stops new actions through agent tools. Active campaigns, queued messages and direct API access continue.">
                <Button type="button" size="sm" variant="outline" disabled={busy || dirty && saved.paused}
                    onClick={() => save.mutate({ ...saved, paused: !saved.paused })}>
                    {saved.paused ? "Resume agents" : "Pause agents"}
                </Button>
            </Row>
            <Row label="Workspace mode" description={p.mode === "legacy"
                ? "Keep current OAuth grants, API key access and Remie’s individual approvals."
                : p.mode === "assistant" ? "Remie asks before changes. External agent tools are read-only."
                : "Enabled actions run automatically. Other changes need review in Remie and are blocked for external agents."}>
                <SelectMenu aria-label="Workspace mode" options={modes} value={p.mode} disabled={busy}
                    onChange={(mode) => { setAgent("workspace"); change({ mode, actions: mode === "custom" && p.mode === "autonomous" ? all : p.actions }); }} />
            </Row>
            {(p.mode === "custom" || p.mode === "autonomous") && <>
                <Row label="Permissions for" description="Limit an individual agent to a subset of the workspace permissions. New agents inherit the workspace settings.">
                    <SelectMenu aria-label="Permissions for" className="max-w-full sm:max-w-64" value={agent} disabled={busy} onChange={setAgent}
                        options={[{ value: "workspace", label: "Workspace defaults" }, ...agents.map(({ id, name }) => ({ value: id, label: name }))]} />
                </Row>
                {agent !== "workspace" && p.agents?.[agent] && <Button type="button" size="sm" variant="outline" disabled={busy}
                    onClick={() => { const agents = { ...p.agents }; delete agents[agent]; change({ agents }); }}>Use workspace defaults</Button>}
                <div className="divide-y divide-slate-100">
                    {all.filter((a) => agent === "inbox" ? a === "records" || a === "replies" : agent !== "advisor" || a === "optimization").map((a) => {
                        const blocked = agent !== "workspace" && !base.includes(a);
                        return <ToggleRow key={a} label={actions[a][0]} description={blocked ? "Off for this workspace" : actions[a][1]}
                            checked={!blocked && scope.includes(a)} onChange={(v) => toggle(a, v)} disabled={busy || blocked} />;
                    })}
                </div>
                <Row label="Monthly agent budget" description={usd(data.reserved_micros) + " reserved this month for store orders and paid placement. Resets on the first day of each UTC month. Zero blocks automatic orders and paid placement. AI usage, renewals and GraphKit have separate limits."}>
                    <label className="inline-flex items-center gap-2 text-xs text-slate-600">USD
                        <NumberInput id="agent-budget" className="w-28" min={0} max={50000} step={1} value={p.monthly_micros / 1e6}
                            onChange={(v) => change({ monthly_micros: Math.round(v * 1e6) })} disabled={busy} />
                    </label>
                </Row>
            </>}
            {dirty && <div className="flex flex-wrap items-center gap-2">
                <Button type="button" size="sm" disabled={busy || stale} onClick={() => save.mutate(p)}>{busy ? "Saving…" : "Save agent settings"}</Button>
                <Button type="button" size="sm" variant="ghost" disabled={busy} onClick={discard}>Discard</Button>
                <span className="text-xs text-slate-600">{stale ? "Settings changed elsewhere. Discard these edits and reload." : "Applies to new requests only."}</span>
            </div>}
            {save.isError && <p role="alert" className="text-xs text-red-700">{buildError(save.error)}</p>}
            {status && <p role="status" className="text-xs text-slate-700">{status}</p>}
            <details className="text-xs text-slate-600">
                <summary className="cursor-pointer font-medium text-slate-800">Recent agent activity</summary>
                {data.recent.length === 0 && <p className="mt-2">No recorded agent actions yet.</p>}
                {data.recent.map((o) => <div key={o.id} className="flex flex-wrap justify-between gap-1 border-b border-slate-100 py-2">
                    <span className="min-w-0 break-words">{label(o.agent)} · {o.tool.replaceAll("_", " ")} · {o.state}</span>
                    <span>{o.reserved_micros > 0 && usd(o.reserved_micros) + " · "}{new Date(o.created_at).toLocaleString()}</span>
                </div>)}
            </details>
        </Section>
    );
}
