// Package controlplane adds per-recipient review and content-bound approval to
// Warmbly campaigns. It is deliberately separate from the campaign/sequence
// services: the only integration point is the release check the send worker
// calls before it reserves a send.
package controlplane

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/microcosm-cc/bluemonday"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

type Service interface {
	Settings(ctx context.Context, orgID, campaignID uuid.UUID) (*models.ControlPlaneCampaignSettings, *errx.Error)
	UpdateSettings(ctx context.Context, orgID, campaignID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneSettingsInput) (*models.ControlPlaneCampaignSettings, *errx.Error)
	ListPolicies(ctx context.Context, orgID uuid.UUID, kind string) ([]models.ControlPlanePolicy, *errx.Error)
	CreatePolicy(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlanePolicyInput) (*models.ControlPlanePolicy, *errx.Error)
	CreateDraft(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneDraftInput) (*models.ControlPlaneDraft, *errx.Error)
	Ingest(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneDraftInput) (*models.ControlPlaneIngestResult, *errx.Error)
	ListDrafts(ctx context.Context, orgID uuid.UUID, filter models.ControlPlaneDraftFilter) ([]models.ControlPlaneDraft, *errx.Error)
	GetDraft(ctx context.Context, orgID, id uuid.UUID) (*models.ControlPlaneDraft, *errx.Error)
	UpdateDraft(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, id uuid.UUID, in *models.ControlPlaneDraftUpdate) (*models.ControlPlaneDraft, *errx.Error)
	Approve(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, id uuid.UUID, in *models.ControlPlaneApproveInput) (*models.ControlPlaneDraft, *errx.Error)
	Decide(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, id uuid.UUID, state string, in *models.ControlPlaneRejectInput) (*models.ControlPlaneDraft, *errx.Error)
	Eligibility(ctx context.Context, orgID, id uuid.UUID) (*models.ControlPlaneEligibility, *errx.Error)
	ReleaseDecision(ctx context.Context, orgID, campaignID, contactID, sequenceID uuid.UUID, stepIndex int) (*models.ControlPlaneReleaseDecision, *errx.Error)
	// ReviewActive reports whether a send for this step must pass the gate.
	ReviewActive(ctx context.Context, orgID, campaignID uuid.UUID, stepIndex int) (bool, *errx.Error)
	// Materialize freezes rendered send-path content as a draft for review.
	Materialize(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneDraftInput, footerProvided bool) (*models.ControlPlaneDraft, *errx.Error)
	PrepareCampaign(ctx context.Context, orgID, campaignID uuid.UUID) *errx.Error
	PublishArtifact(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneArtifactInput) (*models.ControlPlaneArtifactResult, *errx.Error)
	RevokeArtifact(ctx context.Context, orgID, actorID, id uuid.UUID) *errx.Error
	ArtifactByToken(ctx context.Context, token string) (*models.ControlPlaneArtifact, *errx.Error)
	Metrics(ctx context.Context, orgID, campaignID uuid.UUID, windowDays int) (*models.ControlPlaneMetrics, *errx.Error)
	BulkApprove(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneBulkApproveInput) ([]models.ControlPlaneBulkApproveResult, *errx.Error)
	RiskOverride(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, draftID uuid.UUID, in *models.ControlPlaneRiskOverrideInput) (*models.ControlPlaneRiskOverride, *errx.Error)
	RevokeRiskOverride(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, draftID uuid.UUID) *errx.Error
	Coverage(ctx context.Context, orgID, campaignID uuid.UUID, stepIndex int) (total, approved int, xerr *errx.Error)
	CampaignCoverage(ctx context.Context, orgID, campaignID uuid.UUID) (leads, total, approved int, xerr *errx.Error)
}

type service struct {
	repo repository.ControlPlaneRepository
}

func NewService(repo repository.ControlPlaneRepository) Service {
	return &service{repo: repo}
}

func defaultSettings(orgID, campaignID uuid.UUID) *models.ControlPlaneCampaignSettings {
	return &models.ControlPlaneCampaignSettings{
		CampaignID: campaignID, OrganizationID: orgID,
		Enabled: false, ReviewScope: models.ControlPlaneScopeAllSteps,
		RequireVerification: true, RequireQuality: true, Version: 1,
	}
}

func (s *service) Settings(ctx context.Context, orgID, campaignID uuid.UUID) (*models.ControlPlaneCampaignSettings, *errx.Error) {
	if !config.ControlPlaneEnabled() {
		out := defaultSettings(orgID, campaignID)
		out.Enabled = false
		return out, nil
	}
	out, xerr := s.repo.GetSettings(ctx, orgID, campaignID)
	if xerr != nil {
		return nil, xerr
	}
	if out == nil {
		return defaultSettings(orgID, campaignID), nil
	}
	return out, nil
}

func (s *service) UpdateSettings(ctx context.Context, orgID, campaignID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneSettingsInput) (*models.ControlPlaneCampaignSettings, *errx.Error) {
	if _, _, xerr := s.repo.CampaignInfo(ctx, orgID, campaignID); xerr != nil {
		return nil, xerr
	}
	settings, xerr := s.Settings(ctx, orgID, campaignID)
	if xerr != nil {
		return nil, xerr
	}
	wasEnabled := settings.Enabled
	if in != nil {
		if in.Enabled != nil {
			settings.Enabled = *in.Enabled
		}
		if in.Shadow != nil {
			settings.Shadow = *in.Shadow
		}
		if in.ReviewScope != nil {
			scope := strings.TrimSpace(*in.ReviewScope)
			if scope != models.ControlPlaneScopeAllSteps && scope != models.ControlPlaneScopeFirstStep {
				return nil, errx.New(errx.BadRequest, "review_scope must be all_steps or first_step")
			}
			settings.ReviewScope = scope
		}
		if in.RequireVerification != nil {
			settings.RequireVerification = *in.RequireVerification
		}
		if in.RequireQuality != nil {
			settings.RequireQuality = *in.RequireQuality
		}
		if in.QualityPolicyID != nil {
			if *in.QualityPolicyID == uuid.Nil {
				settings.QualityPolicyID = nil
			} else {
				p, xerr := s.repo.PolicyByID(ctx, orgID, *in.QualityPolicyID)
				if xerr != nil {
					return nil, xerr
				}
				if p == nil || p.Kind != "quality" {
					return nil, errx.New(errx.BadRequest, "quality_policy_id must name a quality policy")
				}
				settings.QualityPolicyID = in.QualityPolicyID
			}
		}
		if in.RiskPolicyID != nil {
			if *in.RiskPolicyID == uuid.Nil {
				settings.RiskPolicyID = nil
			} else {
				p, xerr := s.repo.PolicyByID(ctx, orgID, *in.RiskPolicyID)
				if xerr != nil {
					return nil, xerr
				}
				if p == nil || p.Kind != "risk" {
					return nil, errx.New(errx.BadRequest, "risk_policy_id must name a risk policy")
				}
				settings.RiskPolicyID = in.RiskPolicyID
			}
		}
	}
	out, xerr := s.repo.UpsertSettings(ctx, settings)
	if xerr != nil {
		return nil, xerr
	}
	if wasEnabled && !out.Enabled {
		if xerr := s.repo.ReleaseCampaignLeadHolds(ctx, orgID, campaignID); xerr != nil {
			return nil, xerr
		}
	}
	s.event(ctx, orgID, campaignID, nil, nil, actorID, "settings_updated", "", map[string]any{
		"enabled": out.Enabled, "review_scope": out.ReviewScope,
	})
	return out, nil
}

