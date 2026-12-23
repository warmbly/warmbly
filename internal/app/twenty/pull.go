package twenty

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

const (
	pullPageSize      = 100
	pullPageLimit     = 5
	edgePullPageLimit = 50
	pullInterval      = 5 * time.Minute
)

// PullDeps contains only the control-plane ports needed by the Twenty mirror.
type PullDeps struct {
	CRM         repository.CRMProviderRepository
	Connections Connections
	Holds       LeadHolder
	Suppress    Suppressor
	Realtime    Realtime
	Cache       *cache.Cache
	// Checkpoints is the durable continuation store used by production pulls.
	// It is optional so offline adapter tests can use the legacy bounded seam.
	Checkpoints repository.TwentyRepository
	// ClientFactory is injectable for offline contract tests. Production uses
	// the origin-pinned REST client below.
	ClientFactory func(origin, token string) (PeopleLister, error)
	OrgClient     func(ctx context.Context, orgID, connectionID uuid.UUID, target *models.TwentyTargetBinding) (*Client, error)
}

// PeopleLister is the read-only page surface used by the puller.
type PeopleLister interface {
	ListPeople(context.Context, int, string) (PeoplePage, error)
}

// PeopleQueryLister is an optional extension for frozen-window, ordered pulls.
type PeopleQueryLister interface {
	QueryPeople(context.Context, QueryOptions) (PeoplePage, error)
}

// Puller mirrors authorized Twenty People into Warmbly contact records. It is
// deliberately read-only against Twenty and never creates provider records.
type Puller struct {
	Deps PullDeps
}

