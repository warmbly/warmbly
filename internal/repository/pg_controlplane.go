package repository

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
)

// ControlPlaneRepository owns the review tables. It is separate from the
// campaign/sequence repositories so this module's reads and writes stay
// isolated from upstream campaign work.
type ControlPlaneRepository interface {
	GetSettings(ctx context.Context, orgID, campaignID uuid.UUID) (*models.ControlPlaneCampaignSettings, *errx.Error)
	UpsertSettings(ctx context.Context, in *models.ControlPlaneCampaignSettings) (*models.ControlPlaneCampaignSettings, *errx.Error)
	ListPolicies(ctx context.Context, orgID uuid.UUID, kind string) ([]models.ControlPlanePolicy, *errx.Error)
	CreatePolicy(ctx context.Context, in *models.ControlPlanePolicy) (*models.ControlPlanePolicy, *errx.Error)
	PolicyByID(ctx context.Context, orgID, id uuid.UUID) (*models.ControlPlanePolicy, *errx.Error)
	CreateArtifact(ctx context.Context, a *models.ControlPlaneArtifact) (*models.ControlPlaneArtifact, *errx.Error)
	ArtifactByTokenHash(ctx context.Context, hash string) (*models.ControlPlaneArtifact, *errx.Error)
	RevokeArtifact(ctx context.Context, orgID, id uuid.UUID) *errx.Error
	CampaignMetrics(ctx context.Context, orgID, campaignID uuid.UUID, windowDays int) (*models.ControlPlaneMetrics, *errx.Error)
	IngestTarget(ctx context.Context, orgID, campaignID, contactID, sequenceID uuid.UUID, stepIndex int) (bool, *errx.Error)

	CreateDraft(ctx context.Context, draft *models.ControlPlaneDraft, revision *models.ControlPlaneRevision) (*models.ControlPlaneDraft, *errx.Error)
	GetDraft(ctx context.Context, orgID, id uuid.UUID) (*models.ControlPlaneDraft, *errx.Error)
	DraftByIngestKey(ctx context.Context, orgID uuid.UUID, sourceSystem, sourceExternalID string) (*models.ControlPlaneDraft, *errx.Error)
	ListDrafts(ctx context.Context, orgID uuid.UUID, filter models.ControlPlaneDraftFilter) ([]models.ControlPlaneDraft, *errx.Error)
	UpdateDraftRevision(ctx context.Context, orgID, draftID uuid.UUID, expectedRevisionID *uuid.UUID, revision *models.ControlPlaneRevision) (*models.ControlPlaneDraft, *errx.Error)
	SetDraftState(ctx context.Context, orgID, draftID uuid.UUID, state string) *errx.Error

	ApproveDraft(ctx context.Context, orgID, draftID, revisionID uuid.UUID, fingerprint string, actorID *uuid.UUID, warnings []string) (*models.ControlPlaneApproval, *errx.Error)
	RejectDraft(ctx context.Context, orgID, draftID, revisionID uuid.UUID, state, reason string, actorID *uuid.UUID) *errx.Error
	GetActiveApproval(ctx context.Context, draftID uuid.UUID) (*models.ControlPlaneApproval, *errx.Error)
	FindForSend(ctx context.Context, orgID, campaignID, contactID, sequenceID uuid.UUID, stepIndex int) (*models.ControlPlaneDraft, *errx.Error)
	Coverage(ctx context.Context, orgID, campaignID uuid.UUID, stepIndex int) (total, approved int, xerr *errx.Error)
	LeadCount(ctx context.Context, orgID, campaignID uuid.UUID) (int, *errx.Error)
	ReleaseLeadReview(ctx context.Context, orgID, campaignID, contactID uuid.UUID) *errx.Error
	HoldLeadForReview(ctx context.Context, orgID, campaignID, contactID uuid.UUID) *errx.Error
	HoldCampaignLeadsForReview(ctx context.Context, orgID, campaignID uuid.UUID) *errx.Error
	ReleaseCampaignLeadHolds(ctx context.Context, orgID, campaignID uuid.UUID) *errx.Error

	CreateRiskOverride(ctx context.Context, ov *models.ControlPlaneRiskOverride) (*models.ControlPlaneRiskOverride, *errx.Error)
	ActiveRiskOverride(ctx context.Context, orgID, draftID uuid.UUID) (*models.ControlPlaneRiskOverride, *errx.Error)
	RevokeRiskOverride(ctx context.Context, orgID, draftID uuid.UUID) *errx.Error

	SaveQualityRun(ctx context.Context, run *models.ControlPlaneQualityRun) *errx.Error
	LatestQualityRun(ctx context.Context, revisionID uuid.UUID) (*models.ControlPlaneQualityRun, *errx.Error)
	AddEvent(ctx context.Context, event *models.ControlPlaneReviewEvent) *errx.Error

	ResolveContactByEmail(ctx context.Context, orgID uuid.UUID, email string) (*models.ControlPlaneContactSummary, *errx.Error)
	GetContact(ctx context.Context, orgID, contactID uuid.UUID) (*models.ControlPlaneContactSummary, *errx.Error)
	CampaignInfo(ctx context.Context, orgID, campaignID uuid.UUID) (string, string, *errx.Error)
	IsSuppressed(ctx context.Context, orgID uuid.UUID, email string) (bool, string, *errx.Error)
}

type controlPlaneRepository struct {
	DB *db.DB
}

func NewControlPlaneRepository(d *db.DB) ControlPlaneRepository {
	return &controlPlaneRepository{DB: d}
}

const controlPlaneDraftColumns = `
	d.id, d.organization_id, d.campaign_id, d.contact_id,
	COALESCE(d.sequence_id::text, ''), d.step_index, d.source, d.source_system,
	d.source_external_id, COALESCE(d.current_revision_id::text, ''),
	d.review_state, d.quality_state, d.verification_state, d.priority,
	d.created_at, d.updated_at,
	COALESCE(c.name, ''), ct.email, ct.first_name, ct.last_name, ct.company,
	COALESCE(ct.subscribed, true), ct.verification_status, ct.custom_fields`

func scanControlPlaneDraftWithContact(row pgx.Row) (*models.ControlPlaneDraft, error) {
	var d models.ControlPlaneDraft
	var seqID, revID string
	var custom []byte
	var email, first, last, company, verification string
	var subscribed bool
	if err := row.Scan(
		&d.ID, &d.OrganizationID, &d.CampaignID, &d.ContactID,
		&seqID, &d.StepIndex, &d.Source, &d.SourceSystem,
		&d.SourceExternalID, &revID,
		&d.ReviewState, &d.QualityState, &d.VerificationState, &d.Priority,
		&d.CreatedAt, &d.UpdatedAt,
		&d.CampaignName, &email, &first, &last, &company, &subscribed, &verification, &custom,
	); err != nil {
		return nil, err
	}
	if seqID != "" {
		if id, err := uuid.Parse(seqID); err == nil {
			d.SequenceID = &id
		}
	}
	if revID != "" {
		if id, err := uuid.Parse(revID); err == nil {
			d.CurrentRevisionID = &id
		}
	}
	fields := map[string]string{}
	if len(custom) > 0 {
		_ = json.Unmarshal(custom, &fields)
	}
	d.Contact = &models.ControlPlaneContactSummary{
		ID: d.ContactID, Email: email, FirstName: first, LastName: last,
		Company: company, Subscribed: subscribed, Verification: verification,
		CustomFields: fields,
	}
	return &d, nil
}

