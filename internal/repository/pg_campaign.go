package repository

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/app/tz"
	"github.com/warmbly/warmbly/internal/bitmask"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/geo"
	"github.com/warmbly/warmbly/internal/pkg/mailhtml"
	"github.com/warmbly/warmbly/internal/utils"
	"github.com/warmbly/warmbly/internal/utils/paging"
	"github.com/warmbly/warmbly/internal/utils/validate"
)

type CampaignRepository interface {
	Create(ctx context.Context, userID string, orgID *uuid.UUID, data *models.CreateCampaign) (*models.Campaign, *errx.Error)
	// WorkspaceTimezone is the zone a campaign with no timezone of its own is
	// read in: the workspace's, else UTC.
	WorkspaceTimezone(ctx context.Context, orgID uuid.UUID) string
	Get(ctx context.Context, userID, id string) (*models.Campaign, error)
	GetByID(ctx context.Context, campaignID uuid.UUID) (*models.Campaign, error)
	GetSequenceByID(ctx context.Context, sequenceID uuid.UUID) (*models.Sequence, error)
	GetSequencesByCampaignID(ctx context.Context, campaignID uuid.UUID) ([]models.Sequence, error)
	// GetSequencesRoutingByCampaignID returns every step of a campaign with the
	// fields needed to walk the flow graph at reply time: id, position, kind,
	// action config, and the branching tree (conditions). GetSequencesByCampaignID
	// deliberately omits conditions/kind/action, so this is the routing-aware
	// variant used by the instant reply-trigger executor to find the matched
	// branch and follow its action chain.
	GetSequencesRoutingByCampaignID(ctx context.Context, campaignID uuid.UUID) ([]models.Sequence, error)
	// Search filters by name substring, folder id, and status bucket
	// ("draft" | "active" | "paused" | "completed"; paused matches every
	// paused_* variant; empty means all).
	Search(ctx context.Context, userID, query string, cursor, folder *string, status string, limit int32, allowed []uuid.UUID) (*models.CampaignsResult, error)
	// Overview returns status-bucket counts plus per-folder totals for the
	// campaigns browser sidebar.
	Overview(ctx context.Context, orgID string, allowed []uuid.UUID) (*models.CampaignsOverview, error)
	Update(ctx context.Context, orgID, query string, data *models.UpdateCampaign) (*models.Campaign, *errx.Error)
	UpdateStatus(ctx context.Context, campaignID uuid.UUID, status string) error
	// MarkCompleted moves an active campaign to completed; true only for the call that made the change.
	MarkCompleted(ctx context.Context, campaignID uuid.UUID) (bool, error)
	UpdateStatusWithLock(ctx context.Context, campaignID uuid.UUID, status string) error
	// Delete removes the campaign, its cascading data and every pending task
	// parked for it, in one transaction. Tenancy is the caller's job.
	Delete(ctx context.Context, campaignID uuid.UUID) error
	// Duplicate copies a campaign's configuration into a new draft (steps
	// with their branch graph, tags, folders, senders, variants, advanced
	// settings, attachment rows) and none of its execution state.
	Duplicate(ctx context.Context, in DuplicateCampaignInput) (*models.Campaign, error)
	// CopyToOrganization copies a campaign's configuration into a draft in
	// another workspace, without anything that only means something in the source.
	CopyToOrganization(ctx context.Context, in CopyCampaignAcrossInput) (*models.Campaign, []models.CopyReview, bool, error)

	// Campaign start/stop
	StartCampaign(ctx context.Context, campaignID uuid.UUID) error
	StopCampaign(ctx context.Context, campaignID uuid.UUID) error
	ValidateCampaignReady(ctx context.Context, campaignID uuid.UUID) error
	// CountLeadsWithoutSocial is how many of the campaign's leads have no handle, by channel.
	CountLeadsWithoutSocial(ctx context.Context, campaignID uuid.UUID) (map[string]int, error)
	GetPendingCampaignTasks(ctx context.Context, campaignID uuid.UUID) ([]Task, error)
	// IsPacedSuccessor reports whether a pending wakeup was parked by a tick
	// that sent, so it is send spacing rather than a deferral recheck.
	IsPacedSuccessor(ctx context.Context, campaignID uuid.UUID, pending Task) (bool, error)
	// ListCampaignScheduleCandidates returns active campaigns that have NO pending
	// task — their self-perpetuating chain died and needs re-seeding. Used by the
	// campaign reconciler.
	ListCampaignScheduleCandidates(ctx context.Context, limit int) ([]uuid.UUID, error)
	// ListStaleParkedCampaigns returns active campaigns whose EARLIEST pending
	// task is parked further ahead than staleAfter, with that task. Even
	// distribution can only push a successor to the end of the mailbox's current
	// day, so anything beyond a day was parked by a deferral and may be holding
	// the campaign asleep past work that has since become due (leads imported, a
	// reply routing a contact onto a live branch). The reconciler re-checks each.
	ListStaleParkedCampaigns(ctx context.Context, staleAfter time.Duration, limit int) ([]ParkedCampaignTask, error)
	CountActiveForOrganization(ctx context.Context, orgID uuid.UUID) (int, error)
	// ListIDsByStatus lists the org's campaigns parked at one status.
	ListIDsByStatus(ctx context.Context, orgID uuid.UUID, status string) ([]uuid.UUID, error)
	// ListActiveCampaignIDs pages the ids of every active campaign on the
	// instance, keyset-ordered by id from afterID (uuid.Nil for the first page),
	// for the background send-plan snapshotter.
	ListActiveCampaignIDs(ctx context.Context, afterID uuid.UUID, limit int) ([]uuid.UUID, error)
	AccountHasActiveCampaign(ctx context.Context, accountID uuid.UUID) (bool, error)
	// CountActiveCampaignsForAccount returns how many active campaigns send
	// from the given mailbox (matched through the campaign's email tags OR an
	// explicit campaign_senders row). Automatic warmup yields to a mailbox's
	// campaign sending only while this is non-zero.
	CountActiveCampaignsForAccount(ctx context.Context, accountID uuid.UUID) (int, error)
	// CountActiveCampaignsForAccounts is the batched form, keyed by account id,
	// so a status list resolves campaign membership for the whole page in one
	// query. An account backing no active campaign maps to 0.
	CountActiveCampaignsForAccounts(ctx context.Context, accountIDs []uuid.UUID) (map[uuid.UUID]int, error)
	// CampaignSendLoadForAccounts is each mailbox's campaign emails per sending
	// day: today's count, or the average over the days it sent in the last
	// `days`, whichever is higher. A mailbox with no campaign sends is absent.
	CampaignSendLoadForAccounts(ctx context.Context, accountIDs []uuid.UUID, days int) (map[uuid.UUID]int, error)

	// ── Explicit sender pool (feature 1) ────────────────────────────────
	// GetCampaignSenders returns the campaign's explicit sender rows.
	GetCampaignSenders(ctx context.Context, campaignID uuid.UUID) ([]models.CampaignSender, error)
	ReweightSenders(ctx context.Context, orgID, campaignID uuid.UUID, version time.Time, weights map[uuid.UUID]int) *errx.Error
	// ReplaceCampaignSenders atomically replaces the explicit sender pool
	// (delete-all + multi-insert in one tx). Every account must belong to the
	// campaign owner; an empty list clears the pool (the campaign then resolves
	// from its email tags, or all active mailboxes when it has none).
	ReplaceCampaignSenders(ctx context.Context, campaignID uuid.UUID, in []models.CampaignSenderInput) ([]models.CampaignSender, *errx.Error)
	// AdvanceCampaignSender bumps the round-robin cursor and stamps last_sent_at
	// for the chosen mailbox in a single atomic UPDATE. Fires only on a genuine
	// send so the round-robin/LRU cursors stay coherent under concurrency.
	AdvanceCampaignSender(ctx context.Context, campaignID, accountID uuid.UUID) error

	// ── Per-campaign ramp + daily counters (features 2 & 4) ─────────────
	// AdvanceRampLevel settles today's ramp level once per UTC day: it rises
	// only after a day the campaign sent. Idempotent; a no-op when ramp is off.
	AdvanceRampLevel(ctx context.Context, campaignID uuid.UUID) error
	// RampUsage reports which days the campaign sent on, relative to its ramp
	// level, for projections that mirror AdvanceRampLevel.
	RampUsage(ctx context.Context, campaignID uuid.UUID) (CampaignRampUsage, error)
	// CountNewLeadsStartedToday returns new_leads_started for the current UTC
	// day (0 when no row exists yet).
	CountNewLeadsStartedToday(ctx context.Context, campaignID uuid.UUID) (int, error)
	// LeadTimezones counts the campaign's leads by resolved timezone, largest first.
	LeadTimezones(ctx context.Context, orgID, campaignID uuid.UUID) (*models.CampaignLeadTimezones, error)
	// DecrementCampaignDailySend gives back a send that never left, against the
	// day it was counted on (sentAt), so the new-lead cap does not charge for
	// it. The matching increment lives in CampaignProgressRepository.ReserveSend,
	// which counts the send in the same transaction that reserves it.
	DecrementCampaignDailySend(ctx context.Context, campaignID uuid.UUID, sentAt time.Time, newLead bool) error
	// ReopenAfterSendFailure flips a campaign that completed while a send was
	// still in flight back to active, so the failed step is retried instead of
	// being finalised as done. Returns true when the status changed.
	ReopenAfterSendFailure(ctx context.Context, campaignID uuid.UUID) (bool, error)
	// MarkIdle stamps idle_since on an active continuous campaign that has no
	// lead left to send to; true only when it was not already idle.
	MarkIdle(ctx context.Context, campaignID uuid.UUID) (bool, error)
	// ClearIdle removes the idle mark once there is something to send.
	ClearIdle(ctx context.Context, campaignID uuid.UUID) error
	// KeepRunning turns on continuous for one of the organization's campaigns.
	// Returns true only on the transition; ErrResourceNotFound when the
	// campaign is not the organization's.
	KeepRunning(ctx context.Context, orgID, campaignID uuid.UUID) (bool, error)

	// ── Campaign-scoped tracking domain (feature 5) ─────────────────────
	// SetCampaignTrackingDomainVerified flips the verified flag / timestamp on
	// the campaign-scoped tracking-domain override.
	SetCampaignTrackingDomainVerified(ctx context.Context, campaignID uuid.UUID, verified bool, at *time.Time) error
}

type campaignRepository struct {
	DB *db.DB
}

func NewCampaignRepostory(db *db.DB) CampaignRepository {
	return &campaignRepository{
		DB: db,
	}
}

// CAMPAIGN_SELECT and its scan dests (getCampaign), CAMPAIGN_SELECT_FULL +
// getCampaignFull, and the hand-written GetByID Scan MUST stay in lockstep:
// the new send-control columns are appended AFTER created_at in the base list
// (and BETWEEN created_at and the tag/folder aggregates in the _FULL list) so
// every scanner reads the same column order. A mismatch is a runtime scan error
// that compiles and lints cleanly — change all four together.
const CAMPAIGN_SELECT = `id, name, description, status,
		  stop_on_reply, open_tracking, link_tracking,
		  text_only, daily_limit, unsubscribe_header, risky_emails,
		  cc_addr, bcc_addr, start_date, end_date, timezone, COALESCE(NULLIF(timezone, ''), (SELECT NULLIF(o.timezone, '') FROM organizations o WHERE o.id = organization_id), 'UTC') AS effective_timezone, days,
		  start_time, end_time,
		  contact_order_by, contact_order_dir, contact_order_field,
		  updated_at, created_at,
		  sender_strategy, rotation_mode,
		  ramp_enabled, ramp_start, ramp_increment, ramp_ceiling, ramp_level, ramp_level_date,
		  esp_match_mode, max_new_leads_per_day, prioritize_new_leads, entry_delay_minutes,
		  tracking_domain, tracking_domain_verified, tracking_domain_verified_at,
		  schedule_windows,
		  guardrail_enabled, guardrail_bounce_rate_max, guardrail_complaint_rate_max,
		  guardrail_reply_rate_min, guardrail_min_sample, guardrail_window_days,
		  guardrail_tripped_at, guardrail_reason,
		  utm_tracking, utm_source, utm_medium, utm_campaign,
		  unsubscribe_mode,
		  continuous, idle_since, stop_on_meeting,
		  follow_up_sender, timezone_mode, warmup_graduation, review_leads, stop_on_company_reply, exclude_contacted, max_per_company, priority, allocation_mode, allocation_weight, reserved_slots, esp_rules`

func getCampaign(rows db.Scannable, campaign *models.Campaign, extra ...any) error {
	var dest []any = []any{
		&campaign.ID, &campaign.Name, &campaign.Description, &campaign.Status,
		&campaign.StopOnReply, &campaign.OpenTracking, &campaign.LinkTracking,
		&campaign.TextOnly, &campaign.DailyLimit, &campaign.UnsubscribeHeader, &campaign.RiskyEmails,
		&campaign.CC, &campaign.BCC, &campaign.StartDate, &campaign.EndDate, &campaign.Timezone, &campaign.EffectiveTimezone, &campaign.Days,
		&campaign.StartTime, &campaign.EndTime,
		&campaign.ContactOrderBy, &campaign.ContactOrderDir, &campaign.ContactOrderField,
		&campaign.UpdatedAt, &campaign.CreatedAt,
		&campaign.SenderStrategy, &campaign.RotationMode,
		&campaign.RampEnabled, &campaign.RampStart, &campaign.RampIncrement, &campaign.RampCeiling, &campaign.RampLevel, &campaign.RampLevelDate,
		&campaign.ESPMatchMode, &campaign.MaxNewLeadsPerDay, &campaign.PrioritizeNewLeads, &campaign.EntryDelayMinutes,
		&campaign.TrackingDomain, &campaign.TrackingDomainVerified, &campaign.TrackingDomainVerifiedAt,
		&campaign.ScheduleWindows,
		&campaign.GuardrailEnabled, &campaign.GuardrailBounceRateMax, &campaign.GuardrailComplaintRateMax,
		&campaign.GuardrailReplyRateMin, &campaign.GuardrailMinSample, &campaign.GuardrailWindowDays,
		&campaign.GuardrailTrippedAt, &campaign.GuardrailReason,
		&campaign.UTMTracking, &campaign.UTMSource, &campaign.UTMMedium, &campaign.UTMCampaign,
		&campaign.UnsubscribeMode,
		&campaign.Continuous, &campaign.IdleSince, &campaign.StopOnMeeting,
		&campaign.FollowUpSender, &campaign.TimezoneMode, &campaign.WarmupGraduation, &campaign.ReviewLeads, &campaign.StopOnCompanyReply,
		&campaign.ExcludeContacted, &campaign.MaxPerCompany, &campaign.Priority, &campaign.AllocationMode, &campaign.AllocationWeight, &campaign.ReservedSlots, &campaign.ESPRules,
	}
	dest = append(dest, extra...)
	return rows.Scan(
		dest...,
	)
}

