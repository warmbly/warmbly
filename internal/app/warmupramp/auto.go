package warmupramp

import (
	"context"
	"math"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

// PlacementFloor is the least warmup a day that still reaches the placement
// sample inside its window, so an Automatic mailbox stays measured.
const PlacementFloor = (models.WarmupPlacementMinSample + models.WarmupPlacementWindowDays - 1) / models.WarmupPlacementWindowDays

// CampaignLoadLookbackDays is how far back a mailbox's campaign volume is read.
const CampaignLoadLookbackDays = 7

// Load is the campaign sending an Automatic mailbox's warmup shares its day with.
type Load struct {
	// CampaignPerDay is the campaign emails the mailbox sends on a sending day.
	CampaignPerDay int
	// Slots is how many sends the mailbox's minimum gap fits into its warmup hours.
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

// Slots is how many sends a gap of gapSeconds fits between two minutes of the
// day. An unbounded or unreadable window places no limit.
func Slots(startMinute, endMinute, gapSeconds int) int {
	span := (endMinute - startMinute) * 60
	if span <= 0 || gapSeconds <= 0 {
		return math.MaxInt32
	}
	return span/gapSeconds + 1
}

// SlotsFor reads Slots off a mailbox's configured warmup hours and minimum gap.
func SlotsFor(a *models.Email) int {
	return Slots(models.ClockMinutes(a.WarmupStartTime, 8*60), models.ClockMinutes(a.WarmupEndTime, 20*60), a.MinWaitTime)
}

// LoadReader is the campaign surface CampaignLoad reads.
type LoadReader interface {
	CountActiveCampaignsForAccount(ctx context.Context, accountID uuid.UUID) (int, error)
	CampaignSendLoadForAccounts(ctx context.Context, accountIDs []uuid.UUID, days int) (map[uuid.UUID]int, error)
}

// CampaignLoad is the load an Automatic mailbox yields to. A Manual mailbox, no
// live campaign or a failed read is no load, so warmup keeps its ramp.
func CampaignLoad(ctx context.Context, r LoadReader, a *models.Email) Load {
	if r == nil || !a.WarmupAuto() {
		return Load{}
	}
	if n, err := r.CountActiveCampaignsForAccount(ctx, a.ID); err != nil || n == 0 {
		return Load{}
	}
	sends, err := r.CampaignSendLoadForAccounts(ctx, []uuid.UUID{a.ID}, CampaignLoadLookbackDays)
	if err != nil {
		return Load{}
	}
	return Load{CampaignPerDay: sends[a.ID], Slots: SlotsFor(a)}
}
