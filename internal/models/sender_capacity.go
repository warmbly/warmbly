package models

import (
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/errx"
)

type AllocationPatch struct {
	Priority         *string `json:"priority,omitempty" form:"priority"`
	AllocationMode   *string `json:"allocation_mode,omitempty" form:"allocation_mode"`
	AllocationWeight *int    `json:"allocation_weight,omitempty" form:"allocation_weight"`
	ReservedSlots    *int    `json:"reserved_slots,omitempty" form:"reserved_slots"`
}

func (p AllocationPatch) Empty() bool {
	return p.Priority == nil && p.AllocationMode == nil && p.AllocationWeight == nil && p.ReservedSlots == nil
}

func (p AllocationPatch) Apply(c *Campaign) *errx.Error {
	if p.Priority != nil {
		c.Priority = *p.Priority
	}
	if p.AllocationMode != nil {
		c.AllocationMode = *p.AllocationMode
	}
	if p.AllocationWeight != nil {
		c.AllocationWeight = *p.AllocationWeight
	}
	if p.ReservedSlots != nil {
		c.ReservedSlots = *p.ReservedSlots
	}
	switch {
	case c.Priority != "high" && c.Priority != "normal" && c.Priority != "low":
		return errx.New(errx.BadRequest, "Priority must be high, normal or low.")
	case c.AllocationMode != "smart" && c.AllocationMode != "weighted" && c.AllocationMode != "reserved":
		return errx.New(errx.BadRequest, "Allocation mode must be smart, weighted or reserved.")
	case c.AllocationWeight < 0 || c.AllocationWeight > 100:
		return errx.New(errx.BadRequest, "Choose an allocation weight from 1 to 100 or use 0 for automatic weighting.")
	case c.ReservedSlots < 0 || c.ReservedSlots > 1000:
		return errx.New(errx.BadRequest, "Reserve between 0 and 1,000 slots.")
	}
	return nil
}

type CapacityQuery struct {
	AccountID  string `json:"account_id" form:"account_id"`
	CampaignID string `json:"campaign_id" form:"campaign_id"`
	AllocationPatch
}

type SenderCapacity struct {
	Senders []SenderDay `json:"senders"`
}

type SenderDay struct {
	AccountID  uuid.UUID        `json:"account_id"`
	Email      string           `json:"email"`
	DailyCap   int              `json:"daily_cap"`
	SentToday  int              `json:"sent_today"`
	Remaining  int              `json:"remaining"`
	WarmupSent int              `json:"warmup_sent"`
	Reason     string           `json:"reason"`
	Campaigns  []SenderCampaign `json:"campaigns"`
	Queue      []SenderAction   `json:"queue"`
}

type SenderCampaign struct {
	CampaignID            uuid.UUID  `json:"campaign_id"`
	Name                  string     `json:"name"`
	Priority              string     `json:"priority"`
	AllocationMode        string     `json:"allocation_mode"`
	AllocationWeight      int        `json:"allocation_weight"`
	ReservedSlots         int        `json:"reserved_slots"`
	SentToday             int        `json:"sent_today"`
	ExpectedToday         int        `json:"expected_today"`
	PreviousExpectedToday int        `json:"previous_expected_today"`
	Remaining             int        `json:"remaining"`
	FollowUps             int        `json:"follow_ups"`
	Reason                string     `json:"reason"`
	NextAt                *time.Time `json:"next_at,omitempty"`
}

type SenderAction struct {
	CampaignID uuid.UUID `json:"campaign_id"`
	Name       string    `json:"name"`
	Action     string    `json:"action"`
	At         time.Time `json:"at"`
}

// SenderDemand belongs to a day-plan snapshot, before any competing shares are taken out.
type SenderDemand struct {
	Room      int        `json:"room"`
	FollowUps int        `json:"follow_ups"`
	NewLeads  int        `json:"new_leads"`
	FollowAt  *time.Time `json:"follow_at,omitempty"`
	NewAt     *time.Time `json:"new_at,omitempty"`
	// Multiple due times are stored only when the earliest time isn't enough.
	FollowSchedule []SenderDue `json:"follow_schedule,omitempty"`
	NewSchedule    []SenderDue `json:"new_schedule,omitempty"`
}

// SenderDue records the cumulative number of steps due by At.
type SenderDue struct {
	At      time.Time `json:"at"`
	Through int       `json:"through"`
}
