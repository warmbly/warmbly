import Request from "../../Request";
import type {
    ControlPlaneCampaignSettings,
    ControlPlaneCoverage,
    ControlPlaneDraft,
    ControlPlaneDraftFilter,
    ControlPlaneEligibility,
    ControlPlaneMetrics,
    ControlPlanePolicy,
    ControlPlaneRiskOverride,
} from "@/lib/api/models/app/controlplane/ControlPlane";

export async function listControlPlaneDrafts(filter: ControlPlaneDraftFilter): Promise<ControlPlaneDraft[]> {
    const params = new URLSearchParams();
    if (filter.campaign_id) params.set("campaign_id", filter.campaign_id);
    if (filter.review_state) params.set("review_state", filter.review_state);
    if (filter.quality_state) params.set("quality_state", filter.quality_state);
    if (filter.q) params.set("q", filter.q);
    if (filter.limit) params.set("limit", String(filter.limit));
    const res = await Request<{ data: ControlPlaneDraft[] }>({
        method: "GET", url: `/controlplane/drafts?${params.toString()}`, authorization: true,
    });
    return res.data ?? [];
}

export async function getControlPlaneDraft(id: string): Promise<ControlPlaneDraft> {
    return Request<ControlPlaneDraft>({ method: "GET", url: `/controlplane/drafts/${id}`, authorization: true });
}

export async function updateControlPlaneDraft(id: string, data: {
    expected_revision_id?: string;
    subject?: string;
    body_text?: string;
    from_name?: string;
    reply_to?: string;
    artifact_url?: string;
}): Promise<ControlPlaneDraft> {
    return Request<ControlPlaneDraft>({ method: "PATCH", url: `/controlplane/drafts/${id}`, data, authorization: true });
}

export async function approveControlPlaneDraft(id: string, expectedRevisionId: string, acknowledgeWarnings: boolean): Promise<ControlPlaneDraft> {
    return Request<ControlPlaneDraft>({
        method: "POST", url: `/controlplane/drafts/${id}/approve`,
        data: { expected_revision_id: expectedRevisionId, acknowledge_warnings: acknowledgeWarnings }, authorization: true,
    });
}

export async function rejectControlPlaneDraft(id: string, expectedRevisionId: string, reason: string): Promise<ControlPlaneDraft> {
    return Request<ControlPlaneDraft>({
        method: "POST", url: `/controlplane/drafts/${id}/reject`,
        data: { expected_revision_id: expectedRevisionId, reason }, authorization: true,
    });
}

export async function requestControlPlaneRevision(id: string, expectedRevisionId: string, reason: string): Promise<ControlPlaneDraft> {
    return Request<ControlPlaneDraft>({
        method: "POST", url: `/controlplane/drafts/${id}/request-revision`,
        data: { expected_revision_id: expectedRevisionId, reason }, authorization: true,
    });
}

export async function getControlPlaneEligibility(id: string): Promise<ControlPlaneEligibility> {
    return Request<ControlPlaneEligibility>({ method: "GET", url: `/controlplane/drafts/${id}/eligibility`, authorization: true });
}

export async function getControlPlaneSettings(campaignId: string): Promise<ControlPlaneCampaignSettings> {
    return Request<ControlPlaneCampaignSettings>({ method: "GET", url: `/controlplane/campaigns/${campaignId}/settings`, authorization: true });
}

export async function updateControlPlaneSettings(campaignId: string, data: {
    enabled?: boolean;
    shadow?: boolean;
    review_scope?: "all_steps" | "first_step";
    require_verification?: boolean;
    require_quality?: boolean;
    quality_policy_id?: string;
    risk_policy_id?: string;
}): Promise<ControlPlaneCampaignSettings> {
    return Request<ControlPlaneCampaignSettings>({ method: "PUT", url: `/controlplane/campaigns/${campaignId}/settings`, data, authorization: true });
}

export async function getControlPlaneCoverage(campaignId: string, stepIndex = 1): Promise<ControlPlaneCoverage> {
    return Request<ControlPlaneCoverage>({
        method: "GET", url: `/controlplane/campaigns/${campaignId}/coverage?step_index=${stepIndex}`, authorization: true,
    });
}

export async function overrideControlPlaneRisk(id: string, data: { reason: string; expires_in_hours?: number }): Promise<ControlPlaneRiskOverride> {
    return Request<ControlPlaneRiskOverride>({
        method: "POST", url: `/controlplane/drafts/${id}/risk-override`, data, authorization: true,
    });
}

export async function revokeControlPlaneRisk(id: string): Promise<void> {
    await Request<void>({ method: "DELETE", url: `/controlplane/drafts/${id}/risk-override`, authorization: true });
}

export interface ControlPlaneBulkApproveItem {
    draft_id: string;
    revision_id: string;
}

export interface ControlPlaneBulkApproveResult {
    draft_id: string;
    status: "approved" | "failed" | string;
    error?: string;
}

export async function bulkApproveControlPlaneDrafts(items: ControlPlaneBulkApproveItem[]): Promise<ControlPlaneBulkApproveResult[]> {
    const res = await Request<{ data: ControlPlaneBulkApproveResult[] }>({
        method: "POST", url: "/controlplane/drafts/bulk-approve", data: { items }, authorization: true,
    });
    return res.data ?? [];
}

export async function listControlPlanePolicies(kind?: "quality" | "risk"): Promise<ControlPlanePolicy[]> {
    const q = kind ? `?kind=${kind}` : "";
    const res = await Request<{ data: ControlPlanePolicy[] }>({
        method: "GET", url: `/controlplane/policies${q}`, authorization: true,
    });
    return res.data ?? [];
}

export interface ControlPlaneArtifactResult {
    artifact: { id: string; expires_at: string | Date; created_at: string | Date };
    url: string;
    token: string;
}

export async function publishControlPlaneArtifact(data: { html: string; expires_in_hours?: number; campaign_id?: string }): Promise<ControlPlaneArtifactResult> {
    return Request<ControlPlaneArtifactResult>({ method: "POST", url: "/controlplane/artifacts", data, authorization: true });
}

export async function revokeControlPlaneArtifact(id: string): Promise<void> {
    await Request<void>({ method: "DELETE", url: `/controlplane/artifacts/${id}`, authorization: true });
}

export async function getControlPlaneMetrics(campaignId: string, windowDays = 30): Promise<ControlPlaneMetrics> {
    return Request<ControlPlaneMetrics>({ method: "GET", url: `/controlplane/campaigns/${campaignId}/metrics?window_days=${windowDays}`, authorization: true });
}
