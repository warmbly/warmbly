package analytics

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/app/behavior"
	"github.com/warmbly/warmbly/internal/app/warmupramp"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// statusReads are the per-mailbox signals a status needs beyond the mailbox
// row, read for a whole page in a fixed number of queries. Every read is
// best-effort, as it was per mailbox: a failed one leaves its map nil, which
// each consumer treats as no signal.
type statusReads struct {
	now                  time.Time
	diversity            map[uuid.UUID]repository.WarmupPartnerDiversity
	cloud                map[uuid.UUID]*models.WarmupHealthInfo
	ramp                 *rampReads
	failures             map[uuid.UUID]*models.WarmupSendFailure
	nextWarmup           map[uuid.UUID]time.Time
	coldRamp             map[uuid.UUID]repository.ColdRampState
	lifecycles           map[uuid.UUID]models.SendLifecycleState
	sendHolds            map[uuid.UUID]repository.SendRecoveryHold
	sendHoldsUnavailable bool
	sendPauses           map[uuid.UUID]models.SendPauseInfo
	campaignSends        map[uuid.UUID]int
	warmupPlans          map[uuid.UUID]*models.DailyPlan
}

// campaignLoadFor is the load an Automatic mailbox's warmup yields to, the same
// one warmupramp.CampaignLoad gives the scheduler.
func (r *statusReads) campaignLoadFor(email *models.Email, inCampaign bool) warmupramp.Load {
	if !inCampaign || !email.WarmupAuto() {
		return warmupramp.Load{}
	}
	return warmupramp.Load{CampaignPerDay: r.campaignSends[email.ID], Slots: warmupramp.SlotsFor(email, r.warmupPlans[email.ID])}
}

// loadStatusReads reads the signals for emails, asking each query only for the
// mailboxes that would have issued it on their own.
func (s *analyticsService) loadStatusReads(ctx context.Context, emails []models.Email, participants map[uuid.UUID]*models.WarmupParticipantHealth) *statusReads {
	reads := &statusReads{now: time.Now()}
	ids := make([]uuid.UUID, len(emails))
	for i := range emails {
		ids[i] = emails[i].ID
	}
	if reader, ok := s.emailRepo.(interface {
		GetSendRecoveryHolds(context.Context, []uuid.UUID) (map[uuid.UUID]repository.SendRecoveryHold, error)
	}); ok {
		if holds, err := reader.GetSendRecoveryHolds(ctx, ids); err == nil {
			reads.sendHolds = holds
		} else {
			reads.sendHoldsUnavailable = true
		}
	}
	if reader, ok := s.emailRepo.(interface {
		GetSendPauses(context.Context, []uuid.UUID) (map[uuid.UUID]models.SendPauseInfo, error)
	}); ok {
		if pauses, err := reader.GetSendPauses(ctx, ids); err == nil {
			reads.sendPauses = pauses
		}
	}
	if s.lifecycleRepo != nil {
		if m, err := s.lifecycleRepo.GetSendLifecycles(ctx, ids); err == nil {
			reads.lifecycles = m
		}
	}
	if s.warmupRepo == nil {
		return reads
	}

	var pooled, unpooled, warming, failing, coldRamp, auto []uuid.UUID
	var autoEmails []models.Email
	for i := range emails {
		e := &emails[i]
		if participants[e.ID] != nil {
			pooled = append(pooled, e.ID)
		} else {
			unpooled = append(unpooled, e.ID)
		}
		if e.Warmup == nil {
			continue
		}
		if e.IsWarmingActive() {
			warming = append(warming, e.ID)
			if e.WarmupAuto() {
				auto = append(auto, e.ID)
				autoEmails = append(autoEmails, *e)
			}
			if e.TestSendingAllowed() {
				failing = append(failing, e.ID)
			}
		}
		if e.CampaignLimit > 0 {
			coldRamp = append(coldRamp, e.ID)
		}
	}

	if len(pooled) > 0 {
		if m, err := s.warmupRepo.GetPartnerDiversityForAccounts(ctx, pooled, reads.now.Add(-warmupDiversityWindow)); err == nil {
			reads.diversity = m
		}
	}
	if len(unpooled) > 0 {
		if m, err := s.warmupRepo.GetCloudStandings(ctx, unpooled); err == nil {
			reads.cloud = m
		}
	}
	reads.ramp = s.loadRampReads(ctx, warming, reads.now)
	if s.campaignRepo != nil && len(auto) > 0 {
		if m, err := s.campaignRepo.CampaignSendLoadForAccounts(ctx, auto, warmupramp.CampaignLoadLookbackDays); err == nil {
			reads.campaignSends = m
		}
	}
	reads.warmupPlans = s.warmupPlans(ctx, autoEmails, reads.now)
	if reader, ok := s.warmupRepo.(interface {
		NextWarmupSends(context.Context, []uuid.UUID) (map[uuid.UUID]time.Time, error)
	}); ok && len(warming) > 0 {
		if m, err := reader.NextWarmupSends(ctx, warming); err == nil {
			reads.nextWarmup = m
		}
	}
	if len(failing) > 0 {
		if m, err := s.warmupRepo.LastWarmupSendFailures(ctx, failing, reads.now.Add(-24*time.Hour)); err == nil {
			reads.failures = m
		}
	}
	if len(coldRamp) > 0 {
		if m, err := s.warmupRepo.ColdRampStateForAccounts(ctx, coldRamp, reads.now.Add(-warmupramp.LookbackWindow)); err == nil {
			reads.coldRamp = m
		}
	}
	return reads
}

