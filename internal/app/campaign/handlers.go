package campaign

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/rs/zerolog/log"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/app/dailythrottle"
	"github.com/warmbly/warmbly/internal/app/listgate"
	"github.com/warmbly/warmbly/internal/app/tz"
	"github.com/warmbly/warmbly/internal/bitmask"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/pubsub"
	"github.com/warmbly/warmbly/internal/infrastructure/storage"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/mailhtml"
	"github.com/warmbly/warmbly/internal/pkg/tmplvars"
	"github.com/warmbly/warmbly/internal/pkg/trackdns"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/scheduler"
	"github.com/warmbly/warmbly/internal/tasks"
	"github.com/warmbly/warmbly/internal/tasks/proto"
	"github.com/warmbly/warmbly/internal/utils/paging"
	"github.com/warmbly/warmbly/internal/utils/validate"
)

func (s *campaignService) Create(ctx context.Context, userID string, orgID *uuid.UUID, data *models.CreateCampaign) (*models.Campaign, *errx.Error) {
	if err := validate.CampaignName(data.Name); err != nil {
		return nil, err
	}
	if err := validate.CampaignDescription(data.Description); err != nil {
		return nil, err
	}

	// A campaign carries its workspace from creation: suppression, the
	// entitlement gate and the throttle below are all org-scoped, and a row
	// without one would skip every one of them at send time.
	if orgID == nil {
		return nil, errx.ErrNoOrganization
	}
	if err := checkCreateCopy(data); err != nil {
		return nil, errx.InvalidTemplate(err)
	}
	canonicalizeCreateCopy(data)

	// Daily creation throttle (instance setting, default config.DailyThrottleNewCampaigns).
	// Caps per-day new-campaign rate per org so an unlimited plan can't be
	// abused to ramp instantly. A tool migration is held to its own cap instead.
	if s.throttle != nil && !migrationCreate(ctx) {
		if xerr := s.throttle.CheckAndIncrement(ctx, *orgID, dailythrottle.ResourceCampaign, dailythrottle.NewCampaignsPerDay(ctx, s.creationCeiling)); xerr != nil {
			return nil, xerr
		}
	}

	resp, xerr := s.campaignRepository.Create(ctx, userID, orgID, data)
	if xerr != nil {
		return nil, xerr
	}

	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
			BaseEvent: pubsub.BaseEvent{
				EventType: pubsub.EventCampaignCreated,
				UserID:    userID,
			},
			OrgID:      modelOrgID(orgID),
			CampaignID: resp.ID.String(),
			Name:       resp.Name,
			Status:     resp.Status,
		})
	}

	return resp, nil
}

func (s *campaignService) Get(ctx context.Context, orgID, id string) (*models.Campaign, *errx.Error) {
	resp, err := s.campaignRepository.Get(ctx, orgID, id)
	if err != nil {
		if errors.Is(err, errx.ErrResourceNotFound) {
			return nil, errx.ErrNotFound
		}

		return nil, errx.InternalError()
	}

	return resp, nil
}

func (s *campaignService) Search(ctx context.Context, orgID, query, cursor, folder, status, limit string, allowed []uuid.UUID) (*models.CampaignsResult, *errx.Error) {
	cursorId, err := paging.DecodeCursor(cursor)
	if err != nil {
		return nil, err
	}
	folderId, err := validate.Uuid(folder)
	if err != nil {
		return nil, err
	}
	limitN, err := validate.Limit(limit, config.PageLimitMax)
	if err != nil {
		return nil, err
	}
	switch status {
	case "", "draft", "active", "paused", "completed":
	default:
		return nil, errx.New(errx.BadRequest, "invalid status filter: must be draft, active, paused, or completed")
	}

	resp, xerr := s.campaignRepository.Search(ctx, orgID, query, cursorId, folderId, status, limitN, allowed)
	if xerr != nil {
		return nil, errx.InternalError()
	}

	return resp, nil
}

func (s *campaignService) Overview(ctx context.Context, orgID string, allowed []uuid.UUID) (*models.CampaignsOverview, *errx.Error) {
	resp, err := s.campaignRepository.Overview(ctx, orgID, allowed)
	if err != nil {
		return nil, errx.InternalError()
	}
	return resp, nil
}

func (s *campaignService) Update(ctx context.Context, orgID, query string, data *models.UpdateCampaign) (*models.Campaign, *errx.Error) {
	defer s.forgetCapacity(orgID)
	tags, xerr := validate.Uuids(data.EmailTags)
	if xerr != nil {
		return nil, xerr
	}
	folders, xerr := validate.Uuids(data.Folders)
	if xerr != nil {
		return nil, xerr
	}
	data.EmailTags, data.Folders = tags, folders
	resp, err := s.campaignRepository.Update(ctx, orgID, query, data)
	if err != nil {
		return nil, err
	}
	// A schedule edit on a running campaign must move its parked wakeup task:
	// otherwise a cleared or earlier start date only takes effect when the old
	// slot fires, and the campaign looks stuck until then (issue #171).
	reschedule := (data.TouchesSchedule() || data.TouchesPacing()) && resp != nil && resp.Status == "active"
	if (data.Status != nil || reschedule) && s.refreshSocialDemand != nil {
		if org, e := uuid.Parse(orgID); e == nil {
			s.refreshSocialDemand(ctx, org)
		}
	}
	if reschedule {
		s.rescheduleCampaignWakeup(ctx, resp.ID)
	}
	return resp, nil
}

// rescheduleCampaignWakeup drops the campaign's parked pending tasks and seeds
// a fresh wakeup from the just-saved schedule. Best-effort: enqueue handles the
// no-mailbox/completed cases itself, and the campaign reconciler re-seeds any
// chain left without a task.
func (s *campaignService) rescheduleCampaignWakeup(ctx context.Context, campaignID uuid.UUID) {
	if s.taskRepo != nil {
		if pending, err := s.campaignRepository.GetPendingCampaignTasks(ctx, campaignID); err == nil {
			for _, t := range pending {
				_ = s.taskRepo.DeleteTask(ctx, t.ID)
			}
		}
	}
	_ = s.enqueueCampaignWakeup(ctx, campaignID, false)
}

func (s *campaignService) RescheduleForMailboxes(ctx context.Context, orgID uuid.UUID, accountIDs ...uuid.UUID) {
	lister, ok := s.campaignRepository.(interface {
		ActiveCampaignIDsForAccount(context.Context, uuid.UUID, uuid.UUID) ([]uuid.UUID, error)
	})
	if !ok {
		return
	}
	seen := make(map[uuid.UUID]struct{})
	for _, accountID := range accountIDs {
		ids, err := lister.ActiveCampaignIDsForAccount(ctx, orgID, accountID)
		if err != nil {
			continue
		}
		for _, id := range ids {
			if _, done := seen[id]; done {
				continue
			}
			seen[id] = struct{}{}
			s.rescheduleCampaignWakeup(ctx, id)
		}
	}
}

func (s *campaignService) RescheduleForOrganization(ctx context.Context, orgID uuid.UUID) {
	lister, ok := s.campaignRepository.(interface {
		ActiveCampaignIDsForOrganization(context.Context, uuid.UUID) ([]uuid.UUID, error)
	})
	if !ok {
		return
	}
	ids, err := lister.ActiveCampaignIDsForOrganization(ctx, orgID)
	if err != nil {
		return
	}
	for _, id := range ids {
		s.rescheduleCampaignWakeup(ctx, id)
	}
}

func (s *campaignService) Delete(ctx context.Context, orgID uuid.UUID, campaignID string) (*models.Campaign, *errx.Error) {
	defer s.forgetCapacity(orgID.String())
	campaign, cID, xerr := s.campaignForOrg(ctx, orgID, campaignID)
	if xerr != nil {
		return nil, xerr
	}

	// Attachment objects are not reachable once the rows cascade, so list
	// them first and drop the bytes after the delete has committed.
	var attachments []models.CampaignAttachment
	if s.attachmentRepo != nil {
		var err error
		if attachments, err = s.attachmentRepo.ListByCampaign(ctx, cID); err != nil {
			errs.CaptureException(fmt.Errorf("campaign %s delete: list attachments: %w", cID, err))
		}
	}

	if err := s.campaignRepository.Delete(ctx, cID); err != nil {
		if errors.Is(err, errx.ErrResourceNotFound) {
			return nil, errx.ErrNotFound
		}
		return nil, errx.InternalError()
	}

	if s.refreshSocialDemand != nil {
		s.refreshSocialDemand(ctx, orgID)
	}

	if s.storage != nil {
		for _, att := range attachments {
			if err := s.storage.Delete(ctx, att.S3Key); err != nil {
				errs.CaptureException(fmt.Errorf("campaign %s delete: object %s: %w", cID, att.S3Key, err))
			}
		}
	}

	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
			BaseEvent: pubsub.BaseEvent{
				EventType: pubsub.EventCampaignDeleted,
				UserID:    campaign.UserID,
			},
			OrgID:      orgID.String(),
			CampaignID: cID.String(),
			Name:       campaign.Name,
			Status:     campaign.Status,
		})
	}

	return campaign, nil
}