func (r *controlPlaneRepository) GetSettings(ctx context.Context, orgID, campaignID uuid.UUID) (*models.ControlPlaneCampaignSettings, *errx.Error) {
	var s models.ControlPlaneCampaignSettings
	err := r.DB.QueryRow(ctx, `
		SELECT campaign_id, organization_id, enabled, shadow, review_scope,
		       require_verification, require_quality, settings_version,
		       quality_policy_id, risk_policy_id, created_at, updated_at
		FROM controlplane_campaign_settings
		WHERE organization_id = $1 AND campaign_id = $2`, orgID, campaignID).
		Scan(&s.CampaignID, &s.OrganizationID, &s.Enabled, &s.Shadow, &s.ReviewScope,
			&s.RequireVerification, &s.RequireQuality, &s.Version,
			&s.QualityPolicyID, &s.RiskPolicyID, &s.CreatedAt, &s.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		db.CaptureError(err, "controlplane settings get", []any{orgID, campaignID}, "queryrow")
		return nil, errx.InternalError()
	}
	return &s, nil
}

func (r *controlPlaneRepository) UpsertSettings(ctx context.Context, in *models.ControlPlaneCampaignSettings) (*models.ControlPlaneCampaignSettings, *errx.Error) {
	_, err := r.DB.Exec(ctx, `
		INSERT INTO controlplane_campaign_settings
			(campaign_id, organization_id, enabled, shadow, review_scope, require_verification, require_quality, quality_policy_id, risk_policy_id)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
		ON CONFLICT (campaign_id) DO UPDATE SET
			enabled = EXCLUDED.enabled,
			shadow = EXCLUDED.shadow,
			review_scope = EXCLUDED.review_scope,
			require_verification = EXCLUDED.require_verification,
			require_quality = EXCLUDED.require_quality,
			quality_policy_id = EXCLUDED.quality_policy_id,
			risk_policy_id = EXCLUDED.risk_policy_id,
			settings_version = controlplane_campaign_settings.settings_version + 1,
			updated_at = now()`,
		in.CampaignID, in.OrganizationID, in.Enabled, in.Shadow, in.ReviewScope,
		in.RequireVerification, in.RequireQuality, in.QualityPolicyID, in.RiskPolicyID)
	if err != nil {
		db.CaptureError(err, "controlplane settings upsert", nil, "exec")
		return nil, errx.InternalError()
	}
	return r.GetSettings(ctx, in.OrganizationID, in.CampaignID)
}

func (r *controlPlaneRepository) CreateDraft(ctx context.Context, draft *models.ControlPlaneDraft, revision *models.ControlPlaneRevision) (*models.ControlPlaneDraft, *errx.Error) {
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		db.CaptureError(err, "controlplane draft begin", nil, "begin")
		return nil, errx.InternalError()
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if err := tx.QueryRow(ctx, `
		INSERT INTO controlplane_drafts
			(organization_id, campaign_id, contact_id, sequence_id, step_index,
			 source, source_system, source_external_id, review_state,
			 quality_state, verification_state, priority)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)
		RETURNING id, created_at, updated_at`,
		draft.OrganizationID, draft.CampaignID, draft.ContactID, draft.SequenceID, draft.StepIndex,
		draft.Source, draft.SourceSystem, draft.SourceExternalID, draft.ReviewState,
		draft.QualityState, draft.VerificationState, draft.Priority).
		Scan(&draft.ID, &draft.CreatedAt, &draft.UpdatedAt); err != nil {
		if isUniqueViolation(err) {
			return nil, errx.New(errx.Conflict, "a draft for that ingest key already exists")
		}
		db.CaptureError(err, "controlplane draft insert", nil, "queryrow")
		return nil, errx.InternalError()
	}

	revision.DraftID = draft.ID
	if err := tx.QueryRow(ctx, `
		INSERT INTO controlplane_draft_revisions
			(draft_id, revision_no, recipient_email, sender_account_id, from_name,
			 reply_to, subject, body_text, body_html, artifact_url, render_context,
			 content_hash, created_by)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)
		RETURNING id, created_at`,
		draft.ID, revision.RevisionNo, revision.RecipientEmail, revision.SenderAccountID,
		revision.FromName, revision.ReplyTo, revision.Subject, revision.BodyText,
		nullableString(revision.BodyHTML), nullableString(revision.ArtifactURL),
		controlPlaneJSON(revision.RenderContext), revision.ContentHash, revision.CreatedBy).
		Scan(&revision.ID, &revision.CreatedAt); err != nil {
		db.CaptureError(err, "controlplane revision insert", nil, "queryrow")
		return nil, errx.InternalError()
	}

	if _, err := tx.Exec(ctx, `
		UPDATE controlplane_drafts SET current_revision_id = $2, updated_at = now()
		WHERE id = $1`, draft.ID, revision.ID); err != nil {
		db.CaptureError(err, "controlplane draft revision link", nil, "exec")
		return nil, errx.InternalError()
	}
	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "controlplane draft commit", nil, "commit")
		return nil, errx.InternalError()
	}
	return r.GetDraft(ctx, draft.OrganizationID, draft.ID)
}