// RunPuller periodically scans workspaces whose selected CRM is Twenty.
func (p *Puller) RunPuller(ctx context.Context) {
	ticker := time.NewTicker(pullInterval)
	defer ticker.Stop()
	for {
		p.PullAll(ctx)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (p *Puller) claim(ctx context.Context, key string, ttl time.Duration) bool {
	if p == nil || p.Deps.Cache == nil {
		return true
	}
	ok, err := p.Deps.Cache.SetNX(ctx, "twenty:lock:"+key, "1", ttl).Result()
	return err == nil && ok
}

func (p *Puller) release(ctx context.Context, key string) {
	if p == nil || p.Deps.Cache == nil {
		return
	}
	_ = p.Deps.Cache.Del(ctx, "twenty:lock:"+key).Err()
}

// PullAll runs one bounded pass. Failures are isolated to their workspace.
func (p *Puller) PullAll(ctx context.Context) {
	if p == nil || p.Deps.CRM == nil || p.Deps.Connections == nil {
		return
	}
	rows, err := p.Deps.CRM.ListProviderOrgs(ctx, provider)
	if err != nil {
		log.Warn().Err(err).Msg("twenty: list pull workspaces")
		return
	}
	for _, row := range rows {
		if ctx.Err() != nil {
			return
		}
		p.PullOrgIsolated(ctx, row.OrganizationID)
	}
}

// PullOrgIsolated runs one bounded Twenty pull for orgID under a distributed
// lease so concurrent periodic and initial pulls cannot overlap.
func (p *Puller) PullOrgIsolated(ctx context.Context, orgID uuid.UUID) {
	if p == nil || orgID == uuid.Nil {
		return
	}
	key := "pull:" + orgID.String()
	if !p.claim(ctx, key, 4*time.Minute) {
		return
	}
	defer func() {
		rctx, rcancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer rcancel()
		p.release(rctx, key)
	}()
	octx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()
	defer func() {
		if r := recover(); r != nil {
			log.Error().Interface("panic", r).Str("organization_id", orgID.String()).Msg("twenty: pull panicked")
		}
	}()
	if err := p.PullOrganization(octx, orgID); err != nil {
		log.Warn().Err(err).Str("organization_id", orgID.String()).Msg("twenty: pull failed")
	}
}

// PullOrganization mirrors at most five pages and records the cursor only after
// each page has been applied. A partial or malformed page leaves the prior
// cursor intact and is reported through the sync cursor error.
func (p *Puller) PullOrganization(ctx context.Context, orgID uuid.UUID) error {
	if orgID == uuid.Nil || p == nil || p.Deps.CRM == nil || p.Deps.Connections == nil {
		return errors.New("Twenty pull scope is incomplete")
	}
	settings, err := p.Deps.CRM.GetSettings(ctx, orgID)
	if err != nil {
		return err
	}
	if settings == nil || settings.Provider != provider || settings.ConnectionID == nil {
		return nil
	}
	target, err := p.Deps.CRM.GetTwentyTarget(ctx, orgID)
	if err != nil {
		return err
	}
	if target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != *settings.ConnectionID {
		return errors.New("Twenty target is not active for sync")
	}
	var client PeopleLister
	if p.Deps.OrgClient != nil {
		client, err = p.Deps.OrgClient(ctx, orgID, *settings.ConnectionID, target)
	} else {
		config, conn, cerr := p.Deps.Connections.ConnectionConfig(ctx, orgID, *settings.ConnectionID)
		if cerr != nil {
			return cerr
		}
		if conn == nil || conn.Provider != models.IntegrationTwenty {
			return errors.New("Twenty connection is unavailable")
		}
		origin, _ := config["origin"].(string)
		apiKey, _ := config["api_key"].(string)
		if p.Deps.ClientFactory != nil {
			client, err = p.Deps.ClientFactory(origin, apiKey)
		} else {
			client, err = NewClientForWorkspace(origin, apiKey, workspaceBudgetKey(target, *settings.ConnectionID), p.Deps.Cache)
		}
	}
	if err != nil {
		return err
	}

	checkpoint, leaseToken, durable, err := p.beginCheckpoint(ctx, orgID, target)
	if err != nil {
		return err
	}
	if durable && checkpoint == nil {
		return nil
	}
	if durable && leaseToken != uuid.Nil {
		defer p.releaseKindLease(orgID, target.Generation, kindPerson, leaseToken)
	}
	now := time.Now().UTC()
	if checkpoint != nil && checkpoint.WindowUpper == nil {
		if checkpoint.CompletedThrough != nil {
			lower := checkpoint.CompletedThrough.Add(-time.Minute).UTC()
			checkpoint.WindowLower = &lower
		}
		checkpoint.WindowUpper = &now
		rev := target.ConfigurationRevision
		checkpoint.QueryRevision = &rev
		if ok, saveErr := p.Deps.Checkpoints.SaveTwentyCheckpoint(ctx, checkpoint, leaseToken); saveErr != nil {
			return saveErr
		} else if !ok {
			return errors.New("Twenty People checkpoint lease was lost")
		}
	}
	after := ""
	if checkpoint != nil {
		after = checkpoint.NextCursor
	}
	seenCursors := make(map[string]struct{})
	if after != "" {
		seenCursors[after] = struct{}{}
	}
	for pageNo := 0; pageNo < pullPageLimit; pageNo++ {
		var page PeoplePage
		if ql, ok := client.(PeopleQueryLister); ok && checkpoint != nil {
			page, err = ql.QueryPeople(ctx, QueryOptions{
				Limit:   pullPageSize,
				After:   after,
				Filter:  windowFilter(checkpoint.WindowLower, checkpoint.WindowUpper),
				OrderBy: "updatedAt[AscNullsFirst],id[AscNullsFirst]",
			})
		} else {
			page, err = client.ListPeople(ctx, pullPageSize, after)
		}
		if err != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, "people", nil, "Twenty People read failed")
			return err
		}
		if len(page.Data.People) == 0 && page.PageInfo.HasNextPage {
			return errors.New("Twenty People returned an empty nonterminal page")
		}
		if checkpoint != nil {
			checkpoint.NextCursor = page.PageInfo.EndCursor
			if n := len(page.Data.People); n > 0 {
				last := page.Data.People[n-1]
				if last.ID != uuid.Nil {
					id := last.ID
					checkpoint.LastRecordID = &id
				}
				if last.UpdatedAt != nil {
					ts := last.UpdatedAt.UTC()
					checkpoint.LastUpdatedAt = &ts
				}
			}
			if !page.PageInfo.HasNextPage {
				checkpoint.NextCursor = ""
				if checkpoint.WindowUpper != nil {
					completed := *checkpoint.WindowUpper
					checkpoint.CompletedThrough = &completed
				} else {
					checkpoint.CompletedThrough = &now
				}
				checkpoint.WindowLower = nil
				checkpoint.WindowUpper = nil
			}
			ok, saveErr := p.Deps.Checkpoints.WithTwentyCheckpoint(ctx, checkpoint, leaseToken, func(mctx context.Context, tx pgx.Tx) error {
				return p.applyPeoplePageTx(mctx, tx, orgID, page.Data.People)
			})
			if saveErr != nil {
				_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, "people", nil, "Twenty People mirror failed")
				return saveErr
			}
			if !ok {
				return errors.New("Twenty People checkpoint lease was lost")
			}
			if len(page.Data.People) > 0 && p.Deps.Realtime != nil {
				p.Deps.Realtime.PublishCRMSynced(ctx, orgID, []string{kindContact}, "")
			}
			if !page.PageInfo.HasNextPage && checkpoint.CompletedThrough != nil {
				_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, "people", checkpoint.CompletedThrough, "")
			}
		} else {
			if err := p.applyPeoplePageTx(ctx, nil, orgID, page.Data.People); err != nil {
				_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, "people", nil, "Twenty People mirror failed")
				return err
			}
			if len(page.Data.People) > 0 && p.Deps.Realtime != nil {
				p.Deps.Realtime.PublishCRMSynced(ctx, orgID, []string{kindContact}, "")
			}
			if err := p.Deps.CRM.SetCursor(ctx, orgID, provider, "people", &now, ""); err != nil {
				return err
			}
		}
		if !page.PageInfo.HasNextPage {
			if durable {
				return p.pullSecondaryObjects(ctx, orgID, target, settings, client)
			}
			return nil
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return errors.New("Twenty People cursor did not advance")
		}
		if _, seen := seenCursors[page.PageInfo.EndCursor]; seen {
			return errors.New("Twenty People cursor repeated within pass")
		}
		seenCursors[page.PageInfo.EndCursor] = struct{}{}
		after = page.PageInfo.EndCursor
	}
	if durable {
		return p.pullSecondaryObjects(ctx, orgID, target, settings, client)
	}
	return errors.New("Twenty people pull exceeded its page bound")
}

func (p *Puller) pullSecondaryObjects(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, settings *repository.CRMSettingsRow, lister PeopleLister) error {
	c, ok := lister.(*Client)
	if !ok || c == nil || p.Deps.Checkpoints == nil {
		return nil
	}
	if err := p.pullCompanies(ctx, orgID, target, c); err != nil {
		return err
	}
	if err := p.pullOpportunities(ctx, orgID, target, settings, c); err != nil {
		return err
	}
	if err := p.pullTaskTargets(ctx, orgID, target, c); err != nil {
		return err
	}
	if err := p.pullNoteTargets(ctx, orgID, target, c); err != nil {
		return err
	}
	if err := p.pullTasks(ctx, orgID, target, c); err != nil {
		return err
	}
	if err := p.pullNotes(ctx, orgID, target, c); err != nil {
		return err
	}
	return nil
}