func (s *campaignService) Duplicate(ctx context.Context, orgID, userID uuid.UUID, campaignID, name string) (*models.Campaign, *errx.Error) {
	source, cID, xerr := s.campaignForOrg(ctx, orgID, campaignID)
	if xerr != nil {
		return nil, xerr
	}

	if name == "" {
		name = duplicateName(source.Name)
	}
	if xerr := validate.CampaignName(name); xerr != nil {
		return nil, xerr
	}

	// A copy is a new campaign, so it spends the same daily creation budget.
	if s.throttle != nil {
		if xerr := s.throttle.CheckAndIncrement(ctx, orgID, dailythrottle.ResourceCampaign, dailythrottle.NewCampaignsPerDay(ctx, s.creationCeiling)); xerr != nil {
			return nil, xerr
		}
	}

	newID := uuid.New()
	copied, storageLimit, cleanup, xerr := s.copyAttachments(ctx, orgID, cID, newID)
	if xerr != nil {
		return nil, xerr
	}

	campaign, err := s.campaignRepository.Duplicate(ctx, repository.DuplicateCampaignInput{
		SourceID:       cID,
		NewID:          newID,
		UserID:         userID,
		Name:           name,
		Attachments:    copied,
		OrganizationID: orgID,
		StorageLimit:   storageLimit,
	})
	if err != nil {
		cleanup()
		if errors.Is(err, errx.ErrResourceNotFound) {
			return nil, errx.ErrNotFound
		}
		if errors.Is(err, repository.ErrStorageQuotaExceeded) {
			var adding int64
			for _, att := range copied {
				adding += att.Size
			}
			used, _ := s.attachmentRepo.SumStorageUsedByOrg(ctx, orgID)
			var limit int64
			if storageLimit != nil {
				limit, _ = storageLimit(ctx)
			}
			return nil, errx.StorageLimitReached(used, limit, adding)
		}
		return nil, errx.InternalError()
	}

	if s.campaignLogRepo != nil {
		_ = s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: newID,
			EventType:  "created",
			Message:    fmt.Sprintf("Duplicated from %q", source.Name),
			Metadata:   map[string]interface{}{"source_campaign_id": cID.String()},
		})
	}

	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
			BaseEvent: pubsub.BaseEvent{
				EventType: pubsub.EventCampaignCreated,
				UserID:    userID.String(),
			},
			OrgID:      orgID.String(),
			CampaignID: campaign.ID.String(),
			Name:       campaign.Name,
			Status:     campaign.Status,
		})
	}

	return campaign, nil
}

// copyAttachments writes a copy of every attachment object of src under dst
// and returns the rows to insert, the storage limit the insert must respect,
// and a best-effort undo for when the copy transaction fails. The copies
// count against the organization's storage quota exactly like an upload
// would: the read here only refuses a hopeless copy before any bytes move,
// and the insert re-checks under the quota lock. An attachment whose bytes
// cannot be read is reported and skipped rather than failing the whole
// duplicate.
func (s *campaignService) copyAttachments(ctx context.Context, orgID, src, dst uuid.UUID) ([]models.CampaignAttachment, repository.StorageLimitFunc, func(), *errx.Error) {
	noop := func() {}
	if s.attachmentRepo == nil || s.storage == nil {
		return nil, nil, noop, nil
	}
	sources, err := s.attachmentRepo.ListByCampaign(ctx, src)
	if err != nil {
		return nil, nil, noop, errx.InternalError()
	}
	if len(sources) == 0 {
		return nil, nil, noop, nil
	}

	var limit repository.StorageLimitFunc
	if s.featureGate != nil {
		l, xerr := s.featureGate.GetStorageLimitBytes(ctx, orgID)
		if xerr != nil {
			return nil, nil, noop, xerr
		}
		limit = func(ctx context.Context) (int64, error) {
			v, xerr := s.featureGate.GetStorageLimitBytes(ctx, orgID)
			if xerr != nil {
				return 0, xerr
			}
			return v, nil
		}
		used, err := s.attachmentRepo.SumStorageUsedByOrg(ctx, orgID)
		if err != nil {
			return nil, nil, noop, errx.InternalError()
		}
		var adding int64
		for _, att := range sources {
			adding += att.Size
		}
		if used+adding > l {
			return nil, nil, noop, errx.StorageLimitReached(used, l, adding)
		}
	}

	copied := make([]models.CampaignAttachment, 0, len(sources))
	for _, att := range sources {
		body, err := s.storage.Get(ctx, att.S3Key)
		if err != nil {
			errs.CaptureException(fmt.Errorf("campaign %s duplicate: read %s: %w", src, att.S3Key, err))
			continue
		}
		// Duplication preserves accepted files, including those from previous releases.
		key := models.AttachmentObjectKey(dst, att.Filename)
		err = s.storage.Put(ctx, key, body, storage.DownloadType(att.MimeType))
		body.Close()
		if err != nil {
			errs.CaptureException(fmt.Errorf("campaign %s duplicate: write %s: %w", src, key, err))
			continue
		}
		att.S3Key = key
		copied = append(copied, att)
	}
	return copied, limit, func() {
		// The undo must outlive a cancelled request, or the copies are left in
		// storage with no row counting them.
		cleanup, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
		defer cancel()
		for _, att := range copied {
			if err := s.storage.Delete(cleanup, att.S3Key); err != nil {
				errs.CaptureException(fmt.Errorf("campaign %s duplicate undo: object %s: %w", src, att.S3Key, err))
			}
		}
	}, nil
}

// copySuffix matches a name that is already a copy: "X (copy)" or "X (copy 3)".
var copySuffix = regexp.MustCompile(`^(.*?) \(copy(?: (\d+))?\)$`)

// duplicateName derives the copy's name inside the 50 character cap. A copy
// of a copy counts up ("X (copy 2)") instead of stacking suffixes.
func duplicateName(source string) string {
	const maxLen = 50
	base := strings.TrimSpace(source)
	suffix := " (copy)"
	if m := copySuffix.FindStringSubmatch(base); m != nil {
		n := 2
		if m[2] != "" {
			if parsed, err := strconv.Atoi(m[2]); err == nil {
				n = parsed + 1
			}
		}
		base = m[1]
		suffix = fmt.Sprintf(" (copy %d)", n)
	}
	if len(base)+len(suffix) > maxLen {
		base = strings.TrimSpace(truncateUTF8(base, maxLen-len(suffix)))
	}
	return base + suffix
}