func (r *controlPlaneRepository) GetDraft(ctx context.Context, orgID, id uuid.UUID) (*models.ControlPlaneDraft, *errx.Error) {
	d, err := scanControlPlaneDraftWithContact(r.DB.QueryRow(ctx, `
		SELECT `+controlPlaneDraftColumns+`
		FROM controlplane_drafts d
		LEFT JOIN campaigns c ON c.id = d.campaign_id
		JOIN contacts ct ON ct.id = d.contact_id
		WHERE d.organization_id = $1 AND d.id = $2`, orgID, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errx.New(errx.NotFound, "draft not found")
	}
	if err != nil {
		db.CaptureError(err, "controlplane draft get", []any{orgID, id}, "queryrow")
		return nil, errx.InternalError()
	}
	if err := r.hydrateDraft(ctx, d); err != nil {
		return nil, err
	}
	return d, nil
}

func (r *controlPlaneRepository) hydrateDraft(ctx context.Context, d *models.ControlPlaneDraft) *errx.Error {
	if d.CurrentRevisionID != nil {
		rev, xerr := r.getRevision(ctx, *d.CurrentRevisionID)
		if xerr != nil {
			return xerr
		}
		d.CurrentRevision = rev
	}
	appr, xerr := r.GetActiveApproval(ctx, d.ID)
	if xerr != nil {
		return xerr
	}
	d.Approval = appr
	if d.CurrentRevisionID != nil {
		run, xerr := r.LatestQualityRun(ctx, *d.CurrentRevisionID)
		if xerr != nil {
			return xerr
		}
		d.Quality = run
	}
	return nil
}

func (r *controlPlaneRepository) getRevision(ctx context.Context, id uuid.UUID) (*models.ControlPlaneRevision, *errx.Error) {
	var rev models.ControlPlaneRevision
	var senderID, bodyHTML, artifact string
	var raw []byte
	err := r.DB.QueryRow(ctx, `
		SELECT id, draft_id, revision_no, recipient_email,
		       COALESCE(sender_account_id::text, ''), from_name, reply_to,
		       subject, body_text, COALESCE(body_html, ''), COALESCE(artifact_url, ''),
		       render_context, content_hash, created_by, created_at
		FROM controlplane_draft_revisions WHERE id = $1`, id).
		Scan(&rev.ID, &rev.DraftID, &rev.RevisionNo, &rev.RecipientEmail,
			&senderID, &rev.FromName, &rev.ReplyTo,
			&rev.Subject, &rev.BodyText, &bodyHTML, &artifact,
			&raw, &rev.ContentHash, &rev.CreatedBy, &rev.CreatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errx.New(errx.NotFound, "revision not found")
	}
	if err != nil {
		db.CaptureError(err, "controlplane revision get", []any{id}, "queryrow")
		return nil, errx.InternalError()
	}
	if senderID != "" {
		if v, err := uuid.Parse(senderID); err == nil {
			rev.SenderAccountID = &v
		}
	}
	if bodyHTML != "" {
		rev.BodyHTML = &bodyHTML
	}
	if artifact != "" {
		rev.ArtifactURL = &artifact
	}
	rev.RenderContext = map[string]any{}
	if len(raw) > 0 {
		_ = json.Unmarshal(raw, &rev.RenderContext)
	}
	return &rev, nil
}

func (r *controlPlaneRepository) ListDrafts(ctx context.Context, orgID uuid.UUID, f models.ControlPlaneDraftFilter) ([]models.ControlPlaneDraft, *errx.Error) {
	limit := f.Limit
	if limit <= 0 || limit > 2000 {
		limit = 200
	}
	args := []any{orgID}
	where := []string{"d.organization_id = $1"}
	add := func(v any) string { args = append(args, v); return fmt.Sprintf("$%d", len(args)) }
	if f.CampaignID != "" {
		if id, err := uuid.Parse(f.CampaignID); err == nil {
			where = append(where, "d.campaign_id = "+add(id))
		}
	}
	if f.ReviewState != "" {
		where = append(where, "d.review_state = "+add(f.ReviewState))
	}
	if f.QualityState != "" {
		where = append(where, "d.quality_state = "+add(f.QualityState))
	}
	if strings.TrimSpace(f.Search) != "" {
		p := add("%" + strings.TrimSpace(f.Search) + "%")
		where = append(where, "(ct.email ILIKE "+p+" OR ct.company ILIKE "+p+" OR COALESCE(cr.subject,'') ILIKE "+p+")")
	}
	limitArg := add(limit)
	q := `
		SELECT ` + controlPlaneDraftColumns + `,
		       COALESCE(cr.id::text, ''), COALESCE(cr.subject, ''), COALESCE(cr.recipient_email, ''), COALESCE(cr.revision_no, 0)
		FROM controlplane_drafts d
		LEFT JOIN campaigns c ON c.id = d.campaign_id
		JOIN contacts ct ON ct.id = d.contact_id
		LEFT JOIN controlplane_draft_revisions cr ON cr.id = d.current_revision_id
		WHERE ` + strings.Join(where, " AND ") + `
		ORDER BY d.updated_at DESC
		LIMIT ` + limitArg
	rows, err := r.DB.Query(ctx, q, args...)
	if err != nil {
		db.CaptureError(err, "controlplane drafts list", nil, "query")
		return nil, errx.InternalError()
	}
	defer rows.Close()
	out := []models.ControlPlaneDraft{}
	for rows.Next() {
		var d models.ControlPlaneDraft
		var seqID, revID, curRevID string
		var custom []byte
		var subj, rec string
		var revNo int
		var email, first, last, company, verification string
		var subscribed bool
		if err := rows.Scan(
			&d.ID, &d.OrganizationID, &d.CampaignID, &d.ContactID,
			&seqID, &d.StepIndex, &d.Source, &d.SourceSystem, &d.SourceExternalID, &revID,
			&d.ReviewState, &d.QualityState, &d.VerificationState, &d.Priority,
			&d.CreatedAt, &d.UpdatedAt, &d.CampaignName,
			&email, &first, &last, &company, &subscribed, &verification, &custom,
			&curRevID, &subj, &rec, &revNo,
		); err != nil {
			db.CaptureError(err, "controlplane drafts scan", nil, "scan")
			return nil, errx.InternalError()
		}
		d.Contact = &models.ControlPlaneContactSummary{ID: d.ContactID, Email: email, FirstName: first, LastName: last, Company: company, Subscribed: subscribed, Verification: verification}
		if len(custom) > 0 {
			fields := map[string]string{}
			_ = json.Unmarshal(custom, &fields)
			d.Contact.CustomFields = fields
		}
		if revID != "" {
			if id, err := uuid.Parse(revID); err == nil {
				d.CurrentRevisionID = &id
			}
		}
		if seqID != "" {
			if id, err := uuid.Parse(seqID); err == nil {
				d.SequenceID = &id
			}
		}
		if revNo > 0 {
			rev := &models.ControlPlaneRevision{Subject: subj, RecipientEmail: rec, RevisionNo: revNo}
			if curRevID != "" {
				if id, err := uuid.Parse(curRevID); err == nil {
					rev.ID = id
				}
			}
			d.CurrentRevision = rev
		}
		out = append(out, d)
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, "controlplane drafts rows", nil, "rows")
		return nil, errx.InternalError()
	}
	return out, nil
}

func (r *controlPlaneRepository) DraftByIngestKey(ctx context.Context, orgID uuid.UUID, sourceSystem, sourceExternalID string) (*models.ControlPlaneDraft, *errx.Error) {
	var id uuid.UUID
	err := r.DB.QueryRow(ctx, `
		SELECT id FROM controlplane_drafts
		WHERE organization_id = $1 AND source_system = $2 AND source_external_id = $3
		ORDER BY created_at DESC LIMIT 1`, orgID, sourceSystem, sourceExternalID).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		db.CaptureError(err, "controlplane draft by ingest key", nil, "queryrow")
		return nil, errx.InternalError()
	}
	return r.GetDraft(ctx, orgID, id)
}

