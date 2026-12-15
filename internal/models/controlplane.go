package models

import (
	"encoding/json"
	"time"

	"github.com/google/uuid"
)

// Control-plane review states. These describe the human decision on one
// recipient's draft; campaign status remains Warmbly's own lifecycle.
const (
	ControlPlanePendingReview     = "pending_review"
	ControlPlaneApproved          = "approved"
	ControlPlaneRejected          = "rejected"
	ControlPlaneRevisionRequested = "revision_requested"

	ControlPlaneQualityPending = "pending"
	ControlPlaneQualityPassed  = "passed"
	ControlPlaneQualityWarned  = "warned"
	ControlPlaneQualityBlocked = "blocked"
	ControlPlaneQualityError   = "error"

	ControlPlaneJudgeSkipped = "skipped"
	ControlPlaneJudgePassed  = "passed"
	ControlPlaneJudgeWarned  = "warned"
	ControlPlaneJudgeBlocked = "blocked"
	ControlPlaneJudgeError   = "error"

	ControlPlaneScopeAllSteps   = "all_steps"
	ControlPlaneScopeFirstStep  = "first_step"
	ControlPlaneDefaultStep     = 1
	ControlPlaneMaxSubjectChars = 998
	ControlPlaneMaxBodyChars    = 200_000
)

// ControlPlaneCampaignSettings turns review mode on for one campaign. The row
// is deliberately separate from campaigns so upstream campaign changes do not
// rewrite this table.
type ControlPlaneCampaignSettings struct {
	CampaignID     uuid.UUID `json:"campaign_id"`
	OrganizationID uuid.UUID `json:"organization_id"`
	Enabled        bool      `json:"enabled"`
	// Shadow renders and evaluates every send but does not hold it.
	Shadow              bool   `json:"shadow"`
	ReviewScope         string `json:"review_scope"`
	RequireVerification bool   `json:"require_verification"`
	RequireQuality      bool   `json:"require_quality"`
	// Version is bumped on every settings write; an approval is bound to the
	// version it was reviewed under.
	Version         int        `json:"version"`
	QualityPolicyID *uuid.UUID `json:"quality_policy_id,omitempty"`
	RiskPolicyID    *uuid.UUID `json:"risk_policy_id,omitempty"`
	CreatedAt       time.Time  `json:"created_at"`
	UpdatedAt       time.Time  `json:"updated_at"`
}

// ControlPlaneDraft is one recipient's reviewable email. A draft has immutable
// revisions; approving one revision is what makes its content releasable.
type ControlPlaneDraft struct {
	ID                uuid.UUID  `json:"id"`
	OrganizationID    uuid.UUID  `json:"organization_id"`
	CampaignID        uuid.UUID  `json:"campaign_id"`
	ContactID         uuid.UUID  `json:"contact_id"`
	SequenceID        *uuid.UUID `json:"sequence_id,omitempty"`
	StepIndex         int        `json:"step_index"`
	Source            string     `json:"source"`
	SourceSystem      string     `json:"source_system"`
	SourceExternalID  string     `json:"source_external_id"`
	CurrentRevisionID *uuid.UUID `json:"current_revision_id,omitempty"`
	ReviewState       string     `json:"review_state"`
	QualityState      string     `json:"quality_state"`
	VerificationState string     `json:"verification_state"`
	Priority          int        `json:"priority"`
	CreatedAt         time.Time  `json:"created_at"`
	UpdatedAt         time.Time  `json:"updated_at"`

	// Hydrated by reads.
	CurrentRevision *ControlPlaneRevision       `json:"current_revision,omitempty"`
	Approval        *ControlPlaneApproval       `json:"approval,omitempty"`
	Quality         *ControlPlaneQualityRun     `json:"quality,omitempty"`
	Eligibility     *ControlPlaneEligibility    `json:"eligibility,omitempty"`
	Contact         *ControlPlaneContactSummary `json:"contact,omitempty"`
	CampaignName    string                      `json:"campaign_name,omitempty"`
}

