package scheduler

import (
	"bytes"
	"cmp"
	"maps"
	"slices"
	"sort"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// Count a bound follow-up on its own mailbox. A movable lead consumes demand once across the pool.
func planSenderDemand(c *models.Campaign, plan *models.CampaignSendPlan, supply *repository.LeadSupply, lastSends map[uuid.UUID]time.Time, accounts []models.Email) int {
	indices := make(map[uuid.UUID]int)
	var available []int
	for i := range plan.Mailboxes {
		m := &plan.Mailboxes[i]
		indices[m.ID] = i
		m.Demand = &models.SenderDemand{Room: m.ExpectedRemaining}
		if m.ExpectedRemaining > 0 {
			available = append(available, i)
		}
		m.ExpectedRemaining = 0
	}
	if len(available) == 0 || plan.ExpectedRemaining == 0 {
		return 0
	}
	slices.SortFunc(available, func(i, j int) int { return bytes.Compare(plan.Mailboxes[i].ID[:], plan.Mailboxes[j].ID[:]) })
	// The empty key is a wildcard. A strict policy narrows the pool to the
	// mailboxes dispatch would allow; prefer can still use everyone.
	pools := map[string][]int{"": available}
	poolFor := func(g repository.DemandGroup) string {
		p := campaignProviderPolicy(c, g.ESPRule, g.Provider)
		if !p.strict {
			return ""
		}
		if _, ok := pools[p.key]; !ok {
			pools[p.key] = nil
			for _, i := range available {
				if p.match(accounts[i]) {
					pools[p.key] = append(pools[p.key], i)
				}
			}
		}
		return p.key
	}
	type batch struct {
		index    int
		provider string
		rule     string
		follow   bool
		count    int
		at       time.Time
		loc      *time.Location
	}
	var batches []batch
	windows := effectiveWindows(c)
	zones := make(map[string]*time.Location)
	end := plan.ComputedAt.UTC().Truncate(24 * time.Hour).Add(24 * time.Hour)
	if c.EndDate != nil && c.EndDate.Before(end) {
		end = *c.EndDate
	}
	if plan.Window.ClosesAt != nil && plan.Window.ClosesAt.Before(end) {
		end = *plan.Window.ClosesAt
	}
	for g, count := range supply.Demand {
		at := g.DueAt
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
		b := batch{index: -1, rule: g.ESPRule, follow: g.FollowUp, count: count, at: at, loc: zones[zone]}
		if j, ok := indices[g.Sender]; ok && !c.FollowUpSender.Rotates() && plan.Mailboxes[j].Demand.Room > 0 {
			b.index = j
		} else {
			b.provider = poolFor(g)
			if len(pools[b.provider]) == 0 {
				continue
			}
		}
		batches = append(batches, b)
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
		// A wildcard can use another provider. Leave scarce matching slots for
		// constrained leads even when their window opens later in the day.
		if (a.provider == "") != (b.provider == "") {
			return cmp.Compare(b.provider, a.provider)
		}
		// Rule pools can overlap: the one with fewer mailboxes picks first.
		if d := cmp.Compare(len(pools[a.provider]), len(pools[b.provider])); d != 0 && a.index < 0 {
			return d
		}
		return cmp.Or(a.at.Compare(b.at), cmp.Compare(b.provider, a.provider), cmp.Compare(a.rule, b.rule), cmp.Compare(a.index, b.index), cmp.Compare(a.loc.String(), b.loc.String()))
	})
	remaining := plan.ExpectedRemaining
	newRoom := remaining
	if c.MaxNewLeadsPerDay > 0 {
		newRoom = max(0, c.MaxNewLeadsPerDay-plan.Leads.NewLeadsStartedToday)
	}
	// Keep rotating across batches, even when each has only one due step.
	cursor := make(map[string]int)
	providerRoom := maps.Clone(supply.ProviderRoom)
	for _, b := range batches {
		if !b.follow {
			remaining = min(remaining, newRoom)
		}
		if remaining == 0 {
			break
		}
		if room, capped := providerRoom[b.rule]; capped {
			b.count = min(b.count, room)
		}
		targets, pos := pools[b.provider], cursor[b.provider]
		if b.index >= 0 {
			targets, pos = []int{b.index}, 0
		}
		for skipped := 0; skipped < len(targets) && b.count > 0 && remaining > 0; {
			m := &plan.Mailboxes[targets[pos]]
			pos = (pos + 1) % len(targets)
			skipped++
			d := m.Demand
			if m.ExpectedRemaining >= d.Room {
				continue
			}
			at := b.at
			if m.ReopensAt != nil && m.ReopensAt.After(at) {
				at = *m.ReopensAt
			}
			if after := lastSends[m.ID].Add(time.Duration(m.MinGapSeconds) * time.Second); after.After(at) {
				at = after
			}
			if at.After(b.at) {
				at = nextScheduleSlot(at, windows, b.loc)
			}
			if !at.Before(end) {
				continue
			}
			if b.follow {
				d.FollowUps++
				d.FollowSchedule = append(d.FollowSchedule, models.SenderDue{At: at})
			} else {
				d.NewLeads++
				d.NewSchedule = append(d.NewSchedule, models.SenderDue{At: at})
			}
			skipped = 0
			m.ExpectedRemaining++
			b.count--
			remaining--
			if _, capped := providerRoom[b.rule]; capped {
				providerRoom[b.rule]--
			}
		}
		if b.index < 0 {
			cursor[b.provider] = pos
		}
	}
	total := 0
	for _, m := range plan.Mailboxes {
		d := m.Demand
		d.FollowAt, d.FollowSchedule = summarizeDue(d.FollowSchedule)
		d.NewAt, d.NewSchedule = summarizeDue(d.NewSchedule)
		total += m.ExpectedRemaining
	}
	return total
}