func (r *controlPlaneRepository) UpdateDraftRevision(ctx context.Context, orgID, draftID uuid.UUID, expectedRevisionID *uuid.UUID, revision *models.ControlPlaneRevision) (*models.ControlPlaneDraft, *errx.Error) {
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		db.CaptureError(err, "controlplane revision begin", nil, "begin")
		return nil, errx.InternalError()
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var currentRev string
	if err := tx.QueryRow(ctx, `SELECT COALESCE(current_revision_id::text,'') FROM controlplane_drafts WHERE organization_id=$1 AND id=$2 FOR UPDATE`, orgID, draftID).Scan(&currentRev); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errx.New(errx.NotFound, "draft not found")
		}
		db.CaptureError(err, "controlplane revision lock", nil, "queryrow")
		return nil, errx.InternalError()
	}
	if expectedRevisionID != nil && currentRev != expectedRevisionID.String() {
		return nil, errx.NewWithIdentifier(errx.Conflict, "revision_changed", "this draft changed since you opened it; reload before saving")
	}
	var next int
	if err := tx.QueryRow(ctx, `SELECT COALESCE(MAX(revision_no),0)+1 FROM controlplane_draft_revisions WHERE draft_id=$1`, draftID).Scan(&next); err != nil {
		db.CaptureError(err, "controlplane revision number", nil, "queryrow")
		return nil, errx.InternalError()
	}
	revision.DraftID = draftID
	revision.RevisionNo = next
	if err := tx.QueryRow(ctx, `
		INSERT INTO controlplane_draft_revisions
			(draft_id, revision_no, recipient_email, sender_account_id, from_name,
			 reply_to, subject, body_text, body_html, artifact_url, render_context,
			 content_hash, created_by)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)
		RETURNING id, created_at`,
		draftID, next, revision.RecipientEmail, revision.SenderAccountID,
		revision.FromName, revision.ReplyTo, revision.Subject, revision.BodyText,
		nullableString(revision.BodyHTML), nullableString(revision.ArtifactURL),
		controlPlaneJSON(revision.RenderContext), revision.ContentHash, revision.CreatedBy).
		Scan(&revision.ID, &revision.CreatedAt); err != nil {
		db.CaptureError(err, "controlplane revision insert", nil, "queryrow")
		return nil, errx.InternalError()
	}
	if _, err := tx.Exec(ctx, `
		UPDATE controlplane_drafts
		SET current_revision_id=$3, review_state='pending_review', quality_state='pending', updated_at=now()
		WHERE organization_id=$1 AND id=$2`, orgID, draftID, revision.ID); err != nil {
		db.CaptureError(err, "controlplane revision update", nil, "exec")
		return nil, errx.InternalError()
	}
	if _, err := tx.Exec(ctx, `
		UPDATE controlplane_approvals SET revoked_at=now(), revoke_reason='new revision'
		WHERE draft_id=$1 AND revoked_at IS NULL`, draftID); err != nil {
		db.CaptureError(err, "controlplane approval revoke", nil, "exec")
		return nil, errx.InternalError()
	}
	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "controlplane revision commit", nil, "commit")
		return nil, errx.InternalError()
	}
	return r.GetDraft(ctx, orgID, draftID)
}

func (r *controlPlaneRepository) SetDraftState(ctx context.Context, orgID, draftID uuid.UUID, state string) *errx.Error {
	tag, err := r.DB.Exec(ctx, `UPDATE controlplane_drafts SET review_state=$3, updated_at=now() WHERE organization_id=$1 AND id=$2`, orgID, draftID, state)
	if err != nil {
		db.CaptureError(err, "controlplane draft state", nil, "exec")
		return errx.InternalError()
	}
	if tag.RowsAffected() == 0 {
		return errx.New(errx.NotFound, "draft not found")
	}
	return nil
}

func (r *controlPlaneRepository) ApproveDraft(ctx context.Context, orgID, draftID, revisionID uuid.UUID, fingerprint string, actorID *uuid.UUID, warnings []string) (*models.ControlPlaneApproval, *errx.Error) {
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		db.CaptureError(err, "controlplane approve begin", nil, "begin")
		return nil, errx.InternalError()
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var current string
	if err := tx.QueryRow(ctx, `SELECT COALESCE(current_revision_id::text,'') FROM controlplane_drafts WHERE organization_id=$1 AND id=$2 FOR UPDATE`, orgID, draftID).Scan(&current); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errx.New(errx.NotFound, "draft not found")
		}
		db.CaptureError(err, "controlplane approve lock", nil, "queryrow")
		return nil, errx.InternalError()
	}
	if current != revisionID.String() {
		return nil, errx.NewWithIdentifier(errx.Conflict, "revision_changed", "the draft changed since it was loaded; reload before approving")
	}
	if _, err := tx.Exec(ctx, `UPDATE controlplane_approvals SET revoked_at=now(), revoke_reason='replaced' WHERE draft_id=$1 AND revoked_at IS NULL`, draftID); err != nil {
		db.CaptureError(err, "controlplane approve revoke", nil, "exec")
		return nil, errx.InternalError()
	}
	var approval models.ControlPlaneApproval
	raw, _ := json.Marshal(warnings)
	err = tx.QueryRow(ctx, `
		INSERT INTO controlplane_approvals (draft_id, revision_id, approval_fingerprint, approved_by, warnings_ack)
		VALUES ($1,$2,$3,$4,$5)
		RETURNING id, draft_id, revision_id, approval_fingerprint, approved_by, approved_at, warnings_ack, revoked_at, revoked_by, revoke_reason`,
		draftID, revisionID, fingerprint, actorID, string(raw)).
		Scan(&approval.ID, &approval.DraftID, &approval.RevisionID, &approval.ApprovalFingerprint,
			&approval.ApprovedBy, &approval.ApprovedAt, &raw, &approval.RevokedAt,
			&approval.RevokedBy, &approval.RevokeReason)
	if err != nil {
		db.CaptureError(err, "controlplane approve insert", nil, "queryrow")
		return nil, errx.InternalError()
	}
	_ = json.Unmarshal(raw, &approval.WarningsAck)
	if _, err := tx.Exec(ctx, `UPDATE controlplane_drafts SET review_state='approved', updated_at=now() WHERE id=$1`, draftID); err != nil {
		db.CaptureError(err, "controlplane approve state", nil, "exec")
		return nil, errx.InternalError()
	}
	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "controlplane approve commit", nil, "commit")
		return nil, errx.InternalError()
	}
	return &approval, nil
}