func (s *service) ListPolicies(ctx context.Context, orgID uuid.UUID, kind string) ([]models.ControlPlanePolicy, *errx.Error) {
	kind = strings.TrimSpace(kind)
	if kind != "" && kind != "quality" && kind != "risk" {
		return nil, errx.New(errx.BadRequest, "kind must be quality or risk")
	}
	return s.repo.ListPolicies(ctx, orgID, kind)
}

func (s *service) CreatePolicy(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlanePolicyInput) (*models.ControlPlanePolicy, *errx.Error) {
	if in == nil {
		return nil, errx.New(errx.BadRequest, "a policy is required")
	}
	kind := strings.TrimSpace(in.Kind)
	name := strings.TrimSpace(in.Name)
	if kind != "quality" && kind != "risk" {
		return nil, errx.New(errx.BadRequest, "kind must be quality or risk")
	}
	if name == "" {
		return nil, errx.New(errx.BadRequest, "a name is required")
	}
	config := in.Config
	if len(config) == 0 {
		config = []byte("{}")
	}
	if !json.Valid(config) {
		return nil, errx.New(errx.BadRequest, "config must be valid JSON")
	}
	out, xerr := s.repo.CreatePolicy(ctx, &models.ControlPlanePolicy{
		OrganizationID: orgID, Kind: kind, Name: name, Config: config, CreatedBy: actorID,
	})
	if xerr != nil {
		return nil, xerr
	}
	s.event(ctx, orgID, uuid.Nil, nil, nil, actorID, "policy_created", "", map[string]any{
		"policy_id": out.ID, "kind": kind, "name": name, "version": out.Version,
	})
	return out, nil
}

func (s *service) CreateDraft(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneDraftInput) (*models.ControlPlaneDraft, *errx.Error) {
	if in == nil || in.CampaignID == uuid.Nil {
		return nil, errx.New(errx.BadRequest, "campaign_id is required")
	}
	if _, _, xerr := s.repo.CampaignInfo(ctx, orgID, in.CampaignID); xerr != nil {
		return nil, xerr
	}
	contact, xerr := s.resolveContact(ctx, orgID, in)
	if xerr != nil {
		return nil, xerr
	}
	step := in.StepIndex
	if step < 1 {
		step = 1
	}
	source := strings.TrimSpace(in.Source)
	if source == "" {
		source = "manual"
	}
	sourceSystem := strings.TrimSpace(in.SourceSystem)
	if sourceSystem == "" {
		sourceSystem = "controlplane"
	}
	draft := &models.ControlPlaneDraft{
		OrganizationID: orgID, CampaignID: in.CampaignID, ContactID: contact.ID,
		SequenceID: in.SequenceID, StepIndex: step, Source: source,
		SourceSystem: sourceSystem, SourceExternalID: strings.TrimSpace(in.SourceExternalID),
		ReviewState: models.ControlPlanePendingReview, QualityState: models.ControlPlaneQualityPending,
		VerificationState: contact.Verification, Priority: in.Priority,
	}
	if draft.Priority == 0 {
		draft.Priority = 3
	}
	rev := revisionFromInput(in, contact)
	rev.CreatedBy = actorID
	settings, xerr := s.Settings(ctx, orgID, in.CampaignID)
	if xerr != nil {
		return nil, xerr
	}
	run := s.runQuality(ctx, orgID, draft, rev, contact, settings)
	draft.QualityState = run.QualityState
	created, xerr := s.repo.CreateDraft(ctx, draft, rev)
	if xerr != nil {
		return nil, xerr
	}
	s.saveQuality(ctx, created, rev, run)
	s.event(ctx, orgID, in.CampaignID, &created.ID, &rev.ID, actorID, "draft_created", "", map[string]any{
		"recipient": contact.Email, "step_index": step, "source": source,
	})
	return s.repo.GetDraft(ctx, orgID, created.ID)
}

// Ingest is the upstream write: the same ingest key with the same content is
// an idempotent duplicate, while a changed payload is a conflict.
func (s *service) Ingest(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneDraftInput) (*models.ControlPlaneIngestResult, *errx.Error) {
	if !config.ControlPlaneEnabled() {
		return nil, errx.New(errx.ServiceUnavailable, "upstream draft ingestion is disabled")
	}
	if in == nil || strings.TrimSpace(in.SourceSystem) == "" || strings.TrimSpace(in.SourceExternalID) == "" {
		return nil, errx.New(errx.BadRequest, "source_system and source_external_id are required")
	}
	in.SourceSystem = strings.TrimSpace(in.SourceSystem)
	in.SourceExternalID = strings.TrimSpace(in.SourceExternalID)
	if in.CampaignID == uuid.Nil {
		return nil, errx.New(errx.BadRequest, "campaign_id is required")
	}
	if in.SequenceID == nil || *in.SequenceID == uuid.Nil {
		return nil, errx.New(errx.BadRequest, "sequence_id is required for an upstream draft")
	}
	if in.StepIndex < 1 {
		in.StepIndex = 1
	}
	contact, xerr := s.resolveContact(ctx, orgID, in)
	if xerr != nil {
		return nil, xerr
	}
	in.ContactID = &contact.ID
	in.RecipientEmail = contact.Email
	target, xerr := s.repo.IngestTarget(ctx, orgID, in.CampaignID, contact.ID, *in.SequenceID, in.StepIndex)
	if xerr != nil {
		return nil, xerr
	}
	if !target {
		return nil, errx.New(errx.NotFound, "campaign lead or email step not found")
	}
	existing, xerr := s.repo.DraftByIngestKey(ctx, orgID, in.SourceSystem, in.SourceExternalID)
	if xerr != nil {
		return nil, xerr
	}
	if existing != nil {
		if sameIngestContent(existing, in) {
			if xerr := s.holdIngestedLead(ctx, orgID, existing); xerr != nil {
				return nil, xerr
			}
			return &models.ControlPlaneIngestResult{Draft: existing, Duplicate: true}, nil
		}
		return nil, errx.NewWithIdentifier(errx.Conflict, "idempotency_key_reused", "this ingest key already names different content")
	}
	if strings.TrimSpace(in.Source) == "" {
		in.Source = "ingest"
	}
	out, xerr := s.CreateDraft(ctx, orgID, actorID, in)
	if xerr == nil {
		if xerr := s.holdIngestedLead(ctx, orgID, out); xerr != nil {
			return nil, xerr
		}
		return &models.ControlPlaneIngestResult{Draft: out}, nil
	}
	// A concurrent ingest may have won the unique key.
	if again, ferr := s.repo.DraftByIngestKey(ctx, orgID, in.SourceSystem, in.SourceExternalID); ferr == nil && again != nil {
		if sameIngestContent(again, in) {
			if xerr := s.holdIngestedLead(ctx, orgID, again); xerr != nil {
				return nil, xerr
			}
			return &models.ControlPlaneIngestResult{Draft: again, Duplicate: true}, nil
		}
	}
	return nil, xerr
}