// truncateUTF8 cuts s to at most n bytes without splitting a rune.
func truncateUTF8(s string, n int) string {
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

func (s *campaignService) StartCampaign(ctx context.Context, orgID uuid.UUID, campaignID string, opts models.StartCampaignOptions) *errx.Error {
	defer s.forgetCapacity(orgID.String())
	return s.startCampaign(ctx, orgID, campaignID, opts, false)
}

// ValidateLaunch applies the same checks as a member launch without changing state.
func (s *campaignService) ValidateLaunch(ctx context.Context, orgID uuid.UUID, campaignID string) *errx.Error {
	return s.startCampaign(ctx, orgID, campaignID, models.StartCampaignOptions{}, true)
}

func (s *campaignService) startCampaign(ctx context.Context, orgID uuid.UUID, campaignID string, opts models.StartCampaignOptions, validateOnly bool) *errx.Error {
	campaign, cID, accessErr := s.campaignForOrg(ctx, orgID, campaignID)
	if accessErr != nil {
		return accessErr
	}

	// Verify status allows starting. paused_guardrail is included: an
	// auto-pause is meant to be reviewed and then explicitly restarted, not to
	// become a dead end the owner cannot recover from. completed is included
	// for the same reason: a campaign closed by a passed end date must be
	// restartable once the date is extended or cleared, and a truly finished
	// one just re-completes in enqueueCampaignWakeup with a clear message.
	startable := map[string]bool{
		"draft": true, "paused": true, "paused_no_accounts": true,
		"paused_guardrail": true, "paused_undeliverable": true, "completed": true,
	}
	if !startable[campaign.Status] {
		return errx.New(errx.BadRequest, "campaign must be in draft, paused, or completed status to start")
	}

	// Check cooldown. An automatic resume is not a member flapping a button.
	if campaign.LastStatusChangeAt != nil && !opts.Automatic {
		elapsed := time.Since(*campaign.LastStatusChangeAt)
		if elapsed.Seconds() < campaignCooldownSeconds {
			return errx.New(errx.BadRequest, "please wait before changing campaign status")
		}
	}

	// Check feature gate
	if s.featureGate != nil {
		canSend, xerr := s.featureGate.CanSendCampaignEmail(ctx, orgID)
		if xerr != nil {
			return xerr
		}
		if !canSend {
			return errx.New(errx.Forbidden, "your plan does not allow sending campaign emails")
		}
	}

	// Validate campaign readiness
	if err := s.campaignRepository.ValidateCampaignReady(ctx, cID); err != nil {
		var bizErr *errx.Error
		if errors.As(err, &bizErr) {
			return bizErr
		}
		return errx.InternalError()
	}

	// Sender-pool validity (explicit senders OR tags OR "all" fallback) is part
	// of ValidateCampaignReady above, so no separate strategy-gated check here.

	// Block start if any step's template is malformed. Without this, a broken
	// conditional (e.g. an {{if}} with no {{end}}) silently degrades to literal
	// template text in the sent email — better to catch it here with a clear,
	// step-scoped error than to ship {{if ...}} to recipients.
	// Fail closed. This read backs two refusals (a malformed template, and a
	// step with no body at all), so skipping it on a query error would start a
	// campaign that sends {{if}} literals or blank mail to every lead.
	seqs, serr := s.campaignRepository.GetSequencesByCampaignID(ctx, cID)
	if serr != nil {
		errs.CaptureException(serr)
		return errx.InternalError()
	}
	for i, seq := range seqs {
		if terr := tmplvars.CheckCopy(stepCopy(fmt.Sprintf("step %d", i+1), seq.Subject, seq.BodyHTML, seq.BodyPlain)...); terr != nil {
			return errx.InvalidTemplate(terr)
		}
	}
	if s.variants != nil {
		variants, verr := s.variants.ListABVariants(ctx, cID)
		if verr != nil {
			errs.CaptureException(verr)
			return errx.InternalError()
		}
		if terr := checkActiveVariantCopy(variants); terr != nil {
			return errx.InvalidTemplate(terr)
		}
	}
	for i, seq := range seqs {
		// An email step with nothing in either body sends a blank message
		// to every lead it reaches. A step created through the API carries
		// the composer's empty placeholder, which is not an empty string,
		// so this asks whether the body would RENDER anything.
		if seq.Kind == "email" &&
			!mailhtml.HasContent(seq.BodyHTML) &&
			strings.TrimSpace(seq.BodyPlain) == "" {
			return errx.NewWithIdentifier(errx.BadRequest, "empty_step_body", fmt.Sprintf(
				"Step %d has no email body, so it would send a blank message. Write the body before starting.",
				i+1,
			))
		}
	}
	socialChannels := map[string]bool{}
	for i, seq := range seqs {
		if seq.Kind != "action" {
			continue
		}
		var cfg models.ActionConfig
		_ = json.Unmarshal(seq.Action, &cfg)
		if cfg.Type != models.ActionSocial {
			continue
		}
		if cfg.Social == nil || !models.IsSocialChannel(cfg.Social.Channel) {
			return errx.NewWithIdentifier(errx.BadRequest, "social_step_incomplete", fmt.Sprintf(
				"Step %d is a social step with no channel or action picked. Set it up before starting.", i+1))
		}
		socialChannels[cfg.Social.Channel] = true
		if why := cfg.Social.Incomplete(); why != "" {
			return errx.NewWithIdentifier(errx.BadRequest, "social_step_incomplete", fmt.Sprintf(
				"Step %d, a %s step, %s. Finish it before starting.", i+1, models.SocialChannelLabel(cfg.Social.Channel), why))
		}
	}

	// Refuse a launch whose list is known to be largely undeliverable. Only
	// KNOWN-invalid addresses count: a list nobody has verified is not evidence
	// of a bad list, and blocking on that would refuse nearly every launch.
	// The owner can acknowledge the risk and launch anyway (the list may have
	// been verified elsewhere), and a campaign parked by verification has
	// already been told, so its resume is not gated again.
	if s.audienceRepo != nil && !opts.AcknowledgeListRisk && campaign.Status != "paused_undeliverable" {
		audience, aerr := s.audienceRepo.GetCampaignAudience(ctx, orgID, cID)
		switch {
		case aerr != nil:
			if validateOnly {
				return errx.InternalError()
			}
			// Fail open, but never silently: a transient database error must
			// not stop a customer launching, and it must not look like the
			// list passed either.
			log.Warn().Err(aerr).Str("campaign_id", cID.String()).
				Msg("could not measure the campaign's list; launching without the check")
		default:
			if verdict := listgate.Project(audience); verdict.Block {
				return errx.NewWithIdentifier(errx.BadRequest, "list_bounce_risk", verdict.Summary+" "+verdict.Remediation)
			}
		}
	}

	activeCampaigns, err := s.campaignRepository.CountActiveForOrganization(ctx, orgID)
	if err != nil {
		return errx.InternalError()
	}
	maxActive, xerr := s.maxActiveCampaigns(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	if activeCampaigns >= maxActive {
		return errx.New(errx.Forbidden, fmt.Sprintf("You have %d active campaigns, the most this workspace can run at once. Contact us if you need to run more.", maxActive))
	}

	if validateOnly {
		return nil
	}

	// Set status to active
	if err := s.campaignRepository.StartCampaign(ctx, cID); err != nil {
		return errx.InternalError()
	}

	if len(socialChannels) > 0 && s.refreshSocialDemand != nil {
		s.refreshSocialDemand(ctx, orgID)
	}

	// A member pressing play on a campaign with nothing left to send means
	// "run it for the leads to come", never "finish it again": the campaign
	// goes active and waits (issue #340). A platform-initiated restart keeps
	// the campaign's own setting.
	if xerr := s.enqueueCampaignWakeup(ctx, cID, !opts.Automatic); xerr != nil {
		return xerr
	}

	// Log campaign started
	if s.campaignLogRepo != nil {
		s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: cID,
			EventType:  "started",
			Message:    "Campaign started",
		})
	}
	// A warning, not a refusal: a lead with no handle on a channel passes over (or stops at) that channel's steps.
	if len(socialChannels) > 0 && s.campaignLogRepo != nil {
		if counts, cerr := s.campaignRepository.CountLeadsWithoutSocial(ctx, cID); cerr == nil {
			for _, ch := range models.SocialChannels {
				if n := counts[ch]; socialChannels[ch] && n > 0 {
					s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
						CampaignID: cID,
						EventType:  "social_missing_handles",
						Message:    fmt.Sprintf("%d lead(s) have no %s handle, so their %s steps will not reach them", n, models.SocialChannelLabel(ch), models.SocialChannelLabel(ch)),
						Metadata:   map[string]interface{}{"count": n, "channel": ch},
					})
				}
			}
		}
	}

	// Publish realtime event
	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
			BaseEvent: pubsub.BaseEvent{
				EventType: pubsub.EventCampaignStarted,
				UserID:    campaign.UserID,
			},
			OrgID:      modelOrgID(campaign.OrganizationID),
			CampaignID: cID.String(),
			Name:       campaign.Name,
			Status:     "active",
		})
	}

	return nil
}

// WakeCampaigns implements the interface comment on CampaignService: after
// leads are attached to a campaign, pull its parked wakeup forward if the
// campaign can now act sooner than where it sits.
//
// It only ever moves a wakeup EARLIER, and never one a sending tick parked:
// that park is the campaign's send spacing. Best effort: the reconciler and the
// capped deferral horizon are the backstops.
func (s *campaignService) WakeCampaigns(ctx context.Context, orgID uuid.UUID, campaignIDs []string) {
	if s.scheduler == nil || s.tasksClient == nil || s.taskRepo == nil {
		return
	}
	seen := map[uuid.UUID]bool{}
	for _, raw := range campaignIDs {
		id, perr := uuid.Parse(raw)
		if perr != nil || seen[id] {
			continue
		}
		seen[id] = true

		campaign, err := s.campaignRepository.GetByID(ctx, id)
		if err != nil || campaign == nil {
			continue
		}
		if campaign.OrganizationID == nil || *campaign.OrganizationID != orgID {
			continue
		}
		// Finished only means it ran out of leads, and a lead just arrived by
		// whichever path (a linked segment, the API, an automation): restart
		// it through the full launch checks, never a raw status flip.
		if campaign.Status == "completed" {
			s.restartForNewLeads(ctx, orgID, campaign)
			continue
		}
		if campaign.Status != "active" {
			continue
		}

		pending, perr2 := s.campaignRepository.GetPendingCampaignTasks(ctx, id)
		if perr2 != nil {
			continue
		}
		var parked *time.Time
		var parkedTask repository.Task
		for i := range pending {
			at := pending[i].ScheduledAt
			if at != nil && (parked == nil || at.Before(*parked)) {
				parked, parkedTask = at, pending[i]
			}
		}
		// Already about to fire.
		if parked != nil && !parked.After(time.Now().Add(config.CampaignNotDueGraceSeconds*time.Second)) {
			continue
		}
		if parked != nil {
			if paced, perr := s.campaignRepository.IsPacedSuccessor(ctx, id, parkedTask); perr != nil || paced {
				continue
			}
		}

		nextTime, _, _, cerr := s.scheduler.CalculateNextCampaignTime(ctx, id)
		if cerr != nil && !errors.Is(cerr, scheduler.ErrCampaignDeferred) {
			continue
		}
		nextTime = scheduler.WakeSlot(nextTime, cerr)
		if parked != nil && !nextTime.Before(*parked) {
			continue
		}

		for i := range pending {
			_ = s.taskRepo.DeleteTask(ctx, pending[i].ID)
		}
		_ = s.enqueueCampaignWakeup(ctx, id, false)
	}
}

// restartForNewLeads starts a finished campaign again because leads were added
// to it. A refusal is written to the campaign's activity log (once an hour per
// reason) so the owner can see why the new leads are waiting, instead of a
// finished campaign quietly ignoring them.
func (s *campaignService) restartForNewLeads(ctx context.Context, orgID uuid.UUID, campaign *models.Campaign) {
	xerr := s.StartCampaign(ctx, orgID, campaign.ID.String(), models.StartCampaignOptions{Automatic: true})
	if xerr == nil {
		return
	}
	log.Info().Str("campaign_id", campaign.ID.String()).Str("reason", xerr.Message).Msg("finished campaign not restarted for new leads")
	if s.campaignLogRepo == nil {
		return
	}
	entry := &repository.CampaignLogEntry{
		CampaignID: campaign.ID,
		EventType:  "restart_refused",
		Message:    "New leads arrived but the campaign could not restart: " + xerr.Message + " Fix the cause, then press play.",
		Metadata:   map[string]interface{}{"reason": xerr.Message},
	}
	written, lerr := s.campaignLogRepo.CreateLogOnce(ctx, entry, "reason", xerr.Message, time.Now().Add(-time.Hour))
	if lerr != nil || !written || s.streamingPublisher == nil {
		return
	}
	// An update with no status refreshes the activity feed without moving
	// the campaign's badge.
	s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
		BaseEvent:  pubsub.BaseEvent{EventType: pubsub.EventCampaignUpdated, UserID: campaign.UserID},
		OrgID:      modelOrgID(campaign.OrganizationID),
		CampaignID: campaign.ID.String(),
	})
}

// ContinuousOnEventType is the activity log entry written when "Keep running
// for new leads" is turned on by a lead source rather than by hand.
const ContinuousOnEventType = "continuous_on"

// KeepRunning implements the interface comment on CampaignService.
func (s *campaignService) KeepRunning(ctx context.Context, orgID, campaignID uuid.UUID, reason string) *errx.Error {
	transitioned, err := s.campaignRepository.KeepRunning(ctx, orgID, campaignID)
	if err != nil {
		if errors.Is(err, errx.ErrResourceNotFound) {
			return errx.ErrNotFound
		}
		errs.CaptureException(err)
		return errx.InternalError()
	}
	if !transitioned {
		return nil
	}
	if s.campaignLogRepo != nil {
		s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: campaignID,
			EventType:  ContinuousOnEventType,
			Message:    "Keep running for new leads turned on: " + reason + ". Out of leads, the campaign waits instead of finishing; turn it off in the campaign's preferences.",
			Metadata:   map[string]interface{}{"reason": reason},
		})
	}
	if s.streamingPublisher != nil {
		campaign, gerr := s.campaignRepository.GetByID(ctx, campaignID)
		if gerr == nil && campaign != nil {
			s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
				BaseEvent:  pubsub.BaseEvent{EventType: pubsub.EventCampaignUpdated, UserID: campaign.UserID},
				OrgID:      modelOrgID(campaign.OrganizationID),
				CampaignID: campaignID.String(),
				Name:       campaign.Name,
			})
		}
	}
	return nil
}