const CAMPAIGN_SELECT_FULL = `
	c.id, c.name, c.description, c.status,
	c.stop_on_reply, c.open_tracking, c.link_tracking,
	c.text_only, c.daily_limit, c.unsubscribe_header, c.risky_emails,
	c.cc_addr, c.bcc_addr, c.start_date, c.end_date, c.timezone, COALESCE(NULLIF(c.timezone, ''), (SELECT NULLIF(o.timezone, '') FROM organizations o WHERE o.id = c.organization_id), 'UTC') AS effective_timezone, c.days,
	c.start_time, c.end_time,
	c.contact_order_by, c.contact_order_dir, c.contact_order_field,
	c.updated_at, c.created_at,
	c.sender_strategy, c.rotation_mode,
	c.ramp_enabled, c.ramp_start, c.ramp_increment, c.ramp_ceiling, c.ramp_level, c.ramp_level_date,
	c.esp_match_mode, c.max_new_leads_per_day, c.prioritize_new_leads, c.entry_delay_minutes,
	c.tracking_domain, c.tracking_domain_verified, c.tracking_domain_verified_at,
	c.schedule_windows,
	c.guardrail_enabled, c.guardrail_bounce_rate_max, c.guardrail_complaint_rate_max,
	c.guardrail_reply_rate_min, c.guardrail_min_sample, c.guardrail_window_days,
	c.guardrail_tripped_at, c.guardrail_reason,
	c.utm_tracking, c.utm_source, c.utm_medium, c.utm_campaign,
	c.unsubscribe_mode,
	c.continuous, c.idle_since, c.stop_on_meeting,
	c.follow_up_sender, c.timezone_mode, c.warmup_graduation, c.review_leads, c.stop_on_company_reply, c.exclude_contacted, c.max_per_company, c.priority, c.allocation_mode, c.allocation_weight, c.reserved_slots, c.esp_rules,
	COALESCE(array_agg(cet.tag_id) FILTER (WHERE cet.tag_id IS NOT NULL), '{}') AS email_tag_ids,
	COALESCE(array_agg(cec.folder_id) FILTER (WHERE cec.folder_id IS NOT NULL), '{}') AS email_folder_ids
`

func getCampaignFull(rows db.Scannable, campaign *models.Campaign) error {
	return getCampaign(rows, campaign, &campaign.EmailTags, &campaign.Folders)
}

// WorkspaceTimezone is the zone a campaign with none of its own is read in:
// the workspace timezone, else UTC.
func (r *campaignRepository) WorkspaceTimezone(ctx context.Context, orgID uuid.UUID) string {
	var zone string
	if err := resultDB(ctx, r.DB).QueryRow(ctx, `SELECT timezone FROM organizations WHERE id = $1`, orgID).Scan(&zone); err == nil && zone != "" {
		return zone
	}
	return "UTC"
}

// Create inserts a new campaign and, in the same transaction, applies every
// optional bit of initial config the caller sent (schedule, tracking flags,
// sender pool, initial sequences, A/B variants, advanced overrides). The
// previous version omitted updated_at/created_at which are NOT NULL and have
// no DEFAULT, so any call returned a 500.
func (r *campaignRepository) Create(ctx context.Context, userID string, orgID *uuid.UUID, data *models.CreateCampaign) (*models.Campaign, *errx.Error) {
	// Validate all optional inputs up front so we don't open a tx for a
	// payload we'll reject. Required fields are validated by the service.
	days := bitmask.DefaultDays()
	if data.Days != nil {
		if err := validate.CampaignDays(*data.Days); err != nil {
			return nil, err
		}
		days = *data.Days
	}
	// Empty follows the workspace timezone, resolved on every read.
	timezone := ""
	if data.Timezone != nil && *data.Timezone != "" {
		if !tz.Valid(*data.Timezone) {
			return nil, errx.ErrTimezone
		}
		timezone = *data.Timezone
	}
	startTime := "08:00"
	if data.StartTime != nil {
		if err := validate.CampaignTime(*data.StartTime); err != nil {
			return nil, err
		}
		startTime = *data.StartTime
	}
	endTime := "18:00"
	if data.EndTime != nil {
		if err := validate.CampaignTime(*data.EndTime); err != nil {
			return nil, err
		}
		endTime = *data.EndTime
	}
	var scheduleWindows models.ScheduleWindows
	if data.ScheduleWindows != nil {
		if err := validate.CampaignScheduleWindows(data.ScheduleWindows); err != nil {
			return nil, err
		}
		scheduleWindows = *data.ScheduleWindows
	}
	if data.StartDate != nil {
		if err := validate.CampaignStartDate(*data.StartDate); err != nil {
			return nil, err
		}
	}
	if data.EndDate != nil {
		if err := validate.CampaignEndDate(*data.EndDate); err != nil {
			return nil, err
		}
	}
	dailyLimit := config.CampaignLimitDefault
	if data.DailyLimit != nil {
		if err := validate.CampaignDailyLimit(*data.DailyLimit); err != nil {
			return nil, err
		}
		dailyLimit = *data.DailyLimit
	}
	if data.CC != nil && !validate.EmailBulk(data.CC) {
		return nil, errx.ErrEmail
	}
	if data.BCC != nil && !validate.EmailBulk(data.BCC) {
		return nil, errx.ErrEmail
	}
	for i, seq := range data.Sequences {
		if len(seq.Name) > 50 {
			return nil, errx.ErrSequenceName
		}
		if len(seq.Subject) > config.SequenceSubjectLimit {
			return nil, errx.ErrSequenceSubject
		}
		if len(seq.BodyPlain) > config.SequenceBodyLimit || len(seq.BodyHTML) > config.SequenceBodyLimit {
			return nil, errx.ErrSequenceBody
		}
		if seq.Name == "" {
			data.Sequences[i].Name = fmt.Sprintf("Step %d", i+1)
		}
	}
	variants := make([]models.CreateCampaignABVariantRequest, 0, len(data.Variants))
	for _, v := range data.Variants {
		v.SequenceID = nil // Preserve the legacy campaign-wide scope.
		variants = append(variants, v)
	}
	for i, step := range data.Sequences {
		if len(step.Variants) == 0 {
			continue
		}
		if step.Kind != "" && step.Kind != "email" {
			return nil, errx.New(errx.BadRequest, "only email steps can have A/B variants")
		}
		names := make(map[string]bool)
		control := false
		for _, v := range step.Variants {
			if v.SequenceID != nil || v.Weight < 1 || v.Weight > 100 || strings.TrimSpace(v.Name) == "" || names[v.Name] || (v.IsControl && control) {
				return nil, errx.New(errx.BadRequest, fmt.Sprintf("Step %d needs unique variant names, weights from 1 to 100, at most one control and no step_id.", i+1))
			}
			names[v.Name] = true
			control = control || v.IsControl
		}
	}
	for _, v := range data.Variants {
		if v.Name == "" {
			return nil, errx.New(errx.BadRequest, "A/B variant name is required")
		}
		if len(v.Subject) > config.SequenceSubjectLimit {
			return nil, errx.ErrSequenceSubject
		}
		if len(v.BodyPlain) > config.SequenceBodyLimit || len(v.BodyHTML) > config.SequenceBodyLimit {
			return nil, errx.ErrSequenceBody
		}
	}

	cc := data.CC
	if cc == nil {
		cc = []string{}
	}
	bcc := data.BCC
	if bcc == nil {
		bcc = []string{}
	}

	// Default stop_on_reply ON: continuing to cold-email someone who already
	// replied is the classic deliverability / complaint-rate mistake, so new
	// campaigns ship with it on unless the caller explicitly opts out.
	stopOnReply := true
	if data.StopOnReply != nil {
		stopOnReply = *data.StopOnReply
	}
	stopOnMeeting := true
	if data.StopOnMeeting != nil {
		stopOnMeeting = *data.StopOnMeeting
	}
	openTracking := false
	if data.OpenTracking != nil {
		openTracking = *data.OpenTracking
	}
	linkTracking := false
	if data.LinkTracking != nil {
		linkTracking = *data.LinkTracking
	}
	textOnly := false
	if data.TextOnly != nil {
		textOnly = *data.TextOnly
	}
	unsubHeader := true
	if data.UnsubscribeHeader != nil {
		unsubHeader = *data.UnsubscribeHeader
	}
	riskyEmails := true
	if data.RiskyEmails != nil {
		riskyEmails = *data.RiskyEmails
	}
	unsubMode := string(models.UnsubscribeModeInherit)
	if data.UnsubscribeMode != nil {
		if !models.ValidUnsubscribeMode(*data.UnsubscribeMode) {
			return nil, errx.New(errx.BadRequest, "unsubscribe_mode must be inherit, text, link or off")
		}
		unsubMode = *data.UnsubscribeMode
	}

	utmTracking := false
	if data.UTMTracking != nil {
		utmTracking = *data.UTMTracking
	}
	utmSource, utmMedium, utmCampaign := "", "", ""
	if data.UTMSource != nil {
		utmSource = strings.TrimSpace(*data.UTMSource)
	}
	if data.UTMMedium != nil {
		utmMedium = strings.TrimSpace(*data.UTMMedium)
	}
	if data.UTMCampaign != nil {
		utmCampaign = strings.TrimSpace(*data.UTMCampaign)
	}
	for _, v := range []string{utmSource, utmMedium, utmCampaign} {
		if err := validate.CampaignUTMValue(v); err != nil {
			return nil, err
		}
	}

	// ── Net-new send controls. Defaults reproduce today's behavior exactly. ──
	senderStrategy := "tags"
	if data.SenderStrategy != nil {
		if err := validate.CampaignSenderStrategy(*data.SenderStrategy); err != nil {
			return nil, err
		}
		senderStrategy = *data.SenderStrategy
	}
	rotationMode := "weighted"
	if data.RotationMode != nil {
		if err := validate.CampaignRotationMode(*data.RotationMode); err != nil {
			return nil, err
		}
		rotationMode = *data.RotationMode
	}
	followUpSender := string(models.FollowUpSameMailbox)
	if data.FollowUpSender != nil {
		if err := validate.CampaignFollowUpSender(*data.FollowUpSender); err != nil {
			return nil, err
		}
		followUpSender = *data.FollowUpSender
	}
	timezoneMode := string(models.TimezoneModeCampaign)
	if data.TimezoneMode != nil {
		if err := validate.CampaignTimezoneMode(*data.TimezoneMode); err != nil {
			return nil, err
		}
		timezoneMode = *data.TimezoneMode
	}
	rampEnabled := false
	if data.RampEnabled != nil {
		rampEnabled = *data.RampEnabled
	}
	rampStart := config.CampaignRampStartDefault
	if data.RampStart != nil {
		rampStart = *data.RampStart
	}
	rampIncrement := config.CampaignRampIncrementDefault
	if data.RampIncrement != nil {
		rampIncrement = *data.RampIncrement
	}
	rampCeiling := config.CampaignRampCeilingDefault
	if data.RampCeiling != nil {
		rampCeiling = *data.RampCeiling
	}
	if data.RampEnabled != nil || data.RampStart != nil || data.RampIncrement != nil || data.RampCeiling != nil {
		if err := validate.CampaignRamp(rampStart, rampIncrement, rampCeiling); err != nil {
			return nil, err
		}
	}
	warmupGraduation := true
	if data.WarmupGraduation != nil {
		warmupGraduation = *data.WarmupGraduation
	}
	espMatchMode := "off"
	if data.ESPMatchMode != nil {
		if err := validate.CampaignESPMatchMode(*data.ESPMatchMode); err != nil {
			return nil, err
		}
		espMatchMode = *data.ESPMatchMode
	}
	espRules := models.ESPRules{}
	if data.ESPRules != nil {
		rules, err := r.checkESPRules(ctx, *data.ESPRules, orgID, nil)
		if err != nil {
			return nil, err
		}
		espRules = rules
	}
	maxNewLeads := 0
	if data.MaxNewLeadsPerDay != nil {
		if err := validate.CampaignMaxNewLeads(*data.MaxNewLeadsPerDay); err != nil {
			return nil, err
		}
		maxNewLeads = *data.MaxNewLeadsPerDay
	}
	prioritizeNewLeads := false
	if data.PrioritizeNewLeads != nil {
		prioritizeNewLeads = *data.PrioritizeNewLeads
	}
	entryDelay := 0
	maxPerCompany := 0
	if data.MaxPerCompany != nil {
		if err := validate.CampaignMaxPerCompany(*data.MaxPerCompany); err != nil {
			return nil, err
		}
		maxPerCompany = *data.MaxPerCompany
	}
	if data.EntryDelayMinutes != nil {
		if err := validate.CampaignEntryDelay(*data.EntryDelayMinutes); err != nil {
			return nil, err
		}
		entryDelay = *data.EntryDelayMinutes
	}
	continuous := false
	if data.Continuous != nil {
		continuous = *data.Continuous
	}
	trackingDomain := ""
	if data.TrackingDomain != nil {
		// Normalize first so a pasted URL or a trailing dot is reduced to the
		// bare host rather than rejected.
		trackingDomain = config.NormalizeTrackingHost(*data.TrackingDomain)
		if err := validate.CampaignTrackingDomain(trackingDomain); err != nil {
			return nil, err
		}
	}
	// An explicit-strategy campaign must ship at least one sender (the scheduler
	// otherwise falls back to tags, but persisting an empty explicit pool is a
	// configuration error the caller should fix up front).
	if senderStrategy == "explicit" && len(data.Senders) == 0 {
		return nil, errx.New(errx.BadRequest, "explicit sender strategy requires at least one sender")
	}

	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		db.CaptureError(err, "", nil, "begin")
		return nil, errx.InternalError()
	}
	var committed bool
	defer func() {
		if !committed {
			tx.Rollback(ctx)
		}
	}()

	campaign := models.Campaign{Priority: "normal", AllocationMode: "smart"}
	if xerr := data.AllocationPatch.Apply(&campaign); xerr != nil {
		return nil, xerr
	}
	insertSQL := fmt.Sprintf(`
		INSERT INTO campaigns (
			id, name, description, user_id, organization_id,
			stop_on_reply, open_tracking, link_tracking, text_only,
			daily_limit, unsubscribe_header, risky_emails,
			cc_addr, bcc_addr,
			start_date, end_date, timezone, days, start_time, end_time, schedule_windows,
			sender_strategy, rotation_mode,
			ramp_enabled, ramp_start, ramp_increment, ramp_ceiling,
			esp_match_mode, max_new_leads_per_day, prioritize_new_leads,
			tracking_domain,
			utm_tracking, utm_source, utm_medium, utm_campaign,
			unsubscribe_mode, continuous, entry_delay_minutes,
			stop_on_meeting, follow_up_sender, timezone_mode, warmup_graduation,
			stop_on_company_reply, exclude_contacted, max_per_company, priority, allocation_mode, allocation_weight, reserved_slots, esp_rules,
			created_at, updated_at
		) VALUES (
			gen_random_uuid(), $1, $2, $3, $4,
			$5, $6, $7, $8,
			$9, $10, $11,
			$12, $13,
			$14, $15, $16, $17, $18, $19, $20,
			$21, $22,
			$23, $24, $25, $26,
			$27, $28, $29,
			$30,
			$31, $32, $33, $34,
			$35, $36, $37,
			$38, $39, $40, $41,
			$42, $43, $44, $45, $46, $47, $48, $49,
			NOW(), NOW()
		)
		RETURNING %s
	`, CAMPAIGN_SELECT)

	params := []any{
		data.Name,          // $1
		data.Description,   // $2
		userID,             // $3
		orgID,              // $4 (nullable)
		stopOnReply,        // $5
		openTracking,       // $6
		linkTracking,       // $7
		textOnly,           // $8
		dailyLimit,         // $9
		unsubHeader,        // $10
		riskyEmails,        // $11
		cc,                 // $12
		bcc,                // $13
		data.StartDate,     // $14
		data.EndDate,       // $15
		timezone,           // $16
		days,               // $17
		startTime,          // $18
		endTime,            // $19
		scheduleWindows,    // $20
		senderStrategy,     // $21
		rotationMode,       // $22
		rampEnabled,        // $23
		rampStart,          // $24
		rampIncrement,      // $25
		rampCeiling,        // $26
		espMatchMode,       // $27
		maxNewLeads,        // $28
		prioritizeNewLeads, // $29
		trackingDomain,     // $30
		utmTracking,        // $31
		utmSource,          // $32
		utmMedium,          // $33
		utmCampaign,        // $34
		unsubMode,          // $35
		continuous,         // $36
		entryDelay,         // $37
		stopOnMeeting,      // $38
		followUpSender,     // $39
		timezoneMode,       // $40
		warmupGraduation,   // $41
		data.StopOnCompanyReply != nil && *data.StopOnCompanyReply, // $42
		data.ExcludeContacted != nil && *data.ExcludeContacted,     // $43
		maxPerCompany, // $44
		campaign.Priority, campaign.AllocationMode, campaign.AllocationWeight, campaign.ReservedSlots,
		espRules, // $49
	}

	row := tx.QueryRow(ctx, insertSQL, params...)
	if err := getCampaign(row, &campaign); err != nil {
		db.CaptureError(err, insertSQL, params, "queryrow")
		return nil, errx.InternalError()
	}
	if orgID != nil {
		campaign.OrganizationID = orgID
	}

	// Sender pool — email tag links. The tag registry is workspace-scoped, so
	// linking one without a workspace would quietly drop every id rather than
	// say why.
	campaign.EmailTags = make([]string, 0)
	if (len(data.EmailTagIDs) > 0 || len(data.FolderIDs) > 0) && orgID == nil {
		return nil, errx.ErrNoOrganization
	}
	if len(data.EmailTagIDs) > 0 {
		tags, xerr := SyncCampaignEmailTags(ctx, tx, orgID, campaign.ID.String(), data.EmailTagIDs)
		if xerr != nil {
			return nil, xerr
		}
		campaign.EmailTags = tags
	}

	// Folder links.
	campaign.Folders = make([]string, 0)
	if len(data.FolderIDs) > 0 {
		folders, xerr := SyncCampaignFolders(ctx, tx, orgID, campaign.ID.String(), data.FolderIDs)
		if xerr != nil {
			return nil, xerr
		}
		campaign.Folders = folders
	}

	// Explicit sender pool (feature 1). Only persisted when the caller passed a
	// list; validation/ownership checks live in syncCampaignSendersTx.
	if len(data.Senders) > 0 {
		orgStr := ""
		if orgID != nil {
			orgStr = orgID.String()
		}
		senders, xerr := syncCampaignSendersTx(ctx, tx, campaign.ID, userID, orgStr, data.Senders)
		if xerr != nil {
			return nil, xerr
		}
		campaign.Senders = senders
	}

	// Initial sequences. Position is the array index; wait_after defaults
	// to 0 for the first step and 3 days for any follow-ups so a default
	// wizard run still produces something usable. Steps given together are a
	// linear sequence, so each one is connected to the next: routing follows
	// connections only (a step with no outgoing connection ends the flow), and
	// a follow-up that is listed but not connected would never send.
	if len(data.Sequences) > 0 {
		stepIDs := make([]uuid.UUID, 0, len(data.Sequences))
		threadDefaults := models.ThreadReplyDefaults(data.Sequences)
		for i, seq := range data.Sequences {
			waitAfter := 0
			if i > 0 {
				waitAfter = 3
			}
			if seq.WaitAfter != nil {
				if *seq.WaitAfter < 0 || *seq.WaitAfter > config.SequenceWaitAfterMax {
					return nil, errx.ErrSequenceWaitAfter
				}
				waitAfter = *seq.WaitAfter
			}
			bodySync := true
			if seq.BodySync != nil {
				bodySync = *seq.BodySync
			}
			bodyCode := false
			if seq.BodyCode != nil {
				bodyCode = *seq.BodyCode
			}
			// A step given a plain body and no HTML is the API/agent shape.
			// The placeholder below is what the composer stores for an empty
			// step, and the send path puts body_html on the wire as the
			// text/html alternative, so leaving it would ship a blank email
			// with the real copy only in the fallback part.
			bodyHTML := seq.BodyHTML
			if !mailhtml.HasContent(bodyHTML) {
				bodyHTML = mailhtml.FromText(seq.BodyPlain)
			}
			if bodyHTML == "" {
				bodyHTML = emptyBodyHTML
			}
			threadReply := threadDefaults[i]
			if seq.ThreadReply != nil {
				threadReply = *seq.ThreadReply
			}
			kind, action := "email", []byte("{}")
			if seq.Kind != "" && seq.Kind != "email" {
				if seq.Kind != "action" && seq.Kind != "wait" {
					return nil, errx.ErrSequenceKind
				}
				if verr := validateActionConfig(seq.Action); verr != nil {
					return nil, verr
				}
				kind = seq.Kind
				if seq.Action != nil {
					raw, merr := json.Marshal(seq.Action)
					if merr != nil {
						return nil, errx.InternalError()
					}
					action = raw
				}
			}
			seqInsert := `
				INSERT INTO sequences (
					campaign_id, organization_id, name, subject,
					body_plain, body_html, body_sync, body_code,
					wait_after, position, thread_reply, kind, action
				) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
				RETURNING id
			`
			seqParams := []any{
				campaign.ID, orgID, seq.Name, seq.Subject,
				seq.BodyPlain, bodyHTML, bodySync, bodyCode,
				waitAfter, i + 1, threadReply, kind, action,
			}
			var stepID uuid.UUID
			if err := tx.QueryRow(ctx, seqInsert, seqParams...).Scan(&stepID); err != nil {
				db.CaptureError(err, seqInsert, seqParams, "queryrow")
				return nil, errx.InternalError()
			}
			stepIDs = append(stepIDs, stepID)
			for _, v := range seq.Variants {
				v.SequenceID = &stepID
				if v.BodyPlain != "" && !mailhtml.HasContent(v.BodyHTML) {
					v.BodyHTML = mailhtml.FromText(v.BodyPlain)
				}
				if len(v.Subject) > config.SequenceSubjectLimit {
					return nil, errx.ErrSequenceSubject
				}
				if len(v.BodyPlain) > config.SequenceBodyLimit || len(v.BodyHTML) > config.SequenceBodyLimit {
					return nil, errx.ErrSequenceBody
				}
				variants = append(variants, v)
			}
		}
		if err := connectLinearSequenceTx(ctx, tx, stepIDs); err != nil {
			return nil, errx.InternalError()
		}
	}

	// A/B variants.
	for _, v := range variants {
		weight := v.Weight
		if weight <= 0 {
			weight = 100
		}
		isActive := true
		if v.IsActive != nil {
			isActive = *v.IsActive
		}
		metaBytes, mErr := json.Marshal(v.Metadata)
		if mErr != nil {
			metaBytes = []byte(`{}`)
		}
		variantInsert := `
			INSERT INTO campaign_ab_variants (
				campaign_id, name, weight, subject, body_html, body_plain,
				is_control, is_active, metadata, sequence_id, created_at, updated_at
			) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, NOW(), NOW())
		`
		variantParams := []any{
			campaign.ID, v.Name, weight, v.Subject, v.BodyHTML, v.BodyPlain,
			v.IsControl, isActive, metaBytes, v.SequenceID,
		}
		if _, err := tx.Exec(ctx, variantInsert, variantParams...); err != nil {
			db.CaptureError(err, variantInsert, variantParams, "exec")
			return nil, errx.InternalError()
		}
	}

	// Advanced overrides (bounce policy, intent rules, dashboard toggles).
	if data.AdvancedOverrides != nil {
		settingsJSON, mErr := json.Marshal(data.AdvancedOverrides)
		if mErr != nil {
			settingsJSON = []byte(`{}`)
		}
		settingsSQL := `
			INSERT INTO campaign_advanced_settings (campaign_id, settings, updated_at)
			VALUES ($1, $2, NOW())
			ON CONFLICT (campaign_id) DO UPDATE
			  SET settings = EXCLUDED.settings, updated_at = NOW()
		`
		if _, err := tx.Exec(ctx, settingsSQL, campaign.ID, settingsJSON); err != nil {
			db.CaptureError(err, settingsSQL, []any{campaign.ID}, "exec")
			return nil, errx.InternalError()
		}
	}

	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "", nil, "commit")
		return nil, errx.InternalError()
	}
	committed = true

	return &campaign, nil
}