func (r *controlPlaneRepository) RejectDraft(ctx context.Context, orgID, draftID, revisionID uuid.UUID, state, reason string, actorID *uuid.UUID) *errx.Error {
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		db.CaptureError(err, "controlplane reject begin", nil, "begin")
		return errx.InternalError()
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var current string
	if err := tx.QueryRow(ctx, `SELECT COALESCE(current_revision_id::text,'') FROM controlplane_drafts WHERE organization_id=$1 AND id=$2 FOR UPDATE`, orgID, draftID).Scan(&current); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return errx.New(errx.NotFound, "draft not found")
		}
		db.CaptureError(err, "controlplane reject lock", nil, "queryrow")
		return errx.InternalError()
	}
	if current != revisionID.String() {
		return errx.NewWithIdentifier(errx.Conflict, "revision_changed", "the draft changed since it was loaded")
	}
	if _, err := tx.Exec(ctx, `UPDATE controlplane_approvals SET revoked_at=now(), revoke_reason=$2 WHERE draft_id=$1 AND revoked_at IS NULL`, draftID, state); err != nil {
		db.CaptureError(err, "controlplane reject revoke", nil, "exec")
		return errx.InternalError()
	}
	if _, err := tx.Exec(ctx, `UPDATE controlplane_drafts SET review_state=$2, updated_at=now() WHERE id=$1`, draftID, state); err != nil {
		db.CaptureError(err, "controlplane reject state", nil, "exec")
		return errx.InternalError()
	}
	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "controlplane reject commit", nil, "commit")
		return errx.InternalError()
	}
	return nil
}

func (r *controlPlaneRepository) GetActiveApproval(ctx context.Context, draftID uuid.UUID) (*models.ControlPlaneApproval, *errx.Error) {
	var a models.ControlPlaneApproval
	var raw []byte
	err := r.DB.QueryRow(ctx, `
		SELECT id, draft_id, revision_id, approval_fingerprint, approved_by,
		       approved_at, warnings_ack, revoked_at, revoked_by, revoke_reason
		FROM controlplane_approvals
		WHERE draft_id=$1 AND revoked_at IS NULL
		ORDER BY approved_at DESC LIMIT 1`, draftID).
		Scan(&a.ID, &a.DraftID, &a.RevisionID, &a.ApprovalFingerprint, &a.ApprovedBy,
			&a.ApprovedAt, &raw, &a.RevokedAt, &a.RevokedBy, &a.RevokeReason)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		db.CaptureError(err, "controlplane approval get", []any{draftID}, "queryrow")
		return nil, errx.InternalError()
	}
	_ = json.Unmarshal(raw, &a.WarningsAck)
	return &a, nil
}

func (r *controlPlaneRepository) FindForSend(ctx context.Context, orgID, campaignID, contactID, sequenceID uuid.UUID, stepIndex int) (*models.ControlPlaneDraft, *errx.Error) {
	var id uuid.UUID
	err := r.DB.QueryRow(ctx, `
		SELECT d.id FROM controlplane_drafts d
		JOIN campaigns c ON c.id = d.campaign_id AND c.organization_id = $4
		WHERE d.campaign_id=$1 AND d.contact_id=$2
		  AND (
		    d.sequence_id = $5
		    OR (d.sequence_id IS NULL
		        AND $5 = '00000000-0000-0000-0000-000000000000'::uuid
		        AND d.step_index = $3)
		  )
		ORDER BY d.sequence_id NULLS LAST, d.updated_at DESC LIMIT 1`,
		campaignID, contactID, stepIndex, orgID, sequenceID).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		db.CaptureError(err, "controlplane find for send", nil, "queryrow")
		return nil, errx.InternalError()
	}
	return r.GetDraft(ctx, orgID, id)
}

func (r *controlPlaneRepository) Coverage(ctx context.Context, orgID, campaignID uuid.UUID, stepIndex int) (int, int, *errx.Error) {
	var total, approved int
	err := r.DB.QueryRow(ctx, `
		SELECT COUNT(DISTINCT d.contact_id), COUNT(DISTINCT d.contact_id) FILTER (WHERE d.review_state='approved')
		FROM controlplane_drafts d
		JOIN campaigns c ON c.id = d.campaign_id AND c.organization_id = $3
		WHERE d.campaign_id=$1 AND d.step_index=$2`, campaignID, stepIndex, orgID).Scan(&total, &approved)
	if err != nil {
		db.CaptureError(err, "controlplane coverage", nil, "queryrow")
		return 0, 0, errx.InternalError()
	}
	return total, approved, nil
}

func (r *controlPlaneRepository) SaveQualityRun(ctx context.Context, run *models.ControlPlaneQualityRun) *errx.Error {
	findings, _ := json.Marshal(run.Findings)
	judge, _ := json.Marshal(run.JudgeFindings)
	err := r.DB.QueryRow(ctx, `
		INSERT INTO controlplane_quality_runs
			(draft_id, revision_id, quality_state, findings, judge_state, judge_findings)
		VALUES ($1,$2,$3,$4,$5,$6)
		RETURNING id, created_at`,
		run.DraftID, run.RevisionID, run.QualityState, string(findings), run.JudgeState, string(judge)).
		Scan(&run.ID, &run.CreatedAt)
	if err != nil {
		db.CaptureError(err, "controlplane quality insert", nil, "queryrow")
		return errx.InternalError()
	}
	return nil
}

func (r *controlPlaneRepository) LatestQualityRun(ctx context.Context, revisionID uuid.UUID) (*models.ControlPlaneQualityRun, *errx.Error) {
	var run models.ControlPlaneQualityRun
	var findings, judge []byte
	err := r.DB.QueryRow(ctx, `
		SELECT id, draft_id, revision_id, quality_state, findings, judge_state, judge_findings, created_at
		FROM controlplane_quality_runs WHERE revision_id=$1 ORDER BY created_at DESC LIMIT 1`, revisionID).
		Scan(&run.ID, &run.DraftID, &run.RevisionID, &run.QualityState, &findings, &run.JudgeState, &judge, &run.CreatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		db.CaptureError(err, "controlplane quality get", nil, "queryrow")
		return nil, errx.InternalError()
	}
	_ = json.Unmarshal(findings, &run.Findings)
	_ = json.Unmarshal(judge, &run.JudgeFindings)
	return &run, nil
}

func (r *controlPlaneRepository) AddEvent(ctx context.Context, event *models.ControlPlaneReviewEvent) *errx.Error {
	detail, _ := json.Marshal(event.Detail)
	err := r.DB.QueryRow(ctx, `
		INSERT INTO controlplane_review_events
			(organization_id, campaign_id, draft_id, revision_id, actor_id, action, reason, detail)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8)
		RETURNING id, created_at`,
		event.OrganizationID, event.CampaignID, event.DraftID, event.RevisionID,
		event.ActorID, event.Action, event.Reason, string(detail)).
		Scan(&event.ID, &event.CreatedAt)
	if err != nil {
		db.CaptureError(err, "controlplane event insert", nil, "queryrow")
		return errx.InternalError()
	}
	return nil
}

