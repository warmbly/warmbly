package social

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"golang.org/x/sync/errgroup"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/scheduler"
)

type demandRepository interface {
	SocialDemandGeneration(context.Context, uuid.UUID) (int64, error)
	DemandOrganizations(context.Context, uuid.UUID) ([]uuid.UUID, error)
	DemandCampaigns(context.Context, uuid.UUID, uuid.UUID) ([]models.Campaign, error)
	SocialDemand(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, time.Time) (map[repository.SocialDemandGroup]int, error)
	SocialFollowUp(context.Context, models.SocialStepRequest, uuid.UUID) (bool, error)
	SocialCampaignNames(context.Context, uuid.UUID, []uuid.UUID) (map[string]string, error)
}

type socialCapability struct {
	source  repository.SocialSource
	expires time.Time
}

// New action attributes are sent only after this account's current connection
// acknowledges the new API. An older GraphKit can still process the original request.
func (s *Service) attributeStep(ctx context.Context, api socialAPI, req models.SocialStepRequest, a *models.SocialAccount, in *graphkit.ActionInput) {
	repo, ok := s.Repo.(demandRepository)
	if !ok {
		return
	}
	client, ok := api.API.(graphkit.SocialCapacityAPI)
	if !ok {
		return
	}
	s.mu.Lock()
	cap := s.capacity[a.ID]
	s.mu.Unlock()
	if cap.source != api.source || !s.now().Before(cap.expires) {
		check, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		if _, err := client.SocialCapacity(check, ext(req.OrganizationID), a.GraphKitID); err != nil {
			return
		}
		s.noteCapacity(a.ID, api.source)
	}
	in.SourceCampaignID = req.CampaignID.String()
	switch req.Step.Action {
	case graphkit.ActionMessage, graphkit.ActionInmail, graphkit.ActionVoiceNote:
		follow, err := repo.SocialFollowUp(ctx, req, a.ID)
		if err == nil {
			in.FollowUp = follow
		}
	}
}

func (s *Service) noteCapacity(id uuid.UUID, source repository.SocialSource) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	if s.capacity == nil {
		s.capacity = make(map[uuid.UUID]socialCapability)
	}
	s.capacity[id] = socialCapability{source: source, expires: now.Add(10 * time.Minute)}
}

// Reconcile even when the last campaign was paused or detached. The upstream
// snapshot also expires after 30 minutes if this instance is taken offline.
func (s *Service) reconcileDemand(ctx context.Context) error {
	repo, ok := s.Repo.(demandRepository)
	if !ok {
		return nil
	}
	s.mu.Lock()
	for id, c := range s.capacity {
		if !s.now().Before(c.expires) {
			delete(s.capacity, id)
		}
	}
	s.mu.Unlock()
	var result error
	after := uuid.Nil
	for {
		ids, err := repo.DemandOrganizations(ctx, after)
		if err != nil {
			return err
		}
		if len(ids) == 0 {
			return result
		}
		var jobs errgroup.Group
		jobs.SetLimit(6)
		for _, org := range ids {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			jobs.Go(func() error {
				job, cancel := context.WithTimeout(ctx, 30*time.Second)
				defer cancel()
				return s.publishDemand(job, org)
			})
		}
		result = errors.Join(result, jobs.Wait())
		after = ids[len(ids)-1]
	}
}

// RefreshDemand runs after settings or membership changes. Losing the optional
// planner must not roll back an already committed campaign change.
func (s *Service) RefreshDemand(ctx context.Context, org uuid.UUID) {
	job, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	if err := s.publishDemand(job, org); err != nil {
		log.Warn().Str("organization_id", org.String()).Msg("social: sender capacity refresh deferred to reconciliation")
	}
}