func (r *campaignRepository) Get(ctx context.Context, orgID, id string) (*models.Campaign, error) {
	var campaign models.Campaign

	query := fmt.Sprintf(
		`SELECT %s
		 FROM campaigns c
		 LEFT JOIN campaign_email_tags cet ON cet.campaign_id = c.id
		 LEFT JOIN campaign_folders cec ON cec.campaign_id = c.id
		 WHERE c.organization_id = $1 AND c.id = $2
		 GROUP BY c.id`,
		CAMPAIGN_SELECT_FULL,
	)

	params := []any{
		orgID,
		id,
	}

	row := r.DB.QueryRow(
		ctx,
		query,
		params...,
	)
	err := getCampaignFull(row, &campaign)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errx.ErrResourceNotFound
		}
		db.CaptureError(err, query, params, "queryrow")
		return nil, err
	}

	return &campaign, nil
}

func (r *campaignRepository) Search(ctx context.Context, orgID, query string, cursor, folder *string, status string, limit int32, allowed []uuid.UUID) (*models.CampaignsResult, error) {
	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		db.CaptureError(err, "", nil, "begin")
		return nil, err
	}
	defer tx.Rollback(ctx)
	campaigns := make([]models.Campaign, 0, limit+1)

	sql := fmt.Sprintf(`
		SELECT %s
		FROM campaigns c
		LEFT JOIN campaign_email_tags cet ON cet.campaign_id = c.id
		LEFT JOIN campaign_folders cec ON cec.campaign_id = c.id
		WHERE c.organization_id = $1
		 AND ($2::uuid IS NULL OR (c.created_at, c.id) < (
		  SELECT created_at, id
		  FROM campaigns
		  WHERE id = $2
		 ))
		 AND ($3 = '' OR c.name ILIKE '%%' || $3 || '%%')
		 AND ($4::uuid IS NULL OR EXISTS (
		  SELECT 1 FROM campaign_folders cf WHERE cf.campaign_id = c.id AND cf.folder_id = $4
		 ))
		 AND ($5 = '' OR CASE WHEN $5 = 'paused' THEN c.status::text LIKE 'paused%%' ELSE c.status::text = $5 END)
		 AND ($6::uuid[] IS NULL OR c.id = ANY($6))
		GROUP BY c.id
		ORDER BY c.created_at DESC, c.id DESC
		LIMIT %d`,
		CAMPAIGN_SELECT_FULL, limit+1,
	)

	var countSQL string
	if cursor == nil {
		countSQL = `
			SELECT COUNT(DISTINCT c.id)
			FROM campaigns c
			LEFT JOIN campaign_folders cec ON cec.campaign_id = c.id
			WHERE c.organization_id = $1
			  AND ($2 = '' OR c.name ILIKE '%%' || $2 || '%%')
			  AND ($3::uuid IS NULL OR EXISTS (
				SELECT 1 FROM campaign_folders cf WHERE cf.campaign_id = c.id AND cf.folder_id = $3
			  ))
			  AND ($4 = '' OR CASE WHEN $4 = 'paused' THEN c.status::text LIKE 'paused%' ELSE c.status::text = $4 END)
			  AND ($5::uuid[] IS NULL OR c.id = ANY($5))
		`
	}

	params := []any{
		orgID,
		cursor,
		query,
		folder,
		status,
		allowed,
	}

	rows, err := tx.Query(
		ctx,
		sql,
		params...,
	)
	if err != nil {
		db.CaptureError(err, sql, params, "query")
		return nil, err
	}
	defer rows.Close()

	// campaigns is a 0-length slice with capacity limit+1 — append (not
	// index assignment) is required, otherwise the first iteration panics
	// "index out of range". That bug blanked the Campaigns page for any
	// user who actually had campaigns.
	for rows.Next() {
		var campaign models.Campaign
		err = getCampaignFull(rows, &campaign)
		if err != nil {
			db.CaptureError(err, "", nil, "scan")
			return nil, err
		}
		campaigns = append(campaigns, campaign)
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, sql, params, "rows")
		return nil, err
	}

	var total *int64
	var nextCursor *string
	var hasMore bool
	if len(campaigns) > int(limit) {
		hasMore = true
		// The last row returned: the next page starts strictly below it.
		nextCursor = paging.EncodeUUID(campaigns[limit-1].ID)
		campaigns = campaigns[:limit]
	}

	if cursor == nil && countSQL != "" {
		params := []any{
			orgID,
			query,
			folder,
			status,
			allowed,
		}
		var tmp int64
		err = tx.QueryRow(ctx, countSQL, params...).Scan(&tmp)
		if err != nil {
			db.CaptureError(err, countSQL, params, "queryrow")
			return nil, err
		}
		total = &tmp
	}

	return &models.CampaignsResult{
		Data: campaigns,
		Pagination: models.Pagination{
			Total:      total,
			NextCursor: nextCursor,
			HasMore:    hasMore,
		},
	}, nil
}