func (r *controlPlaneRepository) ResolveContactByEmail(ctx context.Context, orgID uuid.UUID, email string) (*models.ControlPlaneContactSummary, *errx.Error) {
	var c models.ControlPlaneContactSummary
	var raw []byte
	err := r.DB.QueryRow(ctx, `
		SELECT id, email, first_name, last_name, company, COALESCE(subscribed,true), verification_status, custom_fields
		FROM contacts WHERE organization_id=$1 AND lower(email)=lower($2) LIMIT 1`, orgID, email).
		Scan(&c.ID, &c.Email, &c.FirstName, &c.LastName, &c.Company, &c.Subscribed, &c.Verification, &raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errx.New(errx.NotFound, "contact not found")
	}
	if err != nil {
		db.CaptureError(err, "controlplane contact resolve", nil, "queryrow")
		return nil, errx.InternalError()
	}
	c.CustomFields = map[string]string{}
	_ = json.Unmarshal(raw, &c.CustomFields)
	return &c, nil
}

func (r *controlPlaneRepository) GetContact(ctx context.Context, orgID, contactID uuid.UUID) (*models.ControlPlaneContactSummary, *errx.Error) {
	var c models.ControlPlaneContactSummary
	var raw []byte
	err := r.DB.QueryRow(ctx, `
		SELECT id, email, first_name, last_name, company, COALESCE(subscribed,true), verification_status, custom_fields
		FROM contacts WHERE organization_id=$1 AND id=$2`, orgID, contactID).
		Scan(&c.ID, &c.Email, &c.FirstName, &c.LastName, &c.Company, &c.Subscribed, &c.Verification, &raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errx.New(errx.NotFound, "contact not found")
	}
	if err != nil {
		db.CaptureError(err, "controlplane contact get", nil, "queryrow")
		return nil, errx.InternalError()
	}
	c.CustomFields = map[string]string{}
	_ = json.Unmarshal(raw, &c.CustomFields)
	return &c, nil
}

func nullableString(v *string) any {
	if v == nil || *v == "" {
		return nil
	}
	return *v
}

func controlPlaneJSON(v map[string]any) string {
	if v == nil {
		v = map[string]any{}
	}
	raw, _ := json.Marshal(v)
	return string(raw)
}

func (r *controlPlaneRepository) CampaignInfo(ctx context.Context, orgID, campaignID uuid.UUID) (string, string, *errx.Error) {
	var name, status string
	err := r.DB.QueryRow(ctx, `SELECT name, status::text FROM campaigns WHERE organization_id=$1 AND id=$2`, orgID, campaignID).Scan(&name, &status)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", "", errx.New(errx.NotFound, "campaign not found")
	}
	if err != nil {
		db.CaptureError(err, "controlplane campaign info", nil, "queryrow")
		return "", "", errx.InternalError()
	}
	return name, status, nil
}

func (r *controlPlaneRepository) IngestTarget(ctx context.Context, orgID, campaignID, contactID, sequenceID uuid.UUID, stepIndex int) (bool, *errx.Error) {
	var exists bool
	err := r.DB.QueryRow(ctx, `
		SELECT EXISTS (
			SELECT 1
			FROM campaign_leads cl
			JOIN campaigns c ON c.id = cl.campaign_id AND c.organization_id = $1
			JOIN sequences s ON s.id = $4 AND s.campaign_id = c.id AND s.organization_id = c.organization_id
			WHERE c.id = $2 AND cl.contact_id = $3 AND s.kind = 'email' AND s.position + 1 = $5
		)`, orgID, campaignID, contactID, sequenceID, stepIndex).Scan(&exists)
	if err != nil {
		db.CaptureError(err, "controlplane ingest target", nil, "queryrow")
		return false, errx.InternalError()
	}
	return exists, nil
}

func (r *controlPlaneRepository) IsSuppressed(ctx context.Context, orgID uuid.UUID, email string) (bool, string, *errx.Error) {
	var reason string
	err := r.DB.QueryRow(ctx, `
		SELECT reason FROM suppressed_recipients
		WHERE organization_id=$1 AND kind='email' AND lower(email)=lower($2)
		  AND (expires_at IS NULL OR expires_at > now())
		LIMIT 1`, orgID, email).Scan(&reason)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, "", nil
	}
	if err != nil {
		db.CaptureError(err, "controlplane suppression", nil, "queryrow")
		return false, "", errx.InternalError()
	}
	return true, reason, nil
}

func (r *controlPlaneRepository) LeadCount(ctx context.Context, orgID, campaignID uuid.UUID) (int, *errx.Error) {
	var n int
	if err := r.DB.QueryRow(ctx, `
		SELECT COUNT(*) FROM campaign_leads cl
		JOIN campaigns c ON c.id = cl.campaign_id AND c.organization_id = $2
		WHERE cl.campaign_id=$1`, campaignID, orgID).Scan(&n); err != nil {
		db.CaptureError(err, "controlplane lead count", nil, "queryrow")
		return 0, errx.InternalError()
	}
	return n, nil
}

// HoldLeadForReview parks a lead whose step was materialized, so routing moves
// to the next lead while the draft waits. A lead already paused by hand keeps
// its pause.
func (r *controlPlaneRepository) HoldLeadForReview(ctx context.Context, orgID, campaignID, contactID uuid.UUID) *errx.Error {
	_, err := r.DB.Exec(ctx, `
		UPDATE campaign_leads cl
		SET review_pending_at = COALESCE(cl.review_pending_at, NOW()),
		    paused_at = CASE WHEN cl.paused_at IS NULL THEN NOW() ELSE cl.paused_at END,
		    paused_until = CASE WHEN cl.paused_at IS NULL THEN NULL ELSE cl.paused_until END,
		    pause_reason = CASE WHEN cl.paused_at IS NULL THEN NULL ELSE cl.pause_reason END,
		    pause_source = CASE WHEN cl.paused_at IS NULL THEN 'review' ELSE cl.pause_source END
		FROM campaigns c
		WHERE c.id = cl.campaign_id AND c.organization_id = $3
		  AND cl.campaign_id = $1 AND cl.contact_id = $2`, campaignID, contactID, orgID)
	if err != nil {
		db.CaptureError(err, "controlplane hold lead review", nil, "exec")
		return errx.InternalError()
	}
	return nil
}

// HoldCampaignLeadsForReview parks every unstarted lead when a reviewed
// campaign starts, so no send can leave before its draft is materialized.
func (r *controlPlaneRepository) HoldCampaignLeadsForReview(ctx context.Context, orgID, campaignID uuid.UUID) *errx.Error {
	_, err := r.DB.Exec(ctx, `
		UPDATE campaign_leads cl
		SET review_pending_at = COALESCE(cl.review_pending_at, NOW()),
		    paused_at = CASE WHEN cl.paused_at IS NULL THEN NOW() ELSE cl.paused_at END,
		    paused_until = CASE WHEN cl.paused_at IS NULL THEN NULL ELSE cl.paused_until END,
		    pause_reason = CASE WHEN cl.paused_at IS NULL THEN NULL ELSE cl.pause_reason END,
		    pause_source = CASE WHEN cl.paused_at IS NULL THEN 'review' ELSE cl.pause_source END
		FROM campaigns c
		WHERE c.id = cl.campaign_id AND c.organization_id = $2
		  AND cl.campaign_id = $1
		  AND NOT EXISTS (
		      SELECT 1 FROM campaign_contact_progress p
		      WHERE p.campaign_id = cl.campaign_id AND p.contact_id = cl.contact_id AND p.sent_at IS NOT NULL
		  )`, campaignID, orgID)
	if err != nil {
		db.CaptureError(err, "controlplane hold campaign leads", nil, "exec")
		return errx.InternalError()
	}
	return nil
}