func (s *service) holdIngestedLead(ctx context.Context, orgID uuid.UUID, draft *models.ControlPlaneDraft) *errx.Error {
	if draft == nil || draft.SequenceID == nil {
		return errx.New(errx.BadRequest, "sequence_id is required for an upstream draft")
	}
	return s.repo.HoldLeadForReview(ctx, orgID, draft.CampaignID, draft.ContactID)
}

func sameIngestContent(existing *models.ControlPlaneDraft, in *models.ControlPlaneDraftInput) bool {
	rev := existing.CurrentRevision
	if rev == nil || in == nil {
		return false
	}
	if existing.CampaignID != in.CampaignID {
		return false
	}
	if in.ContactID != nil && *in.ContactID != uuid.Nil && existing.ContactID != *in.ContactID {
		return false
	}
	if email := strings.TrimSpace(in.RecipientEmail); email != "" && !strings.EqualFold(email, strings.TrimSpace(rev.RecipientEmail)) {
		return false
	}
	if (in.ContactID == nil || *in.ContactID == uuid.Nil) && strings.TrimSpace(in.RecipientEmail) == "" {
		return false
	}
	step := in.StepIndex
	if step < 1 {
		step = 1
	}
	if step != existing.StepIndex {
		return false
	}
	if (existing.SequenceID == nil) != (in.SequenceID == nil) {
		return false
	}
	if existing.SequenceID != nil && in.SequenceID != nil && *existing.SequenceID != *in.SequenceID {
		return false
	}
	if rev.Subject != in.Subject || rev.BodyText != in.BodyText {
		return false
	}
	if in.FromName != "" && rev.FromName != strings.TrimSpace(in.FromName) {
		return false
	}
	if in.ReplyTo != "" && rev.ReplyTo != strings.TrimSpace(in.ReplyTo) {
		return false
	}
	if deref(rev.BodyHTML) != strings.TrimSpace(in.BodyHTML) || deref(rev.ArtifactURL) != strings.TrimSpace(in.ArtifactURL) {
		return false
	}
	if in.SenderAccountID != nil && *in.SenderAccountID != uuid.Nil {
		return rev.SenderAccountID != nil && *rev.SenderAccountID == *in.SenderAccountID
	}
	return true
}

func (s *service) resolveContact(ctx context.Context, orgID uuid.UUID, in *models.ControlPlaneDraftInput) (*models.ControlPlaneContactSummary, *errx.Error) {
	if in.ContactID != nil && *in.ContactID != uuid.Nil {
		return s.repo.GetContact(ctx, orgID, *in.ContactID)
	}
	email := strings.TrimSpace(in.RecipientEmail)
	if email == "" {
		return nil, errx.New(errx.BadRequest, "contact_id or recipient_email is required")
	}
	return s.repo.ResolveContactByEmail(ctx, orgID, email)
}

func (s *service) ListDrafts(ctx context.Context, orgID uuid.UUID, filter models.ControlPlaneDraftFilter) ([]models.ControlPlaneDraft, *errx.Error) {
	return s.repo.ListDrafts(ctx, orgID, filter)
}

func (s *service) GetDraft(ctx context.Context, orgID, id uuid.UUID) (*models.ControlPlaneDraft, *errx.Error) {
	d, xerr := s.repo.GetDraft(ctx, orgID, id)
	if xerr != nil {
		return nil, xerr
	}
	elig, xerr := s.eligibility(ctx, orgID, d)
	if xerr != nil {
		return nil, xerr
	}
	d.Eligibility = elig
	return d, nil
}

func (s *service) UpdateDraft(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, id uuid.UUID, in *models.ControlPlaneDraftUpdate) (*models.ControlPlaneDraft, *errx.Error) {
	if in == nil {
		return nil, errx.New(errx.BadRequest, "a revision body is required")
	}
	draft, xerr := s.repo.GetDraft(ctx, orgID, id)
	if xerr != nil {
		return nil, xerr
	}
	if draft.CurrentRevision == nil {
		return nil, errx.New(errx.Conflict, "draft has no current revision")
	}
	rev := *draft.CurrentRevision
	rev.ID = uuid.Nil
	rev.RevisionNo = 0
	rev.CreatedAt = time.Time{}
	if in.SenderAccountID != nil {
		rev.SenderAccountID = in.SenderAccountID
	}
	if in.FromName != nil {
		rev.FromName = *in.FromName
	}
	if in.ReplyTo != nil {
		rev.ReplyTo = *in.ReplyTo
	}
	if in.Subject != nil {
		rev.Subject = *in.Subject
	}
	if in.BodyText != nil {
		rev.BodyText = *in.BodyText
	}
	if in.BodyHTML != nil {
		rev.BodyHTML = in.BodyHTML
	}
	if in.ArtifactURL != nil {
		rev.ArtifactURL = in.ArtifactURL
	}
	rev.CreatedBy = actorID
	rev.ContentHash = contentHash(&rev)
	contact := draft.Contact
	if contact == nil {
		contact, xerr = s.repo.GetContact(ctx, orgID, draft.ContactID)
		if xerr != nil {
			return nil, xerr
		}
	}
	settings, xerr := s.Settings(ctx, orgID, draft.CampaignID)
	if xerr != nil {
		return nil, xerr
	}
	run := s.runQuality(ctx, orgID, draft, &rev, contact, settings)
	updated, xerr := s.repo.UpdateDraftRevision(ctx, orgID, id, in.ExpectedRevisionID, &rev)
	if xerr != nil {
		return nil, xerr
	}
	draft = updated
	run.DraftID, run.RevisionID = draft.ID, rev.ID
	if xerr := s.repo.SaveQualityRun(ctx, run); xerr != nil {
		return nil, xerr
	}
	if xerr := s.repo.SetDraftState(ctx, orgID, id, models.ControlPlanePendingReview); xerr != nil {
		return nil, xerr
	}
	s.event(ctx, orgID, draft.CampaignID, &draft.ID, &rev.ID, actorID, "revision_created", "", map[string]any{
		"revision_no": rev.RevisionNo,
	})
	return s.repo.GetDraft(ctx, orgID, id)
}

