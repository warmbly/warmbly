import React from "react";
import {
    AlertTriangleIcon,
    CheckCircle2Icon,
    CheckIcon,
    PencilIcon,
    RefreshCwIcon,
    Settings2Icon,
    ShieldCheckIcon,
    XIcon,
} from "lucide-react";
import toast from "react-hot-toast/headless";

import { EmptyBlock, Page, PageBody, PageTopbar, SectionBar, Stat, StatStrip } from "@/components/layout/Page";
import { NoAccess } from "@/components/layout/NoAccess";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { NumberInput, SearchInput, TextInput } from "@/components/ui/field";
import { Textarea } from "@/components/ui/textarea";
import { Sheet, SheetContent, SheetDescription, SheetHeader, SheetTitle } from "@/components/ui/sheet";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { usePermission } from "@/hooks/usePermission";
import { useConfirm } from "@/hooks/context/confirm";
import useCampaigns from "@/lib/api/hooks/app/campaigns/useCampaigns";
import { useRequestContactVerification } from "@/lib/api/hooks/app/contacts/useContactVerification";
import {
    useApproveControlPlaneDraft,
    useBulkApproveControlPlaneDrafts,
    useControlPlaneDraft,
    useControlPlaneDrafts,
    useControlPlaneMetrics,
    useControlPlanePolicies,
    useControlPlaneSettings,
    useOverrideControlPlaneRisk,
    usePublishControlPlaneArtifact,
    useRejectControlPlaneDraft,
    useRequestControlPlaneRevision,
    useRevokeControlPlaneRisk,
    useUpdateControlPlaneDraft,
    useUpdateControlPlaneSettings,
} from "@/lib/api/hooks/app/controlplane";
import type {
    ControlPlaneQualityFinding,
    ReviewState,
} from "@/lib/api/models/app/controlplane/ControlPlane";
import type { AppError } from "@/lib/api/client/normalizeError";
import buildError from "@/lib/helper/buildError";
import { cn } from "@/lib/utils";

const STATE_LABEL: Record<string, string> = {
    pending_review: "Pending",
    approved: "Approved",
    rejected: "Rejected",
    revision_requested: "Revision requested",
};

const STATE_STYLE: Record<string, string> = {
    pending_review: "bg-amber-50 text-amber-700 border-amber-200",
    approved: "bg-emerald-50 text-emerald-700 border-emerald-200",
    rejected: "bg-rose-50 text-rose-700 border-rose-200",
    revision_requested: "bg-violet-50 text-violet-700 border-violet-200",
};

const QUALITY_STYLE: Record<string, string> = {
    passed: "bg-emerald-50 text-emerald-700 border-emerald-200",
    warned: "bg-amber-50 text-amber-700 border-amber-200",
    blocked: "bg-rose-50 text-rose-700 border-rose-200",
    error: "bg-rose-50 text-rose-700 border-rose-200",
    pending: "bg-slate-50 text-slate-600 border-slate-200",
};

function Badge({ children, className }: { children: React.ReactNode; className?: string }) {
    return (
        <span className={cn("inline-flex items-center gap-1 h-5 px-1.5 rounded border text-[10.5px] font-medium", className)}>
            {children}
        </span>
    );
}