// idleContinuousCampaign keeps a continuous campaign active with nothing to
// send: it waits for leads. Logged and broadcast on the transition only.
func (s *campaignService) idleContinuousCampaign(ctx context.Context, campaign *models.Campaign) {
	transitioned, err := s.campaignRepository.MarkIdle(ctx, campaign.ID)
	if err != nil || !transitioned {
		return
	}
	if s.campaignLogRepo != nil {
		s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: campaign.ID,
			EventType:  tasks.CampaignIdleEventType,
			Message:    tasks.CampaignIdleMessage,
		})
	}
	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
			BaseEvent:  pubsub.BaseEvent{EventType: pubsub.EventCampaignIdle, UserID: campaign.UserID},
			OrgID:      modelOrgID(campaign.OrganizationID),
			CampaignID: campaign.ID.String(),
			Name:       campaign.Name,
			Status:     "active",
		})
	}
}

// enqueueCampaignWakeup seeds the campaign's send chain. keepRunningIfEmpty
// turns on "Keep running for new leads" instead of finishing the campaign
// when there is nothing to send, for a start a member asked for.
func (s *campaignService) enqueueCampaignWakeup(ctx context.Context, campaignID uuid.UUID, keepRunningIfEmpty bool) *errx.Error {
	if s.scheduler == nil || s.tasksClient == nil || s.taskRepo == nil {
		return nil
	}

	nextTime, _, accountID, err := s.scheduler.CalculateNextCampaignTime(ctx, campaignID)
	// A deferral still yields a nominal pool mailbox (accountID), so it wakes
	// at the defer slot rather than failing the campaign start.
	if err == nil || errors.Is(err, scheduler.ErrCampaignDeferred) {
		nextTime = scheduler.WakeSlot(nextTime, err)
	}
	if err != nil && !errors.Is(err, scheduler.ErrCampaignDeferred) {
		switch {
		// Checked before ErrNoEmailAccounts, which they wrap.
		case errors.Is(err, scheduler.ErrDomainAuthFailing):
			_ = s.campaignRepository.UpdateStatusWithLock(ctx, campaignID, "paused_no_accounts")
			return errx.New(errx.BadRequest,
				"every mailbox on this campaign is sending from a domain that fails SPF or DMARC authentication; "+
					"add the missing DNS records at your registrar, then re-check the domain from the mailbox")
		case errors.Is(err, scheduler.ErrNoEligibleMailbox):
			_ = s.campaignRepository.UpdateStatusWithLock(ctx, campaignID, "paused_no_accounts")
			return errx.New(errx.BadRequest,
				"no mailbox on this campaign can send under its current sending settings; "+
					"check each mailbox's sending behaviour profile (working days) and timezone")
		case errors.Is(err, scheduler.ErrNoEmailAccounts):
			_ = s.campaignRepository.UpdateStatusWithLock(ctx, campaignID, "paused_no_accounts")
			return errx.New(errx.BadRequest, "no active email accounts found for campaign's email tags")
		case errors.Is(err, scheduler.ErrCampaignCompleted):
			if s.campaignProgressRepo != nil {
				if n, cerr := s.campaignProgressRepo.CountUndeliverableLeads(ctx, campaignID); cerr == nil && n > 0 {
					_ = s.campaignRepository.UpdateStatusWithLock(ctx, campaignID, "paused_undeliverable")
					return errx.NewWithIdentifier(errx.BadRequest, "leads_undeliverable",
						fmt.Sprintf("%d remaining lead(s) were refused by address verification; re-verify them or mark them deliverable to continue", n))
				}
			}
			// A continuous campaign starts with nothing to send and waits.
			c, gerr := s.campaignRepository.GetByID(ctx, campaignID)
			if gerr == nil && c != nil && !c.Continuous && keepRunningIfEmpty && c.OrganizationID != nil {
				if xerr := s.KeepRunning(ctx, *c.OrganizationID, c.ID,
					"the campaign was started with every lead finished, so it waits for new ones instead of finishing again"); xerr == nil {
					c.Continuous = true
				}
			}
			if gerr == nil && c != nil && c.Continuous {
				s.idleContinuousCampaign(ctx, c)
				return nil
			}
			_ = s.campaignRepository.UpdateStatusWithLock(ctx, campaignID, "completed")
			return errx.NewWithIdentifier(errx.BadRequest, "no_remaining_leads",
				"campaign has no remaining contacts to send; turn on Keep running for new leads to keep it active for leads that arrive later")
		case errors.Is(err, scheduler.ErrCampaignEnded):
			_ = s.campaignRepository.UpdateStatusWithLock(ctx, campaignID, "completed")
			return errx.New(errx.BadRequest, "campaign is past its end date; extend or clear the end date to keep sending")
		default:
			errs.CaptureException(err)
			return errx.InternalError()
		}
	}

	taskID := uuid.New()
	task := &repository.Task{
		ID:             taskID,
		TaskType:       "campaign",
		EmailAccountID: accountID,
		Status:         "pending",
		ScheduledAt:    &nextTime,
	}
	campaignTask := &repository.CampaignTask{
		TaskID:     taskID,
		CampaignID: &campaignID,
	}

	created, err := s.taskRepo.CreateTaskWithLock(ctx, task, campaignTask)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}
	if !created {
		return nil
	}
	_ = s.campaignRepository.ClearIdle(ctx, campaignID)

	cloudTaskName, err := s.tasksClient.CreateTask(ctx, &proto.ProcessTask{TaskId: taskID.String()}, nextTime)
	if err != nil {
		_ = s.taskRepo.DeleteTask(ctx, taskID)
		_ = s.campaignRepository.StopCampaign(ctx, campaignID)
		errs.CaptureException(err)
		return errx.New(errx.ServiceUnavailable, "could not schedule campaign right now")
	}
	if err := s.taskRepo.UpdateTaskScheduledAt(ctx, taskID, nextTime, cloudTaskName); err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}

	return nil
}

// ResumeVerificationPaused restarts every campaign of the org parked because
// verification refused its leads. Best effort: a campaign that still has
// nothing to send parks itself again inside StartCampaign.
func (s *campaignService) ResumeVerificationPaused(ctx context.Context, orgID uuid.UUID) {
	ids, err := s.campaignRepository.ListIDsByStatus(ctx, orgID, "paused_undeliverable")
	if err != nil || len(ids) == 0 {
		return
	}
	for _, id := range ids {
		if xerr := s.StartCampaign(ctx, orgID, id.String(), models.StartCampaignOptions{Automatic: true}); xerr != nil {
			log.Info().Str("campaign_id", id.String()).Str("reason", xerr.Message).Msg("campaign stays parked after verification")
		}
	}
}

func (s *campaignService) StopCampaign(ctx context.Context, orgID uuid.UUID, campaignID string) *errx.Error {
	defer s.forgetCapacity(orgID.String())
	cID, parseErr := uuid.Parse(campaignID)
	if parseErr != nil {
		return errx.ErrUuid
	}

	// Get campaign
	campaign, err := s.campaignRepository.GetByID(ctx, cID)
	if err != nil {
		return errx.InternalError()
	}
	if campaign == nil {
		return errx.ErrNotFound
	}

	// Verify it belongs to the org
	if campaign.OrganizationID == nil || *campaign.OrganizationID != orgID {
		return errx.ErrNotFound
	}

	// Verify status
	if campaign.Status != "active" {
		return errx.New(errx.BadRequest, "campaign must be active to stop")
	}

	// Check cooldown
	if campaign.LastStatusChangeAt != nil {
		elapsed := time.Since(*campaign.LastStatusChangeAt)
		if elapsed.Seconds() < campaignCooldownSeconds {
			return errx.New(errx.BadRequest, "please wait before changing campaign status")
		}
	}

	// Set status to paused
	if err := s.campaignRepository.StopCampaign(ctx, cID); err != nil {
		return errx.InternalError()
	}

	if s.refreshSocialDemand != nil {
		s.refreshSocialDemand(ctx, orgID)
	}

	// Log campaign stopped
	if s.campaignLogRepo != nil {
		s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: cID,
			EventType:  "stopped",
			Message:    "Campaign stopped by user",
		})
	}

	// Publish realtime event
	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
			BaseEvent: pubsub.BaseEvent{
				EventType: pubsub.EventCampaignPaused,
				UserID:    campaign.UserID,
			},
			OrgID:      modelOrgID(campaign.OrganizationID),
			CampaignID: cID.String(),
			Name:       campaign.Name,
			Status:     "paused",
		})
	}

	// Get and delete all pending tasks
	pendingTasks, err := s.campaignRepository.GetPendingCampaignTasks(ctx, cID)
	if err != nil {
		// Log but don't fail the stop
		return nil
	}

	for _, task := range pendingTasks {
		// Delete from DB (GCP Cloud Tasks will fail gracefully when triggered)
		if s.taskRepo != nil {
			_ = s.taskRepo.DeleteTask(ctx, task.ID)
		}
	}

	return nil
}