func (s *service) Approve(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, id uuid.UUID, in *models.ControlPlaneApproveInput) (*models.ControlPlaneDraft, *errx.Error) {
	if actorID == nil || *actorID == uuid.Nil {
		return nil, errx.NewWithIdentifier(errx.Forbidden, "approval_actor_required", "an authenticated reviewer is required to approve a draft")
	}
	draft, xerr := s.repo.GetDraft(ctx, orgID, id)
	if xerr != nil {
		return nil, xerr
	}
	if draft.CurrentRevision == nil {
		return nil, errx.New(errx.Conflict, "draft has no current revision")
	}
	if draft.CurrentRevision.CreatedBy == nil && draft.SourceExternalID != "" && draft.SourceSystem != "warmbly_materialized" {
		return nil, errx.NewWithIdentifier(errx.Forbidden, "ingest_author_unknown", "this upstream draft has no recorded author; create a new revision before approving it")
	}
	if actorID != nil && draft.CurrentRevision.CreatedBy != nil && *draft.CurrentRevision.CreatedBy == *actorID {
		return nil, errx.NewWithIdentifier(errx.Forbidden, "self_approval", "a draft cannot be approved by the person who wrote it")
	}
	if in == nil || in.ExpectedRevisionID != draft.CurrentRevision.ID {
		return nil, errx.NewWithIdentifier(errx.Conflict, "revision_changed", "the draft changed since it was loaded; reload before approving")
	}
	if frozen, _ := draft.CurrentRevision.RenderContext["delivery_hash"].(string); strings.TrimSpace(frozen) == "" {
		return nil, errx.NewWithIdentifier(errx.Conflict, "delivery_binding_required", "the campaign delivery settings must be bound before this draft can be approved")
	}
	settings, xerr := s.Settings(ctx, orgID, draft.CampaignID)
	if xerr != nil {
		return nil, xerr
	}
	contact := draft.Contact
	if contact == nil {
		contact, xerr = s.repo.GetContact(ctx, orgID, draft.ContactID)
		if xerr != nil {
			return nil, xerr
		}
	}
	run := draft.Quality
	if run == nil {
		if xerr := s.repo.SaveQualityRun(ctx, s.runQuality(ctx, orgID, draft, draft.CurrentRevision, contact, settings)); xerr != nil {
			return nil, xerr
		}
		run = s.latestQuality(ctx, draft.CurrentRevision.ID)
	}
	override, _ := s.repo.ActiveRiskOverride(ctx, orgID, draft.ID)
	riskRules := s.riskRulesFor(ctx, orgID, settings)
	blocked := run != nil && (run.QualityState == models.ControlPlaneQualityBlocked || run.QualityState == models.ControlPlaneQualityError)
	if blocked && override != nil && riskRules.AllowRiskyWithOverride && !strings.EqualFold(contact.Verification, "invalid") && onlyVerificationBlocks(run) {
		blocked = false
	}
	if blocked {
		return nil, errx.NewWithIdentifier(errx.BadRequest, "quality_blocked", "this revision has a blocking quality finding")
	}
	if run != nil && run.QualityState == models.ControlPlaneQualityWarned && !in.AcknowledgeWarnings {
		return nil, errx.NewWithIdentifier(errx.BadRequest, "warnings_not_acknowledged", "acknowledge the warnings before approving")
	}
	fp := Fingerprint(orgID, draft.CampaignID, draft.ID, draft.CurrentRevision.ID, draft.ContactID, draft.CurrentRevision.RecipientEmail, draft.CurrentRevision.SenderAccountID, draft.CurrentRevision.FromName, draft.CurrentRevision.ReplyTo, draft.CurrentRevision.Subject, draft.CurrentRevision.BodyText, deref(draft.CurrentRevision.BodyHTML), deref(draft.CurrentRevision.ArtifactURL), renderContextHash(draft.CurrentRevision.RenderContext), settings.Version, draft.StepIndex, draft.SequenceID)
	if _, xerr := s.repo.ApproveDraft(ctx, orgID, id, draft.CurrentRevision.ID, fp, actorID, warningCodes(run)); xerr != nil {
		return nil, xerr
	}
	if xerr := s.repo.ReleaseLeadReview(ctx, orgID, draft.CampaignID, draft.ContactID); xerr != nil {
		return nil, xerr
	}
	s.event(ctx, orgID, draft.CampaignID, &draft.ID, &draft.CurrentRevision.ID, actorID, "approved", "", map[string]any{
		"fingerprint": fp,
	})
	return s.GetDraft(ctx, orgID, id)
}

func (s *service) Decide(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, id uuid.UUID, state string, in *models.ControlPlaneRejectInput) (*models.ControlPlaneDraft, *errx.Error) {
	if state != models.ControlPlaneRejected && state != models.ControlPlaneRevisionRequested {
		return nil, errx.New(errx.BadRequest, "invalid review decision")
	}
	draft, xerr := s.repo.GetDraft(ctx, orgID, id)
	if xerr != nil {
		return nil, xerr
	}
	if draft.CurrentRevision == nil {
		return nil, errx.New(errx.Conflict, "draft has no current revision")
	}
	if in == nil || in.ExpectedRevisionID != draft.CurrentRevision.ID {
		return nil, errx.NewWithIdentifier(errx.Conflict, "revision_changed", "the draft changed since it was loaded")
	}
	reason := ""
	if in != nil {
		reason = strings.TrimSpace(in.Reason)
	}
	if reason == "" {
		return nil, errx.New(errx.BadRequest, "a reason is required for this decision")
	}
	if xerr := s.repo.RejectDraft(ctx, orgID, id, draft.CurrentRevision.ID, state, reason, actorID); xerr != nil {
		return nil, xerr
	}
	s.event(ctx, orgID, draft.CampaignID, &draft.ID, &draft.CurrentRevision.ID, actorID, state, reason, nil)
	return s.GetDraft(ctx, orgID, id)
}

// BulkApprove releases an exact set of revisions. Each item is its own
// content-bound approval; one failure does not stop the rest.
func (s *service) BulkApprove(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneBulkApproveInput) ([]models.ControlPlaneBulkApproveResult, *errx.Error) {
	if in == nil || len(in.Items) == 0 {
		return nil, errx.New(errx.BadRequest, "at least one draft is required")
	}
	if len(in.Items) > 200 {
		return nil, errx.New(errx.BadRequest, "bulk approval is limited to 200 drafts")
	}
	out := make([]models.ControlPlaneBulkApproveResult, 0, len(in.Items))
	for _, item := range in.Items {
		result := models.ControlPlaneBulkApproveResult{DraftID: item.DraftID, Status: "approved"}
		if _, xerr := s.Approve(ctx, orgID, actorID, item.DraftID, &models.ControlPlaneApproveInput{
			ExpectedRevisionID: item.RevisionID, AcknowledgeWarnings: false,
		}); xerr != nil {
			result.Status = "failed"
			result.Error = xerr.Message
		}
		out = append(out, result)
	}
	return out, nil
}