// ReleaseCampaignLeadHolds lifts the review holds when control-plane review is
// turned off. It runs only while Warmbly's own lead review is off, so it never
// releases a hold the other review mode still needs.
func (r *controlPlaneRepository) ReleaseCampaignLeadHolds(ctx context.Context, orgID, campaignID uuid.UUID) *errx.Error {
	_, err := r.DB.Exec(ctx, `
		UPDATE campaign_leads cl
		SET review_pending_at = NULL,
		    paused_at = CASE WHEN cl.pause_source = 'review' THEN NULL ELSE cl.paused_at END,
		    paused_until = CASE WHEN cl.pause_source = 'review' THEN NULL ELSE cl.paused_until END,
		    pause_reason = CASE WHEN cl.pause_source = 'review' THEN NULL ELSE cl.pause_reason END,
		    pause_source = CASE WHEN cl.pause_source = 'review' THEN NULL ELSE cl.pause_source END
		FROM campaigns c
		WHERE c.id = cl.campaign_id AND c.organization_id = $2 AND NOT c.review_leads
		  AND cl.campaign_id = $1
		  AND (cl.review_pending_at IS NOT NULL OR cl.pause_source = 'review')`, campaignID, orgID)
	if err != nil {
		db.CaptureError(err, "controlplane release campaign holds", nil, "exec")
		return errx.InternalError()
	}
	return nil
}

// ReleaseLeadReview lifts the first-email review hold after a control-plane
// approval. It touches only a hold whose source is review, so a manual pause
// survives.
func (r *controlPlaneRepository) ReleaseLeadReview(ctx context.Context, orgID, campaignID, contactID uuid.UUID) *errx.Error {
	_, err := r.DB.Exec(ctx, `
		UPDATE campaign_leads cl
		SET review_pending_at = NULL,
		    paused_at = CASE WHEN cl.pause_source = 'review' THEN NULL ELSE cl.paused_at END,
		    paused_until = CASE WHEN cl.pause_source = 'review' THEN NULL ELSE cl.paused_until END,
		    pause_reason = CASE WHEN cl.pause_source = 'review' THEN NULL ELSE cl.pause_reason END,
		    pause_source = CASE WHEN cl.pause_source = 'review' THEN NULL ELSE cl.pause_source END
		FROM campaigns c
		WHERE c.id = cl.campaign_id AND c.organization_id = $3
		  AND cl.campaign_id = $1 AND cl.contact_id = $2
		  AND (cl.review_pending_at IS NOT NULL OR cl.pause_source = 'review')`, campaignID, contactID, orgID)
	if err != nil {
		db.CaptureError(err, "controlplane release lead review", nil, "exec")
		return errx.InternalError()
	}
	return nil
}

func (r *controlPlaneRepository) CreateRiskOverride(ctx context.Context, ov *models.ControlPlaneRiskOverride) (*models.ControlPlaneRiskOverride, *errx.Error) {
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		db.CaptureError(err, "controlplane risk override begin", nil, "begin")
		return nil, errx.InternalError()
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if _, err := tx.Exec(ctx, `
		UPDATE controlplane_risk_overrides
		SET revoked_at = now()
		WHERE organization_id = $1 AND draft_id = $2 AND revoked_at IS NULL`, ov.OrganizationID, ov.DraftID); err != nil {
		db.CaptureError(err, "controlplane risk override revoke previous", nil, "exec")
		return nil, errx.InternalError()
	}
	err = tx.QueryRow(ctx, `
		INSERT INTO controlplane_risk_overrides
			(organization_id, draft_id, reason, created_by, expires_at)
		VALUES ($1,$2,$3,$4,$5)
		RETURNING id, created_at`, ov.OrganizationID, ov.DraftID, ov.Reason, ov.CreatedBy, ov.ExpiresAt).
		Scan(&ov.ID, &ov.CreatedAt)
	if err != nil {
		db.CaptureError(err, "controlplane risk override insert", nil, "queryrow")
		return nil, errx.InternalError()
	}
	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "controlplane risk override commit", nil, "commit")
		return nil, errx.InternalError()
	}
	return ov, nil
}

func (r *controlPlaneRepository) ActiveRiskOverride(ctx context.Context, orgID, draftID uuid.UUID) (*models.ControlPlaneRiskOverride, *errx.Error) {
	var ov models.ControlPlaneRiskOverride
	err := r.DB.QueryRow(ctx, `
		SELECT id, organization_id, draft_id, reason, created_by, expires_at, revoked_at, created_at
		FROM controlplane_risk_overrides
		WHERE organization_id = $1 AND draft_id = $2 AND revoked_at IS NULL AND expires_at > now()
		ORDER BY created_at DESC LIMIT 1`, orgID, draftID).
		Scan(&ov.ID, &ov.OrganizationID, &ov.DraftID, &ov.Reason, &ov.CreatedBy, &ov.ExpiresAt, &ov.RevokedAt, &ov.CreatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		db.CaptureError(err, "controlplane risk override get", nil, "queryrow")
		return nil, errx.InternalError()
	}
	return &ov, nil
}

func (r *controlPlaneRepository) RevokeRiskOverride(ctx context.Context, orgID, draftID uuid.UUID) *errx.Error {
	_, err := r.DB.Exec(ctx, `
		UPDATE controlplane_risk_overrides
		SET revoked_at = now()
		WHERE organization_id = $1 AND draft_id = $2 AND revoked_at IS NULL`, orgID, draftID)
	if err != nil {
		db.CaptureError(err, "controlplane risk override revoke", nil, "exec")
		return errx.InternalError()
	}
	return nil
}

func (r *controlPlaneRepository) ListPolicies(ctx context.Context, orgID uuid.UUID, kind string) ([]models.ControlPlanePolicy, *errx.Error) {
	rows, err := r.DB.Query(ctx, `
		SELECT id, organization_id, kind, name, version, config, created_by, created_at
		FROM controlplane_policies
		WHERE organization_id = $1 AND ($2 = '' OR kind = $2)
		ORDER BY kind, name, version DESC`, orgID, kind)
	if err != nil {
		db.CaptureError(err, "controlplane policies list", nil, "query")
		return nil, errx.InternalError()
	}
	defer rows.Close()
	out := []models.ControlPlanePolicy{}
	for rows.Next() {
		var p models.ControlPlanePolicy
		if err := rows.Scan(&p.ID, &p.OrganizationID, &p.Kind, &p.Name, &p.Version, &p.Config, &p.CreatedBy, &p.CreatedAt); err != nil {
			db.CaptureError(err, "controlplane policies scan", nil, "scan")
			return nil, errx.InternalError()
		}
		out = append(out, p)
	}
	if rows.Err() != nil {
		return nil, errx.InternalError()
	}
	return out, nil
}

