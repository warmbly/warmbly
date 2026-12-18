export type ReviewState = "pending_review" | "approved" | "rejected" | "revision_requested";
export type QualityState = "pending" | "passed" | "warned" | "blocked" | "error";

export interface ControlPlaneCampaignSettings {
    campaign_id: string;
    organization_id: string;
    enabled: boolean;
    shadow: boolean;
    review_scope: "all_steps" | "first_step";
    require_verification: boolean;
    require_quality: boolean;
    version: number;
    quality_policy_id?: string;
    risk_policy_id?: string;
}

export interface ControlPlaneContact {
    id: string;
    email: string;
    first_name: string;
    last_name: string;
    company: string;
    subscribed: boolean;
    verification_status: string;
    custom_fields?: Record<string, string>;
}

export interface ControlPlaneRevision {
    id: string;
    draft_id: string;
    revision_no: number;
    recipient_email: string;
    sender_account_id?: string;
    from_name: string;
    reply_to: string;
    subject: string;
    body_text: string;
    body_html?: string;
    artifact_url?: string;
    content_hash: string;
    created_at: string | Date;
}

export interface ControlPlaneApproval {
    id: string;
    draft_id: string;
    revision_id: string;
    approval_fingerprint: string;
    approved_by?: string;
    approved_at: string | Date;
    warnings_ack: string[];
}

export interface ControlPlaneQualityFinding {
    code: string;
    severity: "block" | "warn" | string;
    message: string;
}

export interface ControlPlaneQualityRun {
    id: string;
    quality_state: QualityState;
    findings: ControlPlaneQualityFinding[];
    judge_state: string;
    judge_findings: ControlPlaneQualityFinding[];
    created_at: string | Date;
}

export interface ControlPlaneEligibilityCheck {
    key: string;
    status: "pass" | "warn" | "fail" | string;
    message: string;
}

export interface ControlPlaneEligibility {
    eligible: boolean;
    checks: ControlPlaneEligibilityCheck[];
}

export interface ControlPlaneDraft {
    id: string;
    organization_id: string;
    campaign_id: string;
    campaign_name?: string;
    contact_id: string;
    sequence_id?: string;
    step_index: number;
    source: string;
    source_system: string;
    source_external_id: string;
    current_revision_id?: string;
    review_state: ReviewState;
    quality_state: QualityState;
    verification_state: string;
    priority: number;
    created_at: string | Date;
    updated_at: string | Date;
    current_revision?: ControlPlaneRevision;
    approval?: ControlPlaneApproval;
    quality?: ControlPlaneQualityRun;
    eligibility?: ControlPlaneEligibility;
    contact?: ControlPlaneContact;
}

export interface ControlPlaneRiskOverride {
    id: string;
    draft_id: string;
    reason: string;
    created_by?: string;
    expires_at: string | Date;
    revoked_at?: string | Date;
    created_at: string | Date;
}

export interface ControlPlaneDraftFilter {
    campaign_id?: string;
    review_state?: string;
    quality_state?: string;
    q?: string;
    limit?: number;
}

export interface ControlPlaneCoverage {
    step_index: number;
    total: number;
    approved: number;
}

export interface ControlPlanePolicy {
    id: string;
    organization_id: string;
    kind: "quality" | "risk";
    name: string;
    version: number;
    config: Record<string, unknown>;
    created_at: string | Date;
}

export interface ControlPlaneMetrics {
    sent: number;
    hard_bounced: number;
    soft_bounced: number;
    complained: number;
    hard_bounce_rate: number;
    soft_bounce_rate: number;
    complaint_rate: number;
    sample_size: number;
    window_days: number;
    last_event_at?: string | Date;
}