function when(value: string | Date | undefined): string {
    if (!value) return "—";
    const date = value instanceof Date ? value : new Date(value);
    if (Number.isNaN(date.getTime())) return "—";
    return date.toLocaleString(undefined, { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" });
}

export default function ReviewQueue({ campaignId, campaignName }: { campaignId?: string; campaignName?: string }) {
    const canView = usePermission("VIEW_CAMPAIGNS");
    if (!canView) return <NoAccess feature="the review queue" permissionLabel="View campaigns" />;
    return <ReviewQueueInner campaignId={campaignId} campaignName={campaignName} />;
}

function ReviewQueueInner({ campaignId, campaignName }: { campaignId?: string; campaignName?: string }) {
    const canManageSettings = usePermission("MANAGE_CAMPAIGNS");
    const canReview = usePermission("REVIEW_CAMPAIGNS");
    const canApprove = usePermission("APPROVE_CAMPAIGNS");
    const confirm = useConfirm();
    const campaigns = useCampaigns({ query: "", folder: "" });
    const [selectedCampaign, setSelectedCampaign] = React.useState(campaignId ?? "");
    const activeCampaign = campaignId ?? selectedCampaign;
    const activeCampaignName = campaignName ?? campaigns.campaigns.find((c) => c.id === activeCampaign)?.name ?? "";

    const [reviewState, setReviewState] = React.useState<"" | ReviewState>("");
    const [qualityState, setQualityState] = React.useState("");
    const [search, setSearch] = React.useState("");
    const [selected, setSelected] = React.useState<Set<string>>(new Set());
    const [openId, setOpenId] = React.useState<string | null>(null);
    const [settingsOpen, setSettingsOpen] = React.useState(false);
    const [reasonAction, setReasonAction] = React.useState<"reject" | "request_revision" | null>(null);
    const [reason, setReason] = React.useState("");

    const drafts = useControlPlaneDrafts({
        campaign_id: activeCampaign || undefined,
        review_state: reviewState || undefined,
        quality_state: qualityState || undefined,
        limit: 2000,
    });
    const metrics = useControlPlaneMetrics(activeCampaign || undefined);

    const rows = React.useMemo(() => {
        const all = drafts.data ?? [];
        const q = search.trim().toLowerCase();
        if (!q) return all;
        return all.filter((d) =>
            [d.contact?.email, d.contact?.company, d.current_revision?.subject, d.campaign_name]
                .filter(Boolean)
                .some((v) => String(v).toLowerCase().includes(q)),
        );
    }, [drafts.data, search]);

    const stats = React.useMemo(() => {
        const all = drafts.data ?? [];
        return {
            pending: all.filter((d) => d.review_state === "pending_review").length,
            approved: all.filter((d) => d.review_state === "approved").length,
            warned: all.filter((d) => d.quality_state === "warned").length,
            blocked: all.filter((d) => d.quality_state === "blocked" || d.quality_state === "error").length,
        };
    }, [drafts.data]);

    const selectedDrafts = React.useMemo(
        () => (drafts.data ?? []).filter((d) => selected.has(d.id)),
        [drafts.data, selected],
    );

    const bulkApprove = useBulkApproveControlPlaneDrafts();
    const reject = useRejectControlPlaneDraft();
    const requestRevision = useRequestControlPlaneRevision();

    const clearSelection = () => setSelected(new Set());
    const toggle = (id: string) => setSelected((prev) => {
        const next = new Set(prev);
        if (next.has(id)) next.delete(id);
        else next.add(id);
        return next;
    });

    async function handleBulkApprove() {
        if (!canApprove || selectedDrafts.length === 0) return;
        const clean = selectedDrafts.filter((d) => d.review_state === "pending_review" && d.quality_state === "passed");
        const skipped = selectedDrafts.length - clean.length;
        if (clean.length === 0) {
            toast.error("Select pending drafts with no warnings to bulk approve.");
            return;
        }
        confirm.show(
            `Approve ${clean.length} clean draft${clean.length === 1 ? "" : "s"}?` +
                (skipped ? ` ${skipped} selected draft${skipped === 1 ? "" : "s"} will be skipped.` : ""),
            async () => {
                try {
                    const results = await bulkApprove.mutateAsync(clean.map((draft) => ({
                        draft_id: draft.id,
                        revision_id: draft.current_revision?.id ?? "",
                    })));
                    const ok = results.filter((r) => r.status === "approved").length;
                    const failed = results.filter((r) => r.status !== "approved");
                    clearSelection();
                    if (failed.length > 0) {
                        toast.error(`${failed.length} draft${failed.length === 1 ? "" : "s"} could not be approved.`);
                    }
                    toast.success(`Approved ${ok} draft${ok === 1 ? "" : "s"}.`);
                } catch (err) {
                    toast.error(buildError(err as AppError));
                }
            },
            undefined,
            { tone: "primary", confirmLabel: "Approve" },
        );
    }

    async function handleReasonSubmit() {
        if (!canReview || !reasonAction || !reason.trim()) return;
        const draft = (drafts.data ?? []).find((d) => d.id === openId);
        if (!draft?.current_revision) return;
        try {
            if (reasonAction === "reject") {
                await reject.mutateAsync({ id: draft.id, expectedRevisionId: draft.current_revision.id, reason: reason.trim() });
                toast.success("Rejected.");
            } else {
                await requestRevision.mutateAsync({ id: draft.id, expectedRevisionId: draft.current_revision.id, reason: reason.trim() });
                toast.success("Revision requested.");
            }
            setReasonAction(null);
            setReason("");
        } catch (err) {
            toast.error(buildError(err as AppError));
        }
    }

    return (
        <Page>
            <PageTopbar eyebrow="Review" subtitle={activeCampaignName ? `${activeCampaignName} · recipient-level approval` : "Approve exact recipient content before it can send"}>
                {!campaignId && (
                    <select
                        value={selectedCampaign}
                        onChange={(e) => { setSelectedCampaign(e.target.value); clearSelection(); }}
                        className="h-7 rounded-md border border-slate-200 bg-white px-2 text-[12px] text-slate-700 focus:border-sky-400 focus:outline-none focus:ring-2 focus:ring-sky-100"
                        aria-label="Filter by campaign"
                    >
                        <option value="">All campaigns</option>
                        {(campaigns.campaigns ?? []).map((campaign) => (
                            <option key={campaign.id} value={campaign.id}>{campaign.name}</option>
                        ))}
                    </select>
                )}
                {activeCampaign && canManageSettings && (
                    <Button variant="outline" size="xs" onClick={() => setSettingsOpen(true)}>
                        <Settings2Icon /> Review settings
                    </Button>
                )}
                <Button variant="outline" size="xs" onClick={() => { clearSelection(); void drafts.refetch(); }} disabled={drafts.isFetching}>
                    <RefreshCwIcon className={drafts.isFetching ? "animate-spin" : ""} /> Refresh
                </Button>
            </PageTopbar>

            {activeCampaign && metrics.data && (
                <StatStrip cols={4}>
                    <Stat label={`Sent ${metrics.data.window_days}d`} value={metrics.data.sent} />
                    <Stat label="Hard bounces" value={metrics.data.hard_bounced} tone={metrics.data.hard_bounced ? "warn" : undefined} />
                    <Stat label="Complaints" value={metrics.data.complained} tone={metrics.data.complained ? "warn" : undefined} />
                    <Stat label="Sample" value={metrics.data.sample_size} />
                </StatStrip>
            )}
            <StatStrip cols={4}>
                <Stat label="Pending" value={stats.pending} accent />
                <Stat label="Approved" value={stats.approved} />
                <Stat label="Warnings" value={stats.warned} tone={stats.warned ? "warn" : undefined} />
                <Stat label="Blocked" value={stats.blocked} tone={stats.blocked ? "warn" : undefined} />
            </StatStrip>

            <SectionBar
                label="Queue"
                count={rows.length}
                meta={drafts.isLoading ? "Loading…" : `${stats.pending} awaiting a decision`}
            >
                <div className="flex items-center gap-1.5 min-w-0">
                    <SearchInput
                        value={search}
                        onChange={setSearch}
                        placeholder="Search recipient, company, or subject…"
                        className="w-[220px]"
                    />
                    <select
                        value={reviewState}
                        onChange={(e) => setReviewState(e.target.value as "" | ReviewState)}
                        className="h-7 rounded-md border border-slate-200 bg-white px-2 text-[12px] text-slate-700 focus:border-sky-400 focus:outline-none focus:ring-2 focus:ring-sky-100"
                        aria-label="Filter by state"
                    >
                        <option value="">All states</option>
                        <option value="pending_review">Pending</option>
                        <option value="approved">Approved</option>
                        <option value="rejected">Rejected</option>
                        <option value="revision_requested">Revision requested</option>
                    </select>
                    <select
                        value={qualityState}
                        onChange={(e) => setQualityState(e.target.value)}
                        className="h-7 rounded-md border border-slate-200 bg-white px-2 text-[12px] text-slate-700 focus:border-sky-400 focus:outline-none focus:ring-2 focus:ring-sky-100"
                        aria-label="Filter by quality"
                    >
                        <option value="">All quality</option>
                        <option value="passed">Clean</option>
                        <option value="warned">Warnings</option>
                        <option value="blocked">Blocked</option>
                    </select>
                    {selected.size > 0 && (
                        <Button size="xs" onClick={handleBulkApprove} disabled={!canApprove || bulkApprove.isPending}>
                            <CheckIcon /> Approve {selected.size}
                        </Button>
                    )}
                </div>
            </SectionBar>

            <PageBody>
                {drafts.isLoading ? (
                    <div className="px-5 py-16 text-center text-[12px] text-slate-400">Loading review queue…</div>
                ) : rows.length === 0 ? (
                    <EmptyBlock
                        title="No drafts in this view"
                        body={activeCampaignName ? "No review drafts match the current filters for this campaign." : "No review drafts match the current filters."}
                    />
                ) : (
                    <table className="w-full border-collapse text-left">
                        <thead className="sticky top-0 z-[1] bg-white">
                            <tr className="border-b border-slate-200 text-[10px] uppercase tracking-[0.12em] text-slate-400">
                                <th className="w-10 px-3 py-2">
                                    <Checkbox
                                        checked={rows.length > 0 && rows.every((d) => selected.has(d.id))}
                                        onChange={(e) => setSelected(e.target.checked ? new Set(rows.map((d) => d.id)) : new Set())}
                                        aria-label="Select all visible drafts"
                                    />
                                </th>
                                <th className="px-3 py-2 font-medium">Recipient</th>
                                <th className="px-3 py-2 font-medium">Campaign</th>
                                <th className="px-3 py-2 font-medium">Subject</th>
                                <th className="px-3 py-2 font-medium">Quality</th>
                                <th className="px-3 py-2 font-medium">State</th>
                                <th className="px-3 py-2 font-medium">Updated</th>
                            </tr>
                        </thead>
                        <tbody>
                            {rows.map((draft) => (
                                <tr
                                    key={draft.id}
                                    className="border-b border-slate-100 hover:bg-slate-50/70 cursor-pointer"
                                    onClick={() => setOpenId(draft.id)}
                                >
                                    <td className="px-3 py-2" onClick={(e) => e.stopPropagation()}>
                                        <Checkbox
                                            checked={selected.has(draft.id)}
                                            onChange={() => toggle(draft.id)}
                                            aria-label={`Select ${draft.contact?.email ?? "draft"}`}
                                        />
                                    </td>
                                    <td className="px-3 py-2 min-w-[190px]">
                                        <div className="text-[12.5px] font-medium text-slate-900">{draft.contact?.email}</div>
                                        <div className="text-[11px] text-slate-400 truncate max-w-[220px]">{draft.contact?.company || "—"}</div>
                                    </td>
                                    <td className="px-3 py-2 text-[12px] text-slate-600">
                                        <div className="truncate max-w-[170px]">{draft.campaign_name || "—"}</div>
                                        <div className="text-[10.5px] text-slate-400">Step {draft.step_index}</div>
                                    </td>
                                    <td className="px-3 py-2 text-[12px] text-slate-700">
                                        <div className="truncate max-w-[320px]">{draft.current_revision?.subject || "(no revision)"}</div>
                                        <div className="text-[10.5px] text-slate-400">
                                            {draft.current_revision ? `Revision ${draft.current_revision.revision_no}` : "—"}
                                            {draft.approval ? " · approved" : ""}
                                        </div>
                                    </td>
                                    <td className="px-3 py-2">
                                        <Badge className={QUALITY_STYLE[draft.quality_state] ?? QUALITY_STYLE.pending}>
                                            {draft.quality_state}
                                        </Badge>
                                    </td>
                                    <td className="px-3 py-2">
                                        <Badge className={STATE_STYLE[draft.review_state] ?? STATE_STYLE.pending_review}>
                                            {STATE_LABEL[draft.review_state] ?? draft.review_state}
                                        </Badge>
                                    </td>
                                    <td className="px-3 py-2 text-[11px] text-slate-400 whitespace-nowrap">{when(draft.updated_at)}</td>
                                </tr>
                            ))}
                        </tbody>
                    </table>
                )}
            </PageBody>

            <DraftSheet
                id={openId}
                canReview={canReview}
                canApprove={canApprove}
                onClose={() => setOpenId(null)}
                onReject={() => { setReasonAction("reject"); setReason(""); }}
                onRequestRevision={() => { setReasonAction("request_revision"); setReason(""); }}
            />

            <ReasonDialog
                open={reasonAction !== null}
                title={reasonAction === "reject" ? "Reject this draft" : "Request a revision"}
                description={reasonAction === "reject" ? "The reason is kept on the audit trail." : "Say what should change before this can be approved."}
                value={reason}
                onChange={setReason}
                onClose={() => setReasonAction(null)}
                onSubmit={handleReasonSubmit}
                pending={reject.isPending || requestRevision.isPending}
            />

            {activeCampaign && (
                <ReviewSettingsDialog
                    open={settingsOpen}
                    onClose={() => setSettingsOpen(false)}
                    campaignId={activeCampaign}
                    campaignName={activeCampaignName}
                />
            )}
        </Page>
    );
}

function DraftSheet({
    id,
    canReview,
    canApprove,
    onClose,
    onReject,
    onRequestRevision,
}: {
    id: string | null;
    canReview: boolean;
    canApprove: boolean;
    onClose: () => void;
    onReject: () => void;
    onRequestRevision: () => void;
}) {
    const draft = useControlPlaneDraft(id ?? undefined);
    const approve = useApproveControlPlaneDraft();
    const update = useUpdateControlPlaneDraft();
    const overrideRisk = useOverrideControlPlaneRisk();
    const revokeRisk = useRevokeControlPlaneRisk();
    const verifyContact = useRequestContactVerification();
    const confirm = useConfirm();
    const canManageRisk = usePermission("MANAGE_CAMPAIGNS");
    const [editing, setEditing] = React.useState(false);
    const [subject, setSubject] = React.useState("");
    const [body, setBody] = React.useState("");
    const [riskOpen, setRiskOpen] = React.useState(false);
    const [riskReason, setRiskReason] = React.useState("");
    const [riskHours, setRiskHours] = React.useState(24);
    const [artifactOpen, setArtifactOpen] = React.useState(false);
    const [artifactHTML, setArtifactHTML] = React.useState("");
    const [artifactHours, setArtifactHours] = React.useState(72);
    const [artifactURL, setArtifactURL] = React.useState("");
    const publishArtifact = usePublishControlPlaneArtifact();

    React.useEffect(() => {
        setEditing(false);
    }, [draft.data?.id]);

    React.useEffect(() => {
        if (editing) return;
        setSubject(draft.data?.current_revision?.subject ?? "");
        setBody(draft.data?.current_revision?.body_text ?? "");
    }, [draft.data?.id, draft.data?.current_revision?.subject, draft.data?.current_revision?.body_text, editing]);

    const data = draft.data;
    const revision = data?.current_revision;
    const warnings = (data?.quality?.findings ?? []).filter((f) => f.severity === "warn");
    const blockers = (data?.quality?.findings ?? []).filter((f) => f.severity === "block");
    const verification = (data?.contact?.verification_status || data?.verification_state || "unknown").toLowerCase();
    const activeOverride = data?.eligibility?.checks.find((c) => c.key === "verification" && c.message.startsWith("risk override active"));

    async function saveOverride() {
        if (!data || !riskReason.trim()) return;
        try {
            await overrideRisk.mutateAsync({ id: data.id, reason: riskReason.trim(), hours: riskHours });
            setRiskOpen(false);
            setRiskReason("");
            toast.success("Risk override saved.");
        } catch (err) {
            toast.error(buildError(err as AppError));
        }
    }

    async function publishArtifactURL() {
        if (!data || !artifactHTML.trim()) return;
        try {
            const published = await publishArtifact.mutateAsync({
                html: artifactHTML,
                expires_in_hours: artifactHours,
                campaign_id: data.campaign_id,
            });
            if (data.current_revision) {
                await update.mutateAsync({
                    id: data.id,
                    data: { expected_revision_id: data.current_revision.id, artifact_url: published.url },
                });
            }
            setArtifactURL(published.url);
            setArtifactOpen(false);
            toast.success("Artifact published and attached to this draft.");
        } catch (err) {
            toast.error(buildError(err as AppError));
        }
    }

    async function clearOverride() {
        if (!data) return;
        confirm.show("Clear the active risk override for this draft?", async () => {
            try {
                await revokeRisk.mutateAsync(data.id);
                toast.success("Risk override cleared.");
            } catch (err) {
                toast.error(buildError(err as AppError));
            }
        }, undefined, { tone: "danger", confirmLabel: "Clear override" });
    }

    async function save() {
        if (!canReview || !data || !revision) return;
        try {
            await update.mutateAsync({
                id: data.id,
                data: { expected_revision_id: revision.id, subject, body_text: body },
            });
            setEditing(false);
            toast.success("Revision saved. Approval was reset.");
        } catch (err) {
            toast.error(buildError(err as AppError));
        }
    }

    async function handleApprove() {
        if (!data || !revision || !canApprove) return;
        try {
            if (warnings.length > 0) {
                confirm.show(
                    "This revision has quality warnings. Approve it anyway?",
                    async () => {
                        await approve.mutateAsync({ id: data.id, expectedRevisionId: revision.id, acknowledgeWarnings: true });
                        toast.success("Approved.");
                    },
                    undefined,
                    { tone: "primary", confirmLabel: "Approve anyway" },
                );
                return;
            }
            await approve.mutateAsync({ id: data.id, expectedRevisionId: revision.id, acknowledgeWarnings: false });
            toast.success("Approved.");
        } catch (err) {
            toast.error(buildError(err as AppError));
        }
    }

    return (
        <Sheet open={!!id} onOpenChange={(open) => { if (!open) onClose(); }}>
            <SheetContent className="sm:max-w-2xl p-0 gap-0">
                <SheetHeader className="px-5 py-4 border-b border-slate-200">
                    <SheetTitle className="text-[14px]">{data?.contact?.email ?? "Draft"}</SheetTitle>
                    <SheetDescription className="text-[11.5px]">
                        {data?.contact?.company || "—"} · {data?.campaign_name || "—"} · Step {data?.step_index ?? 1}
                    </SheetDescription>
                    {data && (
                        <div className="flex flex-wrap items-center gap-1.5 pt-2">
                            <Badge className={STATE_STYLE[data.review_state] ?? STATE_STYLE.pending_review}>
                                {STATE_LABEL[data.review_state] ?? data.review_state}
                            </Badge>
                            <Badge className={QUALITY_STYLE[data.quality_state] ?? QUALITY_STYLE.pending}>{data.quality_state}</Badge>
                            {data.eligibility && (
                                <Badge className={data.eligibility.eligible ? QUALITY_STYLE.passed : QUALITY_STYLE.blocked}>
                                    {data.eligibility.eligible ? "Releasable" : "Not releasable"}
                                </Badge>
                            )}
                            {data.approval && (
                                <span className="text-[10.5px] text-slate-400">approved {when(data.approval.approved_at)}</span>
                            )}
                        </div>
                    )}
                </SheetHeader>

                <div className="flex-1 overflow-y-auto px-5 py-4 space-y-5">
                    {draft.isLoading ? (
                        <div className="text-[12px] text-slate-400">Loading draft…</div>
                    ) : !data ? (
                        <div className="text-[12px] text-slate-400">Draft not found.</div>
                    ) : (
                        <>
                            <div className="space-y-2">
                                <div className="flex items-center justify-between">
                                    <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400">Email</span>
                                    <div className="flex items-center gap-1">
                                        {canReview && revision && data.review_state !== "approved" && (
                                            <Button variant="ghost" size="xs" onClick={() => setArtifactOpen(true)}>
                                                Publish artifact
                                            </Button>
                                        )}
                                        {canReview && !editing && revision && data.review_state !== "approved" && (
                                            <Button variant="ghost" size="xs" onClick={() => setEditing(true)}>
                                                <PencilIcon /> Edit
                                            </Button>
                                        )}
                                    </div>
                                </div>
                                {editing ? (
                                    <div className="space-y-2">
                                        <input
                                            value={subject}
                                            onChange={(e) => setSubject(e.target.value)}
                                            className="w-full h-8 rounded-md border border-slate-200 px-2 text-[12.5px] focus:border-sky-400 focus:outline-none focus:ring-2 focus:ring-sky-100"
                                            aria-label="Subject"
                                        />
                                        <textarea
                                            value={body}
                                            onChange={(e) => setBody(e.target.value)}
                                            rows={12}
                                            className="w-full rounded-md border border-slate-200 p-2 text-[12.5px] leading-relaxed focus:border-sky-400 focus:outline-none focus:ring-2 focus:ring-sky-100"
                                            aria-label="Body"
                                        />
                                        <div className="flex items-center gap-1.5">
                                            <Button size="xs" onClick={save} disabled={update.isPending}>Save revision</Button>
                                            <Button variant="ghost" size="xs" onClick={() => setEditing(false)}>Cancel</Button>
                                        </div>
                                    </div>
                                ) : revision ? (
                                    <div className="rounded-lg border border-slate-200 overflow-hidden">
                                        <div className="px-3 py-2 border-b border-slate-200 bg-slate-50/60">
                                            <div className="text-[12.5px] font-medium text-slate-900">{revision.subject}</div>
                                            <div className="text-[10.5px] text-slate-400">Revision {revision.revision_no} · {when(revision.created_at)}</div>
                                        </div>
                                        <pre className="px-3 py-3 text-[12px] leading-relaxed text-slate-700 whitespace-pre-wrap font-sans max-h-[320px] overflow-y-auto">{revision.body_text}</pre>
                                    </div>
                                ) : (
                                    <div className="text-[12px] text-slate-400">No revision yet.</div>
                                )}
                            </div>

                            <div className="space-y-2">
                                <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400">Quality</span>
                                {(data.quality?.findings ?? []).length === 0 ? (
                                    <div className="flex items-center gap-1.5 text-[12px] text-emerald-700">
                                        <CheckCircle2Icon className="size-3.5" /> No findings.
                                    </div>
                                ) : (
                                    <div className="space-y-1.5">
                                        {(data.quality?.findings ?? []).map((finding: ControlPlaneQualityFinding, i) => (
                                            <div key={`${finding.code}-${i}`} className={cn(
                                                "flex items-start gap-2 rounded-md border px-2.5 py-1.5 text-[11.5px]",
                                                finding.severity === "block"
                                                    ? "border-rose-200 bg-rose-50 text-rose-800"
                                                    : "border-amber-200 bg-amber-50 text-amber-800",
                                            )}>
                                                {finding.severity === "block" ? <XIcon className="size-3.5 mt-0.5 shrink-0" /> : <AlertTriangleIcon className="size-3.5 mt-0.5 shrink-0" />}
                                                <span><span className="font-medium">{finding.code}</span> · {finding.message}</span>
                                            </div>
                                        ))}
                                    </div>
                                )}
                            </div>

                            {data.eligibility && (
                                <div className="space-y-2">
                                    <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400">Release checks</span>
                                    <div className="space-y-1">
                                        {data.eligibility.checks.map((check) => (
                                            <div key={check.key} className="flex items-start gap-2 text-[11.5px]">
                                                <span className={cn(
                                                    "mt-1.5 size-1.5 rounded-full shrink-0",
                                                    check.status === "fail" ? "bg-rose-500" : check.status === "warn" ? "bg-amber-500" : "bg-emerald-500",
                                                )} />
                                                <span className="text-slate-600"><span className="font-medium text-slate-800">{check.key}</span> · {check.message}</span>
                                            </div>
                                        ))}
                                    </div>
                                </div>
                            )}

                            {data.approval && (
                                <div className="rounded-md border border-emerald-200 bg-emerald-50/60 px-3 py-2 text-[11.5px] text-emerald-800">
                                    <div className="flex items-center gap-1.5 font-medium"><ShieldCheckIcon className="size-3.5" /> Approved and fingerprinted</div>
                                    <div className="text-emerald-700/80 mt-0.5 break-all">{data.approval.approval_fingerprint}</div>
                                </div>
                            )}
                        </>
                    )}
                </div>

                {(artifactURL || data?.current_revision?.artifact_url) && (
                    <div className="rounded-md border border-slate-200 bg-slate-50 px-3 py-2 text-[11.5px] text-slate-700">
                        <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400">Hosted artifact</span>
                        <a href={artifactURL || data?.current_revision?.artifact_url} target="_blank" rel="noreferrer" className="block truncate text-sky-700 underline">
                            {artifactURL || data?.current_revision?.artifact_url}
                        </a>
                    </div>
                )}

                {data && canManageRisk && verification !== "valid" && (
                    <div className="rounded-md border border-amber-200 bg-amber-50/60 px-3 py-2 text-[11.5px] text-amber-900 space-y-1.5">
                        <div className="font-medium">Recipient risk: {verification}</div>
                        <div className="text-amber-800/90">
                            {activeOverride ? activeOverride.message : "A scoped override can release this draft. Invalid addresses and suppressions are never overridden."}
                        </div>
                        <div className="flex items-center gap-1.5">
                            {canReview && data.contact && (
                                <Button
                                    variant="ghost"
                                    size="xs"
                                    onClick={async () => {
                                        try {
                                            await verifyContact.mutateAsync({ contacts: [data.contact_id], action: "verify" });
                                            toast.success("Verification queued.");
                                        } catch (err) {
                                            toast.error(buildError(err as AppError));
                                        }
                                    }}
                                    disabled={verifyContact.isPending}
                                >
                                    Verify now
                                </Button>
                            )}
                            <Button variant="outline" size="xs" onClick={() => setRiskOpen(true)}>
                                <ShieldCheckIcon /> {activeOverride ? "Replace override" : "Override risk"}
                            </Button>
                            {activeOverride && (
                                <Button variant="ghost" size="xs" onClick={clearOverride} disabled={revokeRisk.isPending}>
                                    Clear override
                                </Button>
                            )}
                        </div>
                    </div>
                )}

                {data && (canReview || canApprove) && !editing && (
                    <div className="border-t border-slate-200 px-5 py-3 flex items-center gap-1.5">
                        {canApprove && data.review_state !== "approved" && (
                            <Button size="sm" onClick={handleApprove} disabled={approve.isPending || blockers.length > 0}>
                                <CheckIcon /> Approve
                            </Button>
                        )}
                        {warnings.length > 0 && data.review_state !== "approved" && (
                            <span className="text-[10.5px] text-amber-600">{warnings.length} warning{warnings.length === 1 ? "" : "s"}</span>
                        )}
                        {canReview && (
                            <div className="ml-auto flex items-center gap-1.5">
                                <Button variant="outline" size="sm" onClick={onRequestRevision}>Request revision</Button>
                                <Button variant="outline" size="sm" className="text-rose-600 border-rose-200 hover:bg-rose-50" onClick={onReject}>Reject</Button>
                            </div>
                        )}
                    </div>
                )}

                <Dialog open={artifactOpen} onOpenChange={setArtifactOpen}>
                    <DialogContent className="sm:max-w-lg">
                        <DialogHeader>
                            <DialogTitle>Publish hosted artifact</DialogTitle>
                            <DialogDescription>
                                Sanitized HTML behind a random capability link. The link is attached to this draft as {"{{artifact_link}}"}.
                            </DialogDescription>
                        </DialogHeader>
                        <div className="space-y-3 pt-1">
                            <Textarea
                                value={artifactHTML}
                                onChange={(e) => setArtifactHTML(e.target.value)}
                                placeholder="<html>...</html>"
                                rows={8}
                                className="font-mono text-[12px]"
                            />
                            <div className="space-y-1">
                                <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400">Hours</span>
                                <NumberInput value={artifactHours} onChange={setArtifactHours} min={1} max={720} suffix="hours" />
                            </div>
                            <div className="flex justify-end gap-1.5 pt-1">
                                <Button variant="outline" size="sm" onClick={() => setArtifactOpen(false)}>Cancel</Button>
                                <Button size="sm" onClick={publishArtifactURL} disabled={!artifactHTML.trim() || publishArtifact.isPending || update.isPending}>
                                    Publish and attach
                                </Button>
                            </div>
                        </div>
                    </DialogContent>
                </Dialog>

                <Dialog open={riskOpen} onOpenChange={setRiskOpen}>
                    <DialogContent>
                        <DialogHeader>
                            <DialogTitle>Risk override</DialogTitle>
                            <DialogDescription>
                                This exception is scoped to this draft and expires. It never covers a confirmed invalid address or a suppression.
                            </DialogDescription>
                        </DialogHeader>
                        <div className="space-y-3 pt-1">
                            <div className="space-y-1">
                                <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400">Reason</span>
                                <TextInput value={riskReason} onChange={setRiskReason} placeholder="Why is this recipient safe to contact?" autoFocus />
                            </div>
                            <div className="space-y-1">
                                <span className="text-[10px] uppercase tracking-[0.14em] text-slate-400">Hours</span>
                                <NumberInput value={riskHours} onChange={setRiskHours} min={1} max={720} suffix="hours" />
                            </div>
                            <div className="flex justify-end gap-1.5 pt-1">
                                <Button variant="outline" size="sm" onClick={() => setRiskOpen(false)}>Cancel</Button>
                                <Button size="sm" onClick={saveOverride} disabled={!riskReason.trim() || overrideRisk.isPending}>
                                    Save override
                                </Button>
                            </div>
                        </div>
                    </DialogContent>
                </Dialog>
            </SheetContent>
        </Sheet>
    );
}

function ReasonDialog({
    open, title, description, value, onChange, onClose, onSubmit, pending,
}: {
    open: boolean;
    title: string;
    description: string;
    value: string;
    onChange: (v: string) => void;
    onClose: () => void;
    onSubmit: () => void;
    pending: boolean;
}) {
    return (
        <Dialog open={open} onOpenChange={(next) => { if (!next) onClose(); }}>
            <DialogContent className="sm:max-w-md">
                <DialogHeader>
                    <DialogTitle className="text-[15px]">{title}</DialogTitle>
                    <DialogDescription className="text-[12px]">{description}</DialogDescription>
                </DialogHeader>
                <textarea
                    value={value}
                    onChange={(e) => onChange(e.target.value)}
                    rows={4}
                    autoFocus
                    className="w-full rounded-md border border-slate-200 p-2 text-[12.5px] focus:border-sky-400 focus:outline-none focus:ring-2 focus:ring-sky-100"
                    placeholder="Reason"
                />
                <div className="flex justify-end gap-1.5">
                    <Button variant="ghost" size="sm" onClick={onClose}>Cancel</Button>
                    <Button size="sm" onClick={onSubmit} disabled={pending || !value.trim()}>Submit</Button>
                </div>
            </DialogContent>
        </Dialog>
    );
}

function ReviewSettingsDialog({
    open, onClose, campaignId, campaignName,
}: {
    open: boolean;
    onClose: () => void;
    campaignId: string;
    campaignName: string;
}) {
    const settings = useControlPlaneSettings(open ? campaignId : undefined);
    const policies = useControlPlanePolicies(open);
    const save = useUpdateControlPlaneSettings();
    const [qualityPolicy, setQualityPolicy] = React.useState("");
    const [riskPolicy, setRiskPolicy] = React.useState("");
    const [enabled, setEnabled] = React.useState(false);
    const [shadow, setShadow] = React.useState(false);
    const [scope, setScope] = React.useState<"all_steps" | "first_step">("all_steps");
    const [verification, setVerification] = React.useState(true);
    const [quality, setQuality] = React.useState(true);

    React.useEffect(() => {
        if (!settings.data) return;
        setEnabled(settings.data.enabled);
        setShadow(settings.data.shadow);
        setScope(settings.data.review_scope);
        setVerification(settings.data.require_verification);
        setQuality(settings.data.require_quality);
        setQualityPolicy(settings.data.quality_policy_id ?? "");
        setRiskPolicy(settings.data.risk_policy_id ?? "");
    }, [settings.data]);

    async function submit() {
        try {
            await save.mutateAsync({
                campaignId,
                data: {
                    enabled, shadow, review_scope: scope, require_verification: verification, require_quality: quality,
                    quality_policy_id: qualityPolicy || "00000000-0000-0000-0000-000000000000",
                    risk_policy_id: riskPolicy || "00000000-0000-0000-0000-000000000000",
                },
            });
            toast.success("Review settings saved.");
            onClose();
        } catch (err) {
            toast.error(buildError(err as AppError));
        }
    }

    return (
        <Dialog open={open} onOpenChange={(next) => { if (!next) onClose(); }}>
            <DialogContent className="sm:max-w-md">
                <DialogHeader>
                    <DialogTitle className="text-[15px]">Review settings</DialogTitle>
                    <DialogDescription className="text-[12px]">{campaignName}</DialogDescription>
                </DialogHeader>
                <div className="space-y-3">
                    <label className="flex items-start gap-2.5 rounded-md border border-slate-200 p-3">
                        <Checkbox checked={enabled} onChange={(e) => setEnabled(e.target.checked)} className="mt-0.5" />
                        <span>
                            <span className="block text-[12.5px] font-medium text-slate-900">Require approval before sending</span>
                            <span className="block text-[11px] text-slate-500">A recipient receives only an approved revision. Unapproved drafts park the send.</span>
                        </span>
                    </label>
                    <label className="flex items-start gap-2.5 rounded-md border border-slate-200 p-3">
                        <Checkbox checked={shadow} onChange={(e) => setShadow(e.target.checked)} className="mt-0.5" />
                        <span>
                            <span className="block text-[12.5px] font-medium text-slate-900">Observe only (shadow mode)</span>
                            <span className="block text-[11px] text-slate-500">Render and evaluate every send without holding it. Use this before turning enforcement on.</span>
                        </span>
                    </label>
                    <label className="block space-y-1">
                        <span className="text-[11px] font-medium text-slate-600">Review scope</span>
                        <select
                            value={scope}
                            onChange={(e) => setScope(e.target.value as "all_steps" | "first_step")}
                            className="w-full h-8 rounded-md border border-slate-200 bg-white px-2 text-[12px] focus:border-sky-400 focus:outline-none focus:ring-2 focus:ring-sky-100"
                        >
                            <option value="all_steps">Every step</option>
                            <option value="first_step">First contact only</option>
                        </select>
                    </label>
                    <label className="flex items-start gap-2.5 rounded-md border border-slate-200 p-3">
                        <Checkbox checked={verification} onChange={(e) => setVerification(e.target.checked)} className="mt-0.5" />
                        <span>
                            <span className="block text-[12.5px] font-medium text-slate-900">Require recipient verification</span>
                            <span className="block text-[11px] text-slate-500">Unknown is a warning; risky or invalid blocks approval.</span>
                        </span>
                    </label>
                    <label className="block space-y-1">
                        <span className="text-[11px] font-medium text-slate-600">Quality policy</span>
                        <select
                            value={qualityPolicy}
                            onChange={(e) => setQualityPolicy(e.target.value)}
                            className="w-full h-8 rounded-md border border-slate-200 bg-white px-2 text-[12px] focus:border-sky-400 focus:outline-none focus:ring-2 focus:ring-sky-100"
                        >
                            <option value="">Workspace default</option>
                            {(policies.data ?? []).filter((p) => p.kind === "quality").map((p) => (
                                <option key={p.id} value={p.id}>{p.name} v{p.version}</option>
                            ))}
                        </select>
                    </label>
                    <label className="block space-y-1">
                        <span className="text-[11px] font-medium text-slate-600">Risk policy</span>
                        <select
                            value={riskPolicy}
                            onChange={(e) => setRiskPolicy(e.target.value)}
                            className="w-full h-8 rounded-md border border-slate-200 bg-white px-2 text-[12px] focus:border-sky-400 focus:outline-none focus:ring-2 focus:ring-sky-100"
                        >
                            <option value="">Workspace default</option>
                            {(policies.data ?? []).filter((p) => p.kind === "risk").map((p) => (
                                <option key={p.id} value={p.id}>{p.name} v{p.version}</option>
                            ))}
                        </select>
                    </label>
                    <label className="flex items-start gap-2.5 rounded-md border border-slate-200 p-3">
                        <Checkbox checked={quality} onChange={(e) => setQuality(e.target.checked)} className="mt-0.5" />
                        <span>
                            <span className="block text-[12.5px] font-medium text-slate-900">Run quality checks</span>
                            <span className="block text-[11px] text-slate-500">Placeholders, opt-out, header injection, money, links and length.</span>
                        </span>
                    </label>
                </div>
                <div className="flex justify-end gap-1.5">
                    <Button variant="ghost" size="sm" onClick={onClose}>Cancel</Button>
                    <Button size="sm" onClick={submit} disabled={save.isPending}>Save settings</Button>
                </div>
            </DialogContent>
        </Dialog>
    );
}