// ControlPlaneContactSummary is the recipient information the review UI needs.
type ControlPlaneContactSummary struct {
	ID           uuid.UUID         `json:"id"`
	Email        string            `json:"email"`
	FirstName    string            `json:"first_name"`
	LastName     string            `json:"last_name"`
	Company      string            `json:"company"`
	Subscribed   bool              `json:"subscribed"`
	Verification string            `json:"verification_status"`
	CustomFields map[string]string `json:"custom_fields,omitempty"`
}

// ControlPlaneRevision is immutable content. A change creates revision N+1 and
// revokes the approval of revision N.
type ControlPlaneRevision struct {
	ID              uuid.UUID      `json:"id"`
	DraftID         uuid.UUID      `json:"draft_id"`
	RevisionNo      int            `json:"revision_no"`
	RecipientEmail  string         `json:"recipient_email"`
	SenderAccountID *uuid.UUID     `json:"sender_account_id,omitempty"`
	FromName        string         `json:"from_name"`
	ReplyTo         string         `json:"reply_to"`
	Subject         string         `json:"subject"`
	BodyText        string         `json:"body_text"`
	BodyHTML        *string        `json:"body_html,omitempty"`
	ArtifactURL     *string        `json:"artifact_url,omitempty"`
	RenderContext   map[string]any `json:"render_context,omitempty"`
	ContentHash     string         `json:"content_hash"`
	CreatedBy       *uuid.UUID     `json:"created_by,omitempty"`
	CreatedAt       time.Time      `json:"created_at"`
}

// ControlPlaneApproval binds a human decision to exact content.
type ControlPlaneApproval struct {
	ID                  uuid.UUID  `json:"id"`
	DraftID             uuid.UUID  `json:"draft_id"`
	RevisionID          uuid.UUID  `json:"revision_id"`
	ApprovalFingerprint string     `json:"approval_fingerprint"`
	ApprovedBy          *uuid.UUID `json:"approved_by,omitempty"`
	ApprovedAt          time.Time  `json:"approved_at"`
	WarningsAck         []string   `json:"warnings_ack"`
	RevokedAt           *time.Time `json:"revoked_at,omitempty"`
	RevokedBy           *uuid.UUID `json:"revoked_by,omitempty"`
	RevokeReason        string     `json:"revoke_reason,omitempty"`
}

// ControlPlaneQualityFinding is one deterministic check result.
type ControlPlaneQualityFinding struct {
	Code     string `json:"code"`
	Severity string `json:"severity"`
	Message  string `json:"message"`
	Field    string `json:"field,omitempty"`
}

// ControlPlaneQualityRun is the persisted result of the pre-approval gates.
type ControlPlaneQualityRun struct {
	ID            uuid.UUID                    `json:"id"`
	DraftID       uuid.UUID                    `json:"draft_id"`
	RevisionID    uuid.UUID                    `json:"revision_id"`
	QualityState  string                       `json:"quality_state"`
	Findings      []ControlPlaneQualityFinding `json:"findings"`
	JudgeState    string                       `json:"judge_state"`
	JudgeFindings []ControlPlaneQualityFinding `json:"judge_findings"`
	CreatedAt     time.Time                    `json:"created_at"`
}

// ControlPlaneEligibilityCheck is one release gate result.
type ControlPlaneEligibilityCheck struct {
	Key     string `json:"key"`
	Status  string `json:"status"`
	Message string `json:"message"`
}

// ControlPlaneEligibility answers whether the current revision may be sent.
type ControlPlaneEligibility struct {
	Eligible bool                           `json:"eligible"`
	Checks   []ControlPlaneEligibilityCheck `json:"checks"`
}

// ControlPlaneReviewEvent is the audit spine for review actions.
type ControlPlaneReviewEvent struct {
	ID             uuid.UUID      `json:"id"`
	OrganizationID uuid.UUID      `json:"organization_id"`
	CampaignID     *uuid.UUID     `json:"campaign_id,omitempty"`
	DraftID        *uuid.UUID     `json:"draft_id,omitempty"`
	RevisionID     *uuid.UUID     `json:"revision_id,omitempty"`
	ActorID        *uuid.UUID     `json:"actor_id,omitempty"`
	Action         string         `json:"action"`
	Reason         string         `json:"reason,omitempty"`
	Detail         map[string]any `json:"detail,omitempty"`
	CreatedAt      time.Time      `json:"created_at"`
}

