package graphkit

import (
	"context"
	"net/http"
	"time"
)

// SocialCapacityAPI is optional for clients without the sender planner.
type SocialCapacityAPI interface {
	ReplaceSocialDemand(ctx context.Context, externalID string, generation int64, accounts []SocialAccountDemand, key string) (bool, error)
	SocialCapacity(ctx context.Context, externalID, account string) (*SocialCapacity, error)
	PreviewSocialCapacity(ctx context.Context, externalID, account string, demand []SocialDemand, key string) (*SocialCapacity, error)
}

// SocialAccountDemand is one sender's share of a workspace demand snapshot.
type SocialAccountDemand struct {
	AccountID string         `json:"account_id"`
	Campaigns []SocialDemand `json:"campaigns"`
}

// SocialDemand counts candidates in the next sending window. GraphKit separately
// counts the queued and running requests it has already accepted.
type SocialDemand struct {
	KeepAllocation   bool      `json:"-"` // Queued or running work still needs this policy if the forecast is omitted.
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

// ReplaceSocialDemand swaps the entire workspace snapshot atomically. An empty
// list clears all senders. GraphKit ignores generations it has already passed.
func (c *Client) ReplaceSocialDemand(ctx context.Context, externalID string, generation int64, accounts []SocialAccountDemand, key string) (bool, error) {
	if accounts == nil {
		accounts = []SocialAccountDemand{}
	}
	var out struct {
		Updated bool `json:"updated"`
	}
	err := c.send(ctx, http.MethodPut, socialPath(externalID, "demand"), map[string]any{"generation": generation, "accounts": accounts}, key, &out)
	return out.Updated, err
}

func (c *Client) SocialCapacity(ctx context.Context, externalID, account string) (*SocialCapacity, error) {
	var out SocialCapacity
	return ret(&out, c.get(ctx, socialPath(externalID, "accounts", account, "capacity"), nil, &out))
}
func (c *Client) PreviewSocialCapacity(ctx context.Context, externalID, account string, demand []SocialDemand, key string) (*SocialCapacity, error) {
	var out SocialCapacity
	return ret(&out, c.send(ctx, http.MethodPost, socialPath(externalID, "accounts", account, "capacity-preview"), map[string]any{"campaigns": demand}, key, &out))
}