func (s *campaignService) GetLogs(ctx context.Context, orgID, campaignID string, limit int, cursor *string) (*models.CampaignLogsResult, *errx.Error) {
	cID, parseErr := uuid.Parse(campaignID)
	if parseErr != nil {
		return nil, errx.ErrUuid
	}

	// Verify the campaign belongs to the selected workspace
	_, err := s.campaignRepository.Get(ctx, orgID, campaignID)
	if err != nil {
		if errors.Is(err, errx.ErrResourceNotFound) {
			return nil, errx.ErrNotFound
		}
		return nil, errx.InternalError()
	}

	result, err := s.campaignLogRepo.GetLogs(ctx, cID, limit, cursor)
	if err != nil {
		return nil, errx.InternalError()
	}

	return result, nil
}

// campaignForOrg loads a campaign and verifies it belongs to the given org.
func (s *campaignService) campaignForOrg(ctx context.Context, orgID uuid.UUID, campaignID string) (*models.Campaign, uuid.UUID, *errx.Error) {
	cID, parseErr := uuid.Parse(campaignID)
	if parseErr != nil {
		return nil, uuid.Nil, errx.ErrUuid
	}
	campaign, err := s.campaignRepository.GetByID(ctx, cID)
	if err != nil {
		if errors.Is(err, errx.ErrResourceNotFound) {
			return nil, uuid.Nil, errx.ErrNotFound
		}
		return nil, uuid.Nil, errx.InternalError()
	}
	if campaign == nil || campaign.OrganizationID == nil || *campaign.OrganizationID != orgID {
		return nil, uuid.Nil, errx.ErrNotFound
	}
	return campaign, cID, nil
}

// ListCampaignSenders returns the campaign's explicit sender pool.
func (s *campaignService) ListCampaignSenders(ctx context.Context, orgID uuid.UUID, campaignID string) ([]models.CampaignSender, *errx.Error) {
	_, cID, xerr := s.campaignForOrg(ctx, orgID, campaignID)
	if xerr != nil {
		return nil, xerr
	}
	senders, err := s.campaignRepository.GetCampaignSenders(ctx, cID)
	if err != nil {
		return nil, errx.InternalError()
	}
	return senders, nil
}

// ReweightSenders changes only rotation weights. The scheduler reads them on its next turn.
func (s *campaignService) ReweightSenders(ctx context.Context, orgID, campaignID uuid.UUID, version time.Time, weights map[uuid.UUID]int) *errx.Error {
	if len(weights) == 0 {
		return errx.New(errx.BadRequest, "at least one weight must change")
	}
	for _, weight := range weights {
		if xerr := validate.CampaignSenderWeight(weight); xerr != nil {
			return xerr
		}
	}
	return s.campaignRepository.ReweightSenders(ctx, orgID, campaignID, version, weights)
}

// ReplaceCampaignSenders atomically replaces the explicit sender pool.
func (s *campaignService) ReplaceCampaignSenders(ctx context.Context, orgID uuid.UUID, campaignID string, in []models.CampaignSenderInput) ([]models.CampaignSender, *errx.Error) {
	campaign, cID, xerr := s.campaignForOrg(ctx, orgID, campaignID)
	if xerr != nil {
		return nil, xerr
	}
	senders, xerr := s.campaignRepository.ReplaceCampaignSenders(ctx, cID, in)
	if xerr == nil && campaign != nil && campaign.Status == "active" {
		s.rescheduleCampaignWakeup(ctx, cID)
	}
	return senders, xerr
}

// VerifyCampaignTrackingDomain resolves the campaign-scoped tracking domain
// against this install's tracking host and flips verified on success. Only a
// verified override is honored at send time, so an unresolved record stays
// "pending" rather than erroring, and the status carries the reason.
func (s *campaignService) VerifyCampaignTrackingDomain(ctx context.Context, orgID uuid.UUID, campaignID string) (*models.TrackingDomainStatus, *errx.Error) {
	campaign, cID, xerr := s.campaignForOrg(ctx, orgID, campaignID)
	if xerr != nil {
		return nil, xerr
	}

	target := config.TrackingHostname()
	res := s.customHosts.Gate(ctx, trackdns.Verify(ctx, campaign.TrackingDomain, target), orgID, campaign.TrackingDomainVerified)

	status := &models.TrackingDomainStatus{
		TrackingDomain:           res.Domain,
		TrackingDomainVerified:   res.Verified,
		CNAMETarget:              target,
		Status:                   res.Code,
		Message:                  res.Reason,
		Observed:                 res.Observed,
		TrackingHostUnresolvable: res.TargetUnresolvable,
	}
	status.TXTName, status.TXTValue = s.customHosts.Record(orgID, res.Domain)
	if res.Verified {
		now := time.Now().UTC()
		status.TrackingDomainVerifiedAt = &now
	}

	if err := s.campaignRepository.SetCampaignTrackingDomainVerified(ctx, cID, status.TrackingDomainVerified, status.TrackingDomainVerifiedAt); err != nil {
		if errors.Is(err, repository.ErrTrackingDomainTaken) {
			return nil, errx.ErrTrackingDomainTaken
		}
		return nil, errx.InternalError()
	}
	return status, nil
}

// modelOrgID renders an optional org UUID for org-scoped realtime events.
func modelOrgID(orgID *uuid.UUID) string {
	if orgID == nil {
		return ""
	}
	return orgID.String()
}

// estimateHorizonDays bounds the finish-date walk; an audience that needs
// longer than this reports no finish date rather than a meaningless one.
const estimateHorizonDays = 2 * 366

// Estimate projects an audience against a sender pool. With the scheduler
// wired it simulates the campaign day by day under the send path's clamps and
// the warmup mail running alongside; without it, it applies only the cap rule
// and the result is the earliest the last send can land.
// estimateRampUp gives the draft the ramp-up the wizard has: what was sent,
// else the saved campaign's, else a new campaign's defaults.
func estimateRampUp(draft, saved *models.Campaign, in *models.CampaignEstimate) *errx.Error {
	draft.WarmupGraduation = true
	draft.RampStart, draft.RampIncrement, draft.RampCeiling = config.CampaignRampStartDefault, config.CampaignRampIncrementDefault, config.CampaignRampCeilingDefault
	if saved != nil {
		draft.WarmupGraduation, draft.RampEnabled = saved.WarmupGraduation, saved.RampEnabled
		draft.RampStart, draft.RampIncrement, draft.RampCeiling = saved.RampStart, saved.RampIncrement, saved.RampCeiling
		// The saved id lets the projection read which days the campaign sent.
		draft.ID, draft.RampLevel, draft.RampLevelDate = saved.ID, saved.RampLevel, saved.RampLevelDate
	}
	if in.WarmupGraduation != nil {
		draft.WarmupGraduation = *in.WarmupGraduation
	}
	if in.RampEnabled != nil {
		draft.RampEnabled = *in.RampEnabled
	}
	edited := false
	for _, f := range []struct {
		v   *int
		dst *int
	}{{in.RampStart, &draft.RampStart}, {in.RampIncrement, &draft.RampIncrement}, {in.RampCeiling, &draft.RampCeiling}} {
		if f.v != nil && *f.v != *f.dst {
			*f.dst, edited = *f.v, true
		}
	}
	if !draft.RampEnabled {
		return nil
	}
	if xerr := validate.CampaignRamp(draft.RampStart, draft.RampIncrement, draft.RampCeiling); xerr != nil {
		return xerr
	}
	// A ramp edited in the wizard is drawn from its first day.
	if edited || saved == nil || !saved.RampEnabled {
		draft.ID, draft.RampLevel, draft.RampLevelDate = uuid.Nil, 0, nil
	}
	return nil
}