func (s *service) RiskOverride(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, draftID uuid.UUID, in *models.ControlPlaneRiskOverrideInput) (*models.ControlPlaneRiskOverride, *errx.Error) {
	if in == nil || strings.TrimSpace(in.Reason) == "" {
		return nil, errx.New(errx.BadRequest, "a reason is required")
	}
	draft, xerr := s.repo.GetDraft(ctx, orgID, draftID)
	if xerr != nil {
		return nil, xerr
	}
	contact := draft.Contact
	if contact == nil {
		contact, xerr = s.repo.GetContact(ctx, orgID, draft.ContactID)
		if xerr != nil {
			return nil, xerr
		}
	}
	if strings.EqualFold(contact.Verification, "invalid") {
		return nil, errx.NewWithIdentifier(errx.BadRequest, "invalid_recipient", "a confirmed invalid address cannot be overridden")
	}
	hours := in.ExpiresInHours
	if hours <= 0 {
		hours = 24
	}
	if hours > 24*30 {
		hours = 24 * 30
	}
	ov, xerr := s.repo.CreateRiskOverride(ctx, &models.ControlPlaneRiskOverride{
		OrganizationID: orgID, DraftID: draftID, Reason: strings.TrimSpace(in.Reason),
		CreatedBy: actorID, ExpiresAt: time.Now().Add(time.Duration(hours) * time.Hour),
	})
	if xerr != nil {
		return nil, xerr
	}
	s.event(ctx, orgID, draft.CampaignID, &draft.ID, nil, actorID, "risk_override", ov.Reason, map[string]any{
		"expires_at": ov.ExpiresAt,
	})
	return ov, nil
}

func (s *service) RevokeRiskOverride(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, draftID uuid.UUID) *errx.Error {
	draft, xerr := s.repo.GetDraft(ctx, orgID, draftID)
	if xerr != nil {
		return xerr
	}
	if xerr := s.repo.RevokeRiskOverride(ctx, orgID, draftID); xerr != nil {
		return xerr
	}
	s.event(ctx, orgID, draft.CampaignID, &draft.ID, nil, actorID, "risk_override_revoked", "", nil)
	return nil
}

func (s *service) Eligibility(ctx context.Context, orgID, id uuid.UUID) (*models.ControlPlaneEligibility, *errx.Error) {
	draft, xerr := s.repo.GetDraft(ctx, orgID, id)
	if xerr != nil {
		return nil, xerr
	}
	return s.eligibility(ctx, orgID, draft)
}

func (s *service) eligibility(ctx context.Context, orgID uuid.UUID, draft *models.ControlPlaneDraft) (*models.ControlPlaneEligibility, *errx.Error) {
	settings, xerr := s.Settings(ctx, orgID, draft.CampaignID)
	if xerr != nil {
		return nil, xerr
	}
	contact := draft.Contact
	if contact == nil {
		contact, xerr = s.repo.GetContact(ctx, orgID, draft.ContactID)
		if xerr != nil {
			return nil, xerr
		}
	}
	override, _ := s.repo.ActiveRiskOverride(ctx, orgID, draft.ID)
	riskRules := s.riskRulesFor(ctx, orgID, settings)
	checks := []models.ControlPlaneEligibilityCheck{}
	add := func(key, status, message string) {
		checks = append(checks, models.ControlPlaneEligibilityCheck{Key: key, Status: status, Message: message})
	}
	if draft.CurrentRevision == nil {
		add("delivery_binding", "fail", "the campaign delivery settings have not been bound to this revision")
	} else if frozen, _ := draft.CurrentRevision.RenderContext["delivery_hash"].(string); strings.TrimSpace(frozen) == "" {
		add("delivery_binding", "fail", "the campaign delivery settings have not been bound to this revision")
	} else {
		add("delivery_binding", "pass", "the campaign delivery settings are bound to this revision")
	}
	if draft.ReviewState != models.ControlPlaneApproved {
		add("approval", "fail", "the draft is not approved")
	} else if draft.Approval == nil || draft.CurrentRevision == nil {
		add("approval", "fail", "the approved revision is missing")
	} else {
		fp := Fingerprint(orgID, draft.CampaignID, draft.ID, draft.CurrentRevision.ID, draft.ContactID, draft.CurrentRevision.RecipientEmail, draft.CurrentRevision.SenderAccountID, draft.CurrentRevision.FromName, draft.CurrentRevision.ReplyTo, draft.CurrentRevision.Subject, draft.CurrentRevision.BodyText, deref(draft.CurrentRevision.BodyHTML), deref(draft.CurrentRevision.ArtifactURL), renderContextHash(draft.CurrentRevision.RenderContext), settings.Version, draft.StepIndex, draft.SequenceID)
		if fp != draft.Approval.ApprovalFingerprint {
			add("approval", "fail", "the approval does not match the current content")
		} else {
			add("approval", "pass", "the current revision is approved")
		}
	}
	if !contact.Subscribed {
		add("subscription", "fail", "the contact is unsubscribed")
	} else {
		add("subscription", "pass", "the contact is subscribed")
	}
	if suppressed, reason, xerr := s.repo.IsSuppressed(ctx, orgID, contact.Email); xerr != nil {
		return nil, xerr
	} else if suppressed {
		msg := "the recipient is suppressed"
		if reason != "" {
			msg += ": " + reason
		}
		add("suppression", "fail", msg)
	} else {
		add("suppression", "pass", "the recipient is not suppressed")
	}
	if settings.RequireVerification {
		verification := strings.ToLower(strings.TrimSpace(contact.Verification))
		switch {
		case verification == "valid":
			add("verification", "pass", "the recipient is verified")
		case verification == "invalid":
			add("verification", "fail", "the recipient verification is invalid")
		case override != nil && riskRules.AllowRiskyWithOverride:
			add("verification", "pass", "risk override active until "+override.ExpiresAt.Format(time.RFC3339))
		case verification == "unknown" || verification == "":
			if riskRules.BlockUnknown {
				add("verification", "fail", "the recipient is not verified and this risk policy blocks unknown recipients")
			} else {
				add("verification", "warn", "the recipient is not verified")
			}
		default:
			add("verification", "fail", "the recipient verification is "+contact.Verification)
		}
	}
	qualityBlocked := draft.Quality != nil && (draft.Quality.QualityState == models.ControlPlaneQualityBlocked || draft.Quality.QualityState == models.ControlPlaneQualityError)
	if qualityBlocked && override != nil && riskRules.AllowRiskyWithOverride && !strings.EqualFold(contact.Verification, "invalid") && onlyVerificationBlocks(draft.Quality) {
		qualityBlocked = false
	}
	if qualityBlocked {
		add("quality", "fail", "a blocking quality finding remains")
	} else {
		add("quality", "pass", "quality checks pass for this revision")
	}
	eligible := true
	for _, c := range checks {
		if c.Status == "fail" {
			eligible = false
		}
	}
	return &models.ControlPlaneEligibility{Eligible: eligible, Checks: checks}, nil
}

