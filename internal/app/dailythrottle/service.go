// Package dailythrottle stops abuse by capping per-day creation rates
// on resources that are otherwise "unlimited" by plan. The total cap
// (config.HardCap*) bounds the lifetime number; this service bounds
// the per-day rate so a fresh account can't pop 1000 campaigns at
// once.
//
// Mechanism: per-(scope, resource, UTC-day) Redis counters with a 25h
// TTL. CheckAndIncrement is the only entry point; the count and the
// expiry are set in one script, so the key always expires even if the
// process crashes between calls. Resets at UTC midnight by the key
// design, not by a scheduled job.
package dailythrottle

import (
	"context"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/climit"
)

// Resource enumerates the actions the throttle bounds. Keeping the
// list closed lets every key live under a single namespace and lets
// the rate ceiling live alongside the resource name in config.
type Resource string

const (
	ResourceCampaign      Resource = "campaign"
	ResourceOrg           Resource = "org"
	ResourceScheduledSend Resource = "scheduled_send"
)

// CampaignCeiling reads the operator's instance-wide daily campaign ceiling;
// instancesettings.Service satisfies it.
type CampaignCeiling interface {
	NewCampaignsPerDay(ctx context.Context) int
}

// NewCampaignsPerDay is the ceiling every campaign creation path enforces:
// the instance setting when wired, the compiled default otherwise.
func NewCampaignsPerDay(ctx context.Context, c CampaignCeiling) int {
	if c == nil {
		return config.DailyThrottleNewCampaigns
	}
	if v := c.NewCampaignsPerDay(ctx); v > 0 {
		return v
	}
	return config.DailyThrottleNewCampaigns
}

type Service interface {
	// CheckAndIncrement bumps the counter for (scope, resource, today)
	// and returns errx.New(TooManyRequests, ...) when the post-increment
	// value exceeds the ceiling.
	CheckAndIncrement(ctx context.Context, scope uuid.UUID, res Resource, ceiling int) *errx.Error
}

type service struct {
	cache *cache.Cache
}

func NewService(c *cache.Cache) Service {
	return &service{cache: c}
}

func (s *service) CheckAndIncrement(ctx context.Context, scope uuid.UUID, res Resource, ceiling int) *errx.Error {
	if ceiling <= 0 {
		return nil
	}
	if s == nil || s.cache == nil {
		// Fail-open: if Redis isn't wired we don't block creation.
		// The total caps still apply.
		return nil
	}

	key := fmt.Sprintf("dailythrottle:%s:%s:%s",
		res,
		scope.String(),
		time.Now().UTC().Format("2006-01-02"),
	)

	// A 25h expiry outlives the UTC day the key is named for.
	count, err := climit.Limit(ctx, s.cache, key, 25*time.Hour)
	if err != nil {
		errs.CaptureException(err)
		return nil // fail-open
	}

	if int(count) > ceiling {
		return errx.New(errx.TooManyRequests,
			fmt.Sprintf("daily creation limit reached for %s (%d / %d)", res, count, ceiling))
	}
	return nil
}
