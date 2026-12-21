package graphkit

import (
	"context"
	"net/http"
	"time"
)

// SocialCapacityAPI is optional for clients without the sender planner.
type SocialCapacityAPI interface {
	ReplaceSocialDemand(ctx context.Context, externalID, account string, demand []SocialDemand, key string) error
	SocialCapacity(ctx context.Context, externalID, account string) (*SocialCapacity, error)
	PreviewSocialCapacity(ctx context.Context, externalID, account string, demand []SocialDemand, key string) (*SocialCapacity, error)
}

// SocialDemand counts candidates in the next sending window. GraphKit separately
// counts the queued and running requests it has already accepted.
type SocialDemand struct {
	CampaignID       string    `json:"campaign_id"`
	Name             string    `json:"name,omitempty"`
	Action           string    `json:"action"`
	Quantity         int       `json:"quantity"`
	StartsAt         time.Time `json:"starts_at"`
	EndsAt           time.Time `json:"ends_at"`
	Priority         string    `json:"priority"`
	AllocationMode   string    `json:"allocation_mode"`
	AllocationWeight int       `json:"allocation_weight"`
	ReservedSlots    int       `json:"reserved_slots"`
}

type SocialCapacity struct {
	AccountID string    `json:"accountId"`
	Timezone  string    `json:"timezone"`
	AsOf      time.Time `json:"asOf"`
	Status    string    `json:"status"`
	Actions   []struct {
		Type        string `json:"type"`
		DailyLimit  int    `json:"dailyLimit"`
		Used        int    `json:"used"`
		Remaining   int    `json:"remaining"`
		WeeklyLimit int    `json:"weeklyLimit"`
		WeeklyUsed  int    `json:"weeklyUsed"`
	} `json:"actions"`
	Campaigns []struct {
		CampaignID            string     `json:"campaignId"`
		Name                  string     `json:"name"`
		Priority              string     `json:"priority"`
		AllocationMode        string     `json:"allocationMode"`
		AllocationWeight      int        `json:"allocationWeight"`
		ReservedSlots         int        `json:"reservedSlots"`
		Action                string     `json:"action"`
		Used                  int        `json:"used"`
		ExpectedToday         int        `json:"expectedToday"`
		PreviousExpectedToday int        `json:"previousExpectedToday"`
		Demand                int        `json:"demand"`
		NextAt                *time.Time `json:"nextAt"`
		Reason                string     `json:"reason"`
	} `json:"campaigns"`
	Queue []struct {
		CampaignID string    `json:"campaignId"`
		Name       string    `json:"name"`
		Action     string    `json:"action"`
		FollowUp   bool      `json:"followUp"`
		At         time.Time `json:"at"`
	} `json:"queue"`
}

func (c *Client) ReplaceSocialDemand(ctx context.Context, externalID, account string, demand []SocialDemand, key string) error {
	if demand == nil {
		demand = []SocialDemand{}
	}
	return c.send(ctx, http.MethodPut, socialPath(externalID, "accounts", account, "demand"), map[string]any{"campaigns": demand}, key, nil)
}
func (c *Client) SocialCapacity(ctx context.Context, externalID, account string) (*SocialCapacity, error) {
	var out SocialCapacity
	return ret(&out, c.get(ctx, socialPath(externalID, "accounts", account, "capacity"), nil, &out))
}
func (c *Client) PreviewSocialCapacity(ctx context.Context, externalID, account string, demand []SocialDemand, key string) (*SocialCapacity, error) {
	var out SocialCapacity
	return ret(&out, c.send(ctx, http.MethodPost, socialPath(externalID, "accounts", account, "capacity-preview"), map[string]any{"campaigns": demand}, key, &out))
}
