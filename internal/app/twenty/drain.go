package twenty

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/idlepoll"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
	"github.com/warmbly/warmbly/internal/repository"
)

const (
	drainEvery    = 2 * time.Second
	drainIdleMax  = 10 * time.Second
	drainPerTick  = 25
	drainLease    = 3 * time.Minute
	maxRetries    = 6
	backfillBatch = 40
)

var drainRetryDelays = []time.Duration{time.Minute, 5 * time.Minute, 30 * time.Minute, 2 * time.Hour, 6 * time.Hour, 12 * time.Hour}

type errContinue struct{ payload map[string]any }

func (e *errContinue) Error() string { return "continue" }

// Drainer processes queued Twenty CRM sync jobs in the consumer process.
type Drainer struct {
	Repo          repository.CRMProviderRepository
	CRM           repository.CRMRepository
	Contacts      Contacts
	Connections   Connections
	Holds         LeadHolder
	Realtime      Realtime
	Cache         *cache.Cache
	ClientFactory func(ctx context.Context, orgID, connID uuid.UUID) (*Client, error)
}

func (d *Drainer) external() *CRMExternal {
	ext := NewCRMExternalWithCache(d.Repo, d.Connections, d.Cache)
	ext.realtime = d.Realtime
	return ext
}

func (d *Drainer) pusher() PeoplePusher {
	return PeoplePusher{Repo: d.Repo, Connections: d.Connections, Cache: d.Cache}
}

// RunDrainer claims and executes Twenty CRM sync jobs until ctx is canceled.
func (d *Drainer) RunDrainer(ctx context.Context) {
	if d == nil || d.Repo == nil || d.Connections == nil {
		return
	}
	pace := idlepoll.Pace{Min: drainEvery, Max: drainIdleMax}
	t := time.NewTimer(drainEvery)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			ran := 0
			for ran < drainPerTick && ctx.Err() == nil {
				jobs, err := d.Repo.ClaimJobs(ctx, provider, 1, drainLease)
				if err != nil {
					log.Warn().Err(err).Msg("twenty: claim drain jobs")
					break
				}
				if len(jobs) == 0 {
					break
				}
				d.runJob(ctx, &jobs[0])
				ran++
			}
			t.Reset(pace.Next(ran, ran >= drainPerTick))
		}
	}
}

func (d *Drainer) runJob(ctx context.Context, job *models.CRMSyncJob) {
	jctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	defer func() {
		if r := recover(); r != nil {
			log.Error().Interface("panic", r).Str("kind", job.Kind).Msg("twenty: job panicked")
			_ = d.Repo.FailJob(ctx, job, "Warmbly hit an internal error on this item.", nil)
		}
	}()

	settings, err := d.Repo.GetSettings(jctx, job.OrganizationID)
	if err != nil {
		d.retryOrFailJob(ctx, job, "Twenty settings lookup failed; retrying.")
		return
	}
	if settings == nil || settings.Provider != provider || settings.ConnectionID == nil {
		_ = d.Repo.FailJob(ctx, job, "Twenty is no longer this workspace's CRM", nil)
		return
	}
	target, err := d.Repo.GetTwentyTarget(jctx, job.OrganizationID)
	if err != nil {
		d.retryOrFailJob(ctx, job, "Twenty target lookup failed; retrying.")
		return
	}
	if target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != *settings.ConnectionID {
		_ = d.Repo.FailJob(ctx, job, "Twenty target is not active", nil)
		return
	}

	err = d.execute(jctx, job, target)
	if err == nil {
		_ = d.Repo.CompleteJob(ctx, job)
		return
	}
	var cont *errContinue
	if errors.As(err, &cont) {
		_ = d.Repo.ContinueJob(ctx, job, cont.payload)
		return
	}
	if target.ConnectionID != nil {
		markAuthError(jctx, d.Connections, *target.ConnectionID, err)
	}
	msg, retry, retryAfter := d.classify(err)
	if retry && job.Attempts < maxRetries {
		delay := drainRetryDelays[min(max(job.Attempts-1, 0), len(drainRetryDelays)-1)]
		if retryAfter > 0 {
			delay = retryAfter
		}
		at := time.Now().Add(delay)
		_ = d.Repo.FailJob(ctx, job, msg, &at)
		return
	}
	_ = d.Repo.FailJob(ctx, job, msg, nil)
}