func (r *campaignRepository) Overview(ctx context.Context, orgID string, allowed []uuid.UUID) (*models.CampaignsOverview, error) {
	overview := models.CampaignsOverview{Folders: []models.CampaignFolderCount{}}

	countsSQL := `
		SELECT
			COUNT(*),
			COUNT(*) FILTER (WHERE status = 'active'),
			COUNT(*) FILTER (WHERE status::text LIKE 'paused%'),
			COUNT(*) FILTER (WHERE status = 'draft'),
			COUNT(*) FILTER (WHERE status = 'completed')
		FROM campaigns
		WHERE organization_id = $1 AND ($2::uuid[] IS NULL OR id = ANY($2))`
	err := resultDB(ctx, r.DB).QueryRow(ctx, countsSQL, orgID, allowed).Scan(
		&overview.Total,
		&overview.Active,
		&overview.Paused,
		&overview.Draft,
		&overview.Completed,
	)
	if err != nil {
		db.CaptureError(err, countsSQL, []any{orgID}, "queryrow")
		return nil, err
	}

	foldersSQL := `
		SELECT cf.folder_id, COUNT(*)
		FROM campaign_folders cf
		JOIN campaigns c ON c.id = cf.campaign_id
		WHERE c.organization_id = $1 AND ($2::uuid[] IS NULL OR c.id = ANY($2))
		GROUP BY cf.folder_id`
	rows, err := resultDB(ctx, r.DB).Query(ctx, foldersSQL, orgID, allowed)
	if err != nil {
		db.CaptureError(err, foldersSQL, []any{orgID}, "query")
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var count models.CampaignFolderCount
		if err := rows.Scan(&count.FolderID, &count.Total); err != nil {
			db.CaptureError(err, "", nil, "scan")
			return nil, err
		}
		overview.Folders = append(overview.Folders, count)
	}

	return &overview, nil
}

func (r *campaignRepository) Update(ctx context.Context, orgID, campaignID string, data *models.UpdateCampaign) (*models.Campaign, *errx.Error) {
	setClauses := []string{}
	args := []any{orgID, campaignID}
	argPos := 3

	if data.Name != nil {
		if err := validate.CampaignName(*data.Name); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "name", argPos))
		args = append(args, *data.Name)
		argPos++
	}
	if data.Description != nil {
		if err := validate.CampaignDescription(*data.Description); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "description", argPos))
		args = append(args, *data.Description)
		argPos++
	}
	if data.Status != nil {
		// Valid statuses: draft, active, paused, completed, paused_trial_expired,
		// paused_no_accounts, paused_guardrail, paused_undeliverable
		status := *data.Status
		validStatuses := map[string]bool{
			"draft": true, "active": true, "paused": true,
			"completed": true, "paused_trial_expired": true,
			"paused_no_accounts": true, "paused_guardrail": true,
			"paused_undeliverable": true,
		}
		if !validStatuses[status] {
			return nil, errx.ErrInvalid
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "status", argPos))
		args = append(args, status)
		argPos++
	}
	if !data.AllocationPatch.Empty() {
		if xerr := data.AllocationPatch.Apply(&models.Campaign{Priority: "normal", AllocationMode: "smart"}); xerr != nil {
			return nil, xerr
		}
		set := func(name string, v any) {
			setClauses = append(setClauses, fmt.Sprintf("%s = $%d", name, argPos))
			args = append(args, v)
			argPos++
		}
		if data.Priority != nil {
			set("priority", *data.Priority)
		}
		if data.AllocationMode != nil {
			set("allocation_mode", *data.AllocationMode)
		}
		if data.AllocationWeight != nil {
			set("allocation_weight", *data.AllocationWeight)
		}
		if data.ReservedSlots != nil {
			set("reserved_slots", *data.ReservedSlots)
		}
	}
	if data.StopOnReply != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "stop_on_reply", argPos))
		args = append(args, *data.StopOnReply)
		argPos++
	}
	if data.StopOnMeeting != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "stop_on_meeting", argPos))
		args = append(args, *data.StopOnMeeting)
		argPos++
	}
	if data.ExcludeContacted != nil {
		setClauses = append(setClauses, fmt.Sprintf("exclude_contacted = $%d", argPos))
		args = append(args, *data.ExcludeContacted)
		argPos++
	}
	if data.MaxPerCompany != nil {
		if err := validate.CampaignMaxPerCompany(*data.MaxPerCompany); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("max_per_company = $%d", argPos))
		args = append(args, *data.MaxPerCompany)
		argPos++
	}
	if data.StopOnCompanyReply != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "stop_on_company_reply", argPos))
		args = append(args, *data.StopOnCompanyReply)
		argPos++
	}
	if data.OpenTracking != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "open_tracking", argPos))
		args = append(args, *data.OpenTracking)
		argPos++
	}
	if data.LinkTracking != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "link_tracking", argPos))
		args = append(args, *data.LinkTracking)
		argPos++
	}
	if data.TextOnly != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "text_only", argPos))
		args = append(args, *data.TextOnly)
		argPos++
	}
	if data.DailyLimit != nil {
		if err := validate.CampaignDailyLimit(*data.DailyLimit); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "daily_limit", argPos))
		args = append(args, *data.DailyLimit)
		argPos++
	}
	if data.UnsubscribeHeader != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "unsubscribe_header", argPos))
		args = append(args, *data.UnsubscribeHeader)
		argPos++
	}
	if data.RiskyEmails != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "risky_emails", argPos))
		args = append(args, *data.RiskyEmails)
		argPos++
	}
	if data.UnsubscribeMode != nil {
		if !models.ValidUnsubscribeMode(*data.UnsubscribeMode) {
			return nil, errx.New(errx.BadRequest, "unsubscribe_mode must be inherit, text, link or off")
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "unsubscribe_mode", argPos))
		args = append(args, *data.UnsubscribeMode)
		argPos++
	}
	if data.CC != nil {
		if !validate.EmailBulk(data.CC) {
			return nil, errx.ErrEmail
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "cc_addr", argPos))
		args = append(args, data.CC)
		argPos++
	}
	if data.BCC != nil {
		if !validate.EmailBulk(data.BCC) {
			return nil, errx.ErrEmail
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "bcc_addr", argPos))
		args = append(args, data.BCC)
		argPos++
	}
	if data.StartDate.Set {
		if data.StartDate.Value != nil {
			if err := validate.CampaignStartDate(*data.StartDate.Value); err != nil {
				return nil, err
			}
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "start_date", argPos))
		args = append(args, data.StartDate.Value) // nil clears (start now)
		argPos++
	}
	if data.EndDate.Set {
		if data.EndDate.Value != nil {
			if err := validate.CampaignEndDate(*data.EndDate.Value); err != nil {
				return nil, err
			}
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "end_date", argPos))
		args = append(args, data.EndDate.Value) // nil clears (open-ended)
		argPos++
	}
	if data.Timezone != nil {
		if *data.Timezone != "" && !tz.Valid(*data.Timezone) {
			return nil, errx.ErrTimezone
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "timezone", argPos))
		args = append(args, *data.Timezone)
		argPos++
	}
	if data.Days != nil {
		if err := validate.CampaignDays(*data.Days); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "days", argPos))
		args = append(args, *data.Days)
		argPos++
	}
	if data.StartTime != nil {
		if err := validate.CampaignTime(*data.StartTime); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "start_time", argPos))
		args = append(args, *data.StartTime)
		argPos++
	}
	if data.EndTime != nil {
		if err := validate.CampaignTime(*data.EndTime); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "end_time", argPos))
		args = append(args, *data.EndTime)
		argPos++
	}
	if data.ScheduleWindows != nil {
		if err := validate.CampaignScheduleWindows(data.ScheduleWindows); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "schedule_windows", argPos))
		args = append(args, *data.ScheduleWindows)
		argPos++
	}
	if data.ContactOrderBy != nil {
		validOrderBy := map[string]bool{
			"created_at": true, "email": true, "name": true,
			"custom_field": true, "manual": true,
		}
		if !validOrderBy[*data.ContactOrderBy] {
			return nil, errx.ErrInvalid
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "contact_order_by", argPos))
		args = append(args, *data.ContactOrderBy)
		argPos++
	}
	if data.ContactOrderDir != nil {
		if *data.ContactOrderDir != "asc" && *data.ContactOrderDir != "desc" {
			return nil, errx.ErrInvalid
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "contact_order_dir", argPos))
		args = append(args, *data.ContactOrderDir)
		argPos++
	}
	if data.ContactOrderField != nil {
		// This is the order field that reaches an ORDER BY expression, so it is
		// validated on the way in like the two allowlisted ones above. It is a
		// custom-field key, so it answers to the same rule as every other
		// custom-field key in the product.
		field := utils.NormalizeJSONKey(*data.ContactOrderField)
		if field != "" && !utils.IsValidJSONKey(field) {
			return nil, errx.ErrInvalid
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "contact_order_field", argPos))
		args = append(args, field)
		argPos++
	}

	// ── Net-new send controls ───────────────────────────────────────────
	if data.SenderStrategy != nil {
		if err := validate.CampaignSenderStrategy(*data.SenderStrategy); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "sender_strategy", argPos))
		args = append(args, *data.SenderStrategy)
		argPos++
	}
	if data.RotationMode != nil {
		if err := validate.CampaignRotationMode(*data.RotationMode); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "rotation_mode", argPos))
		args = append(args, *data.RotationMode)
		argPos++
	}
	if data.FollowUpSender != nil {
		if err := validate.CampaignFollowUpSender(*data.FollowUpSender); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "follow_up_sender", argPos))
		args = append(args, *data.FollowUpSender)
		argPos++
	}
	if data.TimezoneMode != nil {
		if err := validate.CampaignTimezoneMode(*data.TimezoneMode); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "timezone_mode", argPos))
		args = append(args, *data.TimezoneMode)
		argPos++
	}
	if data.RampEnabled != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "ramp_enabled", argPos))
		args = append(args, *data.RampEnabled)
		argPos++
	}
	if data.RampStart != nil {
		if *data.RampStart < 1 || *data.RampStart > config.LimitMax {
			return nil, errx.New(errx.BadRequest, fmt.Sprintf("ramp start must be between 1 and %d", config.LimitMax))
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "ramp_start", argPos))
		args = append(args, *data.RampStart)
		argPos++
	}
	if data.RampIncrement != nil {
		if *data.RampIncrement < 0 || *data.RampIncrement > 100 {
			return nil, errx.New(errx.BadRequest, "ramp increment must be between 0 and 100")
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "ramp_increment", argPos))
		args = append(args, *data.RampIncrement)
		argPos++
	}
	if data.RampCeiling != nil {
		if *data.RampCeiling < 1 || *data.RampCeiling > config.LimitMax {
			return nil, errx.New(errx.BadRequest, fmt.Sprintf("ramp ceiling must be between 1 and %d", config.LimitMax))
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "ramp_ceiling", argPos))
		args = append(args, *data.RampCeiling)
		argPos++
	}
	// start <= ceiling must hold on the EFFECTIVE pair: a partial update is
	// checked against the stored counterpart or it could persist an invalid pair.
	if data.RampStart != nil || data.RampCeiling != nil {
		start, ceiling := 0, 0
		if data.RampStart == nil || data.RampCeiling == nil {
			err := resultDB(ctx, r.DB).QueryRow(ctx,
				"SELECT ramp_start, ramp_ceiling FROM campaigns WHERE organization_id = $1 AND id = $2",
				orgID, campaignID).Scan(&start, &ceiling)
			if err != nil {
				if errors.Is(err, pgx.ErrNoRows) {
					return nil, errx.ErrNotFound
				}
				db.CaptureError(err, "", nil, "queryrow")
				return nil, errx.InternalError()
			}
		}
		if data.RampStart != nil {
			start = *data.RampStart
		}
		if data.RampCeiling != nil {
			ceiling = *data.RampCeiling
		}
		if start > ceiling {
			return nil, errx.New(errx.BadRequest, "ramp start cannot exceed ramp ceiling")
		}
	}
	if data.WarmupGraduation != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "warmup_graduation", argPos))
		args = append(args, *data.WarmupGraduation)
		argPos++
	}
	if data.ESPMatchMode != nil {
		if err := validate.CampaignESPMatchMode(*data.ESPMatchMode); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "esp_match_mode", argPos))
		args = append(args, *data.ESPMatchMode)
		argPos++
	}
	if data.ESPRules != nil {
		org, cid, perr := parseCampaignRef(orgID, campaignID)
		if perr != nil {
			return nil, errx.ErrInvalid
		}
		rules, err := r.checkESPRules(ctx, *data.ESPRules, &org, &cid)
		if err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("esp_rules = $%d", argPos))
		args = append(args, rules)
		argPos++
	}
	if data.MaxNewLeadsPerDay != nil {
		if err := validate.CampaignMaxNewLeads(*data.MaxNewLeadsPerDay); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "max_new_leads_per_day", argPos))
		args = append(args, *data.MaxNewLeadsPerDay)
		argPos++
	}
	if data.PrioritizeNewLeads != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "prioritize_new_leads", argPos))
		args = append(args, *data.PrioritizeNewLeads)
		argPos++
	}
	if data.EntryDelayMinutes != nil {
		if err := validate.CampaignEntryDelay(*data.EntryDelayMinutes); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "entry_delay_minutes", argPos))
		args = append(args, *data.EntryDelayMinutes)
		argPos++
	}
	if data.Continuous != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "continuous", argPos))
		args = append(args, *data.Continuous)
		argPos++
		// Turning it off ends the wait; the next reconcile pass finishes the
		// campaign if there is still nothing to send.
		if !*data.Continuous {
			setClauses = append(setClauses, "idle_since = NULL")
		}
	}
	if data.TrackingDomain != nil {
		domain := config.NormalizeTrackingHost(*data.TrackingDomain)
		if err := validate.CampaignTrackingDomain(domain); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "tracking_domain", argPos))
		args = append(args, domain)
		// A changed override is unverified until the CNAME is re-resolved; saving the same one keeps its verdict.
		setClauses = append(setClauses,
			fmt.Sprintf("tracking_domain_verified = (tracking_domain_verified AND tracking_domain = $%d)", argPos),
			fmt.Sprintf("tracking_domain_verified_at = CASE WHEN tracking_domain = $%d THEN tracking_domain_verified_at END", argPos))
		argPos++
	}
	if data.UTMTracking != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "utm_tracking", argPos))
		args = append(args, *data.UTMTracking)
		argPos++
	}
	for col, val := range map[string]*string{
		"utm_source":   data.UTMSource,
		"utm_medium":   data.UTMMedium,
		"utm_campaign": data.UTMCampaign,
	} {
		if val == nil {
			continue
		}
		v := strings.TrimSpace(*val)
		if err := validate.CampaignUTMValue(v); err != nil {
			return nil, err
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", col, argPos))
		args = append(args, v)
		argPos++
	}

	// Auto-pause guardrails. Each rate is a percentage in [0,100] where 0 means
	// "this rule is off"; the DB CHECK mirrors these bounds, but rejecting here
	// gives the caller a message instead of a constraint violation.
	guardrailRate := func(column string, value *float64) *errx.Error {
		if value == nil {
			return nil
		}
		if *value < 0 || *value > 100 {
			return errx.New(errx.BadRequest, column+" must be a percentage between 0 and 100")
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", column, argPos))
		args = append(args, *value)
		argPos++
		return nil
	}
	if data.GuardrailEnabled != nil {
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "guardrail_enabled", argPos))
		args = append(args, *data.GuardrailEnabled)
		argPos++
	}
	if err := guardrailRate("guardrail_bounce_rate_max", data.GuardrailBounceRateMax); err != nil {
		return nil, err
	}
	if err := guardrailRate("guardrail_complaint_rate_max", data.GuardrailComplaintRateMax); err != nil {
		return nil, err
	}
	if err := guardrailRate("guardrail_reply_rate_min", data.GuardrailReplyRateMin); err != nil {
		return nil, err
	}
	if data.GuardrailMinSample != nil {
		if *data.GuardrailMinSample < 1 || *data.GuardrailMinSample > 100000 {
			return nil, errx.New(errx.BadRequest, "guardrail sample floor must be between 1 and 100000")
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "guardrail_min_sample", argPos))
		args = append(args, *data.GuardrailMinSample)
		argPos++
	}
	if data.GuardrailWindowDays != nil {
		if *data.GuardrailWindowDays < 0 || *data.GuardrailWindowDays > 365 {
			return nil, errx.New(errx.BadRequest, "guardrail window must be between 0 and 365 days")
		}
		setClauses = append(setClauses, fmt.Sprintf("%s = $%d", "guardrail_window_days", argPos))
		args = append(args, *data.GuardrailWindowDays)
		argPos++
	}

	if argPos == 3 && data.EmailTags == nil && data.Folders == nil {
		return nil, errx.ErrNotEnough
	}

	setClauses = append(setClauses, "updated_at = now()")

	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		db.CaptureError(err, "", nil, "begin")
		return nil, errx.InternalError()
	}

	var committed bool
	defer func() {
		if !committed {
			tx.Rollback(ctx)
		}
	}()

	var query string
	if argPos >= 3 {
		query = fmt.Sprintf(`
			UPDATE campaigns
			SET %s
			WHERE organization_id = $1 AND id = $2
			RETURNING %s
		`, strings.Join(setClauses, ", "), CAMPAIGN_SELECT)
	} else {
		query = fmt.Sprintf(`
			SELECT %s 
			FROM campaigns
			WHERE organization_id = $1 AND id = $2
		`, CAMPAIGN_SELECT)
	}

	var campaign models.Campaign

	row := tx.QueryRow(ctx, query, args...)
	err = getCampaign(row, &campaign)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errx.ErrNotFound
		}
		db.CaptureError(err, query, args, "queryrow")
		return nil, errx.InternalError()
	}

	campaign.EmailTags = make([]string, 0)
	campaign.Folders = make([]string, 0)
	if data.EmailTags != nil || data.Folders != nil {
		// The campaign's own workspace bounds which tags and folders may be
		// linked. CAMPAIGN_SELECT does not carry it, so read it here rather
		// than trusting ids the client sent.
		var orgID *uuid.UUID
		if err := tx.QueryRow(ctx, `SELECT organization_id FROM campaigns WHERE id = $1`, campaignID).Scan(&orgID); err != nil {
			db.CaptureError(err, "campaign org lookup", []any{campaignID}, "queryrow")
			return nil, errx.InternalError()
		}
		// Without one the scope check matches nothing, which would read as
		// "clear every tag and folder" instead of as the refusal it is.
		if orgID == nil {
			return nil, errx.ErrNoOrganization
		}

		if data.EmailTags != nil {
			var err *errx.Error
			campaign.EmailTags, err = SyncCampaignEmailTags(ctx, tx, orgID, campaignID, data.EmailTags)
			if err != nil {
				return nil, err
			}
		}

		if data.Folders != nil {
			var err *errx.Error
			campaign.Folders, err = SyncCampaignFolders(ctx, tx, orgID, campaignID, data.Folders)
			if err != nil {
				return nil, err
			}
		}
	}

	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "", nil, "commit")
		return nil, errx.InternalError()
	}
	committed = true

	return &campaign, nil
}