func (r *controlPlaneRepository) CreatePolicy(ctx context.Context, in *models.ControlPlanePolicy) (*models.ControlPlanePolicy, *errx.Error) {
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		db.CaptureError(err, "controlplane policy begin", nil, "begin")
		return nil, errx.InternalError()
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`,
		in.OrganizationID.String()+":"+in.Kind+":"+in.Name); err != nil {
		db.CaptureError(err, "controlplane policy lock", nil, "exec")
		return nil, errx.InternalError()
	}
	if err := tx.QueryRow(ctx, `
		SELECT COALESCE(MAX(version), 0) + 1 FROM controlplane_policies
		WHERE organization_id = $1 AND kind = $2 AND name = $3`,
		in.OrganizationID, in.Kind, in.Name).Scan(&in.Version); err != nil {
		db.CaptureError(err, "controlplane policy version", nil, "queryrow")
		return nil, errx.InternalError()
	}
	err = tx.QueryRow(ctx, `
		INSERT INTO controlplane_policies (organization_id, kind, name, version, config, created_by)
		VALUES ($1,$2,$3,$4,$5,$6)
		RETURNING id, created_at`,
		in.OrganizationID, in.Kind, in.Name, in.Version, in.Config, in.CreatedBy).
		Scan(&in.ID, &in.CreatedAt)
	if err != nil {
		db.CaptureError(err, "controlplane policy insert", nil, "queryrow")
		return nil, errx.InternalError()
	}
	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "controlplane policy commit", nil, "commit")
		return nil, errx.InternalError()
	}
	return in, nil
}

func (r *controlPlaneRepository) PolicyByID(ctx context.Context, orgID, id uuid.UUID) (*models.ControlPlanePolicy, *errx.Error) {
	var p models.ControlPlanePolicy
	err := r.DB.QueryRow(ctx, `
		SELECT id, organization_id, kind, name, version, config, created_by, created_at
		FROM controlplane_policies WHERE organization_id = $1 AND id = $2`, orgID, id).
		Scan(&p.ID, &p.OrganizationID, &p.Kind, &p.Name, &p.Version, &p.Config, &p.CreatedBy, &p.CreatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		db.CaptureError(err, "controlplane policy get", nil, "queryrow")
		return nil, errx.InternalError()
	}
	return &p, nil
}

func (r *controlPlaneRepository) CreateArtifact(ctx context.Context, a *models.ControlPlaneArtifact) (*models.ControlPlaneArtifact, *errx.Error) {
	err := r.DB.QueryRow(ctx, `
		INSERT INTO controlplane_artifacts (organization_id, campaign_id, token_hash, html, created_by, expires_at)
		VALUES ($1,$2,$3,$4,$5,$6)
		RETURNING id, created_at`,
		a.OrganizationID, a.CampaignID, a.TokenHash, a.HTML, a.CreatedBy, a.ExpiresAt).
		Scan(&a.ID, &a.CreatedAt)
	if err != nil {
		db.CaptureError(err, "controlplane artifact insert", nil, "queryrow")
		return nil, errx.InternalError()
	}
	return a, nil
}

func (r *controlPlaneRepository) ArtifactByTokenHash(ctx context.Context, hash string) (*models.ControlPlaneArtifact, *errx.Error) {
	var a models.ControlPlaneArtifact
	err := r.DB.QueryRow(ctx, `
		SELECT id, organization_id, campaign_id, token_hash, html, created_by, expires_at, revoked_at, created_at
		FROM controlplane_artifacts
		WHERE token_hash = $1 AND revoked_at IS NULL AND expires_at > now()`, hash).
		Scan(&a.ID, &a.OrganizationID, &a.CampaignID, &a.TokenHash, &a.HTML, &a.CreatedBy, &a.ExpiresAt, &a.RevokedAt, &a.CreatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		db.CaptureError(err, "controlplane artifact get", nil, "queryrow")
		return nil, errx.InternalError()
	}
	return &a, nil
}

func (r *controlPlaneRepository) RevokeArtifact(ctx context.Context, orgID, id uuid.UUID) *errx.Error {
	if _, err := r.DB.Exec(ctx, `
		UPDATE controlplane_artifacts SET revoked_at = now()
		WHERE organization_id = $1 AND id = $2 AND revoked_at IS NULL`, orgID, id); err != nil {
		db.CaptureError(err, "controlplane artifact revoke", nil, "exec")
		return errx.InternalError()
	}
	return nil
}

func (r *controlPlaneRepository) CampaignMetrics(ctx context.Context, orgID, campaignID uuid.UUID, windowDays int) (*models.ControlPlaneMetrics, *errx.Error) {
	if _, _, xerr := r.CampaignInfo(ctx, orgID, campaignID); xerr != nil {
		return nil, xerr
	}
	if windowDays < 1 {
		windowDays = 30
	}
	if windowDays > 365 {
		windowDays = 365
	}
	var m models.ControlPlaneMetrics
	m.WindowDays = windowDays
	err := r.DB.QueryRow(ctx, `
		SELECT
		  (SELECT COUNT(*) FROM campaign_contact_progress p
		   WHERE p.campaign_id = $1 AND p.sent_at >= now() - make_interval(days => $2)),
		  (SELECT COUNT(*) FROM deliverability_events e
		   WHERE e.organization_id = $3 AND e.campaign_id = $1 AND e.event_type = 'bounce'
		     AND e.created_at >= now() - make_interval(days => $2)),
		  (SELECT COUNT(*) FROM deliverability_events e
		   WHERE e.organization_id = $3 AND e.campaign_id = $1 AND e.event_type = 'complaint'
		     AND e.created_at >= now() - make_interval(days => $2)),
		  (SELECT MAX(e.created_at) FROM deliverability_events e
		   WHERE e.organization_id = $3 AND e.campaign_id = $1
		     AND e.created_at >= now() - make_interval(days => $2))`,
		campaignID, windowDays, orgID).
		Scan(&m.Sent, &m.HardBounced, &m.Complained, &m.LastEventAt)
	if err != nil {
		db.CaptureError(err, "controlplane campaign metrics", nil, "queryrow")
		return nil, errx.InternalError()
	}
	m.SampleSize = m.Sent
	if m.Sent > 0 {
		m.HardBounceRate = float64(m.HardBounced) / float64(m.Sent)
		m.SoftBounceRate = float64(m.SoftBounced) / float64(m.Sent)
		m.ComplaintRate = float64(m.Complained) / float64(m.Sent)
	}
	return &m, nil
}