func (s *campaignService) Estimate(ctx context.Context, orgID uuid.UUID, in *models.CampaignEstimate) (*models.CampaignEstimateResult, *errx.Error) {
	out := &models.CampaignEstimateResult{}

	if len(in.SegmentIDs) > models.CampaignSegmentsMax {
		return nil, errx.New(errx.BadRequest, fmt.Sprintf("a campaign can link at most %d segments", models.CampaignSegmentsMax))
	}
	seen := map[string]bool{}
	segmentIDs := make([]string, 0, len(in.SegmentIDs))
	for _, raw := range in.SegmentIDs {
		if _, err := uuid.Parse(raw); err != nil {
			return nil, errx.New(errx.BadRequest, "invalid segment id")
		}
		if seen[raw] {
			continue
		}
		seen[raw] = true
		segmentIDs = append(segmentIDs, raw)
	}
	var saved *models.Campaign
	if in.CampaignID != nil && *in.CampaignID != "" {
		c, _, xerr := s.campaignForOrg(ctx, orgID, *in.CampaignID)
		if xerr != nil {
			return nil, xerr
		}
		saved = c
	}
	// Each contact once, whether on several segments or already a lead.
	if (len(segmentIDs) > 0 || saved != nil) && s.segments != nil {
		var savedID *uuid.UUID
		if saved != nil {
			savedID = &saved.ID
		}
		n, xerr := s.segments.CountAudience(ctx, orgID, segmentIDs, savedID)
		if xerr != nil {
			return nil, xerr
		}
		out.Recipients = n
	}

	dailyLimit := config.CampaignLimitDefault
	if saved != nil && saved.DailyLimit > 0 {
		dailyLimit = saved.DailyLimit
	}
	if in.DailyLimit != nil {
		if xerr := validate.CampaignDailyLimit(*in.DailyLimit); xerr != nil {
			return nil, xerr
		}
		dailyLimit = *in.DailyLimit
	}
	if len(in.StepWaits) > models.CampaignEstimateStepsMax {
		return nil, errx.New(errx.BadRequest, fmt.Sprintf("an estimate covers at most %d follow-ups", models.CampaignEstimateStepsMax))
	}
	for _, w := range in.StepWaits {
		if w < 0 || w > 365 {
			return nil, errx.New(errx.BadRequest, "step_waits must be between 0 and 365 days")
		}
	}
	// Unsent times fall back to the saved campaign's usable window, then to a new campaign's.
	startTime, endTime := "08:00", "18:00"
	if saved != nil {
		if s, e := models.ClockMinutes(saved.StartTime, -1), models.ClockMinutes(saved.EndTime, -1); s >= 0 && e > s {
			startTime, endTime = saved.StartTime, saved.EndTime
		}
	}
	timesSent := false
	if in.StartTime != nil && *in.StartTime != "" {
		startTime, timesSent = *in.StartTime, true
	}
	if in.EndTime != nil && *in.EndTime != "" {
		endTime, timesSent = *in.EndTime, true
	}
	startMin, endMin := models.ClockMinutes(startTime, -1), models.ClockMinutes(endTime, -1)
	if startMin < 0 || endMin < 0 {
		return nil, errx.New(errx.BadRequest, "start_time and end_time must be HH:MM")
	}
	if endMin <= startMin {
		return nil, errx.New(errx.BadRequest, "end_time must be after start_time")
	}

	// Same pool as the scheduler: hand-picked senders, else tags, else every active mailbox.
	scope := repository.NewAccountScope(&orgID)
	var accounts []models.Email
	var xerr *errx.Error
	switch {
	case saved != nil && repository.ExplicitSenderPool(saved):
		pool, perr := repository.ResolveCampaignSenderPool(ctx, s.emailRepo, saved)
		accounts, xerr = pool.Accounts, perr
	case len(in.EmailTagIDs) > 0:
		accounts, xerr = s.emailRepo.GetByTags(ctx, scope, in.EmailTagIDs)
	default:
		accounts, xerr = s.emailRepo.GetAllActiveInScope(ctx, scope)
	}
	if xerr != nil {
		return nil, xerr
	}
	out.Mailboxes = len(accounts)
	out.Steps = 1 + len(in.StepWaits)
	out.TotalSends = out.Recipients * out.Steps
	out.Timeline, out.Senders = []models.CampaignEstimateDay{}, []models.CampaignEstimateSender{}

	days := bitmask.DefaultDays()
	if saved != nil && saved.Days != 0 {
		days = saved.Days
	}
	if in.Days != nil && *in.Days != 0 {
		days = *in.Days
	}
	// No timezone, or an empty one, means the campaign will follow the workspace.
	zone := s.campaignRepository.WorkspaceTimezone(ctx, orgID)
	if saved != nil && in.Timezone == nil && saved.Timezone != "" {
		zone = saved.Timezone
	}
	if in.Timezone != nil && *in.Timezone != "" && tz.Valid(*in.Timezone) {
		zone = *in.Timezone
	}
	draft := &models.Campaign{OrganizationID: &orgID, DailyLimit: dailyLimit, Days: days, Timezone: zone, StartDate: in.StartDate, StartTime: startTime, EndTime: endTime}
	draft.Priority, draft.AllocationMode = "normal", "smart"
	var savedID uuid.UUID
	if saved != nil {
		savedID = saved.ID
		draft.Priority, draft.AllocationMode = saved.Priority, saved.AllocationMode
		draft.AllocationWeight, draft.ReservedSlots = saved.AllocationWeight, saved.ReservedSlots
	}
	if xerr := in.AllocationPatch.Apply(draft); xerr != nil {
		return nil, xerr
	}
	if xerr := estimateRampUp(draft, saved, in); xerr != nil {
		return nil, xerr
	}
	// A saved campaign's own per-day windows stand unless a window is sent.
	if saved != nil && !timesSent && !saved.ScheduleWindows.IsEmpty() {
		draft.ScheduleWindows = saved.ScheduleWindows
	}

	// The pool's day under the same clamps the scheduler applies (the
	// graduation ceiling, the workspace's risk band, a warmup health hold,
	// domain authentication, cold rotation), so the wizard promises what the
	// send path will honour rather than the caps added up.
	if planner, ok := s.planner(); ok {
		capacity, err := planner.PoolCapacityToday(ctx, &models.Campaign{
			ID: draft.ID, OrganizationID: &orgID, DailyLimit: dailyLimit, WarmupGraduation: draft.WarmupGraduation,
			RampEnabled: draft.RampEnabled, RampStart: draft.RampStart, RampIncrement: draft.RampIncrement,
			RampCeiling: draft.RampCeiling, RampLevel: draft.RampLevel, RampLevelDate: draft.RampLevelDate,
		}, accounts)
		if err != nil {
			errs.CaptureException(err)
			return nil, errx.InternalError()
		}
		projected, err := planner.ProjectCampaign(ctx, scheduler.CampaignProjectionInput{
			Campaign: draft, SavedID: savedID, Accounts: accounts, Recipients: out.Recipients, StepWaits: in.StepWaits,
			OrgDailyLimit: s.orgDailyLimit(ctx, orgID),
		})
		if err != nil {
			errs.CaptureException(err)
			return nil, errx.InternalError()
		}
		projected.DailyCapacity, projected.RemainingToday = capacity.Capacity, capacity.Remaining
		return projected, nil
	}

	for _, acct := range accounts {
		lim := max(0, min(acct.CampaignLimit, dailyLimit))
		out.DailyCapacity += lim
		sent, err := s.taskRepo.CountCampaignEmailsSentToday(ctx, acct.ID)
		if err != nil {
			// A counter blip must not blank the whole estimate, but it must
			// not flatter it either: a mailbox whose sends today are unknown
			// contributes nothing to today and only counts from tomorrow.
			continue
		}
		out.RemainingToday += max(0, lim-sent)
	}
	if limit := s.orgDailyLimit(ctx, orgID); limit >= 0 {
		out.DailyCapacity = min(out.DailyCapacity, limit)
		if s.campaignProgressRepo != nil {
			if sent, err := s.campaignProgressRepo.CountEmailsSentTodayByOrganization(ctx, orgID); err == nil {
				out.RemainingToday = min(out.RemainingToday, max(0, limit-sent))
			}
		}
	}
	if out.Recipients == 0 || out.DailyCapacity == 0 {
		return out, nil
	}

	// Without the scheduler, walk calendar days spending each sending day's
	// capacity until the audience is covered. Today only has what the pool
	// has not already sent.
	loc := time.UTC
	if l, err := time.LoadLocation(zone); err == nil {
		loc = l
	}
	now := time.Now().In(loc)
	start := now
	if in.StartDate != nil && in.StartDate.After(now) {
		start = in.StartDate.In(loc)
	}
	startDay := time.Date(start.Year(), start.Month(), start.Day(), 0, 0, 0, 0, loc)
	startsToday := startDay.Equal(time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, loc))
	remaining := out.TotalSends
	sendingDays := 0
	for i := 0; i < estimateHorizonDays; i++ {
		d := startDay.AddDate(0, 0, i)
		// Mask bit 0 is Monday; time.Weekday starts at Sunday.
		if days&(1<<((int(d.Weekday())+6)%7)) == 0 {
			continue
		}
		capacity := out.DailyCapacity
		if i == 0 && startsToday {
			capacity = out.RemainingToday
		}
		if capacity <= 0 {
			continue
		}
		sendingDays++
		remaining -= capacity
		if remaining <= 0 {
			finish := d
			out.SendingDays = &sendingDays
			out.EstimatedFinishAt = &finish
			break
		}
	}
	return out, nil
}

// PauseLead parks one lead's flow. The campaign must be the organization's and
// the contact must already be a lead of it, so a pause can never be used to
// probe another workspace's ids.
func (s *campaignService) PauseLead(ctx context.Context, orgID, campaignID, contactID uuid.UUID, until *time.Time, reason string) (*models.LeadHold, *errx.Error) {
	return s.pauseLead(ctx, orgID, campaignID, contactID, until, reason, false)
}

// PauseLeadIfUnheld is PauseLead that leaves a live hold in place and refuses.
func (s *campaignService) PauseLeadIfUnheld(ctx context.Context, orgID, campaignID, contactID uuid.UUID, until *time.Time, reason string) (*models.LeadHold, *errx.Error) {
	return s.pauseLead(ctx, orgID, campaignID, contactID, until, reason, true)
}

func (s *campaignService) pauseLead(ctx context.Context, orgID, campaignID, contactID uuid.UUID, until *time.Time, reason string, onlyIfUnheld bool) (*models.LeadHold, *errx.Error) {
	if s.campaignProgressRepo == nil {
		return nil, errx.InternalError()
	}
	if xerr := s.ownedCampaign(ctx, orgID, campaignID); xerr != nil {
		return nil, xerr
	}
	if xerr := validLeadHoldUntil(until); xerr != nil {
		return nil, xerr
	}
	reason = models.ClampLine(reason, leadHoldReasonMaxLen)
	if onlyIfUnheld {
		hold, err := s.campaignProgressRepo.HoldLeadIfUnheld(ctx, campaignID, contactID, until, reason)
		switch {
		case errors.Is(err, repository.ErrLeadNotInCampaign):
			return nil, errx.New(errx.NotFound, "contact is not a lead of this campaign")
		case errors.Is(err, repository.ErrLeadAlreadyHeld):
			return nil, errx.NewWithIdentifier(errx.Conflict, "lead_already_held",
				"this lead is already held in this campaign; review that hold before changing it")
		case err != nil:
			return nil, errx.InternalError()
		}
		return hold, nil
	}
	hold, err := s.campaignProgressRepo.HoldLead(ctx, campaignID, contactID,
		until, reason, models.LeadHoldSourceManual)
	if err != nil {
		return nil, errx.InternalError()
	}
	if hold == nil {
		// A manual pause is never refused by the guard, so no row means the
		// contact is not a lead of this campaign.
		return nil, errx.New(errx.NotFound, "contact is not a lead of this campaign")
	}
	return hold, nil
}

// validLeadHoldUntil refuses an end that has passed or lies beyond the longest hold.
func validLeadHoldUntil(until *time.Time) *errx.Error {
	if until == nil {
		return nil
	}
	now := time.Now()
	if !until.After(now) {
		return errx.New(errx.BadRequest, "until must be in the future")
	}
	if until.After(now.AddDate(0, 0, leadHoldMaxDays)) {
		return errx.New(errx.BadRequest, "until must be within a year; remove the lead from the campaign instead")
	}
	return nil
}