func (d *Drainer) retryOrFailJob(ctx context.Context, job *models.CRMSyncJob, msg string) {
	if job.Attempts < maxRetries {
		at := time.Now().Add(drainRetryDelays[min(max(job.Attempts-1, 0), len(drainRetryDelays)-1)])
		_ = d.Repo.FailJob(ctx, job, msg, &at)
		return
	}
	_ = d.Repo.FailJob(ctx, job, "Twenty sync failed after retries.", nil)
}

func (d *Drainer) classify(err error) (string, bool, time.Duration) {
	var xe *errx.Error
	if errors.As(err, &xe) {
		if xe.Identifier == "crm_sync_pending" || xe.Code == errx.ServiceUnavailable || xe.Code == errx.TooManyRequests {
			return xe.Message, true, 0
		}
		return xe.Message, false, 0
	}
	var pe *twentyrest.Error
	if errors.As(err, &pe) {
		switch pe.Category {
		case twentyrest.CategoryUnauthorized, twentyrest.CategoryForbidden:
			return "Reconnect Twenty: the API key was revoked or lacks permission.", false, 0
		case twentyrest.CategoryNotFound:
			return "This record no longer exists in Twenty.", false, 0
		case twentyrest.CategoryValidation, twentyrest.CategoryInvalid:
			return "Twenty refused the change.", false, 0
		case twentyrest.CategoryRateLimited:
			return "Twenty asked Warmbly to slow down; retrying.", true, pe.RetryAfter
		case twentyrest.CategoryUnavailable:
			return "Twenty did not answer; retrying.", true, 0
		}
	}
	var ne net.Error
	if errors.As(err, &ne) || errors.Is(err, context.DeadlineExceeded) {
		return "Warmbly could not reach Twenty; retrying.", true, 0
	}
	if strings.Contains(err.Error(), "Twenty") {
		return err.Error(), true, 0
	}
	return "Twenty sync failed; retrying.", true, 0
}

func (d *Drainer) execute(ctx context.Context, job *models.CRMSyncJob, target *models.TwentyTargetBinding) error {
	switch job.Kind {
	case models.CRMJobReplyOutcome:
		return d.replyOutcome(ctx, job.OrganizationID, target, job.Payload)
	case models.CRMJobBackfill:
		return d.backfill(ctx, job.OrganizationID, job.Payload)
	case models.CRMJobRefreshObject:
		return d.refreshFromWebhook(ctx, job.OrganizationID, target, job.Payload)
	case models.CRMJobPushContact, "push_person":
		projection, err := ContactProjectionFromEvent(job.Payload)
		if err != nil && d.Contacts != nil {
			if cid, perr := uuid.Parse(str(job.Payload, "contact_id")); perr == nil && cid != uuid.Nil {
				if rows, xerr := d.Contacts.GetByIDsAndOrganization(ctx, job.OrganizationID, []uuid.UUID{cid}); xerr == nil && len(rows) > 0 {
					c := rows[0]
					projection = ContactProjection{LocalID: c.ID, PrimaryEmail: c.Email}
					if c.FirstName != "" {
						v := c.FirstName
						projection.FirstName = &v
					}
					if c.LastName != "" {
						v := c.LastName
						projection.LastName = &v
					}
					if c.Phone != "" {
						v := c.Phone
						projection.Phone = &v
					}
					err = nil
				}
			}
		}
		if err != nil {
			return err
		}
		_, err = d.pusher().PushContact(ctx, job.OrganizationID, *target.ConnectionID, projection)
		return err
	case models.CRMJobPushDeal:
		if d.CRM == nil {
			return nil
		}
		localID, err := uuid.Parse(firstNonEmpty(str(job.Payload, "local_id"), str(job.Payload, "deal_id")))
		if err != nil || localID == uuid.Nil {
			return errors.New("deal id is required")
		}
		deal, err := d.CRM.GetDeal(ctx, job.OrganizationID, localID)
		if err != nil || deal == nil {
			return err
		}
		if xerr := d.external().PushDealCreate(ctx, job.OrganizationID, deal); xerr != nil {
			return xerr
		}
		return nil
	case models.CRMJobPushTask:
		if d.CRM == nil {
			return nil
		}
		localID, err := uuid.Parse(firstNonEmpty(str(job.Payload, "local_id"), str(job.Payload, "task_id")))
		if err != nil || localID == uuid.Nil {
			return errors.New("task id is required")
		}
		task, err := d.CRM.GetCRMTask(ctx, job.OrganizationID, localID)
		if err != nil || task == nil {
			return err
		}
		if xerr := d.external().PushTaskCreate(ctx, job.OrganizationID, task); xerr != nil {
			return xerr
		}
		return nil
	case models.CRMJobPushNote:
		if d.CRM == nil {
			return nil
		}
		localID, err := uuid.Parse(firstNonEmpty(str(job.Payload, "local_id"), str(job.Payload, "note_id")))
		if err != nil || localID == uuid.Nil {
			return errors.New("note id is required")
		}
		note, err := d.CRM.GetNote(ctx, job.OrganizationID, localID)
		if err != nil || note == nil {
			return err
		}
		if xerr := d.external().PushNoteCreate(ctx, job.OrganizationID, note); xerr != nil {
			return xerr
		}
		return nil
	default:
		return fmt.Errorf("unsupported Twenty job kind %q", job.Kind)
	}
}

