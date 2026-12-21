package scheduler

import (
	"bytes"
	"cmp"
	"slices"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// Count a bound follow-up on its own mailbox. A movable lead consumes demand once across the pool.
func planSenderDemand(c *models.Campaign, plan *models.CampaignSendPlan, supply *repository.LeadSupply, lastSends map[uuid.UUID]time.Time) {
	indices := make(map[uuid.UUID]int)
	available := []int{}
	for i := range plan.Mailboxes {
		m := &plan.Mailboxes[i]
		indices[m.ID] = i
		m.Demand = &models.SenderDemand{Room: m.ExpectedRemaining}
		if m.ExpectedRemaining > 0 {
			available = append(available, i)
		}
	}
	if len(available) == 0 || plan.ExpectedRemaining == 0 {
		return
	}
	slices.SortFunc(available, func(i, j int) int { return bytes.Compare(plan.Mailboxes[i].ID[:], plan.Mailboxes[j].ID[:]) })
	type batch struct {
		index  int
		follow bool
		count  int
		at     time.Time
	}
	var batches []batch
	windows := effectiveWindows(c)
	zones := make(map[string]*time.Location)
	end := plan.ComputedAt.UTC().Truncate(24 * time.Hour).Add(24 * time.Hour)
	if c.EndDate != nil && c.EndDate.Before(end) {
		end = *c.EndDate
	}
	for g, d := range supply.Demand {
		at := d.Earliest
		if c.StartDate != nil && c.StartDate.After(at) {
			at = *c.StartDate
		}
		zone := c.ClockTimezone()
		if c.SendsInRecipientTimezone() && g.Zone != "" {
			zone = g.Zone
		}
		if zones[zone] == nil {
			zones[zone] = loadLocation(zone)
		}
		at = nextScheduleSlot(at, windows, zones[zone])
		if !at.Before(end) {
			continue
		}
		i := -1
		if j, ok := indices[g.Sender]; ok && !c.FollowUpSender.Rotates() && plan.Mailboxes[j].ExpectedRemaining > 0 {
			i = j
		}
		batches = append(batches, batch{i, g.FollowUp, d.Count, at})
	}
	slices.SortFunc(batches, func(a, b batch) int {
		if a.follow != b.follow {
			if a.follow {
				return -1
			}
			return 1
		}
		if (a.index < 0) != (b.index < 0) {
			return cmp.Compare(b.index, a.index)
		}
		return a.at.Compare(b.at)
	})
	remaining := plan.ExpectedRemaining
	for _, b := range batches {
		targets := available
		if b.index >= 0 {
			targets = []int{b.index}
		}
		count := min(remaining, b.count)
		for len(targets) > 0 && count > 0 {
			next := make([]int, 0, len(targets))
			per := (count + len(targets) - 1) / len(targets)
			for _, i := range targets {
				m := &plan.Mailboxes[i]
				d := m.Demand
				take := min(count, per, d.Room-d.FollowUps-d.NewLeads)
				if take <= 0 {
					continue
				}
				at := b.at
				if m.ReopensAt != nil && m.ReopensAt.After(at) {
					at = *m.ReopensAt
				}
				if after := lastSends[m.ID].Add(time.Duration(m.MinGapSeconds) * time.Second); after.After(at) {
					at = after
				}
				if !at.Before(end) || (plan.Window.ClosesAt != nil && !at.Before(*plan.Window.ClosesAt)) {
					continue
				}
				if b.follow {
					d.FollowUps += take
					if d.FollowAt == nil || at.Before(*d.FollowAt) {
						d.FollowAt = &at
					}
				} else {
					d.NewLeads += take
					if d.NewAt == nil || at.Before(*d.NewAt) {
						d.NewAt = &at
					}
				}
				count -= take
				remaining -= take
				if d.Room > d.FollowUps+d.NewLeads {
					next = append(next, i)
				}
			}
			targets = next
		}
		if remaining <= 0 {
			break
		}
	}
}

type senderBid struct {
	campaign *models.Campaign
	mailbox  models.CampaignMailboxPlan
	demand   models.SenderDemand
	closes   *time.Time
	wake     *time.Time
	leads    models.CampaignLeadSupply
	sent     int
	reason   string
}

type senderShare struct {
	row    models.SenderCampaign
	follow int
}

func priorityWeight(priority string) int {
	switch priority {
	case "high":
		return 20
	case "low":
		return 5
	}
	return 10
}

func shareWeight(c *models.Campaign) int {
	if c.AllocationMode != "weighted" {
		return 10
	}
	if c.AllocationWeight > 0 {
		return c.AllocationWeight
	}
	return priorityWeight(c.Priority)
}

// Reserve follow-ups, then share scarce minimums proportionally, then split surplus by weight.
func shareScore(b senderBid, s senderShare, now time.Time) (tier, numerator, denominator int) {
	if b.demand.FollowUps > s.follow {
		if b.demand.FollowAt != nil && !b.demand.FollowAt.After(now) {
			return 0, s.follow, 1
		}
		return 1, s.follow, 1
	}
	floor := 0
	if b.campaign.AllocationMode == "reserved" {
		floor = b.campaign.ReservedSlots
	}
	if s.row.ExpectedToday < floor {
		return 2, s.row.ExpectedToday, floor
	}
	return 3, s.row.ExpectedToday - floor, shareWeight(b.campaign)
}

// Compare attained daily shares, including sends before this planning pass.
func prefers(a, b senderBid, x, y senderShare, now time.Time) bool {
	at, an, ad := shareScore(a, x, now)
	bt, bn, bd := shareScore(b, y, now)
	if at != bt {
		return at < bt
	}
	if an*bd != bn*ad {
		return an*bd < bn*ad
	}
	if p, q := priorityWeight(a.campaign.Priority), priorityWeight(b.campaign.Priority); p != q {
		return p > q
	}
	return bytes.Compare(a.campaign.ID[:], b.campaign.ID[:]) < 0
}

func allocateDay(bids []senderBid, room int, now time.Time) []senderShare {
	shares := make([]senderShare, len(bids))
	for i, b := range bids {
		c := b.campaign
		shares[i].row = models.SenderCampaign{CampaignID: c.ID, Name: c.Name, Priority: c.Priority, AllocationMode: c.AllocationMode, AllocationWeight: c.AllocationWeight, ReservedSlots: c.ReservedSlots, SentToday: b.sent, ExpectedToday: b.sent, Reason: b.reason}
	}
	for ; room > 0; room-- {
		winner := -1
		for i, b := range bids {
			x := shares[i]
			if x.row.Remaining >= min(b.demand.Room, b.demand.FollowUps+b.demand.NewLeads) {
				continue
			}
			if winner < 0 || prefers(b, bids[winner], x, shares[winner], now) {
				winner = i
			}
		}
		if winner < 0 {
			break
		}
		x := &shares[winner]
		x.row.Remaining++
		x.row.ExpectedToday++
		if x.follow < bids[winner].demand.FollowUps {
			x.follow++
			x.row.FollowUps++
		}
	}
	return shares
}

// Show ten actions, but walk far enough to estimate every campaign’s first turn.
func plannedQueue(bids []senderBid, shares []senderShare, now time.Time) []models.SenderAction {
	queue := []models.SenderAction{}
	used := make([]senderShare, len(shares))
	unseen := 0
	for i, b := range bids {
		used[i].row.ExpectedToday = b.sent
		if shares[i].row.Remaining > 0 {
			unseen++
		}
	}
	at := now
	reset := now.UTC().Truncate(24 * time.Hour).Add(24 * time.Hour)
	for len(queue) < 10 || unseen > 0 {
		winner := -1
		var next time.Time
		var follow bool
		for i, b := range bids {
			if used[i].row.Remaining >= shares[i].row.Remaining {
				continue
			}
			due := b.demand.NewAt
			if used[i].row.Remaining-used[i].follow >= shares[i].row.Remaining-shares[i].follow {
				due = nil
			}
			warm := used[i].follow < shares[i].follow && b.demand.FollowAt != nil && (due == nil || !b.demand.FollowAt.After(at) || b.demand.FollowAt.Before(*due))
			if warm {
				due = b.demand.FollowAt
			}
			if due == nil {
				continue
			}
			when := at
			if due.After(when) {
				when = *due
			}
			if b.wake != nil && b.wake.After(when) {
				when = *b.wake
			}
			if !when.Before(reset) || (b.closes != nil && !when.Before(*b.closes)) {
				continue
			}
			if winner < 0 || when.Before(next) || (when.Equal(next) && ((warm && !follow) || (warm == follow && prefers(b, bids[winner], used[i], used[winner], when)))) {
				winner = i
				next = when
				follow = warm
			}
		}
		if winner < 0 {
			break
		}
		x := &shares[winner].row
		if x.NextAt == nil {
			x.NextAt = &next
			unseen--
		}
		action := "new_lead"
		if follow {
			action = "follow_up"
			used[winner].follow++
		}
		used[winner].row.Remaining++
		used[winner].row.ExpectedToday++
		if len(queue) < 10 {
			queue = append(queue, models.SenderAction{CampaignID: x.CampaignID, Name: x.Name, Action: action, At: next})
		}
		at = next.Add(time.Duration(bids[winner].mailbox.MinGapSeconds) * time.Second)
	}
	return queue
}