func (p *Puller) pullCompanies(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, c *Client) error {
	cp, lease, ok, err := p.beginKindCheckpoint(ctx, orgID, target, kindCompany)
	if err != nil || !ok {
		return err
	}
	if lease != uuid.Nil {
		defer p.releaseKindLease(orgID, target.Generation, kindCompany, lease)
	}
	if err := p.prepareWindow(ctx, cp, lease, target.ConfigurationRevision); err != nil {
		return err
	}
	after := cp.NextCursor
	for pageNo := 0; pageNo < pullPageLimit; pageNo++ {
		page, err := c.QueryCompanies(ctx, QueryOptions{
			Limit:   pullPageSize,
			After:   after,
			Filter:  windowFilter(cp.WindowLower, cp.WindowUpper),
			OrderBy: "updatedAt[AscNullsFirst],id[AscNullsFirst]",
		})
		if err != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindCompany, nil, "Twenty Company read failed")
			return err
		}
		activeCompanies := make([]Company, 0, len(page.Data))
		var deletedCompanies []string
		for _, co := range page.Data {
			if co.DeletedAt != nil {
				if co.ID != uuid.Nil {
					deletedCompanies = append(deletedCompanies, co.ID.String())
				}
				continue
			}
			activeCompanies = append(activeCompanies, co)
		}
		set, err := BuildCompanyMirrorSet(orgID, activeCompanies)
		if err != nil {
			return err
		}
		set.DeletedCompanies = deletedCompanies
		advanceCheckpointWindow(cp, page.PageInfo)
		committed, saveErr := p.Deps.Checkpoints.WithTwentyCheckpoint(ctx, cp, lease, func(mctx context.Context, tx pgx.Tx) error {
			return ApplyMirrorSet(mctx, tx, p.Deps.CRM, orgID, set)
		})
		if saveErr != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindCompany, nil, "Twenty Company mirror failed")
			return saveErr
		}
		if !committed {
			return errors.New("Twenty company checkpoint lease was lost")
		}
		if !page.PageInfo.HasNextPage {
			if cp.CompletedThrough != nil {
				_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindCompany, cp.CompletedThrough, "")
			}
			return nil
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return errors.New("Twenty Company cursor did not advance")
		}
		after = page.PageInfo.EndCursor
	}
	return nil
}

func (p *Puller) pullOpportunities(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, settings *repository.CRMSettingsRow, c *Client) error {
	cp, lease, ok, err := p.beginKindCheckpoint(ctx, orgID, target, kindOpportunity)
	if err != nil || !ok {
		return err
	}
	if lease != uuid.Nil {
		defer p.releaseKindLease(orgID, target.Generation, kindOpportunity, lease)
	}
	if err := p.prepareWindow(ctx, cp, lease, target.ConfigurationRevision); err != nil {
		return err
	}
	hadCompletedWindow := cp.CompletedThrough != nil
	pipelineID, err := p.Deps.CRM.MirrorPipeline(ctx, orgID, provider, "twenty:default", "Twenty Pipeline", 0)
	if err != nil {
		return err
	}
	stageMap := map[string]uuid.UUID{}
	for idx, stage := range []string{"NEW", "SCREENING", "MEETING", "PROPOSAL", "CUSTOMER"} {
		var meta map[string]any
		if stage == "CUSTOMER" {
			meta = map[string]any{"closed": true, "won": true}
		}
		sid, serr := p.Deps.CRM.MirrorStage(ctx, orgID, pipelineID, provider, stage, stage, "#64748b", idx, meta)
		if serr != nil {
			return serr
		}
		if sid == uuid.Nil {
			return errors.New("Twenty default stage mirror returned nil id")
		}
		stageMap[stage] = sid
	}
	after := cp.NextCursor
	for pageNo := 0; pageNo < pullPageLimit; pageNo++ {
		page, err := c.QueryOpportunities(ctx, QueryOptions{
			Limit:   pullPageSize,
			After:   after,
			Filter:  windowFilter(cp.WindowLower, cp.WindowUpper),
			OrderBy: "updatedAt[AscNullsFirst],id[AscNullsFirst]",
		})
		if err != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindOpportunity, nil, "Twenty Opportunity read failed")
			return err
		}
		for _, opp := range page.Data {
			if opp.DeletedAt != nil || opp.Stage == "" {
				continue
			}
			if _, exists := stageMap[opp.Stage]; !exists {
				sid, serr := p.Deps.CRM.MirrorStage(ctx, orgID, pipelineID, provider, opp.Stage, opp.Stage, "#64748b", len(stageMap), nil)
				if serr != nil {
					return serr
				}
				if sid == uuid.Nil {
					return errors.New("Twenty custom stage mirror returned nil id")
				}
				stageMap[opp.Stage] = sid
			}
		}
		set, err := BuildOpportunityMirrorSet(ctx, p.Deps.CRM, orgID, pipelineID, stageMap, page.Data)
		if err != nil {
			return err
		}
		advanceCheckpointWindow(cp, page.PageInfo)
		var newContacts []uuid.UUID
		committed, saveErr := p.Deps.Checkpoints.WithTwentyCheckpoint(ctx, cp, lease, func(mctx context.Context, tx pgx.Tx) error {
			for _, d := range set.Deals {
				_, created, derr := p.Deps.CRM.MirrorDealTx(mctx, tx, d)
				if derr != nil {
					return derr
				}
				if created && d.ContactID != nil {
					newContacts = append(newContacts, *d.ContactID)
				}
			}
			for _, extID := range set.DeletedDeals {
				if derr := p.Deps.CRM.DeleteMirroredTx(mctx, tx, orgID, provider, models.CRMObjectDeal, extID); derr != nil {
					return derr
				}
			}
			return nil
		})
		if saveErr != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindOpportunity, nil, "Twenty Opportunity mirror failed")
			return saveErr
		}
		if !committed {
			return errors.New("Twenty opportunity checkpoint lease was lost")
		}
		if hadCompletedWindow && p.Deps.Holds != nil && settings != nil && settings.Config.ExitRules.DealCreated {
			for _, cid := range newContacts {
				if _, herr := p.Deps.Holds.HoldLeadEverywhere(ctx, cid, nil, "Opportunity opened in Twenty", "crm"); herr != nil {
					_ = p.Deps.CRM.EnqueueJob(ctx, &models.CRMSyncJob{
						OrganizationID: orgID,
						Provider:       provider,
						Kind:           "hold_lead_deal_created",
						DedupeKey:      "twenty:hold:deal:" + cid.String(),
						Subject:        "Hold lead after Twenty opportunity",
						Payload:        map[string]any{"contact_id": cid.String(), "reason": "Opportunity opened in Twenty"},
					})
				}
			}
		}
		if (len(set.Deals) > 0 || len(set.DeletedDeals) > 0) && p.Deps.Realtime != nil {
			p.Deps.Realtime.PublishCRMSynced(ctx, orgID, []string{"deal", "pipeline"}, "")
		}
		if !page.PageInfo.HasNextPage {
			if cp.CompletedThrough != nil {
				_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindOpportunity, cp.CompletedThrough, "")
			}
			return nil
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return errors.New("Twenty Opportunity cursor did not advance")
		}
		after = page.PageInfo.EndCursor
	}
	return nil
}

