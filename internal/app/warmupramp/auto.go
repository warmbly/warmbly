package warmupramp

import (
	"context"
	"math"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

// PlacementFloor is the least warmup a day that still reaches the placement
// sample inside its window on a mailbox that warms every day.
const PlacementFloor = (models.WarmupPlacementMinSample + models.WarmupPlacementWindowDays - 1) / models.WarmupPlacementWindowDays

// CampaignLoadLookbackDays is how far back a mailbox's campaign volume is read.
const CampaignLoadLookbackDays = 7

// unbounded is the slot count of a window that places no limit.
const unbounded = math.MaxInt32

// Load is the campaign sending an Automatic mailbox's warmup shares its day with.
type Load struct {
	// CampaignPerDay is the campaign emails the mailbox sends on a sending day.
	CampaignPerDay int
	// Slots is how many sends fit into the mailbox's warmup day (see SlotsFor).
	Slots int
}

// Share is an Automatic mailbox's warmup beside a campaign: the send slots the
// campaign leaves, never above the ramp and never below PlacementFloor.
func Share(target int, load Load) int {
	if load.CampaignPerDay <= 0 || target <= PlacementFloor {
		return target
	}
	return min(target, max(PlacementFloor, load.Slots-load.CampaignPerDay))
}

// SlotsFor is how many sends fit into the mailbox's warmup day: its warmup
// hours, narrowed to the day's sending-plan workday and break when one applies,
// at the plan's mean gap or else the mailbox's minimum gap.
func SlotsFor(a *models.Email, plan *models.DailyPlan) int {
	start, end := models.ClockMinutes(a.WarmupStartTime, 8*60), models.ClockMinutes(a.WarmupEndTime, 20*60)
	gap := a.MinWaitTime
	if plan == nil {
		if end <= start || gap <= 0 {
			return unbounded
		}
		return (end-start)*60/gap + 1
	}
	start, end = max(start, plan.WorkStartMinute), min(end, plan.WorkEndMinute)
	minutes := end - start
	if plan.HasLunch() {
		minutes -= max(0, min(end, *plan.LunchEndMinute)-max(start, *plan.LunchStartMinute))
	}
	if g := (plan.GapMinSeconds + plan.GapMaxSeconds) / 2; g > 0 {
		gap = g
	}
	if minutes <= 0 {
		return 0
	}
	if gap <= 0 {
		return unbounded
	}
	return minutes*60/gap + 1
}

// LoadReader is the campaign surface CampaignLoad reads.
type LoadReader interface {
	CountActiveCampaignsForAccount(ctx context.Context, accountID uuid.UUID) (int, error)
	CampaignSendLoadForAccounts(ctx context.Context, accountIDs []uuid.UUID, days int) (map[uuid.UUID]int, error)
}

// CampaignLoad is the load an Automatic mailbox yields to; plan is the day's
// sending plan for warmup, nil on a fixed schedule. A Manual mailbox or one
// with no live campaign has none. A failed read is returned, never read as
// "no campaign", so the caller decides whether warmup may take the full ramp.
func CampaignLoad(ctx context.Context, r LoadReader, a *models.Email, plan *models.DailyPlan) (Load, error) {
	if r == nil || !a.WarmupAuto() {
		return Load{}, nil
	}
	n, err := r.CountActiveCampaignsForAccount(ctx, a.ID)
	if err != nil || n == 0 {
		return Load{}, err
	}
	sends, err := r.CampaignSendLoadForAccounts(ctx, []uuid.UUID{a.ID}, CampaignLoadLookbackDays)
	if err != nil {
		return Load{}, err
	}
	return Load{CampaignPerDay: sends[a.ID], Slots: SlotsFor(a, plan)}, nil
}