// rampReads answers warmupramp.Resolve from a page's prefetch, and asks the
// repository for anything the prefetch did not cover.
type rampReads struct {
	fallback        warmupramp.Reader
	placementsSince time.Time
	placements      map[uuid.UUID][]time.Time
	sentSince       time.Time
	sent            map[uuid.UUID]int
}

func (s *analyticsService) loadRampReads(ctx context.Context, warming []uuid.UUID, now time.Time) *rampReads {
	r := &rampReads{
		fallback:        s.warmupRepo,
		placementsSince: now.Add(-warmupramp.LookbackWindow),
		sentSince:       now.Add(-warmupramp.SoftSignalWindow),
	}
	if len(warming) == 0 {
		return r
	}
	placements, err := s.warmupRepo.SpamPlacementsSinceForAccounts(ctx, warming, r.placementsSince)
	if err != nil {
		return r
	}
	r.placements = placements
	// Resolve reads sends only for a mailbox with a placement inside the soft window.
	var recent []uuid.UUID
	for id, at := range placements {
		for _, p := range at {
			if !p.Before(r.sentSince) {
				recent = append(recent, id)
				break
			}
		}
	}
	if len(recent) > 0 {
		if sent, err := s.warmupRepo.SumWarmupSentSinceForAccounts(ctx, recent, r.sentSince); err == nil {
			r.sent = sent
		}
	}
	return r
}

func (r *rampReads) SpamPlacementsSince(ctx context.Context, accountID uuid.UUID, since time.Time) ([]time.Time, error) {
	if at, ok := r.placements[accountID]; ok && since.Equal(r.placementsSince) {
		return at, nil
	}
	return r.fallback.SpamPlacementsSince(ctx, accountID, since)
}

func (r *rampReads) SumWarmupSentSince(ctx context.Context, accountID uuid.UUID, since time.Time) (int, error) {
	if n, ok := r.sent[accountID]; ok && since.Equal(r.sentSince) {
		return n, nil
	}
	return r.fallback.SumWarmupSentSince(ctx, accountID, since)
}

// warmupPlans rolls today's sending plan for each mailbox on one, the plan the
// scheduler's slot count reads. Rolled from the profile, so nothing is written.
func (s *analyticsService) warmupPlans(ctx context.Context, emails []models.Email, now time.Time) map[uuid.UUID]*models.DailyPlan {
	if s.behaviorSvc == nil || len(emails) == 0 {
		return nil
	}
	plans := make(map[uuid.UUID]*models.DailyPlan, len(emails))
	for id, r := range s.behaviorSvc.ResolveMany(ctx, emails) {
		if !r.Enabled {
			continue
		}
		days := 0
		for i := range emails {
			if emails[i].ID == id {
				days = emails[i].WarmupDays
				break
			}
		}
		plan := behavior.NewStandalone(r.Behavior, r.Loc).ForWarmup(days).PlanOn(behavior.PlanDateFor(now, r.Loc))
		plans[id] = &plan
	}
	return plans
}

// WireBehavior attaches the sending plans the Automatic warmup slot count reads.
func (s *analyticsService) WireBehavior(svc behavior.Service) {
	s.behaviorSvc = svc
}

// BehaviorAware is the optional capability the caller uses to attach it.
type BehaviorAware interface {
	WireBehavior(svc behavior.Service)
}