func (p *Puller) pullNotes(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, c *Client) error {
	cp, lease, ok, err := p.beginKindCheckpoint(ctx, orgID, target, kindNote)
	if err != nil || !ok {
		return err
	}
	if lease != uuid.Nil {
		defer p.releaseKindLease(orgID, target.Generation, kindNote, lease)
	}
	if err := p.prepareWindow(ctx, cp, lease, target.ConfigurationRevision); err != nil {
		return err
	}
	actor, _ := p.Deps.CRM.FallbackActor(ctx, orgID)
	after := cp.NextCursor
	for pageNo := 0; pageNo < pullPageLimit; pageNo++ {
		page, err := c.QueryNotes(ctx, QueryOptions{
			Limit:   pullPageSize,
			After:   after,
			Filter:  windowFilter(cp.WindowLower, cp.WindowUpper),
			OrderBy: "updatedAt[AscNullsFirst],id[AscNullsFirst]",
		})
		if err != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindNote, nil, "Twenty Note read failed")
			return err
		}
		set, err := BuildNoteMirrorSet(ctx, p.Deps.CRM, p.Deps.Checkpoints, orgID, target.Generation, actor, page.Data)
		if err != nil {
			return err
		}
		for _, deferredNoteID := range set.DeferredNotes {
			_ = p.Deps.CRM.EnqueueJob(ctx, &models.CRMSyncJob{
				OrganizationID: orgID,
				Provider:       provider,
				Kind:           models.CRMJobRefreshObject,
				DedupeKey:      "twenty:refresh:note:" + deferredNoteID.String(),
				Subject:        "Hydrate deferred note " + deferredNoteID.String(),
				Payload:        map[string]any{"object_type": kindNote, "external_id": deferredNoteID.String(), "event": "note.updated"},
				NextAttemptAt:  time.Now().Add(30 * time.Second),
			})
		}
		advanceCheckpointWindow(cp, page.PageInfo)
		committed, saveErr := p.Deps.Checkpoints.WithTwentyCheckpoint(ctx, cp, lease, func(mctx context.Context, tx pgx.Tx) error {
			return ApplyMirrorSet(mctx, tx, p.Deps.CRM, orgID, set)
		})
		if saveErr != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindNote, nil, "Twenty Note mirror failed")
			return saveErr
		}
		if !committed {
			return errors.New("Twenty note checkpoint lease was lost")
		}
		if (len(set.Notes) > 0 || len(set.DeletedNotes) > 0) && p.Deps.Realtime != nil {
			p.Deps.Realtime.PublishCRMSynced(ctx, orgID, []string{kindNote}, "")
		}
		if !page.PageInfo.HasNextPage {
			if cp.CompletedThrough != nil {
				_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindNote, cp.CompletedThrough, "")
			}
			return nil
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return errors.New("Twenty Note cursor did not advance")
		}
		after = page.PageInfo.EndCursor
	}
	return nil
}

