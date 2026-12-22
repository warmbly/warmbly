package social

import (
	"cmp"
	"context"
	"encoding/json"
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
	WithSocialDemandSnapshot(context.Context, uuid.UUID, bool, func(context.Context, repository.SocialSource, int64) error) error
	QueuedSocialAllocations(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, uuid.UUID) (map[repository.SocialAllocationKey]repository.QueuedSocialAllocation, error)
	DemandOrganizations(context.Context, uuid.UUID) ([]uuid.UUID, error)
	DemandCampaigns(context.Context, uuid.UUID, uuid.UUID) ([]models.Campaign, error)
	SocialDemand(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, time.Time) (map[repository.SocialDemandGroup]int, error)
	SocialFollowUp(context.Context, models.SocialStepRequest, uuid.UUID) (bool, error)
	SocialCampaignNames(context.Context, uuid.UUID, []uuid.UUID) (map[string]string, error)
}

func (s *Service) attributeStep(ctx context.Context, req models.SocialStepRequest, a *models.SocialAccount, in *graphkit.ActionInput) {
	repo, ok := s.Repo.(demandRepository)
	if !ok {
		return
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

// Reconcile even when the last campaign was paused or detached. The upstream
// snapshot also expires after 30 minutes if this instance is taken offline.
func (s *Service) reconcileDemand(ctx context.Context) error {
	repo, ok := s.Repo.(demandRepository)
	if !ok {
		return nil
	}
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
	// If the link changed during collection, discard the entire snapshot.
	// Recapture once, then leave further changes to periodic reconciliation.
	err := s.publishDemandSnapshot(ctx, repo, org)
	if errors.Is(err, repository.ErrGraphKitWorkspaceConflict) {
		return s.publishDemandSnapshot(ctx, repo, org)
	}
	return err
}

func (s *Service) publishDemandSnapshot(ctx context.Context, repo demandRepository, org uuid.UUID) error {
	var generation int64
	var source repository.SocialSource
	var demand map[uuid.UUID]graphkit.SocialAccountDemand
	err := repo.WithSocialDemandSnapshot(ctx, org, true, func(snapshot context.Context, captured repository.SocialSource, version int64) error {
		source, generation = captured, version
		var readErr error
		demand, readErr = s.demandFor(snapshot, repo, org, source.ConnectionID, uuid.Nil, uuid.Nil)
		return readErr
	})
	if err != nil || generation == 0 {
		return err
	}
	accounts, omitted, err := fitSocialDemand(demand)
	if err != nil {
		return err
	}
	api, err := s.resolveAPI(ctx, org)
	if err != nil {
		return nil
	}
	if api.source != source {
		return repository.ErrGraphKitWorkspaceConflict
	}
	client, ok := api.API.(graphkit.SocialCapacityAPI)
	if !ok {
		return nil
	}
	updated, err := client.ReplaceSocialDemand(ctx, ext(org), generation, accounts, opKey("demand"))
	if ge, ok := graphkit.AsError(err); ok && ge.Status == http.StatusNotFound && ge.Code == graphkit.CodeNotFound {
		return nil // Older GraphKit without the optional planner.
	}
	if err == nil && updated && omitted > 0 {
		log.Warn().Str("organization_id", org.String()).Int("omitted_forecasts", omitted).
			Msg("social: cleared sender forecasts that exceeded the GraphKit snapshot limits")
	}
	return err
}

// Reserve room for every accepted action's allocation before adding forecasts.
// Upgrade senders to complete forecasts only. A partial split would distort shares.
func fitSocialDemand(demand map[uuid.UUID]graphkit.SocialAccountDemand) ([]graphkit.SocialAccountDemand, int, error) {
	type candidate struct {
		full, policy graphkit.SocialAccountDemand
		extraBytes   int
	}
	// Include a comma per account and reserve the envelope with a 19-digit generation.
	bytesLeft, rowsLeft := (1<<20)-64, 10000
	candidates := make([]candidate, 0, len(demand))
	for _, a := range demand {
		policy := graphkit.SocialAccountDemand{AccountID: a.AccountID}
		for _, row := range a.Campaigns {
			if row.KeepAllocation {
				row.Quantity, row.Name = 0, ""
				policy.Campaigns = append(policy.Campaigns, row)
			}
		}
		size := 0
		if len(policy.Campaigns) > 0 {
			b, err := json.Marshal(policy)
			if err != nil {
				return nil, 0, err
			}
			size = len(b) + 1
			bytesLeft -= size
			rowsLeft -= len(policy.Campaigns)
			if len(policy.Campaigns) > 500 || bytesLeft < 0 || rowsLeft < 0 {
				// Do not replace a valid snapshot with one missing queued-work policy.
				return nil, 0, errors.New("social: queued allocations exceed GraphKit snapshot limits")
			}
		}
		b, err := json.Marshal(a)
		if err != nil {
			return nil, 0, err
		}
		candidates = append(candidates, candidate{a, policy, len(b) + 1 - size})
	}
	slices.SortFunc(candidates, func(a, b candidate) int {
		return cmp.Or(cmp.Compare(a.extraBytes, b.extraBytes), cmp.Compare(a.full.AccountID, b.full.AccountID))
	})
	accounts := make([]graphkit.SocialAccountDemand, 0, len(candidates))
	omitted := 0
	for _, c := range candidates {
		extraRows := len(c.full.Campaigns) - len(c.policy.Campaigns)
		if len(c.full.Campaigns) > 500 || c.extraBytes > bytesLeft || extraRows > rowsLeft {
			if len(c.policy.Campaigns) > 0 {
				accounts = append(accounts, c.policy)
			}
			omitted++
			continue
		}
		accounts = append(accounts, c.full)
		bytesLeft -= c.extraBytes
		rowsLeft -= extraRows
	}
	return accounts, omitted, nil
}

func (s *Service) demandFor(ctx context.Context, repo demandRepository, org, connection, preview, account uuid.UUID) (map[uuid.UUID]graphkit.SocialAccountDemand, error) {
	campaigns, err := repo.DemandCampaigns(ctx, org, preview)
	if err != nil {
		return nil, err
	}
	if preview != uuid.Nil && len(campaigns) == 0 {
		return nil, errNotFound
	}
	queued, err := repo.QueuedSocialAllocations(ctx, org, connection, preview, account)
	if err != nil {
		return nil, err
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
				key := repository.SocialAllocationKey{AccountID: a.ID, CampaignID: c.ID, Action: row.Action}
				_, row.KeepAllocation = queued[key]
				delete(queued, key)
				sender.Campaigns = append(sender.Campaigns, row)
			}
			out[a.ID] = sender
		}
	}
	// GraphKit already counts these actions. Publish just their settings,
	// including when no active campaign still lists their original sender.
	for key, policy := range queued {
		sender := out[key.AccountID]
		sender.AccountID = policy.GraphKitID
		sender.Campaigns = append(sender.Campaigns, graphkit.SocialDemand{
			CampaignID: key.CampaignID.String(), Name: demandName(policy.Name), Action: key.Action,
			StartsAt: now, EndsAt: until, KeepAllocation: true, Priority: policy.Priority,
			AllocationMode: policy.Mode, AllocationWeight: policy.Weight, ReservedSlots: policy.Slots,
		})
		out[key.AccountID] = sender
	}
	return out, nil
}