func (s *service) ReleaseDecision(ctx context.Context, orgID, campaignID, contactID, sequenceID uuid.UUID, stepIndex int) (*models.ControlPlaneReleaseDecision, *errx.Error) {
	settings, xerr := s.Settings(ctx, orgID, campaignID)
	if xerr != nil {
		return nil, xerr
	}
	if !settings.Enabled {
		return &models.ControlPlaneReleaseDecision{Approved: true, Reason: "review mode is off"}, nil
	}
	if settings.ReviewScope == models.ControlPlaneScopeFirstStep && stepIndex > 1 {
		return &models.ControlPlaneReleaseDecision{Approved: true, Reason: "only the first step is reviewed"}, nil
	}
	if settings.Shadow {
		return &models.ControlPlaneReleaseDecision{Approved: false, Reason: "no_review_draft", Shadow: true}, nil
	}
	draft, xerr := s.repo.FindForSend(ctx, orgID, campaignID, contactID, sequenceID, stepIndex)
	if xerr != nil {
		return nil, xerr
	}
	if draft == nil {
		return &models.ControlPlaneReleaseDecision{Approved: false, Reason: "no_review_draft"}, nil
	}
	if draft.CurrentRevision == nil {
		return &models.ControlPlaneReleaseDecision{Approved: false, Reason: "delivery_binding_required", DraftID: draft.ID}, nil
	}
	if frozen, _ := draft.CurrentRevision.RenderContext["delivery_hash"].(string); strings.TrimSpace(frozen) == "" {
		return &models.ControlPlaneReleaseDecision{Approved: false, Reason: "delivery_binding_required", DraftID: draft.ID}, nil
	}
	elig, xerr := s.eligibility(ctx, orgID, draft)
	if xerr != nil {
		return nil, xerr
	}
	if !elig.Eligible || draft.CurrentRevision == nil || draft.Approval == nil {
		return &models.ControlPlaneReleaseDecision{Approved: false, Reason: "not_eligible", DraftID: draft.ID}, nil
	}
	return &models.ControlPlaneReleaseDecision{
		Approved: true, Reason: "approved", Fingerprint: draft.Approval.ApprovalFingerprint,
		Revision: draft.CurrentRevision, DraftID: draft.ID, ApprovalID: draft.Approval.ID,
		SettingsVersion: settings.Version,
	}, nil
}

// ReviewActive is the cheap check the send path uses before rendering, so a
// reviewed send never draws a live A/B arm or spends AI credit on copy that
// will be replaced.
func (s *service) ReviewActive(ctx context.Context, orgID, campaignID uuid.UUID, stepIndex int) (bool, *errx.Error) {
	settings, xerr := s.Settings(ctx, orgID, campaignID)
	if xerr != nil {
		return false, xerr
	}
	if !settings.Enabled || settings.Shadow {
		return false, nil
	}
	if settings.ReviewScope == models.ControlPlaneScopeFirstStep && stepIndex > 1 {
		return false, nil
	}
	return true, nil
}

func sanitizeArtifactHTML(html string) string {
	policy := bluemonday.UGCPolicy()
	policy.RequireNoFollowOnLinks(true)
	return policy.Sanitize(html)
}

// PublishArtifact stores sanitized HTML behind a random capability URL.
func (s *service) PublishArtifact(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneArtifactInput) (*models.ControlPlaneArtifactResult, *errx.Error) {
	if in == nil || strings.TrimSpace(in.HTML) == "" {
		return nil, errx.New(errx.BadRequest, "html is required")
	}
	base := config.ArtifactBaseURL()
	if base == "" {
		return nil, errx.New(errx.ServiceUnavailable, "hosted review artifacts are not configured")
	}
	html := sanitizeArtifactHTML(in.HTML)
	if strings.TrimSpace(html) == "" {
		return nil, errx.New(errx.BadRequest, "html has no renderable content")
	}
	hours := in.ExpiresInHours
	if hours <= 0 {
		hours = 72
	}
	if hours > 24*30 {
		hours = 24 * 30
	}
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return nil, errx.InternalError()
	}
	token := base64.RawURLEncoding.EncodeToString(raw)
	sum := sha256.Sum256([]byte(token))
	art, xerr := s.repo.CreateArtifact(ctx, &models.ControlPlaneArtifact{
		OrganizationID: orgID, CampaignID: in.CampaignID, TokenHash: hex.EncodeToString(sum[:]),
		HTML: html, CreatedBy: actorID, ExpiresAt: time.Now().Add(time.Duration(hours) * time.Hour),
	})
	if xerr != nil {
		return nil, xerr
	}
	return &models.ControlPlaneArtifactResult{Artifact: art, URL: base + "/a/" + token, Token: token}, nil
}

func (s *service) ArtifactByToken(ctx context.Context, token string) (*models.ControlPlaneArtifact, *errx.Error) {
	token = strings.TrimSpace(token)
	if token == "" {
		return nil, nil
	}
	sum := sha256.Sum256([]byte(token))
	return s.repo.ArtifactByTokenHash(ctx, hex.EncodeToString(sum[:]))
}

func (s *service) Metrics(ctx context.Context, orgID, campaignID uuid.UUID, windowDays int) (*models.ControlPlaneMetrics, *errx.Error) {
	return s.repo.CampaignMetrics(ctx, orgID, campaignID, windowDays)
}

func (s *service) RevokeArtifact(ctx context.Context, orgID, actorID, id uuid.UUID) *errx.Error {
	if xerr := s.repo.RevokeArtifact(ctx, orgID, id); xerr != nil {
		return xerr
	}
	s.event(ctx, orgID, uuid.Nil, nil, nil, &actorID, "artifact_revoked", "", map[string]any{"artifact_id": id})
	return nil
}

// PrepareCampaign parks every unstarted lead when a reviewed campaign starts.
func (s *service) PrepareCampaign(ctx context.Context, orgID, campaignID uuid.UUID) *errx.Error {
	settings, xerr := s.Settings(ctx, orgID, campaignID)
	if xerr != nil {
		return xerr
	}
	if !settings.Enabled || settings.Shadow {
		return nil
	}
	return s.repo.HoldCampaignLeadsForReview(ctx, orgID, campaignID)
}