func (p *Puller) pullTasks(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, c *Client) error {
	cp, lease, ok, err := p.beginKindCheckpoint(ctx, orgID, target, kindTask)
	if err != nil || !ok {
		return err
	}
	if lease != uuid.Nil {
		defer p.releaseKindLease(orgID, target.Generation, kindTask, lease)
	}
	if err := p.prepareWindow(ctx, cp, lease, target.ConfigurationRevision); err != nil {
		return err
	}
	actor, _ := p.Deps.CRM.FallbackActor(ctx, orgID)
	after := cp.NextCursor
	for pageNo := 0; pageNo < pullPageLimit; pageNo++ {
		page, err := c.QueryTasks(ctx, QueryOptions{
			Limit:   pullPageSize,
			After:   after,
			Filter:  windowFilter(cp.WindowLower, cp.WindowUpper),
			OrderBy: "updatedAt[AscNullsFirst],id[AscNullsFirst]",
		})
		if err != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindTask, nil, "Twenty Task read failed")
			return err
		}
		set, err := BuildTaskMirrorSet(ctx, p.Deps.CRM, p.Deps.Checkpoints, orgID, target.Generation, actor, page.Data)
		if err != nil {
			return err
		}
		advanceCheckpointWindow(cp, page.PageInfo)
		committed, saveErr := p.Deps.Checkpoints.WithTwentyCheckpoint(ctx, cp, lease, func(mctx context.Context, tx pgx.Tx) error {
			return ApplyMirrorSet(mctx, tx, p.Deps.CRM, orgID, set)
		})
		if saveErr != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindTask, nil, "Twenty Task mirror failed")
			return saveErr
		}
		if !committed {
			return errors.New("Twenty task checkpoint lease was lost")
		}
		if (len(set.Tasks) > 0 || len(set.DeletedTasks) > 0) && p.Deps.Realtime != nil {
			p.Deps.Realtime.PublishCRMSynced(ctx, orgID, []string{kindTask}, "")
		}
		if !page.PageInfo.HasNextPage {
			if cp.CompletedThrough != nil {
				_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindTask, cp.CompletedThrough, "")
			}
			return nil
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return errors.New("Twenty Task cursor did not advance")
		}
		after = page.PageInfo.EndCursor
	}
	return nil
}

func (p *Puller) pullTaskTargets(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, c *Client) error {
	cp, lease, ok, err := p.beginKindCheckpoint(ctx, orgID, target, kindTaskTarget)
	if err != nil || !ok {
		return err
	}
	if lease != uuid.Nil {
		defer p.releaseKindLease(orgID, target.Generation, kindTaskTarget, lease)
	}
	after := cp.NextCursor
	var seenEdges []uuid.UUID
	var scanStart *time.Time
	if after == "" {
		// Buffer 5s behind local wall clock so Postgres NOW() on upserted edges
		// is never treated as older than scanStart due to clock skew.
		now := time.Now().UTC().Add(-5 * time.Second)
		scanStart = &now
		cp.WindowLower = scanStart
	} else {
		scanStart = cp.WindowLower
	}
	for pageNo := 0; pageNo < edgePullPageLimit; pageNo++ {
		page, err := c.QueryTaskTargets(ctx, QueryOptions{Limit: pullPageSize, After: after, OrderBy: "id[AscNullsFirst]"})
		if err != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindTaskTarget, nil, "Twenty task_target read failed")
			return err
		}
		set := &MirrorWriteSet{}
		for _, tt := range page.Data {
			tkind, tid := targetKindAndID(tt.TargetPersonID, tt.TargetCompanyID, tt.TargetOpportunityID)
			if tt.ID == uuid.Nil || tt.TaskID == uuid.Nil || tid == uuid.Nil {
				continue
			}
			seenEdges = append(seenEdges, tt.ID)
			set.RelationLinks = append(set.RelationLinks, &models.TwentyRelationLink{
				OrganizationID: orgID,
				Generation:     target.Generation,
				Kind:           kindTaskTarget,
				ParentRemoteID: tt.TaskID,
				TargetKind:     tkind,
				TargetRemoteID: tid,
				EdgeRemoteID:   tt.ID,
				VersionDigest:  VersionDigest(tt),
			})
		}
		now := time.Now().UTC()
		cp.NextCursor = page.PageInfo.EndCursor
		if !page.PageInfo.HasNextPage {
			cp.NextCursor = ""
			cp.CompletedThrough = &now
			cp.WindowLower = nil
		}
		committed, saveErr := p.Deps.Checkpoints.WithTwentyCheckpoint(ctx, cp, lease, func(mctx context.Context, tx pgx.Tx) error {
			if err := ApplyMirrorSet(mctx, tx, p.Deps.CRM, orgID, set); err != nil {
				return err
			}
			if !page.PageInfo.HasNextPage && scanStart != nil && pageNo == 0 && after == "" {
				return p.Deps.Checkpoints.ArchiveStaleTwentyRelationLinksTx(mctx, tx, orgID, target.Generation, kindTaskTarget, seenEdges)
			}
			return nil
		})
		if saveErr != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindTaskTarget, nil, "Twenty task_target mirror failed")
			return saveErr
		}
		if !committed {
			return errors.New("Twenty task_target checkpoint lease was lost")
		}
		if !page.PageInfo.HasNextPage {
			if scanStart != nil && (pageNo > 0 || after != "") {
				// Multi-page or multi-pass scan finished: archive only edges not updated since scanStart.
				if aerr := p.Deps.Checkpoints.ArchiveStaleTwentyRelationLinksBeforeTx(ctx, orgID, target.Generation, kindTaskTarget, *scanStart); aerr != nil {
					return aerr
				}
			}
			if cp.CompletedThrough != nil {
				_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindTaskTarget, cp.CompletedThrough, "")
			}
			return nil
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return errors.New("Twenty task_target cursor did not advance")
		}
		after = page.PageInfo.EndCursor
	}
	return nil
}