func demandName(name string) string {
	if len(name) > 500 {
		return ""
	}
	return name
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
			row = graphkit.SocialDemand{
				CampaignID: c.ID.String(), Name: demandName(c.Name), Action: w.action,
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
	repo, ok := s.Repo.(demandRepository)
	if !ok {
		return nil, errUnavailable
	}
	var a *models.SocialAccount
	var source repository.SocialSource
	var plans map[uuid.UUID]graphkit.SocialAccountDemand
	err := repo.WithSocialDemandSnapshot(ctx, org, false, func(snapshot context.Context, captured repository.SocialSource, _ int64) error {
		source = captured
		var readErr error
		a, readErr = s.live(snapshot, org, id)
		if readErr == nil && preview != uuid.Nil {
			plans, readErr = s.demandFor(snapshot, repo, org, source.ConnectionID, preview, id)
		}
		return readErr
	})
	if errors.Is(err, repository.ErrGraphKitWorkspaceConflict) {
		return nil, errUnavailable
	}
	if err != nil {
		return nil, err
	}
	api, err := s.resolveAPI(ctx, org)
	if err != nil || api.source != source {
		return nil, errUnavailable
	}
	client, ok := api.API.(graphkit.SocialCapacityAPI)
	if !ok {
		return nil, errUnavailable
	}
	var out *graphkit.SocialCapacity
	if preview != uuid.Nil {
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
