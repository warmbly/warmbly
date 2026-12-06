package config

import (
	"os"
	"strconv"
	"strings"
)

// NewCampaignsPerDay is the per-organization daily campaign creation ceiling. A self-hosted instance may raise it with WARMBLY_DAILY_THROTTLE_NEW_CAMPAIGNS; hosted deployments ignore it.
func NewCampaignsPerDay() int {
	if !SelfHosted() {
		return DailyThrottleNewCampaigns
	}
	n, err := strconv.Atoi(strings.TrimSpace(os.Getenv("WARMBLY_DAILY_THROTTLE_NEW_CAMPAIGNS")))
	if err != nil || n < 1 {
		return DailyThrottleNewCampaigns
	}
	return n
}