func isNotFound(err error) bool {
	if errors.Is(err, ErrPersonNotFound) {
		return true
	}
	var perr *twentyrest.Error
	return errors.As(err, &perr) && perr.Status == 404
}

func (d *Drainer) refreshFromWebhook(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, p map[string]any) error {
	extID, err := uuid.Parse(str(p, "external_id"))
	if err != nil || extID == uuid.Nil {
		return nil
	}
	var client *Client
	if d.ClientFactory != nil {
		client, err = d.ClientFactory(ctx, orgID, *target.ConnectionID)
	} else {
		cfg, conn, cerr := d.Connections.ConnectionConfig(ctx, orgID, *target.ConnectionID)
		if cerr != nil || conn == nil {
			return cerr
		}
		origin, _ := cfg["origin"].(string)
		apiKey, _ := cfg["api_key"].(string)
		client, err = NewClientForWorkspace(origin, apiKey, workspaceBudgetKey(target, *target.ConnectionID), d.Cache)
	}
	if err != nil {
		return err
	}
	objType := str(p, "object_type")
	evName := str(p, "event")
	switch objType {
	case "person":
		if evName == "person.deleted" {
			if err := d.Repo.DeleteContactRecord(ctx, orgID, provider, extID.String()); err != nil {
				return err
			}
			if d.Realtime != nil {
				d.Realtime.PublishCRMSynced(ctx, orgID, []string{"contact"}, "")
			}
			return nil
		}
		person, err := client.GetPerson(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := d.Repo.DeleteContactRecord(ctx, orgID, provider, extID.String()); derr != nil {
					return derr
				}
				if d.Realtime != nil {
					d.Realtime.PublishCRMSynced(ctx, orgID, []string{"contact"}, "")
				}
				return nil
			}
			return err
		}
		set, err := BuildPeopleMirrorSet(ctx, d.Repo, orgID, []Person{person})
		if err != nil {
			return err
		}
		if err := ApplyMirrorSet(ctx, nil, d.Repo, orgID, set); err != nil {
			return err
		}
		if person.DeletedAt != nil {
			if d.Realtime != nil {
				d.Realtime.PublishCRMSynced(ctx, orgID, []string{kindContact}, "")
			}
			return nil
		}
		if settings, serr := d.Repo.GetSettings(ctx, orgID); serr == nil && settings != nil {
			for _, rec := range set.Contacts {
				if uerr := syncMappedContactFields(ctx, nil, d.Repo, settings, orgID, rec.ContactID, person); uerr != nil {
					return uerr
				}
				if herr := applyPersonExitRules(ctx, d.Holds, settings, rec, person, rec.ContactID); herr != nil {
					return herr
				}
			}
		}
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{"contact"}, "")
		}
	case kindCompany:
		if evName == "company.deleted" {
			if err := d.Repo.DeleteMirrored(ctx, orgID, provider, kindCompany, extID.String()); err != nil {
				return err
			}
			if d.Realtime != nil {
				d.Realtime.PublishCRMSynced(ctx, orgID, []string{kindCompany}, "")
			}
			return nil
		}
		co, err := client.GetCompany(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := d.Repo.DeleteMirrored(ctx, orgID, provider, kindCompany, extID.String()); derr != nil {
					return derr
				}
				if d.Realtime != nil {
					d.Realtime.PublishCRMSynced(ctx, orgID, []string{kindCompany}, "")
				}
				return nil
			}
			return err
		}
		var set *MirrorWriteSet
		if co.DeletedAt != nil {
			set = &MirrorWriteSet{DeletedCompanies: []string{co.ID.String()}}
		} else {
			set, err = BuildCompanyMirrorSet(orgID, []Company{co})
			if err != nil {
				return err
			}
		}
		if err := ApplyMirrorSet(ctx, nil, d.Repo, orgID, set); err != nil {
			return err
		}
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{kindCompany}, "")
		}
	case "opportunity":
		if evName == "opportunity.deleted" {
			if err := d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectDeal, extID.String()); err != nil {
				return err
			}
			if d.Realtime != nil {
				d.Realtime.PublishCRMSynced(ctx, orgID, []string{"deal"}, "")
			}
			return nil
		}
		opp, err := client.GetOpportunity(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectDeal, extID.String()); derr != nil {
					return derr
				}
				if d.Realtime != nil {
					d.Realtime.PublishCRMSynced(ctx, orgID, []string{"deal"}, "")
				}
				return nil
			}
			return err
		}
		pipelineID, err := d.Repo.MirrorPipeline(ctx, orgID, provider, "twenty:default", "Twenty Pipeline", 0)
		if err != nil {
			return err
		}
		stageMap := map[string]uuid.UUID{}
		for idx, st := range []string{"NEW", "SCREENING", "MEETING", "PROPOSAL", "CUSTOMER"} {
			sid, serr := d.Repo.MirrorStage(ctx, orgID, pipelineID, provider, st, st, "#64748b", idx, nil)
			if serr != nil {
				return serr
			}
			if sid == uuid.Nil {
				return errors.New("Twenty default stage mirror returned nil id")
			}
			stageMap[st] = sid
		}
		if opp.Stage != "" {
			if _, ok := stageMap[opp.Stage]; !ok {
				sid, serr := d.Repo.MirrorStage(ctx, orgID, pipelineID, provider, opp.Stage, opp.Stage, "#64748b", len(stageMap), nil)
				if serr != nil {
					return serr
				}
				if sid == uuid.Nil {
					return errors.New("Twenty custom stage mirror returned nil id")
				}
				stageMap[opp.Stage] = sid
			}
		}
		set, err := BuildOpportunityMirrorSet(ctx, d.Repo, orgID, pipelineID, stageMap, []Opportunity{opp})
		if err != nil {
			return err
		}
		var newContacts []uuid.UUID
		for _, dl := range set.Deals {
			_, created, merr := d.Repo.MirrorDealTx(ctx, nil, dl)
			if merr != nil {
				return merr
			}
			if created && dl.ContactID != nil {
				newContacts = append(newContacts, *dl.ContactID)
			}
		}
		for _, delID := range set.DeletedDeals {
			if derr := d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectDeal, delID); derr != nil {
				return derr
			}
		}
		if len(newContacts) > 0 && d.Holds != nil {
			if settings, serr := d.Repo.GetSettings(ctx, orgID); serr == nil && settings != nil && settings.Config.ExitRules.DealCreated {
				for _, cid := range newContacts {
					if _, herr := d.Holds.HoldLeadEverywhere(ctx, cid, nil, "Opportunity opened in Twenty", "crm"); herr != nil {
						return herr
					}
				}
			}
		}
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{"deal"}, "")
		}
	case "task":
		if evName == "task.deleted" {
			if err := d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectTask, extID.String()); err != nil {
				return err
			}
			if d.Realtime != nil {
				d.Realtime.PublishCRMSynced(ctx, orgID, []string{"task"}, "")
			}
			return nil
		}
		task, err := client.GetTask(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectTask, extID.String()); derr != nil {
					return derr
				}
				if d.Realtime != nil {
					d.Realtime.PublishCRMSynced(ctx, orgID, []string{"task"}, "")
				}
				return nil
			}
			return err
		}
		actor, _ := d.Repo.FallbackActor(ctx, orgID)
		set, err := BuildTaskMirrorSet(ctx, d.Repo, d.Repo, orgID, target.Generation, actor, []Task{task})
		if err != nil {
			return err
		}
		if err := ApplyMirrorSet(ctx, nil, d.Repo, orgID, set); err != nil {
			return err
		}
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{"task"}, "")
		}
	case "note":
		if evName == "note.deleted" {
			if err := d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectNote, extID.String()); err != nil {
				return err
			}
			if d.Realtime != nil {
				d.Realtime.PublishCRMSynced(ctx, orgID, []string{"note"}, "")
			}
			return nil
		}
		note, err := client.GetNote(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectNote, extID.String()); derr != nil {
					return derr
				}
				if d.Realtime != nil {
					d.Realtime.PublishCRMSynced(ctx, orgID, []string{"note"}, "")
				}
				return nil
			}
			return err
		}
		actor, _ := d.Repo.FallbackActor(ctx, orgID)
		set, err := BuildNoteMirrorSet(ctx, d.Repo, d.Repo, orgID, target.Generation, actor, []Note{note})
		if err != nil {
			return err
		}
		if err := ApplyMirrorSet(ctx, nil, d.Repo, orgID, set); err != nil {
			return err
		}
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{"note"}, "")
		}
	case "taskTarget":
		var parentTaskID uuid.UUID
		archiveTaskTarget := func() error {
			pid, _ := d.Repo.TwentyRelationParentByEdge(ctx, orgID, target.Generation, "task_target", extID)
			set := &MirrorWriteSet{ArchivedEdges: []ArchivedRelationEdge{{
				Generation: target.Generation, Kind: "task_target", EdgeRemoteID: extID,
			}}}
			if err := ApplyMirrorSet(ctx, nil, d.Repo, orgID, set); err != nil {
				return err
			}
			if pid != uuid.Nil {
				if err := d.reprojectTask(ctx, orgID, target.Generation, client, pid); err != nil {
					return err
				}
			}
			if d.Realtime != nil {
				d.Realtime.PublishCRMSynced(ctx, orgID, []string{"task"}, "")
			}
			return nil
		}
		if evName == "taskTarget.deleted" {
			return archiveTaskTarget()
		}
		tt, err := client.GetTaskTarget(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				return archiveTaskTarget()
			}
			return err
		}
		tkind, tid := targetKindAndID(tt.TargetPersonID, tt.TargetCompanyID, tt.TargetOpportunityID)
		if tt.ID == uuid.Nil || tt.TaskID == uuid.Nil || tid == uuid.Nil {
			return nil
		}
		parentTaskID = tt.TaskID
		set := &MirrorWriteSet{RelationLinks: []*models.TwentyRelationLink{{
			OrganizationID: orgID, Generation: target.Generation, Kind: "task_target",
			ParentRemoteID: tt.TaskID, TargetKind: tkind, TargetRemoteID: tid,
			EdgeRemoteID: tt.ID, VersionDigest: VersionDigest(tt),
		}}}
		if err := ApplyMirrorSet(ctx, nil, d.Repo, orgID, set); err != nil {
			return err
		}
		if err := d.reprojectTask(ctx, orgID, target.Generation, client, parentTaskID); err != nil {
			return err
		}
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{"task"}, "")
		}
	case "noteTarget":
		var parentNoteID uuid.UUID
		archiveNoteTarget := func() error {
			pid, _ := d.Repo.TwentyRelationParentByEdge(ctx, orgID, target.Generation, "note_target", extID)
			set := &MirrorWriteSet{ArchivedEdges: []ArchivedRelationEdge{{
				Generation: target.Generation, Kind: "note_target", EdgeRemoteID: extID,
			}}}
			if err := ApplyMirrorSet(ctx, nil, d.Repo, orgID, set); err != nil {
				return err
			}
			if pid != uuid.Nil {
				if err := d.reprojectNote(ctx, orgID, target.Generation, client, pid); err != nil {
					return err
				}
			}
			if d.Realtime != nil {
				d.Realtime.PublishCRMSynced(ctx, orgID, []string{"note"}, "")
			}
			return nil
		}
		if evName == "noteTarget.deleted" {
			return archiveNoteTarget()
		}
		nt, err := client.GetNoteTarget(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				return archiveNoteTarget()
			}
			return err
		}
		tkind, tid := targetKindAndID(nt.TargetPersonID, nt.TargetCompanyID, nt.TargetOpportunityID)
		if nt.ID == uuid.Nil || nt.NoteID == uuid.Nil || tid == uuid.Nil {
			return nil
		}
		parentNoteID = nt.NoteID
		set := &MirrorWriteSet{RelationLinks: []*models.TwentyRelationLink{{
			OrganizationID: orgID, Generation: target.Generation, Kind: "note_target",
			ParentRemoteID: nt.NoteID, TargetKind: tkind, TargetRemoteID: tid,
			EdgeRemoteID: nt.ID, VersionDigest: VersionDigest(nt),
		}}}
		if err := ApplyMirrorSet(ctx, nil, d.Repo, orgID, set); err != nil {
			return err
		}
		if err := d.reprojectNote(ctx, orgID, target.Generation, client, parentNoteID); err != nil {
			return err
		}
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{"note"}, "")
		}
	}
	return nil
}