func (p *Puller) pullNoteTargets(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, c *Client) error {
	cp, lease, ok, err := p.beginKindCheckpoint(ctx, orgID, target, kindNoteTarget)
	if err != nil || !ok {
		return err
	}
	if lease != uuid.Nil {
		defer p.releaseKindLease(orgID, target.Generation, kindNoteTarget, lease)
	}
	after := cp.NextCursor
	var seenEdges []uuid.UUID
	var scanStart *time.Time
	if after == "" {
		// Buffer 5s behind local wall clock so Postgres NOW() on upserted edges
		// is never treated as older than scanStart due to clock skew.
		now := time.Now().UTC().Add(-5 * time.Second)
		scanStart = &now
		cp.WindowLower = scanStart
	} else {
		scanStart = cp.WindowLower
	}
	for pageNo := 0; pageNo < edgePullPageLimit; pageNo++ {
		page, err := c.QueryNoteTargets(ctx, QueryOptions{Limit: pullPageSize, After: after, OrderBy: "id[AscNullsFirst]"})
		if err != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindNoteTarget, nil, "Twenty note_target read failed")
			return err
		}
		set := &MirrorWriteSet{}
		for _, nt := range page.Data {
			tkind, tid := targetKindAndID(nt.TargetPersonID, nt.TargetCompanyID, nt.TargetOpportunityID)
			if nt.ID == uuid.Nil || nt.NoteID == uuid.Nil || tid == uuid.Nil {
				continue
			}
			seenEdges = append(seenEdges, nt.ID)
			set.RelationLinks = append(set.RelationLinks, &models.TwentyRelationLink{
				OrganizationID: orgID,
				Generation:     target.Generation,
				Kind:           kindNoteTarget,
				ParentRemoteID: nt.NoteID,
				TargetKind:     tkind,
				TargetRemoteID: tid,
				EdgeRemoteID:   nt.ID,
				VersionDigest:  VersionDigest(nt),
			})
		}
		now := time.Now().UTC()
		cp.NextCursor = page.PageInfo.EndCursor
		if !page.PageInfo.HasNextPage {
			cp.NextCursor = ""
			cp.CompletedThrough = &now
			cp.WindowLower = nil
		}
		committed, saveErr := p.Deps.Checkpoints.WithTwentyCheckpoint(ctx, cp, lease, func(mctx context.Context, tx pgx.Tx) error {
			if err := ApplyMirrorSet(mctx, tx, p.Deps.CRM, orgID, set); err != nil {
				return err
			}
			if !page.PageInfo.HasNextPage && scanStart != nil && pageNo == 0 && after == "" {
				return p.Deps.Checkpoints.ArchiveStaleTwentyRelationLinksTx(mctx, tx, orgID, target.Generation, kindNoteTarget, seenEdges)
			}
			return nil
		})
		if saveErr != nil {
			_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindNoteTarget, nil, "Twenty note_target mirror failed")
			return saveErr
		}
		if !committed {
			return errors.New("Twenty note_target checkpoint lease was lost")
		}
		if !page.PageInfo.HasNextPage {
			if scanStart != nil && (pageNo > 0 || after != "") {
				if aerr := p.Deps.Checkpoints.ArchiveStaleTwentyRelationLinksBeforeTx(ctx, orgID, target.Generation, kindNoteTarget, *scanStart); aerr != nil {
					return aerr
				}
			}
			if cp.CompletedThrough != nil {
				_ = p.Deps.CRM.SetCursor(ctx, orgID, provider, kindNoteTarget, cp.CompletedThrough, "")
			}
			return nil
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return errors.New("Twenty note_target cursor did not advance")
		}
		after = page.PageInfo.EndCursor
	}
	return nil
}

func (p *Puller) releaseKindLease(orgID uuid.UUID, generation int64, kind string, lease uuid.UUID) {
	if p == nil || p.Deps.Checkpoints == nil || lease == uuid.Nil {
		return
	}
	if rel, ok := p.Deps.Checkpoints.(interface {
		ReleaseTwentyCheckpoint(context.Context, uuid.UUID, int64, string, uuid.UUID) error
	}); ok {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = rel.ReleaseTwentyCheckpoint(ctx, orgID, generation, kind, lease)
	}
}

func (p *Puller) beginKindCheckpoint(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, kind string) (*models.TwentyPullCheckpoint, uuid.UUID, bool, error) {
	cp, err := p.Deps.Checkpoints.GetTwentyCheckpoint(ctx, orgID, target.Generation, kind)
	if err != nil {
		return nil, uuid.Nil, false, err
	}
	if cp == nil {
		cp = &models.TwentyPullCheckpoint{OrganizationID: orgID, Generation: target.Generation, ObjectKind: kind}
	}
	lease, claimed, err := p.Deps.Checkpoints.ClaimTwentyCheckpoint(ctx, cp, 5*time.Minute)
	return cp, lease, claimed, err
}

func (p *Puller) prepareWindow(ctx context.Context, cp *models.TwentyPullCheckpoint, lease uuid.UUID, rev int64) error {
	if cp == nil || cp.WindowUpper != nil {
		return nil
	}
	now := time.Now().UTC()
	// Buffer WindowUpper slightly ahead to absorb local/remote clock skew and
	// advance CompletedThrough to `now` (not the future buffer) when finished.
	upper := now.Add(5 * time.Second)
	if cp.CompletedThrough != nil {
		lower := cp.CompletedThrough.Add(-time.Minute).UTC()
		cp.WindowLower = &lower
	}
	cp.WindowUpper = &upper
	cp.QueryRevision = &rev
	ok, err := p.Deps.Checkpoints.SaveTwentyCheckpoint(ctx, cp, lease)
	if err != nil {
		return err
	}
	if !ok {
		return errors.New("Twenty checkpoint lease was lost")
	}
	return nil
}