// ControlPlaneDraftInput creates a draft and its first revision.
type ControlPlaneDraftInput struct {
	CampaignID       uuid.UUID      `json:"campaign_id"`
	ContactID        *uuid.UUID     `json:"contact_id,omitempty"`
	RecipientEmail   string         `json:"recipient_email,omitempty"`
	SequenceID       *uuid.UUID     `json:"sequence_id,omitempty"`
	StepIndex        int            `json:"step_index,omitempty"`
	Source           string         `json:"source,omitempty"`
	SourceSystem     string         `json:"source_system,omitempty"`
	SourceExternalID string         `json:"source_external_id,omitempty"`
	SenderAccountID  *uuid.UUID     `json:"sender_account_id,omitempty"`
	FromName         string         `json:"from_name,omitempty"`
	ReplyTo          string         `json:"reply_to,omitempty"`
	Subject          string         `json:"subject"`
	BodyText         string         `json:"body_text"`
	BodyHTML         string         `json:"body_html,omitempty"`
	ArtifactURL      string         `json:"artifact_url,omitempty"`
	Priority         int            `json:"priority,omitempty"`
	RenderContext    map[string]any `json:"render_context,omitempty"`
}

// ControlPlaneDraftUpdate creates a new revision. ExpectedRevisionID enforces
// compare-and-swap so two reviewers cannot silently overwrite each other.
type ControlPlaneDraftUpdate struct {
	ExpectedRevisionID *uuid.UUID `json:"expected_revision_id"`
	SenderAccountID    *uuid.UUID `json:"sender_account_id,omitempty"`
	FromName           *string    `json:"from_name,omitempty"`
	ReplyTo            *string    `json:"reply_to,omitempty"`
	Subject            *string    `json:"subject,omitempty"`
	BodyText           *string    `json:"body_text,omitempty"`
	BodyHTML           *string    `json:"body_html,omitempty"`
	ArtifactURL        *string    `json:"artifact_url,omitempty"`
}

// ControlPlaneApproveInput names the revision being approved.
type ControlPlaneApproveInput struct {
	ExpectedRevisionID  uuid.UUID `json:"expected_revision_id"`
	AcknowledgeWarnings bool      `json:"acknowledge_warnings"`
}

// ControlPlaneRejectInput carries the audit reason.
type ControlPlaneRejectInput struct {
	ExpectedRevisionID uuid.UUID `json:"expected_revision_id"`
	Reason             string    `json:"reason"`
}

// ControlPlaneSettingsInput is the campaign review-mode toggle.
type ControlPlaneSettingsInput struct {
	Enabled             *bool      `json:"enabled"`
	Shadow              *bool      `json:"shadow"`
	ReviewScope         *string    `json:"review_scope"`
	RequireVerification *bool      `json:"require_verification"`
	RequireQuality      *bool      `json:"require_quality"`
	QualityPolicyID     *uuid.UUID `json:"quality_policy_id,omitempty"`
	RiskPolicyID        *uuid.UUID `json:"risk_policy_id,omitempty"`
}

// ControlPlaneDraftFilter is the queue query.
type ControlPlaneDraftFilter struct {
	CampaignID   string
	ReviewState  string
	QualityState string
	Search       string
	Limit        int
}

// ControlPlaneReleaseDecision is what the send path receives. The approved
// revision's content is authoritative; the fingerprint is rechecked at send.
type ControlPlaneReleaseDecision struct {
	// Shadow means the send is evaluated but not held.
	Shadow          bool                  `json:"shadow"`
	Approved        bool                  `json:"approved"`
	Reason          string                `json:"reason,omitempty"`
	Fingerprint     string                `json:"fingerprint,omitempty"`
	Revision        *ControlPlaneRevision `json:"revision,omitempty"`
	DraftID         uuid.UUID             `json:"draft_id,omitempty"`
	ApprovalID      uuid.UUID             `json:"approval_id,omitempty"`
	SettingsVersion int                   `json:"settings_version,omitempty"`
}