func (d *Drainer) reprojectTask(ctx context.Context, orgID uuid.UUID, generation int64, client *Client, taskID uuid.UUID) error {
	if taskID == uuid.Nil {
		return nil
	}
	task, err := client.GetTask(ctx, taskID)
	if err != nil {
		if isNotFound(err) {
			return nil
		}
		return err
	}
	actor, _ := d.Repo.FallbackActor(ctx, orgID)
	set, err := BuildTaskMirrorSet(ctx, d.Repo, d.Repo, orgID, generation, actor, []Task{task})
	if err != nil {
		return err
	}
	return ApplyMirrorSet(ctx, nil, d.Repo, orgID, set)
}

func (d *Drainer) reprojectNote(ctx context.Context, orgID uuid.UUID, generation int64, client *Client, noteID uuid.UUID) error {
	if noteID == uuid.Nil {
		return nil
	}
	note, err := client.GetNote(ctx, noteID)
	if err != nil {
		if isNotFound(err) {
			return nil
		}
		return err
	}
	actor, _ := d.Repo.FallbackActor(ctx, orgID)
	set, err := BuildNoteMirrorSet(ctx, d.Repo, d.Repo, orgID, generation, actor, []Note{note})
	if err != nil {
		return err
	}
	return ApplyMirrorSet(ctx, nil, d.Repo, orgID, set)
}