func advanceCheckpointWindow(cp *models.TwentyPullCheckpoint, pi PageInfo) {
	cp.NextCursor = pi.EndCursor
	if pi.HasNextPage {
		return
	}
	cp.NextCursor = ""
	now := time.Now().UTC()
	if cp.WindowUpper != nil && !cp.WindowUpper.After(now) {
		completed := *cp.WindowUpper
		cp.CompletedThrough = &completed
	} else {
		cp.CompletedThrough = &now
	}
	cp.WindowLower = nil
	cp.WindowUpper = nil
}

func targetKindAndID(person, company, opp *uuid.UUID) (string, uuid.UUID) {
	if person != nil && *person != uuid.Nil {
		return kindPerson, *person
	}
	if company != nil && *company != uuid.Nil {
		return kindCompany, *company
	}
	if opp != nil && *opp != uuid.Nil {
		return kindOpportunity, *opp
	}
	return "", uuid.Nil
}

func (p *Puller) beginCheckpoint(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding) (*models.TwentyPullCheckpoint, uuid.UUID, bool, error) {
	if p.Deps.Checkpoints == nil {
		return nil, uuid.Nil, false, nil
	}
	checkpoint, err := p.Deps.Checkpoints.GetTwentyCheckpoint(ctx, orgID, target.Generation, kindPerson)
	if err != nil {
		return nil, uuid.Nil, true, err
	}
	if checkpoint == nil {
		checkpoint = &models.TwentyPullCheckpoint{OrganizationID: orgID, Generation: target.Generation, ObjectKind: kindPerson}
	}
	leaseToken, claimed, err := p.Deps.Checkpoints.ClaimTwentyCheckpoint(ctx, checkpoint, 5*time.Minute)
	if err != nil {
		return nil, uuid.Nil, true, err
	}
	if !claimed {
		return nil, uuid.Nil, true, nil
	}
	return checkpoint, leaseToken, true, nil
}

func windowFilter(lower, upper *time.Time) string {
	var parts []string
	if lower != nil {
		parts = append(parts, `updatedAt[gte]:"`+lower.UTC().Format(time.RFC3339)+`"`)
	}
	if upper != nil {
		parts = append(parts, `updatedAt[lt]:"`+upper.UTC().Format(time.RFC3339)+`"`)
	}
	return strings.Join(parts, ",")
}

func (p *Puller) applyPeoplePage(ctx context.Context, orgID uuid.UUID, people []Person) error {
	if err := p.applyPeoplePageTx(ctx, nil, orgID, people); err != nil {
		return err
	}
	if len(people) > 0 && p.Deps.Realtime != nil {
		p.Deps.Realtime.PublishCRMSynced(ctx, orgID, []string{kindContact}, "")
	}
	return nil
}

func (p *Puller) applyPeoplePageTx(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, people []Person) error {
	if len(people) == 0 {
		return nil
	}
	emails := make([]string, 0, len(people))
	extIDs := make([]string, 0, len(people))
	for _, person := range people {
		if person.ID == uuid.Nil {
			return errors.New("Twenty People page contains a nil person id")
		}
		if person.DeletedAt == nil {
			extIDs = append(extIDs, person.ID.String())
			if e := NormalizeEmail(person.Emails.PrimaryEmail); e != "" {
				emails = append(emails, e)
			}
		}
	}
	linksByExt, err := p.Deps.CRM.LinksForExternal(ctx, orgID, provider, kindContact, extIDs)
	if err != nil {
		return err
	}
	localIDs, err := p.Deps.CRM.ContactIDsByEmail(ctx, orgID, emails)
	if err != nil {
		return err
	}
	settings, err := p.Deps.CRM.GetSettings(ctx, orgID)
	if err != nil {
		return err
	}
	type resolvedPerson struct {
		person  Person
		localID uuid.UUID
	}
	resolved := make([]resolvedPerson, 0, len(people))
	matchedIDs := make([]uuid.UUID, 0, len(people))
	for _, person := range people {
		if person.DeletedAt != nil {
			if derr := p.Deps.CRM.DeleteContactRecordTx(ctx, tx, orgID, provider, person.ID.String()); derr != nil {
				return derr
			}
			continue
		}
		var localID uuid.UUID
		if link, ok := linksByExt[person.ID.String()]; ok && link.LocalID != uuid.Nil {
			localID = link.LocalID
		} else if email := NormalizeEmail(person.Emails.PrimaryEmail); email != "" {
			localID = localIDs[email]
		}
		if localID == uuid.Nil {
			continue
		}
		resolved = append(resolved, resolvedPerson{person: person, localID: localID})
		matchedIDs = append(matchedIDs, localID)
	}
	existingByID, err := p.Deps.CRM.GetContactRecordsByIDsTx(ctx, tx, orgID, provider, matchedIDs)
	if err != nil {
		return err
	}
	for _, item := range resolved {
		person := item.person
		localID := item.localID
		rec := &models.CRMContactRecord{
			OrganizationID:    orgID,
			ContactID:         localID,
			Provider:          provider,
			ExternalID:        person.ID.String(),
			ExternalUpdatedAt: person.UpdatedAt,
			SyncedAt:          time.Now().UTC(),
		}
		if existing := existingByID[localID]; existing != nil {
			rec.OwnerExternalID = existing.OwnerExternalID
			rec.LifecycleStage = existing.LifecycleStage
			rec.LeadStatus = existing.LeadStatus
			rec.OptedOut = existing.OptedOut
		}
		applyMappedPersonFields(rec, settings, person)
		extLink := &models.CRMExternalLink{
			OrganizationID: orgID,
			Provider:       provider,
			ObjectType:     kindContact,
			LocalID:        localID,
			ExternalID:     person.ID.String(),
			SyncedAt:       time.Now().UTC(),
		}
		if tx != nil {
			if err := p.Deps.CRM.UpsertContactRecordTx(ctx, tx, rec); err != nil {
				return err
			}
			if err := p.Deps.CRM.UpsertLinkTx(ctx, tx, extLink); err != nil {
				return err
			}
		} else {
			if err := p.Deps.CRM.UpsertContactRecord(ctx, rec); err != nil {
				return err
			}
			if err := p.Deps.CRM.UpsertLink(ctx, extLink); err != nil {
				return err
			}
		}
		if settings != nil {
			if uerr := syncMappedContactFields(ctx, tx, p.Deps.CRM, settings, orgID, localID, person); uerr != nil {
				return uerr
			}
			if err := applyPersonExitRules(ctx, p.Deps.Holds, p.Deps.Suppress, settings, rec, person, localID); err != nil {
				return err
			}
		}
	}
	return nil
}