// GetByID retrieves a campaign by ID without requiring orgID (for internal service use)
func (r *campaignRepository) GetByID(ctx context.Context, campaignID uuid.UUID) (*models.Campaign, error) {
	var campaign models.Campaign

	// organization_id is scanned explicitly: callers (start/stop, sender pool,
	// advanced settings, tracking domain) gate on campaign.OrganizationID, so it
	// must be populated or those org checks 404 every campaign.
	query := fmt.Sprintf(
		`SELECT c.user_id, c.organization_id, %s
		 FROM campaigns c
		 LEFT JOIN campaign_email_tags cet ON cet.campaign_id = c.id
		 LEFT JOIN campaign_folders cec ON cec.campaign_id = c.id
		 WHERE c.id = $1
		 GROUP BY c.id`,
		CAMPAIGN_SELECT_FULL,
	)

	row := resultDB(ctx, r.DB).QueryRow(ctx, query, campaignID)
	err := row.Scan(
		&campaign.UserID, &campaign.OrganizationID,
		&campaign.ID, &campaign.Name, &campaign.Description, &campaign.Status,
		&campaign.StopOnReply, &campaign.OpenTracking, &campaign.LinkTracking,
		&campaign.TextOnly, &campaign.DailyLimit, &campaign.UnsubscribeHeader, &campaign.RiskyEmails,
		&campaign.CC, &campaign.BCC, &campaign.StartDate, &campaign.EndDate, &campaign.Timezone, &campaign.EffectiveTimezone, &campaign.Days,
		&campaign.StartTime, &campaign.EndTime,
		&campaign.ContactOrderBy, &campaign.ContactOrderDir, &campaign.ContactOrderField,
		&campaign.UpdatedAt, &campaign.CreatedAt,
		&campaign.SenderStrategy, &campaign.RotationMode,
		&campaign.RampEnabled, &campaign.RampStart, &campaign.RampIncrement, &campaign.RampCeiling, &campaign.RampLevel, &campaign.RampLevelDate,
		&campaign.ESPMatchMode, &campaign.MaxNewLeadsPerDay, &campaign.PrioritizeNewLeads, &campaign.EntryDelayMinutes,
		&campaign.TrackingDomain, &campaign.TrackingDomainVerified, &campaign.TrackingDomainVerifiedAt,
		&campaign.ScheduleWindows,
		&campaign.GuardrailEnabled, &campaign.GuardrailBounceRateMax, &campaign.GuardrailComplaintRateMax,
		&campaign.GuardrailReplyRateMin, &campaign.GuardrailMinSample, &campaign.GuardrailWindowDays,
		&campaign.GuardrailTrippedAt, &campaign.GuardrailReason,
		&campaign.UTMTracking, &campaign.UTMSource, &campaign.UTMMedium, &campaign.UTMCampaign,
		&campaign.UnsubscribeMode,
		&campaign.Continuous, &campaign.IdleSince, &campaign.StopOnMeeting,
		&campaign.FollowUpSender, &campaign.TimezoneMode, &campaign.WarmupGraduation, &campaign.ReviewLeads, &campaign.StopOnCompanyReply,
		&campaign.ExcludeContacted, &campaign.MaxPerCompany, &campaign.Priority, &campaign.AllocationMode, &campaign.AllocationWeight, &campaign.ReservedSlots, &campaign.ESPRules,
		&campaign.EmailTags, &campaign.Folders,
	)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errx.ErrResourceNotFound
		}
		db.CaptureError(err, query, []any{campaignID}, "queryrow")
		return nil, err
	}

	return &campaign, nil
}

// GetSequenceByID retrieves a sequence by ID
func (r *campaignRepository) GetSequenceByID(ctx context.Context, sequenceID uuid.UUID) (*models.Sequence, error) {
	query := `
		SELECT id, name, subject, body_plain, body_html, body_sync, body_code, wait_after, thread_reply, kind, action, updated_at, created_at
		FROM sequences
		WHERE id = $1
	`

	var seq models.Sequence
	err := resultDB(ctx, r.DB).QueryRow(ctx, query, sequenceID).Scan(
		&seq.ID, &seq.Name, &seq.Subject, &seq.BodyPlain, &seq.BodyHTML,
		&seq.BodySync, &seq.BodyCode, &seq.WaitAfter, &seq.ThreadReply, &seq.Kind, &seq.Action, &seq.UpdatedAt, &seq.CreatedAt,
	)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errx.ErrResourceNotFound
		}
		db.CaptureError(err, query, []any{sequenceID}, "queryrow")
		return nil, err
	}

	return &seq, nil
}

// GetSequencesByCampaignID retrieves all sequences for a campaign ordered by position
func (r *campaignRepository) GetSequencesByCampaignID(ctx context.Context, campaignID uuid.UUID) ([]models.Sequence, error) {
	query := `
		SELECT id, name, subject, body_plain, body_html, body_sync, body_code, wait_after, position, thread_reply, kind, updated_at, created_at
		FROM sequences
		WHERE campaign_id = $1
		ORDER BY position ASC, created_at ASC
	`

	rows, err := resultDB(ctx, r.DB).Query(ctx, query, campaignID)
	if err != nil {
		db.CaptureError(err, query, []any{campaignID}, "query")
		return nil, err
	}
	defer rows.Close()

	var sequences []models.Sequence
	for rows.Next() {
		var seq models.Sequence
		err := rows.Scan(
			&seq.ID, &seq.Name, &seq.Subject, &seq.BodyPlain, &seq.BodyHTML,
			&seq.BodySync, &seq.BodyCode, &seq.WaitAfter, &seq.Position, &seq.ThreadReply, &seq.Kind, &seq.UpdatedAt, &seq.CreatedAt,
		)
		if err != nil {
			db.CaptureError(err, "", nil, "scan")
			return nil, err
		}
		sequences = append(sequences, seq)
	}

	return sequences, rows.Err()
}

// GetSequencesRoutingByCampaignID loads every step with its routing fields
// (kind, action, conditions) so the instant reply-trigger executor can locate
// the matched reply branch and walk the linear action chain it targets. Ordered
// by position so the caller can resolve "next step by position" if it ever needs
// to (the chain here only follows explicit branch targets).
func (r *campaignRepository) GetSequencesRoutingByCampaignID(ctx context.Context, campaignID uuid.UUID) ([]models.Sequence, error) {
	query := `
		SELECT id, position, kind, action, conditions
		FROM sequences
		WHERE campaign_id = $1
		ORDER BY position ASC, created_at ASC
	`

	rows, err := resultDB(ctx, r.DB).Query(ctx, query, campaignID)
	if err != nil {
		db.CaptureError(err, query, []any{campaignID}, "query")
		return nil, err
	}
	defer rows.Close()

	var sequences []models.Sequence
	for rows.Next() {
		var seq models.Sequence
		if err := rows.Scan(&seq.ID, &seq.Position, &seq.Kind, &seq.Action, &seq.Conditions); err != nil {
			db.CaptureError(err, "", nil, "scan")
			return nil, err
		}
		sequences = append(sequences, seq)
	}

	return sequences, rows.Err()
}

// validCampaignTransitions defines which status transitions are allowed.
// Key is the current status, values are the statuses it can transition to.
var validCampaignTransitions = map[string]map[string]bool{
	"draft":              {"active": true},
	"active":             {"paused": true, "completed": true, "paused_no_accounts": true, "paused_trial_expired": true, "paused_guardrail": true, "paused_undeliverable": true},
	"paused":             {"active": true, "draft": true},
	"paused_no_accounts": {"active": true, "paused": true},
	// Parked because verification refused every remaining lead; resumes once
	// they are re-verified or marked deliverable.
	"paused_undeliverable": {"active": true, "paused": true},
	"paused_trial_expired": {"active": true, "paused": true},
	// An auto-pause is resumable, but only deliberately: the owner has to
	// restart the campaign (or park it) after looking at why it tripped.
	"paused_guardrail": {"active": true, "paused": true},
	"completed":        {}, // terminal state
}

// UpdateStatus updates only the status of a campaign with state machine validation
func (r *campaignRepository) UpdateStatus(ctx context.Context, campaignID uuid.UUID, status string) error {
	// The allowed predecessors are checked in the write itself, so a status
	// another writer commits first (a completion, say) is never overwritten.
	from := []string{}
	for prev, next := range validCampaignTransitions {
		if next[status] {
			from = append(from, prev)
		}
	}
	tag, err := resultDB(ctx, r.DB).Exec(ctx,
		`UPDATE campaigns SET status = $1, idle_since = NULL, updated_at = NOW() WHERE id = $2 AND status::text = ANY($3::text[])`,
		status, campaignID, from)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		var currentStatus string
		if err := resultDB(ctx, r.DB).QueryRow(ctx, `SELECT status FROM campaigns WHERE id = $1`, campaignID).Scan(&currentStatus); err != nil {
			return err
		}
		return fmt.Errorf("invalid campaign transition from %q to %q", currentStatus, status)
	}
	return nil
}

// ErrCampaignSendsSettling refuses to close a campaign one of whose sends was
// walked back within config.CampaignCompletionSettleSeconds.
var ErrCampaignSendsSettling = errors.New("a campaign send was walked back moments ago; the campaign is not finished yet")

// MarkCompleted is the compare-and-swap form of active -> completed, so
// concurrent completers can tell which one closed the campaign. It takes the
// campaign row lock a release takes before reopening, then refuses while a
// recent walk-back may have given a step back after the caller read it as sent.
func (r *campaignRepository) MarkCompleted(ctx context.Context, campaignID uuid.UUID) (bool, error) {
	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var active bool
	if err = tx.QueryRow(ctx, `SELECT status = 'active' FROM campaigns WHERE id = $1 FOR NO KEY UPDATE`, campaignID).Scan(&active); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	if !active {
		return false, nil
	}
	var settling bool
	if err = tx.QueryRow(ctx, `
		SELECT EXISTS (
		  SELECT 1 FROM campaign_tasks ct JOIN tasks t ON t.id = ct.task_id
		  WHERE ct.campaign_id = $1 AND ct.contact_id IS NOT NULL
		    AND t.send_released_at > NOW() - make_interval(secs => $2)
		)`, campaignID, config.CampaignCompletionSettleSeconds).Scan(&settling); err != nil {
		return false, err
	}
	if settling {
		return false, ErrCampaignSendsSettling
	}
	if _, err = tx.Exec(ctx, `UPDATE campaigns SET status = 'completed', idle_since = NULL, updated_at = NOW() WHERE id = $1`, campaignID); err != nil {
		return false, err
	}
	return true, tx.Commit(ctx)
}