// Bound and movable steps can arrive out of order. Cache one entry per distinct time.
func summarizeDue(steps []models.SenderDue) (*time.Time, []models.SenderDue) {
	if len(steps) == 0 {
		return nil, nil
	}
	slices.SortFunc(steps, func(a, b models.SenderDue) int { return a.At.Compare(b.At) })
	first := steps[0].At
	groups := steps[:0]
	for i, step := range steps {
		if i == 0 || !step.At.Equal(groups[len(groups)-1].At) {
			groups = append(groups, step)
		}
		groups[len(groups)-1].Through = i + 1
	}
	if len(groups) == 1 {
		return &first, nil
	}
	return &first, groups
}

// Count from the unspent end so debiting a cached plan never mutates its schedule.
func dueAt(d models.SenderDemand, follow bool, used int) *time.Time {
	first, remaining, schedule := d.NewAt, d.NewLeads, d.NewSchedule
	if follow {
		first, remaining, schedule = d.FollowAt, d.FollowUps, d.FollowSchedule
	}
	if used >= remaining {
		return nil
	}
	if used == 0 || len(schedule) == 0 {
		return first
	}
	target := schedule[len(schedule)-1].Through - remaining + used
	i := sort.Search(len(schedule), func(i int) bool { return schedule[i].Through > target })
	return &schedule[i].At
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
		if at := dueAt(b.demand, true, s.follow); at != nil && !at.After(now) {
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
			when := at
			if b.wake != nil && b.wake.After(when) {
				when = *b.wake
			}
			var due, followDue *time.Time
			if n := used[i].row.Remaining - used[i].follow; n < shares[i].row.Remaining-shares[i].follow {
				due = dueAt(b.demand, false, n)
			}
			if used[i].follow < shares[i].follow {
				followDue = dueAt(b.demand, true, used[i].follow)
			}
			warm := followDue != nil && (due == nil || !followDue.After(when) || !followDue.After(*due))
			if warm {
				due = followDue
			}
			if due == nil {
				continue
			}
			if due.After(when) {
				when = *due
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