func applyPersonExitRules(ctx context.Context, holds LeadHolder, suppress Suppressor, settings *repository.CRMSettingsRow, rec *models.CRMContactRecord, person Person, localID uuid.UUID) error {
	if settings == nil || localID == uuid.Nil {
		return nil
	}
	optedOut := rec != nil && rec.OptedOut
	if !optedOut && person.RawFields != nil {
		if optField := settings.Config.FieldMap["opted_out"]; optField != "" {
			if parseOptedOutValue(person.RawFields[optField]) {
				optedOut = true
			}
		}
	}
	if settings.Config.ExitRules.OptedOut && optedOut {
		if holds != nil {
			if _, err := holds.HoldLeadEverywhere(ctx, localID, nil, "Opted out in Twenty", "crm"); err != nil {
				return err
			}
		}
		if suppress != nil {
			if email := NormalizeEmail(person.Emails.PrimaryEmail); email != "" {
				if err := suppress.UpsertSuppressedRecipient(ctx, &models.SuppressedRecipient{
					OrganizationID: settings.OrganizationID,
					Email:          email,
					Kind:           models.SuppressionKindEmail,
					Reason:         "Opted out of email in Twenty",
					Source:         models.DeliverabilityEventUnsubscribe,
					Metadata:       map[string]any{"provider": string(provider), "contact_id": localID.String()},
				}); err != nil {
					return err
				}
			}
		}
	}
	if holds == nil {
		return nil
	}
	if len(settings.Config.ExitRules.LifecycleStages) > 0 && rec != nil && strings.TrimSpace(rec.LifecycleStage) != "" {
		stage := strings.TrimSpace(rec.LifecycleStage)
		for _, exitStage := range settings.Config.ExitRules.LifecycleStages {
			if strings.EqualFold(strings.TrimSpace(exitStage), stage) {
				if _, err := holds.HoldLeadEverywhere(ctx, localID, nil, "Lifecycle stage in Twenty: "+stage, "crm"); err != nil {
					return err
				}
				break
			}
		}
	}
	return nil
}

func syncMappedContactFields(ctx context.Context, tx pgx.Tx, crmRepo repository.CRMProviderRepository, settings *repository.CRMSettingsRow, orgID, localID uuid.UUID, person Person) error {
	if settings == nil || crmRepo == nil || localID == uuid.Nil {
		return nil
	}
	fields := map[string]string{}
	custom := map[string]string{}
	for localField, remoteField := range settings.Config.FieldMap {
		if settings.Config.FieldDirection[localField] == models.CRMFieldPush {
			continue
		}
		var val string
		var present bool
		switch strings.ToLower(remoteField) {
		case "firstname", "name.firstname", "first_name":
			val, present = strings.TrimSpace(person.Name.FirstName), true
		case "lastname", "name.lastname", "last_name":
			val, present = strings.TrimSpace(person.Name.LastName), true
		case "primaryphonenumber", "phones.primaryphonenumber", "phone":
			val, present = formatPersonPhone(person.Phones), true
		case "jobtitle", "job_title":
			val, present = strings.TrimSpace(person.JobTitle), true
		default:
			if person.RawFields != nil {
				if rawVal, ok := person.RawFields[remoteField]; ok {
					switch v := rawVal.(type) {
					case nil:
						val, present = "", true
					case string:
						val, present = strings.TrimSpace(v), true
					case bool, int, int64, float64:
						val, present = strings.TrimSpace(fmt.Sprint(v)), true
					}
				}
			}
		}
		if !present {
			continue
		}
		if strings.HasPrefix(localField, "custom:") {
			custom[strings.TrimPrefix(localField, "custom:")] = val
		} else if localField == "first_name" || localField == "last_name" || localField == "phone" || localField == "company" {
			fields[localField] = val
		}
	}
	if len(fields) == 0 && len(custom) == 0 {
		return nil
	}
	if tx != nil {
		return crmRepo.UpdateContactFieldsTx(ctx, tx, orgID, localID, fields, custom)
	}
	return crmRepo.UpdateContactFields(ctx, orgID, localID, fields, custom)
}