// ControlPlaneRiskOverride is a scoped, expiring exception to a recipient
// risk verdict. It can never cover suppression or a confirmed invalid address.
type ControlPlaneRiskOverride struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"organization_id"`
	DraftID        uuid.UUID  `json:"draft_id"`
	Reason         string     `json:"reason"`
	CreatedBy      *uuid.UUID `json:"created_by,omitempty"`
	ExpiresAt      time.Time  `json:"expires_at"`
	RevokedAt      *time.Time `json:"revoked_at,omitempty"`
	CreatedAt      time.Time  `json:"created_at"`
}

type ControlPlaneRiskOverrideInput struct {
	Reason         string `json:"reason" binding:"required"`
	ExpiresInHours int    `json:"expires_in_hours"`
}

type ControlPlaneBulkApproveItem struct {
	DraftID    uuid.UUID `json:"draft_id" binding:"required"`
	RevisionID uuid.UUID `json:"revision_id" binding:"required"`
}

type ControlPlaneBulkApproveInput struct {
	Items []ControlPlaneBulkApproveItem `json:"items" binding:"required"`
}

type ControlPlaneBulkApproveResult struct {
	DraftID uuid.UUID `json:"draft_id"`
	Status  string    `json:"status"`
	Error   string    `json:"error,omitempty"`
}

type ControlPlaneIngestResult struct {
	Draft     *ControlPlaneDraft `json:"draft"`
	Duplicate bool               `json:"duplicate"`
}

type ControlPlanePolicy struct {
	ID             uuid.UUID       `json:"id"`
	OrganizationID uuid.UUID       `json:"organization_id"`
	Kind           string          `json:"kind"`
	Name           string          `json:"name"`
	Version        int             `json:"version"`
	Config         json.RawMessage `json:"config"`
	CreatedBy      *uuid.UUID      `json:"created_by,omitempty"`
	CreatedAt      time.Time       `json:"created_at"`
}

type ControlPlanePolicyInput struct {
	Kind   string          `json:"kind" binding:"required"`
	Name   string          `json:"name" binding:"required"`
	Config json.RawMessage `json:"config"`
}

type ControlPlaneArtifact struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"organization_id"`
	CampaignID     *uuid.UUID `json:"campaign_id,omitempty"`
	TokenHash      string     `json:"-"`
	HTML           string     `json:"-"`
	CreatedBy      *uuid.UUID `json:"created_by,omitempty"`
	ExpiresAt      time.Time  `json:"expires_at"`
	RevokedAt      *time.Time `json:"revoked_at,omitempty"`
	CreatedAt      time.Time  `json:"created_at"`
}

type ControlPlaneArtifactInput struct {
	CampaignID     *uuid.UUID `json:"campaign_id,omitempty"`
	HTML           string     `json:"html" binding:"required"`
	ExpiresInHours int        `json:"expires_in_hours"`
}

type ControlPlaneArtifactResult struct {
	Artifact *ControlPlaneArtifact `json:"artifact"`
	URL      string                `json:"url"`
	Token    string                `json:"token"`
}

type ControlPlaneMetrics struct {
	Sent           int        `json:"sent"`
	HardBounced    int        `json:"hard_bounced"`
	SoftBounced    int        `json:"soft_bounced"`
	Complained     int        `json:"complained"`
	HardBounceRate float64    `json:"hard_bounce_rate"`
	SoftBounceRate float64    `json:"soft_bounce_rate"`
	ComplaintRate  float64    `json:"complaint_rate"`
	SampleSize     int        `json:"sample_size"`
	WindowDays     int        `json:"window_days"`
	LastEventAt    *time.Time `json:"last_event_at,omitempty"`
}