// StartCampaign sets campaign status to active and updates last_status_change_at.
// When ramp is enabled and not yet started (ramp_level = 0), it also seeds the
// ramp at ramp_start for today so the first day sends at the ramp floor rather
// than ramp_start+increment. Pause/resume preserves ramp_level, so a resume
// continues from the persisted level (this only fires on a fresh start).
func (r *campaignRepository) StartCampaign(ctx context.Context, campaignID uuid.UUID) error {
	query := `
		UPDATE campaigns
		SET status = 'active',
		    last_status_change_at = NOW(),
		    updated_at = NOW(),
		    idle_since = NULL,
		    ramp_level = CASE WHEN ramp_enabled AND ramp_level = 0 THEN ramp_start ELSE ramp_level END,
		    ramp_level_date = CASE WHEN ramp_enabled AND ramp_level = 0 THEN CURRENT_DATE ELSE ramp_level_date END,
		    -- Starting again clears any auto-pause marker: the badge describes
		    -- the pause, and the pause is over. The next sweep re-evaluates
		    -- from scratch and will trip again if nothing was actually fixed.
		    guardrail_tripped_at = NULL,
		    guardrail_reason = ''
		WHERE id = $1`
	_, err := resultDB(ctx, r.DB).Exec(ctx, query, campaignID)
	return err
}

// StopCampaign sets campaign status to paused and updates last_status_change_at
func (r *campaignRepository) StopCampaign(ctx context.Context, campaignID uuid.UUID) error {
	query := `UPDATE campaigns SET status = 'paused', idle_since = NULL, last_status_change_at = NOW(), updated_at = NOW() WHERE id = $1`
	_, err := resultDB(ctx, r.DB).Exec(ctx, query, campaignID)
	return err
}

// ValidateCampaignReady checks if a campaign has sequences, contacts, and email tags
func (r *campaignRepository) ValidateCampaignReady(ctx context.Context, campaignID uuid.UUID) error {
	// Check sequences
	var seqCount int
	err := resultDB(ctx, r.DB).QueryRow(ctx, `SELECT COUNT(*) FROM sequences WHERE campaign_id = $1`, campaignID).Scan(&seqCount)
	if err != nil {
		return err
	}
	if seqCount == 0 {
		return errx.New(errx.BadRequest, "campaign must have at least one sequence")
	}

	// Check contacts. A continuous campaign may start empty: it waits for
	// leads instead of needing them up front.
	var contactCount int
	var continuous bool
	err = resultDB(ctx, r.DB).QueryRow(ctx, `
		SELECT (SELECT COUNT(*) FROM campaign_leads WHERE campaign_id = $1),
		       (SELECT continuous FROM campaigns WHERE id = $1)`, campaignID).Scan(&contactCount, &continuous)
	if err != nil {
		return err
	}
	if contactCount == 0 && !continuous {
		return errx.NewWithIdentifier(errx.BadRequest, "no_leads",
			"campaign has no leads yet; add contacts, or turn on Keep running for new leads to start it empty and send as they arrive")
	}

	// Social steps need a campaign social account on their channel; a campaign of only social steps needs no sender pool.
	var socialSteps, emailSteps, orgMailboxes int
	var missing []string
	if err := resultDB(ctx, r.DB).QueryRow(ctx, `
		SELECT COUNT(*) FILTER (WHERE kind = 'action' AND action->>'type' = 'social'),
		       COUNT(*) FILTER (WHERE kind = 'email'),
		       (SELECT COUNT(*) FROM email_accounts WHERE organization_id = (SELECT organization_id FROM campaigns WHERE id = $1)),
		       COALESCE((SELECT array_agg(DISTINCT s.action->'social'->>'channel') FROM sequences s
		         WHERE s.campaign_id = $1 AND s.kind = 'action' AND s.action->>'type' = 'social' AND s.action->'social'->>'channel' IS NOT NULL
		           AND NOT EXISTS (SELECT 1 FROM campaign_social_accounts csa
		             JOIN social_accounts a ON a.id = csa.social_account_id
		             JOIN campaigns ca ON ca.id = csa.campaign_id
		             WHERE csa.campaign_id = $1 AND a.organization_id = ca.organization_id AND a.removed_at IS NULL
		               AND a.channel = s.action->'social'->>'channel')), '{}')
		FROM sequences WHERE campaign_id = $1`, campaignID).Scan(&socialSteps, &emailSteps, &orgMailboxes, &missing); err != nil {
		return err
	}
	if len(missing) > 0 {
		names := make([]string, 0, len(missing))
		for _, ch := range models.SocialChannels {
			for _, m := range missing {
				if m == ch {
					names = append(names, models.SocialChannelLabel(ch))
				}
			}
		}
		list := strings.Join(names, " and ")
		return errx.NewWithIdentifier(errx.BadRequest, "social_accounts_required",
			"this campaign has "+list+" steps but no "+list+" account to run them; add one to its social senders first")
	}
	if socialSteps > 0 && emailSteps == 0 {
		if orgMailboxes == 0 {
			return errx.NewWithIdentifier(errx.BadRequest, "social_needs_mailbox",
				"connect one mailbox to this workspace first; campaigns are scheduled through a mailbox even when they send no email")
		}
		return nil
	}

	// Sender pool (unified): valid if it has any enabled explicit sender OR any
	// email tag OR — when neither is selected ("all") — at least one active
	// mailbox in the campaign's organization to fall back to.
	var senderCount int
	if err := resultDB(ctx, r.DB).QueryRow(ctx, `SELECT COUNT(*) FROM campaign_senders WHERE campaign_id = $1 AND enabled`, campaignID).Scan(&senderCount); err != nil {
		return err
	}
	var tagCount int
	if err := resultDB(ctx, r.DB).QueryRow(ctx, `SELECT COUNT(*) FROM campaign_email_tags WHERE campaign_id = $1`, campaignID).Scan(&tagCount); err != nil {
		return err
	}
	if senderCount > 0 || tagCount > 0 {
		return nil
	}
	// A campaign that named its mailboxes by hand does NOT fall back to every
	// active mailbox (see ExplicitSenderPool), so the check must not either:
	// a check that passes a pool the scheduler would find empty is how a
	// campaign starts and then parks itself on its first tick (issue #340 is
	// the same mistake in the other direction).
	var strategy string
	if err := resultDB(ctx, r.DB).QueryRow(ctx, `SELECT sender_strategy FROM campaigns WHERE id = $1`, campaignID).Scan(&strategy); err != nil {
		return err
	}
	if strategy == CampaignSenderStrategyExplicit {
		return errx.New(errx.BadRequest,
			"this campaign sends from mailboxes picked by hand and none are left; pick its sending accounts again, or switch it back to selecting by tag")
	}
	var activeMailboxes int
	if err := resultDB(ctx, r.DB).QueryRow(ctx, `
		SELECT COUNT(*) FROM email_accounts
		WHERE organization_id = (SELECT organization_id FROM campaigns WHERE id = $1) AND status = 'active'
	`, campaignID).Scan(&activeMailboxes); err != nil {
		return err
	}
	if activeMailboxes == 0 {
		return errx.New(errx.BadRequest, "campaign must have at least one active sending mailbox")
	}
	return nil
}

// CountLeadsWithoutSocial implements the interface comment on CampaignRepository.
func (r *campaignRepository) CountLeadsWithoutSocial(ctx context.Context, campaignID uuid.UUID) (map[string]int, error) {
	out := map[string]int{}
	rows, err := resultDB(ctx, r.DB).Query(ctx, `SELECT ch.channel, count(*) FROM campaign_leads cl
		JOIN campaigns ca ON ca.id = cl.campaign_id
		CROSS JOIN unnest($2::text[]) AS ch(channel)
		WHERE cl.campaign_id = $1 AND NOT EXISTS (SELECT 1 FROM contact_social_identities i
			WHERE i.contact_id = cl.contact_id AND i.channel = ch.channel AND i.organization_id = ca.organization_id)
		GROUP BY ch.channel`, campaignID, models.SocialChannels)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var ch string
		var n int
		if err := rows.Scan(&ch, &n); err != nil {
			return nil, err
		}
		out[ch] = n
	}
	return out, rows.Err()
}

// IsPacedSuccessor implements the interface comment on CampaignRepository. A
// sending tick completes and parks its successor in the same call, so a wakeup
// created later than that (a reconciler re-seed) is not its successor.
func (r *campaignRepository) IsPacedSuccessor(ctx context.Context, campaignID uuid.UUID, pending Task) (bool, error) {
	var paced bool
	err := resultDB(ctx, r.DB).QueryRow(ctx, `
		SELECT `+taskDispatchedEmail+` AND t.completed_at >= $2::timestamptz - interval '1 minute'
		FROM tasks t
		JOIN campaign_tasks ct ON ct.task_id = t.id
		WHERE ct.campaign_id = $1 AND t.task_type = 'campaign'
		  AND t.status NOT IN ('pending', 'cancelled') AND t.created_at < $2
		ORDER BY t.created_at DESC
		LIMIT 1
	`, campaignID, pending.CreatedAt).Scan(&paced)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	return paced, err
}