// Materialize creates the draft for a step the send path has just rendered. It
// is idempotent: a concurrent tick that wins the unique (campaign, contact,
// step) index is returned instead of an error.
func (s *service) Materialize(ctx context.Context, orgID uuid.UUID, actorID *uuid.UUID, in *models.ControlPlaneDraftInput, footerProvided bool) (*models.ControlPlaneDraft, *errx.Error) {
	if in == nil || in.CampaignID == uuid.Nil || in.ContactID == nil || *in.ContactID == uuid.Nil || in.SequenceID == nil || *in.SequenceID == uuid.Nil {
		return nil, errx.New(errx.BadRequest, "campaign_id, contact_id and sequence_id are required")
	}
	if in.RenderContext == nil {
		return nil, errx.New(errx.BadRequest, "send-path delivery context is required")
	}
	currentHash, _ := in.RenderContext["delivery_hash"].(string)
	if strings.TrimSpace(currentHash) == "" {
		return nil, errx.New(errx.BadRequest, "send-path delivery hash is required")
	}
	if in.StepIndex < 1 {
		in.StepIndex = 1
	}
	existing, xerr := s.repo.FindForSend(ctx, orgID, in.CampaignID, *in.ContactID, *in.SequenceID, in.StepIndex)
	if xerr != nil {
		return nil, xerr
	}
	if existing != nil {
		if existing.CurrentRevision == nil {
			return nil, errx.New(errx.Conflict, "draft has no current revision")
		}
		contact, xerr := s.repo.GetContact(ctx, orgID, *in.ContactID)
		if xerr != nil {
			return nil, xerr
		}
		recipient := strings.TrimSpace(in.RecipientEmail)
		if recipient == "" {
			recipient = contact.Email
		}
		oldHash, _ := existing.CurrentRevision.RenderContext["delivery_hash"].(string)
		sameSender := (existing.CurrentRevision.SenderAccountID == nil) == (in.SenderAccountID == nil)
		if sameSender && in.SenderAccountID != nil {
			sameSender = *existing.CurrentRevision.SenderAccountID == *in.SenderAccountID
		}
		if oldHash == currentHash && sameSender && strings.EqualFold(existing.CurrentRevision.RecipientEmail, recipient) {
			if xerr := s.repo.HoldLeadForReview(ctx, orgID, in.CampaignID, *in.ContactID); xerr != nil {
				return nil, xerr
			}
			return existing, nil
		}

		// Bind the approved content to the actual send configuration. Creating a
		// new revision revokes any prior approval, so a changed sender or delivery
		// setup returns to review instead of being sent under stale approval.
		rev := *existing.CurrentRevision
		rev.ID = uuid.Nil
		rev.RevisionNo = 0
		rev.CreatedAt = time.Time{}
		rev.CreatedBy = actorID
		rev.SenderAccountID = in.SenderAccountID
		rev.RecipientEmail = recipient
		rev.FromName = strings.TrimSpace(in.FromName)
		rev.ReplyTo = strings.TrimSpace(in.ReplyTo)
		rev.RenderContext = make(map[string]any, len(existing.CurrentRevision.RenderContext)+len(in.RenderContext)+1)
		for key, value := range existing.CurrentRevision.RenderContext {
			rev.RenderContext[key] = value
		}
		for key, value := range in.RenderContext {
			rev.RenderContext[key] = value
		}
		rev.RenderContext["footer_provided"] = footerProvided
		rev.ContentHash = contentHash(&rev)
		updated, xerr := s.repo.UpdateDraftRevision(ctx, orgID, existing.ID, &existing.CurrentRevision.ID, &rev)
		if xerr != nil {
			return nil, xerr
		}
		settings, xerr := s.Settings(ctx, orgID, in.CampaignID)
		if xerr != nil {
			return nil, xerr
		}
		run := s.runQuality(ctx, orgID, updated, &rev, contact, settings)
		run.DraftID, run.RevisionID = updated.ID, rev.ID
		if xerr := s.repo.SaveQualityRun(ctx, run); xerr != nil {
			return nil, xerr
		}
		if xerr := s.repo.HoldLeadForReview(ctx, orgID, in.CampaignID, *in.ContactID); xerr != nil {
			return nil, xerr
		}
		s.event(ctx, orgID, in.CampaignID, &updated.ID, &rev.ID, actorID, "delivery_bound", "", map[string]any{
			"delivery_hash": currentHash,
		})
		return s.repo.GetDraft(ctx, orgID, updated.ID)
	}
	in.Source = "materialized"
	in.SourceSystem = "warmbly_materialized"
	in.SourceExternalID = in.SequenceID.String()
	in.RenderContext["footer_provided"] = footerProvided
	out, xerr := s.CreateDraft(ctx, orgID, actorID, in)
	if xerr == nil {
		if xerr := s.repo.HoldLeadForReview(ctx, orgID, in.CampaignID, *in.ContactID); xerr != nil {
			return nil, xerr
		}
		return out, nil
	}
	if again, ferr := s.repo.FindForSend(ctx, orgID, in.CampaignID, *in.ContactID, *in.SequenceID, in.StepIndex); ferr == nil && again != nil {
		return again, nil
	}
	return nil, xerr
}

func (s *service) Coverage(ctx context.Context, orgID, campaignID uuid.UUID, stepIndex int) (int, int, *errx.Error) {
	if _, _, xerr := s.repo.CampaignInfo(ctx, orgID, campaignID); xerr != nil {
		return 0, 0, xerr
	}
	return s.repo.Coverage(ctx, orgID, campaignID, stepIndex)
}

func (s *service) qualityRulesFor(ctx context.Context, orgID uuid.UUID, settings *models.ControlPlaneCampaignSettings) QualityRules {
	if settings == nil || settings.QualityPolicyID == nil {
		return DefaultQualityRules()
	}
	p, xerr := s.repo.PolicyByID(ctx, orgID, *settings.QualityPolicyID)
	if xerr != nil || p == nil {
		return DefaultQualityRules()
	}
	return ParseQualityRules(p.Config)
}

func (s *service) riskRulesFor(ctx context.Context, orgID uuid.UUID, settings *models.ControlPlaneCampaignSettings) RiskRules {
	if settings == nil || settings.RiskPolicyID == nil {
		return DefaultRiskRules()
	}
	p, xerr := s.repo.PolicyByID(ctx, orgID, *settings.RiskPolicyID)
	if xerr != nil || p == nil {
		return DefaultRiskRules()
	}
	return ParseRiskRules(p.Config)
}