func (s *Service) publishDemand(ctx context.Context, org uuid.UUID) error {
	repo, ok := s.Repo.(demandRepository)
	if !ok {
		return nil
	}
	generation, err := repo.SocialDemandGeneration(ctx, org)
	if err != nil || generation == 0 {
		return err
	}
	api, err := s.resolveAPI(ctx, org)
	if err != nil {
		return nil
	}
	client, ok := api.API.(graphkit.SocialCapacityAPI)
	if !ok {
		return nil
	}
	demand, err := s.demandFor(ctx, repo, org, uuid.Nil, uuid.Nil)
	if err != nil {
		return err
	}
	// Unbound leads are shared across senders. Only publish a whole generation,
	// including an empty one when the last campaign pauses or detaches.
	accounts := make([]graphkit.SocialAccountDemand, 0, len(demand))
	total := 0
	for _, account := range demand {
		total += len(account.Campaigns)
		if len(account.Campaigns) > 500 || total > 10000 {
			return errors.New("social: sender demand exceeds the GraphKit snapshot limit")
		}
		accounts = append(accounts, account)
	}
	updated, err := client.ReplaceSocialDemand(ctx, ext(org), generation, accounts, opKey("demand"))
	if ge, ok := graphkit.AsError(err); ok && ge.Status == http.StatusNotFound && ge.Code == graphkit.CodeNotFound {
		return nil // Older GraphKit without the optional planner.
	}
	if err != nil || !updated {
		return err
	}
	for id := range demand {
		s.noteCapacity(id, api.source)
	}
	return nil
}

func (s *Service) demandFor(ctx context.Context, repo demandRepository, org, preview, account uuid.UUID) (map[uuid.UUID]graphkit.SocialAccountDemand, error) {
	campaigns, err := repo.DemandCampaigns(ctx, org, preview)
	if err != nil {
		return nil, err
	}
	if preview != uuid.Nil && len(campaigns) == 0 {
		return nil, errNotFound
	}
	out := map[uuid.UUID]graphkit.SocialAccountDemand{}
	now := s.now()
	until := now.Add(26 * time.Hour)
	for i := range campaigns {
		c := &campaigns[i]
		pool, err := s.Repo.CampaignAccounts(ctx, org, c.ID)
		if err != nil {
			return nil, err
		}
		attached := false
		invitesPaused := map[uuid.UUID]bool{}
		for j := range pool {
			if pool[j].ID == account {
				attached = true
			}
			if pool[j].Channel == models.SocialLinkedIn && accountSnapshot(&pool[j]).InvitePause != nil {
				invitesPaused[pool[j].ID] = true
			}
		}
		if preview != uuid.Nil && !attached {
			return nil, errNotFound
		}
		groups, err := repo.SocialDemand(ctx, org, c.ID, account, until)
		if err != nil {
			return nil, err
		}
		for j := range pool {
			a := &pool[j]
			if !sendable(a) || account != uuid.Nil && a.ID != account {
				continue
			}
			rows := demandOnSender(c, groups, pool, invitesPaused, a, now, until)
			if len(rows) == 0 {
				continue
			}
			sender := out[a.ID]
			sender.AccountID = a.GraphKitID
			for _, row := range rows {
				sender.Campaigns = append(sender.Campaigns, row)
			}
			out[a.ID] = sender
		}
	}
	return out, nil
}

