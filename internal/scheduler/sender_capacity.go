package scheduler

import (
	"context"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

type senderPlans interface {
	SenderUsage(context.Context, uuid.UUID, []uuid.UUID) (map[uuid.UUID]repository.SenderUsage, error)
	SenderPlans(context.Context, uuid.UUID, []uuid.UUID, bool) (map[uuid.UUID]*models.CampaignSendPlan, error)
}

type senderBook struct {
	bids   []senderBid
	spent  int
	warmup int
}

func (b senderBook) room() int {
	room := 0
	for _, bid := range b.bids {
		if bid.demand.NewLeads+bid.demand.FollowUps > 0 {
			room = max(room, bid.demand.Room)
		}
	}
	return room
}

// Versions of the send plan before allocation have no demand. Recompute once on a cold read.
func (s *schedulerService) senderBooks(ctx context.Context, org uuid.UUID, ids []uuid.UUID, focus *models.Campaign, plan *models.CampaignSendPlan, limit int, live bool) (map[uuid.UUID]senderBook, error) {
	out := make(map[uuid.UUID]senderBook)
	source, ok := s.campaignRepo.(senderPlans)
	if !ok || len(ids) == 0 {
		return out, nil
	}
	plans, err := source.SenderPlans(ctx, org, ids, live && plan == nil)
	if err != nil {
		return nil, err
	}
	if plan != nil {
		plans[focus.ID] = plan
	}
	if live && len(plans) < 2 {
		return out, nil
	}
	usage, err := source.SenderUsage(ctx, org, ids)
	if err != nil {
		return nil, err
	}
	for _, id := range ids {
		out[id] = senderBook{spent: usage[id].Booked, warmup: usage[id].Warmup}
	}
	now := time.Now()
	for id, p := range plans {
		c := focus
		if c == nil || id != c.ID {
			c, err = s.campaignRepo.GetByID(ctx, id)
			if err != nil {
				return nil, err
			}
		}
		if c.OrganizationID == nil || *c.OrganizationID != org || c.Status != "active" {
			continue
		}
		if p == nil {
			p, err = s.rawPlanDay(ctx, c, limit)
			if err != nil {
				return nil, err
			}
		}
		for _, m := range p.Mailboxes {
			book, ok := out[m.ID]
			if !ok || m.Demand == nil {
				continue
			}
			b := senderBid{campaign: c, mailbox: m, demand: *m.Demand, sent: usage[m.ID].ByCampaign[id], closes: p.Window.ClosesAt, leads: p.Leads, wake: p.NextWakeAt}
			// Never double-spend a snapshot. Debit live sends since it was computed.
			spent := max(0, b.sent-m.SentToday)
			b.demand.Room = max(0, min(m.CapToday-book.spent, b.demand.Room-max(0, book.spent-m.SentToday-m.SentByOtherCampaigns)))
			if b.demand.FollowAt != nil && !b.demand.FollowAt.After(now) {
				used := min(spent, b.demand.FollowUps)
				b.demand.FollowUps -= used
				spent -= used
			}
			b.demand.NewLeads = max(0, b.demand.NewLeads-spent)
			switch {
			case b.closes != nil && !now.Before(*b.closes) || p.Window.MinutesLeft == 0:
				b.demand.Room = 0
				b.reason = "No sending window remains today."
			case b.demand.Room == 0:
				b.reason = "Mailbox unavailable (" + strings.ReplaceAll(m.State, "_", " ") + ")."
				if book.spent >= m.CapToday {
					b.reason = "Today's sending limit has been reached."
				}
			case b.demand.FollowUps+b.demand.NewLeads == 0:
				b.reason = "No eligible steps remain today."
				if p.Bottleneck != "" {
					b.reason = "Waiting on " + strings.ReplaceAll(p.Bottleneck, "_", " ") + "."
				}
			case p.Window.OpensAt != nil && now.Before(*p.Window.OpensAt):
				b.reason = "Waiting for the sending window."
			}
			book.bids = append(book.bids, b)
			out[m.ID] = book
		}
	}
	for _, book := range out {
		slices.SortFunc(book.bids, func(a, b senderBid) int { return strings.Compare(a.campaign.ID.String(), b.campaign.ID.String()) })
	}
	return out, nil
}

// Reuse the same policy for launch previews, background snapshots and the live sender gate.
func (s *schedulerService) planDay(ctx context.Context, c *models.Campaign, limit int) (*models.CampaignSendPlan, error) {
	plan, err := s.rawPlanDay(ctx, c, limit)
	if err != nil || c.OrganizationID == nil || c.Status != "active" || plan.ExpectedRemaining == 0 {
		return plan, err
	}
	ids := make([]uuid.UUID, 0, len(plan.Mailboxes))
	for _, m := range plan.Mailboxes {
		ids = append(ids, m.ID)
	}
	books, err := s.senderBooks(ctx, *c.OrganizationID, ids, c, plan, limit, true)
	if err != nil {
		return nil, err
	}
	total := 0
	for i, m := range plan.Mailboxes {
		b := books[m.ID]
		if len(b.bids) > 1 {
			for _, x := range allocateDay(b.bids, b.room(), plan.ComputedAt) {
				if x.row.CampaignID == c.ID {
					plan.Mailboxes[i].ExpectedRemaining = x.row.Remaining
				}
			}
		}
		total += plan.Mailboxes[i].ExpectedRemaining
	}
	if cut := plan.ExpectedRemaining - total; cut > 0 {
		plan.ExpectedRemaining = total
		plan.Projected -= cut
		plan.Bottleneck = models.SendLimitOtherCampaigns
		for i, l := range plan.Limits {
			if l.Kind == models.SendLimitOtherCampaigns {
				plan.Limits[i].Emails += cut
				return plan, nil
			}
		}
		plan.Limits = append(plan.Limits, models.CampaignSendLimit{Kind: models.SendLimitOtherCampaigns, Emails: cut})
	}
	return plan, nil
}

type CapacityPlanner interface {
	SenderCapacity(context.Context, uuid.UUID, []models.Email, *models.Campaign, models.AllocationPatch, int) (*models.SenderCapacity, error)
}

func (s *schedulerService) SenderCapacity(ctx context.Context, org uuid.UUID, accounts []models.Email, focus *models.Campaign, patch models.AllocationPatch, limit int) (*models.SenderCapacity, error) {
	ids := make([]uuid.UUID, 0, len(accounts))
	for _, a := range accounts {
		ids = append(ids, a.ID)
	}
	var plan *models.CampaignSendPlan
	var err error
	var before models.Campaign
	if focus != nil {
		before = *focus
		copy := *focus
		focus = &copy
		focus.Status = "active"
		if xerr := patch.Apply(focus); xerr != nil {
			return nil, xerr
		}
		plan, err = s.rawPlanDay(ctx, focus, limit)
		if err != nil {
			return nil, err
		}
	}
	books, err := s.senderBooks(ctx, org, ids, focus, plan, limit, false)
	if err != nil {
		return nil, err
	}
	out := &models.SenderCapacity{Senders: []models.SenderDay{}}
	now := time.Now()

	for _, acct := range accounts {
		b := books[acct.ID]
		day := models.SenderDay{AccountID: acct.ID, Email: acct.Email, DailyCap: acct.CampaignLimit, SentToday: b.spent, Remaining: max(0, acct.CampaignLimit-b.spent), WarmupSent: b.warmup, Campaigns: []models.SenderCampaign{}}
		old := senderBook{spent: b.spent}
		for _, bid := range b.bids {
			if bid.campaign.ID == before.ID {
				if before.Status != "active" {
					continue
				}
				bid.campaign = &before
			}
			old.bids = append(old.bids, bid)
		}
		previous := map[uuid.UUID]int{}
		for _, x := range allocateDay(old.bids, old.room(), now) {
			previous[x.row.CampaignID] = x.row.ExpectedToday
		}
		shares := allocateDay(b.bids, b.room(), now)
		day.Queue = plannedQueue(b.bids, shares, now)
		for _, x := range shares {
			x.row.PreviousExpectedToday = max(x.row.SentToday, previous[x.row.CampaignID])
			if x.row.Reason == "" && x.row.Remaining == 0 {
				x.row.Reason = "Today's available slots are allocated to other campaigns."
			}
			day.Campaigns = append(day.Campaigns, x.row)
		}
		switch {
		case acct.Status != "active":
			day.Reason = "Mailbox is not active."
		case len(day.Campaigns) == 0:
			day.Reason = "No active campaigns use this mailbox."
		case day.Remaining == 0:
			day.Reason = "Today's mailbox budget is spent."
		case len(day.Queue) == 0:
			day.Reason = "No more eligible sends today."
		}
		out.Senders = append(out.Senders, day)
	}
	return out, nil
}

// A live route can be newer than the snapshot, especially immediately after an import.
func (b senderBook) admission(c *models.Campaign, newLead bool, room int, now time.Time) (*repository.SenderAllowance, bool) {
	if len(b.bids) < 2 {
		return nil, true
	}
	bids := slices.Clone(b.bids)
	self := -1
	for i := range bids {
		bid := &bids[i]
		if bid.campaign.ID == c.ID {
			self = i
			room = min(room, max(0, bid.mailbox.CapToday-b.spent))
			bid.demand.Room = room
			if newLead {
				bid.demand.NewLeads = max(1, bid.demand.NewLeads)
				bid.demand.NewAt = &now
			} else {
				bid.demand.FollowUps = max(1, bid.demand.FollowUps)
				bid.demand.FollowAt = &now
			}
		} else if newLead && bid.demand.Room > 0 && bid.demand.FollowUps > 0 && bid.demand.FollowAt != nil && !bid.demand.FollowAt.After(now) {
			return nil, false
		}
	}
	if self < 0 {
		return nil, true
	}
	shares := allocateDay(bids, max(b.room(), room), now)
	mine := shares[self]
	left := mine.row.Remaining
	if newLead {
		left -= mine.follow
	}
	if left <= 0 {
		return nil, false
	}
	return &repository.SenderAllowance{CampaignLimit: bids[self].sent + left, MailboxLimit: b.spent + room, Day: now.UTC().Format(time.DateOnly)}, true
}