var backfillKinds = []struct{ flag, object string }{
	{"deals", models.CRMObjectDeal},
	{"tasks", models.CRMObjectTask},
	{"notes", models.CRMObjectNote},
}

func (d *Drainer) backfill(ctx context.Context, orgID uuid.UUID, p map[string]any) error {
	if d.CRM == nil {
		return nil
	}
	ext := d.external()
	for _, k := range backfillKinds {
		if on, _ := p[k.flag].(bool); !on {
			continue
		}
		if done, _ := p["done_"+k.flag].(bool); done {
			continue
		}
		after, _ := uuid.Parse(str(p, "after_"+k.flag))
		ids, err := d.Repo.UnlinkedNative(ctx, orgID, k.object, after, backfillBatch)
		if err != nil {
			return err
		}
		for _, id := range ids {
			switch k.object {
			case models.CRMObjectDeal:
				deal, derr := d.CRM.GetDeal(ctx, orgID, id)
				if derr != nil {
					return derr
				}
				if deal != nil {
					if xerr := ext.PushDealCreate(ctx, orgID, deal); xerr != nil {
						return xerr
					}
				}
			case models.CRMObjectTask:
				task, terr := d.CRM.GetCRMTask(ctx, orgID, id)
				if terr != nil {
					return terr
				}
				if task != nil {
					if xerr := ext.PushTaskCreate(ctx, orgID, task); xerr != nil {
						return xerr
					}
				}
			case models.CRMObjectNote:
				note, nerr := d.CRM.GetNote(ctx, orgID, id)
				if nerr != nil {
					return nerr
				}
				if note != nil {
					if xerr := ext.PushNoteCreate(ctx, orgID, note); xerr != nil {
						return xerr
					}
				}
			}
			p["after_"+k.flag] = id.String()
		}
		if len(ids) < backfillBatch {
			p["done_"+k.flag] = true
		}
		return &errContinue{payload: p}
	}
	if d.Realtime != nil {
		d.Realtime.PublishCRMSynced(ctx, orgID, []string{"deal", "task", "note"}, "")
	}
	return nil
}