// A contact bound to an account stays there. Divide the remaining candidates
// over connected senders on the same channel, once per group. Only the next
// window is advertised. The following pass advances it as windows close.
func demandOnSender(c *models.Campaign, groups map[repository.SocialDemandGroup]int, pool []models.SocialAccount, invitesPaused map[uuid.UUID]bool, a *models.SocialAccount, now, until time.Time) map[string]graphkit.SocialDemand {
	var index, total, inviteIndex, inviteTotal int
	for i := range pool {
		if pool[i].Channel == a.Channel && sendable(&pool[i]) {
			if pool[i].ID == a.ID {
				index = total
				inviteIndex = inviteTotal
			}
			total++
			if !invitesPaused[pool[i].ID] {
				inviteTotal++
			}
		}
	}
	type candidate struct {
		action     string
		start, end time.Time
		quantity   int
	}
	var windows []candidate
	for g, n := range groups {
		if g.Channel != a.Channel || g.Bound != uuid.Nil && g.Bound != a.ID {
			continue
		}
		if g.AllocationOnly {
			windows = append(windows, candidate{g.Action, now, until, 0})
			continue
		}
		slot, count := index, total
		if g.Action == graphkit.ActionInvite {
			if invitesPaused[a.ID] {
				continue
			}
			slot, count = inviteIndex, inviteTotal
		}
		if g.Bound == uuid.Nil {
			if count == 0 {
				continue
			}
			n = (n + count - 1 - slot) / count
			if n == 0 {
				continue
			}
		}
		at := now
		if g.Due.After(at) {
			at = g.Due
		}
		start, end, ok := scheduler.SocialDemandWindow(c, g.Zone, at, until)
		if !ok {
			continue
		}
		windows = append(windows, candidate{g.Action, start, end, n})
	}
	// A later window can overlap the first through an intermediate window.
	// Process them in time order so the map's iteration order cannot drop it.
	slices.SortFunc(windows, func(a, b candidate) int { return a.start.Compare(b.start) })
	byAction := map[string]graphkit.SocialDemand{}
	for _, w := range windows {
		row, exists := byAction[w.action]
		if exists && w.quantity == 0 {
			continue
		}
		if !exists || row.Quantity == 0 {
			name := c.Name
			if len(name) > 500 {
				name = ""
			}
			row = graphkit.SocialDemand{
				CampaignID: c.ID.String(), Name: name, Action: w.action,
				StartsAt: w.start, EndsAt: w.end, Priority: c.Priority,
				AllocationMode: c.AllocationMode, AllocationWeight: c.AllocationWeight, ReservedSlots: c.ReservedSlots,
			}
		}
		if !w.start.Before(row.EndsAt) {
			continue
		}
		if w.end.After(row.EndsAt) {
			row.EndsAt = w.end
		}
		row.Quantity = min(10000000, row.Quantity+w.quantity)
		byAction[w.action] = row
	}
	return byAction
}

// Capacity accepts only the caller's Warmbly ids. Resolve campaign names locally
// so a linked GraphKit workspace never grants access to a different campaign.
func (s *Service) Capacity(ctx context.Context, org, id, preview uuid.UUID) (*graphkit.SocialCapacity, error) {
	a, err := s.live(ctx, org, id)
	if err != nil {
		return nil, err
	}
	api, err := s.resolveAPI(ctx, org)
	if err != nil {
		return nil, errUnavailable
	}
	client, ok := api.API.(graphkit.SocialCapacityAPI)
	if !ok {
		return nil, errUnavailable
	}
	repo, ok := s.Repo.(demandRepository)
	if !ok {
		return nil, errUnavailable
	}
	var out *graphkit.SocialCapacity
	if preview != uuid.Nil {
		plans, planErr := s.demandFor(ctx, repo, org, preview, id)
		if planErr != nil {
			return nil, planErr
		}
		if len(plans[id].Campaigns) == 0 {
			// The sender is unavailable or the campaign has no steps on this channel.
			zone := accountSnapshot(a).Timezone
			if _, err := time.LoadLocation(zone); err != nil || zone == "" {
				zone = "UTC"
			}
			empty := &graphkit.SocialCapacity{AccountID: id.String(), Timezone: zone, Status: a.Status, AsOf: s.now()}
			empty.Actions, empty.Campaigns, empty.Queue = nonNil(empty.Actions), nonNil(empty.Campaigns), nonNil(empty.Queue)
			return empty, nil
		}
		out, err = client.PreviewSocialCapacity(ctx, ext(org), a.GraphKitID, plans[id].Campaigns, opKey("capacity-preview"))
	} else {
		out, err = client.SocialCapacity(ctx, ext(org), a.GraphKitID)
	}
	if err != nil {
		return nil, s.upstream(ctx, "social.capacity", err)
	}
	s.noteCapacity(a.ID, api.source)
	out.AccountID = id.String()
	var ids []uuid.UUID
	for _, row := range out.Campaigns {
		if cid, err := uuid.Parse(row.CampaignID); err == nil {
			ids = append(ids, cid)
		}
	}
	names, err := repo.SocialCampaignNames(ctx, org, ids)
	if err != nil {
		return nil, err
	}
	name := func(cid string) (string, string) {
		if n, ok := names[cid]; ok {
			return cid, n
		}
		return "other", "Other campaigns"
	}
	for i := range out.Campaigns {
		row := &out.Campaigns[i]
		row.CampaignID, row.Name = name(row.CampaignID)
	}
	for i := range out.Queue {
		item := &out.Queue[i]
		item.CampaignID, item.Name = name(item.CampaignID)
	}
	return out, nil
}