// PauseLeadIfHoldIs is PauseLead guarded by the effective hold the caller reviewed.
func (s *campaignService) PauseLeadIfHoldIs(ctx context.Context, orgID, campaignID, contactID uuid.UUID, expected *models.LeadHold, until *time.Time, reason string) (*models.LeadHold, *errx.Error) {
	if expected == nil {
		return s.pauseLead(ctx, orgID, campaignID, contactID, until, reason, true)
	}
	if s.campaignProgressRepo == nil {
		return nil, errx.InternalError()
	}
	if xerr := s.ownedCampaign(ctx, orgID, campaignID); xerr != nil {
		return nil, xerr
	}
	if xerr := validLeadHoldUntil(until); xerr != nil {
		return nil, xerr
	}
	if !ordinaryLeadHoldSource(expected.Source) {
		return nil, leadHoldNotResumable()
	}
	hold, err := s.campaignProgressRepo.ReplaceLeadHoldIfHeld(ctx, campaignID, contactID, *expected,
		until, models.ClampLine(reason, leadHoldReasonMaxLen))
	if err != nil {
		return nil, leadHoldGuardError(err)
	}
	return hold, nil
}

// ResumeLeadIfHoldIs is ResumeLeadIfHeld, or with nil expected a read that refuses a lead held since review.
func (s *campaignService) ResumeLeadIfHoldIs(ctx context.Context, orgID, campaignID, contactID uuid.UUID, expected *models.LeadHold) (bool, *errx.Error) {
	if expected != nil {
		if !ordinaryLeadHoldSource(expected.Source) {
			if xerr := s.ownedCampaign(ctx, orgID, campaignID); xerr != nil {
				return false, xerr
			}
			return false, leadHoldNotResumable()
		}
		return s.ResumeLeadIfHeld(ctx, orgID, campaignID, contactID, *expected)
	}
	// Nothing to lift and nothing written, so a read decides it.
	hold, xerr := s.readLeadHold(ctx, orgID, campaignID, contactID, true)
	if xerr != nil {
		return false, xerr
	}
	if hold == nil {
		return false, nil
	}
	if !ordinaryLeadHoldSource(hold.Source) {
		return false, leadHoldNotResumable()
	}
	return false, leadHoldGuardError(repository.ErrLeadHoldChanged)
}

// GetEffectiveLeadHolds reads the hold routing enforces on many leads of one campaign at once.
func (s *campaignService) GetEffectiveLeadHolds(ctx context.Context, orgID, campaignID uuid.UUID, contactIDs []uuid.UUID) (map[uuid.UUID]*models.LeadHold, *errx.Error) {
	if s.campaignProgressRepo == nil {
		return nil, errx.InternalError()
	}
	if xerr := s.ownedCampaign(ctx, orgID, campaignID); xerr != nil {
		return nil, xerr
	}
	holds, err := s.campaignProgressRepo.GetEffectiveLeadHolds(ctx, campaignID, contactIDs)
	if err != nil {
		return nil, errx.InternalError()
	}
	return holds, nil
}

// ordinaryLeadHoldSource is a hold the slot carries; review and a pending send outcome settle on their own.
func ordinaryLeadHoldSource(source string) bool {
	return source != models.LeadHoldSourceReview && source != leadHoldSourceSendRecovery
}

// leadHoldSourceSendRecovery is the effective source of a lead waiting for a send outcome.
const leadHoldSourceSendRecovery = "send_recovery"

func leadHoldNotResumable() *errx.Error {
	return errx.NewWithIdentifier(errx.Conflict, "lead_hold_not_resumable",
		"this lead is waiting for review or for a send to be confirmed; it continues once that is settled")
}

// leadHoldGuardError answers a refused guarded hold write.
func leadHoldGuardError(err error) *errx.Error {
	switch {
	case errors.Is(err, repository.ErrLeadNotInCampaign):
		return errx.New(errx.NotFound, "contact is not a lead of this campaign")
	case errors.Is(err, repository.ErrLeadHoldNotResumable):
		return leadHoldNotResumable()
	case errors.Is(err, repository.ErrLeadHoldChanged):
		return errx.NewWithIdentifier(errx.Conflict, "lead_hold_changed",
			"this lead's hold changed since it was read; review the current hold before changing it")
	}
	return errx.InternalError()
}

// ResumeLead lifts the hold and, only when there was one to lift, pulls the
// campaign's wakeup forward so the lead does not sit until the chain's next
// parked slot. Waking unconditionally would restart a campaign that had
// legitimately finished, for a call that changed nothing.
func (s *campaignService) ResumeLead(ctx context.Context, orgID, campaignID, contactID uuid.UUID) *errx.Error {
	if s.campaignProgressRepo == nil {
		return errx.InternalError()
	}
	if xerr := s.ownedCampaign(ctx, orgID, campaignID); xerr != nil {
		return xerr
	}
	lifted, err := s.campaignProgressRepo.ResumeLead(ctx, campaignID, contactID)
	if errors.Is(err, repository.ErrLeadNotInCampaign) {
		return errx.New(errx.NotFound, "contact is not a lead of this campaign")
	}
	if err != nil {
		return errx.InternalError()
	}
	// Resuming a lead that was not held is a success that changed nothing: the
	// caller asked for "not held" and that is the state either way.
	if lifted {
		s.WakeCampaigns(ctx, orgID, []string{campaignID.String()})
	}
	return nil
}

// ResumeLeadIfHeld is ResumeLead guarded by the hold the caller reviewed; it wakes only on a lift.
func (s *campaignService) ResumeLeadIfHeld(ctx context.Context, orgID, campaignID, contactID uuid.UUID, expected models.LeadHold) (bool, *errx.Error) {
	if s.campaignProgressRepo == nil {
		return false, errx.InternalError()
	}
	if xerr := s.ownedCampaign(ctx, orgID, campaignID); xerr != nil {
		return false, xerr
	}
	lifted, err := s.campaignProgressRepo.ResumeLeadIfHeld(ctx, campaignID, contactID, expected)
	if err != nil {
		return false, leadHoldGuardError(err)
	}
	if lifted {
		s.WakeCampaigns(ctx, orgID, []string{campaignID.String()})
	}
	return lifted, nil
}

// GetEffectiveLeadHold reads the hold routing enforces on one lead.
func (s *campaignService) GetEffectiveLeadHold(ctx context.Context, orgID, campaignID, contactID uuid.UUID) (*models.LeadHold, *errx.Error) {
	return s.readLeadHold(ctx, orgID, campaignID, contactID, true)
}

// GetLeadHold reads the live hold on one lead.
func (s *campaignService) GetLeadHold(ctx context.Context, orgID, campaignID, contactID uuid.UUID) (*models.LeadHold, *errx.Error) {
	return s.readLeadHold(ctx, orgID, campaignID, contactID, false)
}

func (s *campaignService) readLeadHold(ctx context.Context, orgID, campaignID, contactID uuid.UUID, effective bool) (*models.LeadHold, *errx.Error) {
	if s.campaignProgressRepo == nil {
		return nil, errx.InternalError()
	}
	if xerr := s.ownedCampaign(ctx, orgID, campaignID); xerr != nil {
		return nil, xerr
	}
	read := s.campaignProgressRepo.GetLeadHold
	if effective {
		read = s.campaignProgressRepo.GetEffectiveLeadHold
	}
	hold, err := read(ctx, campaignID, contactID)
	if errors.Is(err, repository.ErrLeadNotInCampaign) {
		return nil, errx.New(errx.NotFound, "contact is not a lead of this campaign")
	}
	if err != nil {
		return nil, errx.InternalError()
	}
	return hold, nil
}

// ownedCampaign refuses a campaign that is not this organization's, through the
// same load-and-check every other campaign endpoint uses, so a repository
// failure reads as a failure rather than as "the campaign does not exist".
func (s *campaignService) ownedCampaign(ctx context.Context, orgID, campaignID uuid.UUID) *errx.Error {
	_, _, xerr := s.campaignForOrg(ctx, orgID, campaignID.String())
	return xerr
}

// planner is the scheduler's send-plan face, when the wired scheduler has one.
func (s *campaignService) planner() (scheduler.CampaignSendPlanner, bool) {
	p, ok := s.scheduler.(scheduler.CampaignSendPlanner)
	return p, ok && p != nil
}

// orgDailyLimit is the workspace's plan-level daily campaign limit, negative
// when unlimited or unknown. A gate that cannot be read clamps nothing here;
// the send path asks again for itself.
func (s *campaignService) orgDailyLimit(ctx context.Context, orgID uuid.UUID) int {
	if s.featureGate == nil {
		return -1
	}
	limit, xerr := s.featureGate.GetDailyEmailLimit(ctx, orgID)
	if xerr != nil {
		return -1
	}
	return limit
}

// sendPlanStageTimings is the read path's elapsed time split into the stages a
// timeout can hide in: lookup (campaign load, snapshot read, connection/pool
// acquisition) and the expensive planner walk.
type sendPlanStageTimings struct {
	lookup  time.Duration
	planner time.Duration
	total   time.Duration
}

// safeDetail renders the stage timings as a one-line diagnostic carrying no
// secret, credential, or underlying error text, safe to log against a request id.
func (t sendPlanStageTimings) safeDetail(timeout bool) string {
	return fmt.Sprintf("send plan failed (timeout=%t): lookup=%dms planner=%dms total=%dms",
		timeout, t.lookup.Milliseconds(), t.planner.Milliseconds(), t.total.Milliseconds())
}