func (s *service) runQuality(ctx context.Context, orgID uuid.UUID, draft *models.ControlPlaneDraft, rev *models.ControlPlaneRevision, contact *models.ControlPlaneContactSummary, settings *models.ControlPlaneCampaignSettings) *models.ControlPlaneQualityRun {
	suppressed, reason, _ := s.repo.IsSuppressed(ctx, orgID, contact.Email)
	riskRules := s.riskRulesFor(ctx, orgID, settings)
	overridden := false
	if draft.ID != uuid.Nil && riskRules.AllowRiskyWithOverride {
		if ov, xerr := s.repo.ActiveRiskOverride(ctx, orgID, draft.ID); xerr == nil && ov != nil {
			overridden = true
		}
	}
	rules := s.qualityRulesFor(ctx, orgID, settings)
	run := RunQuality(QualityInput{
		Rules:   &rules,
		Subject: rev.Subject, BodyText: rev.BodyText, BodyHTML: deref(rev.BodyHTML),
		ArtifactURL: deref(rev.ArtifactURL), FromName: rev.FromName, ReplyTo: rev.ReplyTo,
		Recipient: contact.Email, Verification: contact.Verification,
		RequireVerification: settings.RequireVerification, Suppressed: suppressed, SuppressionReason: reason,
		SkipQuality: !settings.RequireQuality, SkipOptOutCheck: rev.RenderContext["footer_provided"] == true,
		VerificationOverridden: overridden,
	})
	run.DraftID = draft.ID
	if rev.ID != uuid.Nil {
		run.RevisionID = rev.ID
	}
	return run
}

func (s *service) saveQuality(ctx context.Context, draft *models.ControlPlaneDraft, rev *models.ControlPlaneRevision, run *models.ControlPlaneQualityRun) {
	if rev.ID == uuid.Nil {
		return
	}
	run.DraftID, run.RevisionID = draft.ID, rev.ID
	_ = s.repo.SaveQualityRun(ctx, run)
}

func (s *service) latestQuality(ctx context.Context, revisionID uuid.UUID) *models.ControlPlaneQualityRun {
	run, _ := s.repo.LatestQualityRun(ctx, revisionID)
	return run
}

func (s *service) event(ctx context.Context, orgID, campaignID uuid.UUID, draftID, revisionID *uuid.UUID, actorID *uuid.UUID, action, reason string, detail map[string]any) {
	var campaignRef *uuid.UUID
	if campaignID != uuid.Nil {
		campaignRef = &campaignID
	}
	_ = s.repo.AddEvent(ctx, &models.ControlPlaneReviewEvent{
		OrganizationID: orgID, CampaignID: campaignRef, DraftID: draftID,
		RevisionID: revisionID, ActorID: actorID, Action: action, Reason: reason, Detail: detail,
	})
}

func revisionFromInput(in *models.ControlPlaneDraftInput, contact *models.ControlPlaneContactSummary) *models.ControlPlaneRevision {
	rev := &models.ControlPlaneRevision{
		RevisionNo: 1, RecipientEmail: contact.Email, SenderAccountID: in.SenderAccountID,
		FromName: strings.TrimSpace(in.FromName), ReplyTo: strings.TrimSpace(in.ReplyTo),
		Subject: in.Subject, BodyText: in.BodyText, RenderContext: in.RenderContext,
	}
	if strings.TrimSpace(in.BodyHTML) != "" {
		v := in.BodyHTML
		rev.BodyHTML = &v
	}
	if strings.TrimSpace(in.ArtifactURL) != "" {
		v := strings.TrimSpace(in.ArtifactURL)
		rev.ArtifactURL = &v
	}
	rev.ContentHash = contentHash(rev)
	return rev
}

func contentHash(rev *models.ControlPlaneRevision) string {
	h := sha256.New()
	for _, part := range []string{rev.Subject, rev.BodyText, deref(rev.BodyHTML), deref(rev.ArtifactURL), rev.FromName, rev.ReplyTo} {
		_, _ = h.Write([]byte(part))
		_, _ = h.Write([]byte{0})
	}
	return hex.EncodeToString(h.Sum(nil))
}

func warningCodes(run *models.ControlPlaneQualityRun) []string {
	if run == nil {
		return nil
	}
	out := []string{}
	for _, f := range run.Findings {
		if f.Severity == "warn" {
			out = append(out, f.Code)
		}
	}
	return out
}

func deref(v *string) string {
	if v == nil {
		return ""
	}
	return *v
}

// Fingerprint binds an approval to the exact send context and content.
func Fingerprint(orgID, campaignID, draftID, revisionID, contactID uuid.UUID, recipientEmail string, senderAccountID *uuid.UUID, fromName, replyTo, subject, bodyText, bodyHTML, artifactURL, renderContextHash string, settingsVersion, stepIndex int, sequenceID *uuid.UUID) string {
	sender := ""
	if senderAccountID != nil {
		sender = senderAccountID.String()
	}
	seq := ""
	if sequenceID != nil {
		seq = sequenceID.String()
	}
	raw, _ := json.Marshal(struct {
		Org, Campaign, Draft, Revision, Contact                                          string
		Recipient, Sender, From, Reply, Subject, Text, HTML, Artifact, Context, Sequence string
		Step, SettingsVersion                                                            int
	}{
		Org: orgID.String(), Campaign: campaignID.String(), Draft: draftID.String(),
		Revision: revisionID.String(), Contact: contactID.String(), Recipient: recipientEmail,
		Sender: sender, From: fromName, Reply: replyTo, Subject: subject, Text: bodyText,
		HTML: bodyHTML, Artifact: artifactURL, Context: renderContextHash, Sequence: seq, Step: stepIndex, SettingsVersion: settingsVersion,
	})
	sum := sha256.Sum256(raw)
	return fmt.Sprintf("%x", sum)
}

func onlyVerificationBlocks(run *models.ControlPlaneQualityRun) bool {
	if run == nil {
		return false
	}
	for _, f := range run.Findings {
		if f.Severity == "block" && f.Code != "RECIPIENT_VERIFICATION_FAILED" {
			return false
		}
	}
	return true
}

func renderContextHash(ctx map[string]any) string {
	if len(ctx) == 0 {
		return ""
	}
	raw, err := json.Marshal(ctx)
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(raw)
	return fmt.Sprintf("%x", sum)
}

func (s *service) CampaignCoverage(ctx context.Context, orgID, campaignID uuid.UUID) (int, int, int, *errx.Error) {
	if _, _, xerr := s.repo.CampaignInfo(ctx, orgID, campaignID); xerr != nil {
		return 0, 0, 0, xerr
	}
	leads, xerr := s.repo.LeadCount(ctx, orgID, campaignID)
	if xerr != nil {
		return 0, 0, 0, xerr
	}
	total, approved, xerr := s.repo.Coverage(ctx, orgID, campaignID, 1)
	if xerr != nil {
		return 0, 0, 0, xerr
	}
	return leads, total, approved, nil
}

// onlyVerificationBlocks reports whether every blocking quality finding is the
// recipient-verification result, so a scoped risk override can clear it.