// GetPendingCampaignTasks returns all pending tasks for a campaign
func (r *campaignRepository) GetPendingCampaignTasks(ctx context.Context, campaignID uuid.UUID) ([]Task, error) {
	query := `
		SELECT t.id, t.task_type, t.email_account_id, t.status, t.message_id,
		       t.scheduled_at, t.completed_at, t.cloud_task_name, t.created_at, t.updated_at
		FROM tasks t
		JOIN campaign_tasks ct ON ct.task_id = t.id
		WHERE ct.campaign_id = $1 AND t.status = 'pending'
	`

	rows, err := resultDB(ctx, r.DB).Query(ctx, query, campaignID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var tasks []Task
	for rows.Next() {
		var task Task
		err := rows.Scan(
			&task.ID, &task.TaskType, &task.EmailAccountID, &task.Status, &task.MessageID,
			&task.ScheduledAt, &task.CompletedAt, &task.CloudTaskName, &task.CreatedAt, &task.UpdatedAt,
		)
		if err != nil {
			return nil, err
		}
		tasks = append(tasks, task)
	}

	return tasks, rows.Err()
}

// ListCampaignScheduleCandidates returns active campaigns with no pending task,
// i.e. chains that stalled (a swallowed enqueue or a crash between ticks left no
// successor). The reconciler re-seeds each. createCampaignTask's advisory lock
// makes a concurrent real-tick enqueue safe (one wins, the other no-ops).
func (r *campaignRepository) ListCampaignScheduleCandidates(ctx context.Context, limit int) ([]uuid.UUID, error) {
	query := `
		SELECT c.id
		FROM campaigns c
		WHERE c.status = 'active'
		  AND NOT EXISTS (
		    SELECT 1
		    FROM campaign_tasks ct
		    JOIN tasks t ON t.id = ct.task_id
		    WHERE ct.campaign_id = c.id AND t.status = 'pending'
		  )
		ORDER BY c.idle_since ASC NULLS FIRST
		LIMIT $1`

	rows, err := resultDB(ctx, r.DB).Query(ctx, query, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var ids []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

// ListActiveCampaignIDs pages active campaign ids keyset-ordered by id, so the
// snapshotter walks the whole fleet one bounded batch at a time regardless of
// how many campaigns are active.
func (r *campaignRepository) ListActiveCampaignIDs(ctx context.Context, afterID uuid.UUID, limit int) ([]uuid.UUID, error) {
	if limit <= 0 {
		limit = 500
	}
	rows, err := resultDB(ctx, r.DB).Query(ctx, `
		SELECT id FROM campaigns
		WHERE status = 'active' AND id > $1
		ORDER BY id
		LIMIT $2`, afterID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

// ParkedCampaignTask is one active campaign together with the pending wakeup
// task holding its chain, for the reconciler's stale-park check.
type ParkedCampaignTask struct {
	CampaignID  uuid.UUID
	TaskID      uuid.UUID
	ScheduledAt time.Time
}

// ListStaleParkedCampaigns implements the interface comment above. Only the
// earliest pending task per campaign is returned: that is the one that decides
// when the chain next wakes.
func (r *campaignRepository) ListStaleParkedCampaigns(ctx context.Context, staleAfter time.Duration, limit int) ([]ParkedCampaignTask, error) {
	if limit <= 0 {
		limit = 500
	}
	// The staleness filter sits OUTSIDE the DISTINCT ON, so the inner query
	// still picks each campaign's earliest pending task: filtering inside would
	// hide a nearby wakeup and make a later one look like the one holding the
	// chain.
	query := `
		SELECT p.campaign_id, p.id, p.scheduled_at
		FROM (
			SELECT DISTINCT ON (ct.campaign_id) ct.campaign_id, t.id, t.scheduled_at
			FROM campaigns c
			JOIN campaign_tasks ct ON ct.campaign_id = c.id
			JOIN tasks t ON t.id = ct.task_id
			WHERE c.status = 'active'
			  AND t.status = 'pending'
			  AND t.scheduled_at IS NOT NULL
			ORDER BY ct.campaign_id, t.scheduled_at ASC
		) p
		WHERE p.scheduled_at > NOW() + $1::interval
		LIMIT $2`

	rows, err := resultDB(ctx, r.DB).Query(ctx, query, staleAfter.String(), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []ParkedCampaignTask
	for rows.Next() {
		var p ParkedCampaignTask
		if err := rows.Scan(&p.CampaignID, &p.TaskID, &p.ScheduledAt); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

func (r *campaignRepository) CountActiveForOrganization(ctx context.Context, orgID uuid.UUID) (int, error) {
	query := `SELECT COUNT(*) FROM campaigns WHERE organization_id = $1 AND status = 'active'`
	var count int
	err := resultDB(ctx, r.DB).QueryRow(ctx, query, orgID).Scan(&count)
	return count, err
}

// ListIDsByStatus lists the org's campaigns parked at one status.
func (r *campaignRepository) ListIDsByStatus(ctx context.Context, orgID uuid.UUID, status string) ([]uuid.UUID, error) {
	rows, err := resultDB(ctx, r.DB).Query(ctx, `SELECT id FROM campaigns WHERE organization_id = $1 AND status = $2`, orgID, status)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

// AccountHasActiveCampaign reports whether the mailbox backs at least one active
// campaign, counting BOTH tag-based campaigns AND explicit-sender campaigns
// (campaign_senders). The explicit lane matters for the warmup health-check
// floor: an explicit-sender mailbox sends cold and must keep its in-campaign
// warmup heartbeat just like a tag-based one.
func (r *campaignRepository) AccountHasActiveCampaign(ctx context.Context, accountID uuid.UUID) (bool, error) {
	query := `
		SELECT EXISTS (
			-- tag-resolved
			SELECT 1
			FROM email_accounts ea
			JOIN email_tags et ON et.email_id = ea.id
			JOIN campaign_email_tags cet ON cet.tag_id = et.tag_id
			JOIN campaigns c ON c.id = cet.campaign_id
			WHERE ea.id = $1
			  AND ea.status = 'active'
			  AND c.status = 'active'
			UNION ALL
			-- explicit sender
			SELECT 1
			FROM campaign_senders cs
			JOIN campaigns c ON c.id = cs.campaign_id
			JOIN email_accounts ea ON ea.id = cs.email_account_id
			WHERE cs.email_account_id = $1
			  AND cs.enabled
			  AND ea.status = 'active'
			  AND c.status = 'active'
			UNION ALL
			-- "all" campaigns (no tags, no enabled senders) back every active
			-- mailbox in their tenant. Joined on the organization, like the
			-- scheduler's AccountScope: on the owner it also counted a multi-org
			-- user's OTHER workspace.
			SELECT 1
			FROM campaigns c
			JOIN email_accounts ea ON ea.organization_id = c.organization_id
			WHERE ea.id = $1
			  AND ea.status = 'active'
			  AND c.status = 'active'
			  AND NOT EXISTS (SELECT 1 FROM campaign_email_tags cet2 WHERE cet2.campaign_id = c.id)
			  AND NOT EXISTS (SELECT 1 FROM campaign_senders cs2 WHERE cs2.campaign_id = c.id AND cs2.enabled)
		)
	`
	var exists bool
	err := resultDB(ctx, r.DB).QueryRow(ctx, query, accountID).Scan(&exists)
	return exists, err
}

// activeCampaignsForAccountSQL selects the distinct active campaigns mailbox $1 backs: tag-resolved, explicit sender, or a tenant-wide "all" campaign.
const activeCampaignsForAccountSQL = `
			-- tag-resolved
			SELECT c.id
			FROM campaigns c
			JOIN campaign_email_tags cet ON cet.campaign_id = c.id
			JOIN email_tags et ON et.tag_id = cet.tag_id
			WHERE et.email_id = $1
			  AND c.status = 'active'
			UNION
			-- explicit sender
			SELECT c.id
			FROM campaigns c
			JOIN campaign_senders cs ON cs.campaign_id = c.id
			WHERE cs.email_account_id = $1
			  AND cs.enabled
			  AND c.status = 'active'
			UNION
			-- "all" campaigns (no tags, no enabled senders) count for every active
			-- mailbox in their tenant — same scope rule as the scheduler.
			SELECT c.id
			FROM campaigns c
			JOIN email_accounts ea ON ea.organization_id = c.organization_id
			WHERE ea.id = $1
			  AND ea.status = 'active'
			  AND c.status = 'active'
			  AND NOT EXISTS (SELECT 1 FROM campaign_email_tags cet2 WHERE cet2.campaign_id = c.id)
			  AND NOT EXISTS (SELECT 1 FROM campaign_senders cs2 WHERE cs2.campaign_id = c.id AND cs2.enabled)
`

// ActiveCampaignIDsForAccount lists orgID's active campaigns the mailbox backs, under the same scope rule as the count.
func (r *campaignRepository) ActiveCampaignIDsForAccount(ctx context.Context, orgID, accountID uuid.UUID) ([]uuid.UUID, error) {
	rows, err := resultDB(ctx, r.DB).Query(ctx, `SELECT c.id FROM (`+activeCampaignsForAccountSQL+`) a JOIN campaigns c ON c.id = a.id WHERE c.organization_id = $2`, accountID, orgID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

// CountActiveCampaignsForAccount counts distinct active campaigns the mailbox
// backs, via the campaign's email tags (tag strategy) OR an enabled
// campaign_senders row (explicit strategy).
func (r *campaignRepository) CountActiveCampaignsForAccount(ctx context.Context, accountID uuid.UUID) (int, error) {
	query := `SELECT COUNT(*) FROM (` + activeCampaignsForAccountSQL + `) AS active_campaigns`
	var count int
	err := resultDB(ctx, r.DB).QueryRow(ctx, query, accountID).Scan(&count)
	return count, err
}

// CountActiveCampaignsForAccounts counts, for each mailbox in the set, the
// distinct active campaigns it backs. Same scope rule as the single-account
// form: tag-resolved, explicit enabled sender, or an "all" campaign (no tags,
// no enabled senders) in the mailbox's tenant when the mailbox is active.
func (r *campaignRepository) CountActiveCampaignsForAccounts(ctx context.Context, accountIDs []uuid.UUID) (map[uuid.UUID]int, error) {
	out := make(map[uuid.UUID]int, len(accountIDs))
	if len(accountIDs) == 0 {
		return out, nil
	}
	for _, id := range accountIDs {
		out[id] = 0
	}

	query := `
		SELECT a.id, COUNT(DISTINCT c.id) ` + activeCampaignJoin + `
		GROUP BY a.id`

	rows, err := resultDB(ctx, r.DB).Query(ctx, query, accountIDs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	for rows.Next() {
		var id uuid.UUID
		var count int
		if err := rows.Scan(&id, &count); err != nil {
			return nil, err
		}
		out[id] = count
	}
	return out, rows.Err()
}

func (r *campaignRepository) CampaignSendLoadForAccounts(ctx context.Context, accountIDs []uuid.UUID, days int) (map[uuid.UUID]int, error) {
	out := make(map[uuid.UUID]int, len(accountIDs))
	if len(accountIDs) == 0 || days <= 0 {
		return out, nil
	}
	query := `
		WITH today AS (SELECT (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::date::timestamp AT TIME ZONE 'UTC' AS starts_at)
		SELECT t.email_account_id,
		       COUNT(*) FILTER (WHERE t.completed_at >= today.starts_at),
		       COUNT(*) FILTER (WHERE t.completed_at < today.starts_at),
		       COUNT(DISTINCT (t.completed_at AT TIME ZONE 'UTC')::date) FILTER (WHERE t.completed_at < today.starts_at)
		FROM tasks t CROSS JOIN today
		WHERE t.email_account_id = ANY($1)
		  AND t.task_type = 'campaign'
		  AND t.status = 'completed'
		  AND t.completed_at >= today.starts_at - make_interval(days => $2)
		  AND ` + taskDispatchedEmail + `
		GROUP BY t.email_account_id`
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, accountIDs, days)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var today, past, sendingDays int
		if err := rows.Scan(&id, &today, &past, &sendingDays); err != nil {
			return nil, err
		}
		load := today
		if sendingDays > 0 {
			load = max(load, (past+sendingDays-1)/sendingDays)
		}
		out[id] = load
	}
	return out, rows.Err()
}

// syncCampaignSendersTx replaces the explicit sender pool inside an existing tx.
// It deletes the current rows and multi-inserts the new set, validating that
// every account is reachable in the campaign's context — by the campaign's
// organization (orgID) for org-scoped campaigns, or by the owner (userID) for a
// personal campaign with no org. rotation_position and last_sent_at are
// preserved for accounts that remain in the pool so a rewrite of weights/enabled
// flags does not reset the round-robin/LRU cursors.
func syncCampaignSendersTx(ctx context.Context, tx pgx.Tx, campaignID uuid.UUID, userID, orgID string, in []models.CampaignSenderInput) ([]models.CampaignSender, *errx.Error) {
	accountIDs := make([]uuid.UUID, 0, len(in))
	weights := make(map[uuid.UUID]int, len(in))
	enabledFor := make(map[uuid.UUID]bool, len(in))
	seen := make(map[uuid.UUID]struct{}, len(in))
	for _, s := range in {
		if s.EmailAccountID == uuid.Nil {
			return nil, errx.New(errx.BadRequest, "sender email_account_id is required")
		}
		if _, dup := seen[s.EmailAccountID]; dup {
			return nil, errx.New(errx.BadRequest, "duplicate sender email_account_id")
		}
		seen[s.EmailAccountID] = struct{}{}
		weight := config.CampaignSenderWeightDefault
		if s.Weight != nil {
			if err := validate.CampaignSenderWeight(*s.Weight); err != nil {
				return nil, err
			}
			weight = *s.Weight
		}
		enabled := true
		if s.Enabled != nil {
			enabled = *s.Enabled
		}
		accountIDs = append(accountIDs, s.EmailAccountID)
		weights[s.EmailAccountID] = weight
		enabledFor[s.EmailAccountID] = enabled
	}

	// Ownership check: every referenced mailbox must be reachable in the
	// campaign's context. Org-scoped campaigns (the org-gated senders route)
	// validate against the organization, so any member with PermManageCampaigns
	// can pick the org's mailboxes; a personal campaign with no org falls back to
	// the owner's user_id. (ownerCol is a fixed literal, never user input.)
	ownerCol, ownerVal := "user_id", userID
	if orgID != "" {
		ownerCol, ownerVal = "organization_id", orgID
	}
	var ownedCount int
	if err := tx.QueryRow(ctx,
		`SELECT COUNT(*) FROM email_accounts WHERE `+ownerCol+` = $1 AND id = ANY($2)`,
		ownerVal, accountIDs,
	).Scan(&ownedCount); err != nil {
		db.CaptureError(err, "campaign_senders ownership", []any{ownerVal}, "queryrow")
		return nil, errx.InternalError()
	}
	if ownedCount != len(accountIDs) {
		return nil, errx.New(errx.BadRequest, "one or more sender mailboxes do not belong to this account")
	}

	// Delete rows that are no longer in the set (CASCADE-safe; preserves the
	// surviving rows so their cursors carry over).
	if _, err := tx.Exec(ctx,
		`DELETE FROM campaign_senders WHERE campaign_id = $1 AND email_account_id <> ALL($2)`,
		campaignID, accountIDs,
	); err != nil {
		db.CaptureError(err, "campaign_senders delete", []any{campaignID}, "exec")
		return nil, errx.InternalError()
	}

	// Upsert the desired rows. ON CONFLICT updates weight/enabled but leaves
	// rotation_position/last_sent_at untouched.
	for _, id := range accountIDs {
		if _, err := tx.Exec(ctx, `
			INSERT INTO campaign_senders (campaign_id, email_account_id, weight, enabled)
			VALUES ($1, $2, $3, $4)
			ON CONFLICT (campaign_id, email_account_id)
			DO UPDATE SET weight = EXCLUDED.weight, enabled = EXCLUDED.enabled
		`, campaignID, id, weights[id], enabledFor[id]); err != nil {
			db.CaptureError(err, "campaign_senders upsert", []any{campaignID, id}, "exec")
			return nil, errx.InternalError()
		}
	}

	return readCampaignSendersTx(ctx, tx, campaignID)
}

// campaignSenderQuerier is satisfied by both *db.DB (via the embedded pool) and
// pgx.Tx, so readCampaignSendersTx works inside or outside a transaction.
type campaignSenderQuerier interface {
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
}

// readCampaignSendersTx loads the explicit sender pool inside a tx.
func readCampaignSendersTx(ctx context.Context, q campaignSenderQuerier, campaignID uuid.UUID) ([]models.CampaignSender, *errx.Error) {
	rows, err := q.Query(ctx, `
		SELECT email_account_id, weight, last_sent_at, enabled
		FROM campaign_senders
		WHERE campaign_id = $1
		ORDER BY created_at ASC, email_account_id ASC
	`, campaignID)
	if err != nil {
		db.CaptureError(err, "campaign_senders select", []any{campaignID}, "query")
		return nil, errx.InternalError()
	}
	defer rows.Close()

	senders := make([]models.CampaignSender, 0)
	for rows.Next() {
		var s models.CampaignSender
		if err := rows.Scan(&s.EmailAccountID, &s.Weight, &s.LastSentAt, &s.Enabled); err != nil {
			db.CaptureError(err, "", nil, "scan")
			return nil, errx.InternalError()
		}
		senders = append(senders, s)
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, "", nil, "rows")
		return nil, errx.InternalError()
	}
	return senders, nil
}

// GetCampaignSenders returns the explicit sender pool for a campaign.
func (r *campaignRepository) GetCampaignSenders(ctx context.Context, campaignID uuid.UUID) ([]models.CampaignSender, error) {
	senders, xerr := readCampaignSendersTx(ctx, r.DB, campaignID)
	if xerr != nil {
		return nil, xerr
	}
	return senders, nil
}

// ReweightSenders never recreates or enables a sender. A concurrent campaign edit
// or a newly held mailbox invalidates the plan as a whole.
func (r *campaignRepository) ReweightSenders(ctx context.Context, orgID, campaignID uuid.UUID, version time.Time, weights map[uuid.UUID]int) *errx.Error {
	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		return errx.InternalError()
	}
	defer func() { _ = tx.Rollback(ctx) }()
	changed := errx.New(errx.Conflict, "the campaign or a sender changed, refresh the plan")
	ids := make([]uuid.UUID, 0, len(weights))
	values := make([]int, 0, len(weights))
	for id, weight := range weights {
		ids = append(ids, id)
		values = append(values, weight)
	}
	update, err := tx.Exec(ctx, `
        UPDATE campaign_senders cs SET weight = changes.weight
        FROM unnest($3::uuid[], $4::int[]) AS changes(id, weight)
        JOIN email_accounts ea ON ea.id = changes.id
        WHERE cs.campaign_id = $1 AND cs.email_account_id = changes.id AND cs.enabled
          AND ea.organization_id = $2 AND ea.status = 'active' AND ea.send_lifecycle = 'active' AND ea.advisor_cold_cap IS NULL
    `, campaignID, orgID, ids, values)
	if err != nil {
		return errx.InternalError()
	}
	if update.RowsAffected() != int64(len(weights)) {
		return changed
	}
	camp, err := tx.Exec(ctx, `
        UPDATE campaigns SET updated_at = NOW()
        WHERE id = $1 AND organization_id = $2 AND updated_at = $3
          AND status = 'active' AND sender_strategy = 'explicit' AND rotation_mode = 'weighted'
    `, campaignID, orgID, version)
	if err != nil {
		return errx.InternalError()
	}
	if camp.RowsAffected() != 1 {
		return changed
	}
	if err := tx.Commit(ctx); err != nil {
		return errx.InternalError()
	}
	return nil
}

// ReplaceCampaignSenders atomically swaps the explicit sender pool.
//
// An empty list is allowed and clears the pool: it is how the dashboard's
// sending-accounts picker deselects everything. What that then means depends
// on the campaign's sender_strategy, which is the safety boundary — a 'tags'
// campaign falls back to its tags or to every active mailbox, and an
// 'explicit' one resolves to no mailboxes at all rather than widening to the
// whole workspace (see ExplicitSenderPool).
func (r *campaignRepository) ReplaceCampaignSenders(ctx context.Context, campaignID uuid.UUID, in []models.CampaignSenderInput) ([]models.CampaignSender, *errx.Error) {
	// Resolve the campaign owner + organization so we can validate mailbox
	// ownership against the org (the senders route is org-scoped).
	var userID string
	var orgID *uuid.UUID
	if err := resultDB(ctx, r.DB).QueryRow(ctx, `SELECT user_id, organization_id FROM campaigns WHERE id = $1`, campaignID).Scan(&userID, &orgID); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errx.ErrNotFound
		}
		db.CaptureError(err, "campaign owner lookup", []any{campaignID}, "queryrow")
		return nil, errx.InternalError()
	}
	orgStr := ""
	if orgID != nil {
		orgStr = orgID.String()
	}

	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		db.CaptureError(err, "", nil, "begin")
		return nil, errx.InternalError()
	}
	var committed bool
	defer func() {
		if !committed {
			tx.Rollback(ctx)
		}
	}()

	senders, xerr := syncCampaignSendersTx(ctx, tx, campaignID, userID, orgStr, in)
	if xerr != nil {
		return nil, xerr
	}

	// The send-plan snapshot is keyed on updated_at, so a sender edit must move it.
	if _, err := tx.Exec(ctx, `UPDATE campaigns SET updated_at = now() WHERE id = $1`, campaignID); err != nil {
		db.CaptureError(err, "campaign updated_at", []any{campaignID}, "exec")
		return nil, errx.InternalError()
	}

	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "", nil, "commit")
		return nil, errx.InternalError()
	}
	committed = true
	return senders, nil
}

// AdvanceCampaignSender bumps the round-robin cursor and stamps last_sent_at in
// a single atomic UPDATE (no read-modify-write), keeping cursors coherent when
// multiple campaign tasks for the same campaign run concurrently.
func (r *campaignRepository) AdvanceCampaignSender(ctx context.Context, campaignID, accountID uuid.UUID) error {
	_, err := resultDB(ctx, r.DB).Exec(ctx, `
		UPDATE campaign_senders
		SET rotation_position = rotation_position + 1, last_sent_at = NOW()
		WHERE campaign_id = $1 AND email_account_id = $2
	`, campaignID, accountID)
	return err
}

// CampaignRampUsage is what the ramp reads off campaign_daily_sends.
type CampaignRampUsage struct {
	// SentDays counts the days before today the campaign sent on. Today's level
	// is never above ramp_start plus that many increments.
	SentDays int
	// SentSinceLevel is a send between ramp_level_date and yesterday, which is
	// what spends the current level.
	SentSinceLevel bool
	SentToday      bool
}

// rampSentSQL selects campaign c's sending days matching a send_date filter.
const rampSentSQL = `SELECT 1 FROM campaign_daily_sends d WHERE d.campaign_id = c.id AND d.emails_sent > 0 AND %s`

var (
	rampSentDaysSQL       = "(SELECT count(*) FROM (" + fmt.Sprintf(rampSentSQL, "d.send_date < CURRENT_DATE") + ") s)"
	rampSentSinceLevelSQL = "EXISTS (" + fmt.Sprintf(rampSentSQL, "d.send_date >= COALESCE(c.ramp_level_date, '-infinity'::date) AND d.send_date < CURRENT_DATE") + ")"
	rampSentTodaySQL      = "EXISTS (" + fmt.Sprintf(rampSentSQL, "d.send_date = CURRENT_DATE") + ")"
	// rampEarnedSQL is the most today's level can be: one increment per day sent.
	rampEarnedSQL = "(c.ramp_start + c.ramp_increment * " + rampSentDaysSQL + ")"
)

// AdvanceRampLevel settles the persisted ramp level once per UTC day. The
// level counts sending days, not calendar days: it holds at ramp_start until
// the first send (a campaign scheduled to start later does not ramp while it
// waits) and rises by one increment only after a day it sent on, so paused,
// out-of-window and scheduled days do not count. It is never above ramp_start
// plus one increment per sending day, which also pulls a level raised on idle
// days back down the same day. Mirrored by settleRampLevel in the scheduler.
// Applied via min() so it can only LOWER the cap.
func (r *campaignRepository) AdvanceRampLevel(ctx context.Context, campaignID uuid.UUID) error {
	_, err := resultDB(ctx, r.DB).Exec(ctx, `
		UPDATE campaigns c
		SET ramp_level = LEAST(c.ramp_ceiling, `+rampEarnedSQL+`, CASE
		        WHEN c.ramp_level < c.ramp_start THEN c.ramp_start
		        WHEN (c.ramp_level_date IS NULL OR c.ramp_level_date < CURRENT_DATE) AND `+rampSentSinceLevelSQL+` THEN c.ramp_level + c.ramp_increment
		        ELSE c.ramp_level
		    END),
		    ramp_level_date = CURRENT_DATE
		WHERE c.id = $1
		  AND c.ramp_enabled
		  AND (c.ramp_level_date IS NULL OR c.ramp_level_date < CURRENT_DATE OR c.ramp_level > `+rampEarnedSQL+`)
	`, campaignID)
	return err
}

// RampUsage implements CampaignRepository.
func (r *campaignRepository) RampUsage(ctx context.Context, campaignID uuid.UUID) (CampaignRampUsage, error) {
	var u CampaignRampUsage
	err := resultDB(ctx, r.DB).QueryRow(ctx, `
		SELECT `+rampSentDaysSQL+`, `+rampSentSinceLevelSQL+`, `+rampSentTodaySQL+`
		FROM campaigns c WHERE c.id = $1
	`, campaignID).Scan(&u.SentDays, &u.SentSinceLevel, &u.SentToday)
	if errors.Is(err, pgx.ErrNoRows) {
		return CampaignRampUsage{}, nil
	}
	return u, err
}

// DecrementCampaignDailySend reverses the count ReserveSend took for a send
// that failed in the worker. Clamped at zero; a missing row is left alone.
func (r *campaignRepository) DecrementCampaignDailySend(ctx context.Context, campaignID uuid.UUID, sentAt time.Time, newLead bool) error {
	newLeadDec := 0
	if newLead {
		newLeadDec = 1
	}
	_, err := resultDB(ctx, r.DB).Exec(ctx, `
		UPDATE campaign_daily_sends
		SET emails_sent = GREATEST(emails_sent - 1, 0),
		    new_leads_started = GREATEST(new_leads_started - $3, 0)
		WHERE campaign_id = $1 AND send_date = $2::date
	`, campaignID, sentAt.UTC(), newLeadDec)
	return err
}

// ReopenAfterSendFailure moves a completed campaign back to active. Only the
// completed state is touched: a paused campaign stays paused and picks the
// retry up when it is resumed.
func (r *campaignRepository) ReopenAfterSendFailure(ctx context.Context, campaignID uuid.UUID) (bool, error) {
	db := resultDB(ctx, r.DB)
	// Held to the failure's commit, so a MarkCompleted waiting on it sees the walk-back and one that won is reopened.
	if _, err := db.Exec(ctx, `SELECT 1 FROM campaigns WHERE id = $1 FOR NO KEY UPDATE`, campaignID); err != nil {
		return false, err
	}
	tag, err := db.Exec(ctx, `
		UPDATE campaigns
		SET status = 'active', last_status_change_at = NOW(), updated_at = NOW()
		WHERE id = $1 AND status = 'completed'
	`, campaignID)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// MarkIdle records that an active continuous campaign ran out of leads and is
// waiting for more. Returns true only on the transition, so the caller logs
// and broadcasts it once rather than on every pass that finds nothing.
func (r *campaignRepository) MarkIdle(ctx context.Context, campaignID uuid.UUID) (bool, error) {
	tag, err := resultDB(ctx, r.DB).Exec(ctx, `
		UPDATE campaigns
		SET idle_since = NOW(), updated_at = NOW()
		WHERE id = $1 AND status = 'active' AND continuous AND idle_since IS NULL
	`, campaignID)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// KeepRunning implements the interface comment: it flips continuous on, scoped
// to the organization so a foreign campaign id cannot be reached.
func (r *campaignRepository) KeepRunning(ctx context.Context, orgID, campaignID uuid.UUID) (bool, error) {
	var continuous bool
	err := resultDB(ctx, r.DB).QueryRow(ctx, `
		SELECT continuous FROM campaigns WHERE id = $1 AND organization_id = $2
	`, campaignID, orgID).Scan(&continuous)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, errx.ErrResourceNotFound
	}
	if err != nil {
		return false, err
	}
	if continuous {
		return false, nil
	}
	tag, err := resultDB(ctx, r.DB).Exec(ctx, `
		UPDATE campaigns SET continuous = true, updated_at = NOW()
		WHERE id = $1 AND organization_id = $2 AND NOT continuous
	`, campaignID, orgID)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// ClearIdle ends the wait once the campaign has something to send again.
func (r *campaignRepository) ClearIdle(ctx context.Context, campaignID uuid.UUID) error {
	_, err := resultDB(ctx, r.DB).Exec(ctx, `
		UPDATE campaigns SET idle_since = NULL, updated_at = NOW()
		WHERE id = $1 AND idle_since IS NOT NULL
	`, campaignID)
	return err
}

// CountNewLeadsStartedToday returns new_leads_started for the current UTC day.
func (r *campaignRepository) CountNewLeadsStartedToday(ctx context.Context, campaignID uuid.UUID) (int, error) {
	var n int
	err := resultDB(ctx, r.DB).QueryRow(ctx, `
		SELECT COALESCE(new_leads_started, 0)
		FROM campaign_daily_sends
		WHERE campaign_id = $1 AND send_date = CURRENT_DATE
	`, campaignID).Scan(&n)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, nil
	}
	return n, err
}

// SetCampaignTrackingDomainVerified flips the verified flag/timestamp on the
// campaign-scoped tracking-domain override.
func (r *campaignRepository) SetCampaignTrackingDomainVerified(ctx context.Context, campaignID uuid.UUID, verified bool, at *time.Time) error {
	_, err := resultDB(ctx, r.DB).Exec(ctx, `
		UPDATE campaigns
		SET tracking_domain_verified = $2, tracking_domain_verified_at = $3, updated_at = NOW()
		WHERE id = $1
	`, campaignID, verified, at)
	if isTrackingDomainTaken(err) {
		return ErrTrackingDomainTaken
	}
	return err
}

// UpdateStatusWithLock updates campaign status using a PostgreSQL advisory lock to prevent concurrent updates.
// The WHERE clause guards against races: only updates if the campaign is currently 'active'.
func (r *campaignRepository) UpdateStatusWithLock(ctx context.Context, campaignID uuid.UUID, status string) error {
	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		db.CaptureError(err, "", nil, "begin")
		return err
	}

	var committed bool
	defer func() {
		if !committed {
			tx.Rollback(ctx)
		}
	}()

	// Acquire advisory lock scoped to this campaign's status updates
	_, err = tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext('campaign_status_' || $1::text))`, campaignID)
	if err != nil {
		db.CaptureError(err, "", nil, "advisory_lock")
		return err
	}

	query := `UPDATE campaigns SET status = $1, idle_since = NULL, last_status_change_at = NOW(), updated_at = NOW() WHERE id = $2 AND status = 'active'`
	_, err = tx.Exec(ctx, query, status, campaignID)
	if err != nil {
		db.CaptureError(err, query, []any{status, campaignID}, "exec")
		return err
	}

	err = tx.Commit(ctx)
	if err == nil {
		committed = true
	}
	return err
}

// connectLinearSequenceTx links steps in order with an unconditional
// connection from each to the next, the same shape the sequence canvas writes
// when a step is dragged onto another ("just go there after the wait").
func connectLinearSequenceTx(ctx context.Context, tx pgx.Tx, stepIDs []uuid.UUID) error {
	for i := 0; i+1 < len(stepIDs); i++ {
		next := stepIDs[i+1]
		conditions, err := json.Marshal(models.BranchConditions{
			Branches: []models.Branch{{
				BranchID:         uuid.New().String(),
				TargetSequenceID: &next,
			}},
		})
		if err != nil {
			return err
		}
		const q = `UPDATE sequences SET conditions = $2 WHERE id = $1`
		if _, err := tx.Exec(ctx, q, stepIDs[i], conditions); err != nil {
			db.CaptureError(err, q, []any{stepIDs[i]}, "exec")
			return err
		}
	}
	return nil
}

// ActiveCampaignIDsForOrganization lists the workspace's active campaigns.
func (r *campaignRepository) ActiveCampaignIDsForOrganization(ctx context.Context, orgID uuid.UUID) ([]uuid.UUID, error) {
	rows, err := resultDB(ctx, r.DB).Query(ctx, `SELECT id FROM campaigns WHERE organization_id = $1 AND status = 'active'`, orgID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

func (r *campaignRepository) LeadTimezones(ctx context.Context, orgID, campaignID uuid.UUID) (*models.CampaignLeadTimezones, error) {
	query := `
		SELECT c.location_timezone, COUNT(*),
		       COUNT(*) FILTER (WHERE c.location_fingerprint IS DISTINCT FROM contact_location_fingerprint(c.custom_fields, c.phone, c.email))
		FROM campaign_leads cl
		JOIN campaigns ca ON ca.id = cl.campaign_id
		JOIN contacts c ON c.id = cl.contact_id
		WHERE cl.campaign_id = $1 AND ca.organization_id = $2
		GROUP BY c.location_timezone
		ORDER BY COUNT(*) DESC, c.location_timezone
	`
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, campaignID, orgID)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	out := &models.CampaignLeadTimezones{CampaignID: campaignID, Zones: []models.CampaignLeadZone{}}
	for rows.Next() {
		var zone string
		var leads, resolving int
		if err := rows.Scan(&zone, &leads, &resolving); err != nil {
			return nil, err
		}
		out.Total += leads
		out.Resolving += resolving
		if zone == "" {
			out.Unknown += leads
			continue
		}
		out.Zones = append(out.Zones, models.CampaignLeadZone{Timezone: zone, Country: geo.ZoneCountry(zone), Leads: leads})
	}
	return out, rows.Err()
}

// checkESPRules validates a campaign's provider rules and that every mailbox
// they name belongs to the workspace. One the campaign's rules already hold is
// let through, so a deleted mailbox never blocks an unrelated edit.
func (r *campaignRepository) checkESPRules(ctx context.Context, in models.ESPRules, orgID, campaignID *uuid.UUID) (models.ESPRules, *errx.Error) {
	rules, xerr := validate.CampaignESPRules(in)
	if xerr != nil {
		return nil, xerr
	}
	ids := rules.MailboxIDs()
	if len(ids) == 0 {
		return rules, nil
	}
	const q = `
		SELECT EXISTS (
			SELECT 1 FROM unnest($1::uuid[]) AS picked(id)
			WHERE NOT EXISTS (SELECT 1 FROM email_accounts ea WHERE ea.id = picked.id AND ea.organization_id = $2)
			  AND NOT EXISTS (
				SELECT 1 FROM campaigns c, jsonb_each(c.esp_rules) rule
				WHERE c.id = $3 AND c.organization_id = $2 AND rule.value -> 'mailboxes' ? picked.id::text
			  )
		)`
	var unknown bool
	if err := resultDB(ctx, r.DB).QueryRow(ctx, q, ids, orgID, campaignID).Scan(&unknown); err != nil {
		db.CaptureError(err, q, []any{ids, orgID, campaignID}, "queryrow")
		return nil, errx.InternalError()
	}
	if unknown {
		return nil, errx.New(errx.BadRequest, "esp_rules name a mailbox that does not belong to this workspace")
	}
	return rules, nil
}

func parseCampaignRef(orgID, campaignID string) (org, campaign uuid.UUID, err error) {
	if org, err = uuid.Parse(orgID); err != nil {
		return
	}
	campaign, err = uuid.Parse(campaignID)
	return
}