// LaunchPlan simulates today's email capacity on a copy, keeping the live snapshot untouched.
func (s *campaignService) LaunchPlan(ctx context.Context, orgID uuid.UUID, campaignID string) (*models.CampaignSendPlan, *errx.Error) {
	campaign, _, xerr := s.campaignForOrg(ctx, orgID, campaignID)
	if xerr != nil {
		return nil, xerr
	}
	planner, ok := s.scheduler.(interface {
		PlanLaunchDay(context.Context, models.Campaign, int) (*models.CampaignSendPlan, error)
	})
	if !ok {
		return nil, errx.New(errx.Internal, "send planning is not available")
	}
	plan, err := planner.PlanLaunchDay(ctx, *campaign, s.orgDailyLimit(ctx, orgID))
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	return plan, nil
}

// SendPlan returns today's send plan for a campaign, serving the background
// snapshot when one exists and computing a bounded cold fallback otherwise.
func (s *campaignService) SendPlan(ctx context.Context, orgID uuid.UUID, campaignID string) (*models.CampaignSendPlan, *errx.Error) {
	start := time.Now()
	campaign, xerr := s.Get(ctx, orgID.String(), campaignID)
	if xerr != nil {
		return nil, xerr
	}
	if _, ok := s.planner(); !ok {
		return nil, errx.New(errx.Internal, "send planning is not available")
	}
	// Keyed on the campaign's own version, so an edit or a start/stop is
	// answered fresh while two viewers of an unchanged campaign share a read.
	key := planVersionKey(campaign)

	// Fast path: serve the background snapshot. The planner walk (lead supply,
	// per-mailbox history) is what makes a huge campaign slow, and it runs in
	// the snapshotter loop, not here, so a read is a single row fetch whatever
	// the campaign's size. A snapshot the campaign has outrun (an edit, or a new
	// budget day) is still served, marked stale, while a fresh walk runs in the
	// background: a read is always fast and never recomputes a 70k-lead plan
	// inline.
	if s.planSnapshotRepo != nil {
		if snap, err := s.planSnapshotRepo.Get(ctx, orgID, campaign.ID); err == nil && snap != nil && snap.Plan != nil {
			plan := snap.Plan
			// Also stale when the snapshot has aged past the freshness window:
			// the version key alone never changes on intra-day drift, so a
			// stalled snapshotter would otherwise serve old figures as fresh.
			now := time.Now()
			plan.Stale = snap.VersionKey != key || snap.Day != planBudgetDay(now) ||
				now.Sub(snap.ComputedAt) > s.sendPlanMaxAge()
			if plan.Stale {
				s.refreshPlanAsync(campaign, orgID, key)
			}
			if snap.Day == planBudgetDay(now) {
				s.overlayLiveSends(ctx, plan)
			}
			return plan, nil
		} else if err != nil {
			// A snapshot read that failed is logged and falls through to a
			// bounded compute rather than failing the request.
			log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Msg("send plan: snapshot read failed; computing inline")
		}
	}

	// Cold: no snapshot yet (a brand-new campaign, or the snapshotter has not
	// reached it). Compute once, shared across concurrent viewers, and persist
	// so the next read is a snapshot hit. A never-snapshotted campaign's lead
	// supply is the small case; the bounded single-flight is the backstop.
	walk := func(walkCtx context.Context) (*models.CampaignSendPlan, error) {
		return s.computeAndStore(walkCtx, campaign, orgID, key)
	}
	var (
		plan *models.CampaignSendPlan
		err  error
	)
	// Pre-walk work (campaign load, snapshot read, connection acquisition) is the
	// lookup stage; the planner walk below is the expensive stage a read times out in.
	timings := sendPlanStageTimings{lookup: time.Since(start)}
	walkStart := time.Now()
	if s.planCache != nil {
		plan, err = s.planCache.getOrCompute(ctx, key, walk)
	} else {
		plan, err = walk(ctx)
	}
	timings.planner = time.Since(walkStart)
	timings.total = time.Since(start)
	if err != nil {
		// Retain safe timing diagnostics for a planner failure or deadline: the
		// caller still gets the generic sentence and request id, the stage timings
		// are logged server-side against that id (errx.Internal blanks the detail
		// in the response but logs it), never the underlying error text.
		timeout := errors.Is(err, context.DeadlineExceeded)
		log.Warn().
			Err(err).
			Str("campaign_id", campaign.ID.String()).
			Dur("lookup", timings.lookup).
			Dur("planner", timings.planner).
			Dur("total", timings.total).
			Bool("timeout", timeout).
			Msg("send plan: compute failed; retaining timing diagnostics")
		errs.CaptureException(err)
		return nil, errx.New(errx.Internal, timings.safeDetail(timeout))
	}
	return plan, nil
}

// overlayLiveSends moves a stored plan's sent counts up to the sends made
// since it was walked, taking each from what was still to go, so the numbers
// track every send while the walk itself runs on its own interval.
func (s *campaignService) overlayLiveSends(ctx context.Context, plan *models.CampaignSendPlan) {
	if s.taskRepo == nil {
		return
	}
	live, err := s.taskRepo.CountCampaignSendsTodayBySender(ctx, plan.CampaignID)
	if err != nil {
		return
	}
	total := 0
	for i := range plan.Mailboxes {
		mp := &plan.Mailboxes[i]
		if d := live[mp.ID] - mp.SentToday; d > 0 {
			mp.SentToday += d
			mp.ExpectedRemaining = max(0, mp.ExpectedRemaining-d)
		}
	}
	for _, n := range live {
		total += n
	}
	if d := total - plan.SentToday; d > 0 {
		plan.SentToday = total
		plan.ExpectedRemaining = max(0, plan.ExpectedRemaining-d)
		plan.Projected = max(plan.Projected, plan.SentToday+plan.ExpectedRemaining)
	}
}

// forgetCapacity drops the workspace's cached capacity after a change to
// which campaigns run or how they are clamped.
func (s *campaignService) forgetCapacity(orgID string) {
	if s.capacityCache != nil {
		s.capacityCache.forget(orgID)
	}
}

func (s *campaignService) WorkspaceCapacity(ctx context.Context, orgID uuid.UUID) (*models.WorkspaceSendCapacity, *errx.Error) {
	planner, ok := s.planner()
	if !ok {
		return nil, errx.New(errx.Internal, "send planning is not available")
	}
	var gen uint64
	if s.capacityCache != nil {
		if out, ok := s.capacityCache.get(orgID.String()); ok {
			return out, nil
		}
		gen = s.capacityCache.generation(orgID.String())
	}
	accounts, xerr := s.emailRepo.GetAllActiveInScope(ctx, repository.NewAccountScope(&orgID))
	if xerr != nil {
		return nil, xerr
	}
	out, err := planner.WorkspaceCapacityToday(ctx, orgID, accounts)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	if limit := s.orgDailyLimit(ctx, orgID); limit >= 0 && s.campaignProgressRepo != nil {
		// The plan's daily allowance caps the workspace as a whole.
		if sent, err := s.campaignProgressRepo.CountEmailsSentTodayByOrganization(ctx, orgID); err == nil {
			out.Capacity = min(out.Capacity, limit)
			out.Remaining = min(out.Remaining, max(0, limit-sent))
		}
	}
	if s.capacityCache != nil {
		s.capacityCache.putAt(orgID.String(), out, gen)
	}
	return out, nil
}

func (s *campaignService) LeadTimezones(ctx context.Context, orgID uuid.UUID, campaignID string) (*models.CampaignLeadTimezones, *errx.Error) {
	campaign, xerr := s.Get(ctx, orgID.String(), campaignID)
	if xerr != nil {
		return nil, xerr
	}
	out, err := s.campaignRepository.LeadTimezones(ctx, orgID, campaign.ID)
	if err != nil {
		log.Error().Err(err).Str("campaign_id", campaign.ID.String()).Msg("campaign lead timezones")
		return nil, errx.InternalError()
	}
	out.TimezoneMode = campaign.TimezoneMode
	out.Timezone = campaign.ClockTimezone()
	return out, nil
}

// maxActiveCampaigns is the organization's effective active-campaign limit, the hard cap when none resolves.
func (s *campaignService) maxActiveCampaigns(ctx context.Context, orgID uuid.UUID) (int, *errx.Error) {
	if s.limits == nil {
		return config.HardCapCampaignsActive, nil
	}
	limits, xerr := s.limits.GetEffectiveLimits(ctx, orgID)
	if xerr != nil {
		return 0, xerr
	}
	if limits == nil || limits.MaxActiveCampaigns == nil {
		return config.HardCapCampaignsActive, nil
	}
	return *limits.MaxActiveCampaigns, nil
}

func (s *campaignService) ChangeExternalReplies(ctx context.Context, change models.ExternalReplyChange) (int, *errx.Error) {
	if s.campaignProgressRepo == nil {
		return 0, errx.InternalError()
	}
	if change.UndoID == nil {
		switch change.Input.Source {
		case "email", "phone", "sms", "linkedin", "whatsapp", "in_person", "other":
		default:
			return 0, errx.New(errx.BadRequest, "Choose how the lead replied.")
		}
		switch change.Input.StopScope {
		case "campaign", "none":
		case "all_active":
			if change.Restricted {
				return 0, errx.ErrForbidden
			}
		default:
			return 0, errx.New(errx.BadRequest, "Choose where to stop follow-ups.")
		}
		change.Input.Note = strings.TrimSpace(change.Input.Note)
		if utf8.RuneCountInString(change.Input.Note) > 500 {
			return 0, errx.New(errx.BadRequest, "Keep the note to 500 characters.")
		}
	}
	changed, wake, err := s.campaignProgressRepo.ChangeExternalReplies(ctx, change)
	if errors.Is(err, repository.ErrLeadNotInCampaign) {
		return 0, errx.ErrNotFound
	}
	if errors.Is(err, repository.ErrExternalReplyScope) {
		return 0, errx.ErrForbidden
	}
	if err != nil {
		errs.CaptureException(err)
		return 0, errx.InternalError()
	}
	if len(wake) > 0 {
		s.WakeCampaigns(ctx, change.OrganizationID, wake)
	}
	return changed, nil
}
