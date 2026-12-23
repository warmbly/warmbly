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
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/idlepoll"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
)

const (
	drainEvery    = 1 * time.Second
	drainIdleMax  = 3 * time.Second
	drainPerTick  = 25
	drainLease    = 3 * time.Minute
	maxRetries    = 6
	backfillBatch = 40
)

var drainRetryDelays = []time.Duration{time.Minute, 5 * time.Minute, 30 * time.Minute, 2 * time.Hour, 6 * time.Hour, 12 * time.Hour}

type errContinue struct{ payload map[string]any }

func (e *errContinue) Error() string { return "continue" }

// RunDrainer claims and executes Twenty CRM sync jobs until ctx is canceled.
func (s *Service) RunDrainer(ctx context.Context) {
	if s == nil || s.d.Repo == nil || s.d.Connections == nil {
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
				jobs, err := s.d.Repo.ClaimJobs(ctx, provider, 1, drainLease)
				if err != nil {
					log.Warn().Err(err).Msg("twenty: claim drain jobs")
					break
				}
				if len(jobs) == 0 {
					break
				}
				s.runJob(ctx, &jobs[0])
				ran++
			}
			t.Reset(pace.Next(ran, ran >= drainPerTick))
		}
	}
}

func (s *Service) runJob(ctx context.Context, job *models.CRMSyncJob) {
	jctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	defer func() {
		if r := recover(); r != nil {
			log.Error().Interface("panic", r).Str("kind", job.Kind).Msg("twenty: job panicked")
			_ = s.d.Repo.FailJob(ctx, job, "Warmbly hit an internal error on this item.", nil)
		}
	}()

	settings, err := s.d.Repo.GetSettings(jctx, job.OrganizationID)
	if err != nil {
		s.retryOrFailJob(ctx, job, "Twenty settings lookup failed; retrying.")
		return
	}
	if settings == nil || settings.Provider != provider || settings.ConnectionID == nil {
		_ = s.d.Repo.FailJob(ctx, job, "Twenty is no longer this workspace's CRM", nil)
		return
	}
	target, err := s.d.Repo.GetTwentyTarget(jctx, job.OrganizationID)
	if err != nil {
		s.retryOrFailJob(ctx, job, "Twenty target lookup failed; retrying.")
		return
	}
	if target == nil || target.ConnectionID == nil || *target.ConnectionID != *settings.ConnectionID {
		_ = s.d.Repo.FailJob(ctx, job, "Twenty target is not active", nil)
		return
	}
	if target.State != models.TwentyTargetActive {
		if target.State == models.TwentyTargetBlocked || target.State == models.TwentyTargetPending {
			s.retryOrFailJob(ctx, job, "Twenty target is awaiting reconnect; retrying.")
		} else {
			_ = s.d.Repo.FailJob(ctx, job, "Twenty target is not active", nil)
		}
		return
	}

	err = s.execute(jctx, job, target)
	if err == nil {
		_ = s.d.Repo.CompleteJob(ctx, job)
		return
	}
	var cont *errContinue
	if errors.As(err, &cont) {
		_ = s.d.Repo.ContinueJob(ctx, job, cont.payload)
		return
	}
	if target.ConnectionID != nil {
		markAuthError(jctx, s.d.Connections, *target.ConnectionID, err)
	}
	msg, retry, retryAfter := s.classify(err)
	log.Warn().Err(err).
		Str("org_id", job.OrganizationID.String()).
		Str("kind", job.Kind).
		Int("attempt", job.Attempts).
		Bool("retry", retry).
		Msg("twenty: sync job failed")
	if retry && job.Attempts < maxRetries {
		delay := drainRetryDelays[min(max(job.Attempts-1, 0), len(drainRetryDelays)-1)]
		if retryAfter > 0 {
			delay = retryAfter
		}
		at := time.Now().Add(delay)
		_ = s.d.Repo.FailJob(ctx, job, msg, &at)
		return
	}
	_ = s.d.Repo.FailJob(ctx, job, msg, nil)
}

func (s *Service) retryOrFailJob(ctx context.Context, job *models.CRMSyncJob, msg string) {
	if job.Attempts < maxRetries {
		at := time.Now().Add(drainRetryDelays[min(max(job.Attempts-1, 0), len(drainRetryDelays)-1)])
		_ = s.d.Repo.FailJob(ctx, job, msg, &at)
		return
	}
	_ = s.d.Repo.FailJob(ctx, job, "Twenty sync failed after retries.", nil)
}

func (s *Service) classify(err error) (string, bool, time.Duration) {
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

func (s *Service) execute(ctx context.Context, job *models.CRMSyncJob, target *models.TwentyTargetBinding) error {
	switch job.Kind {
	case "hold_lead_deal_created":
		if s.d.Holds == nil {
			return nil
		}
		settings, err := s.d.Repo.GetSettings(ctx, job.OrganizationID)
		if err != nil {
			return err
		}
		if settings == nil || settings.Provider != provider || !settings.Config.ExitRules.DealCreated {
			return nil
		}
		cid, err := uuid.Parse(str(job.Payload, "contact_id"))
		if err != nil || cid == uuid.Nil {
			return nil
		}
		reason := firstNonEmpty(str(job.Payload, "reason"), "Opportunity opened in Twenty")
		_, err = s.d.Holds.HoldLeadEverywhere(ctx, cid, nil, reason, "crm")
		return err
	case models.CRMJobReplyOutcome:
		return s.replyOutcome(ctx, job.OrganizationID, target, job.Payload)
	case models.CRMJobBackfill:
		return s.backfill(ctx, job.OrganizationID, job.Payload)
	case models.CRMJobRefreshObject:
		return s.refreshFromWebhook(ctx, job.OrganizationID, target, job.Payload)
	case models.CRMJobPushContact, "push_person":
		projection, err := ContactProjectionFromEvent(job.Payload)
		if err != nil && s.d.Contacts != nil {
			if cid, perr := uuid.Parse(str(job.Payload, "contact_id")); perr == nil && cid != uuid.Nil {
				if rows, xerr := s.d.Contacts.GetByIDsAndOrganization(ctx, job.OrganizationID, []uuid.UUID{cid}); xerr == nil && len(rows) > 0 {
					c := rows[0]
					settings, _ := s.settingsRow(ctx, job.OrganizationID)
					projection = ContactProjection{LocalID: c.ID, PrimaryEmail: c.Email}
					canPush := func(field string) bool {
						return settings == nil || settings.Config.FieldDirection[field] != models.CRMFieldPull
					}
					if c.FirstName != "" && canPush("first_name") {
						v := c.FirstName
						projection.FirstName = &v
					}
					if c.LastName != "" && canPush("last_name") {
						v := c.LastName
						projection.LastName = &v
					}
					if c.Phone != "" && canPush("phone") {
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
		_, err = s.PeoplePusher().PushContact(ctx, job.OrganizationID, *target.ConnectionID, projection)
		return err
	case models.CRMJobPushDeal:
		if s.d.CRM == nil {
			return nil
		}
		localID, err := uuid.Parse(firstNonEmpty(str(job.Payload, "local_id"), str(job.Payload, "deal_id")))
		if err != nil || localID == uuid.Nil {
			return errors.New("deal id is required")
		}
		deal, err := s.d.CRM.GetDeal(ctx, job.OrganizationID, localID)
		if err != nil || deal == nil {
			return err
		}
		link, lerr := s.d.Repo.GetLinkByLocal(ctx, job.OrganizationID, provider, models.CRMObjectDeal, deal.ID)
		if lerr != nil {
			return lerr
		}
		if link == nil {
			if xerr := s.PushDealCreate(ctx, job.OrganizationID, deal); xerr != nil {
				return xerr
			}
			return nil
		}
		upd := &models.UpdateDeal{
			Name:              &deal.Name,
			StageID:           &deal.StageID,
			Value:             deal.Value,
			Currency:          &deal.Currency,
			ContactID:         deal.ContactID,
			ExpectedCloseDate: deal.ExpectedCloseDate,
			AssignedTo:        deal.AssignedTo,
		}
		if _, xerr := s.PushDealUpdate(ctx, job.OrganizationID, deal, upd); xerr != nil {
			return xerr
		}
		return nil
	case models.CRMJobPushTask:
		if s.d.CRM == nil {
			return nil
		}
		localID, err := uuid.Parse(firstNonEmpty(str(job.Payload, "local_id"), str(job.Payload, "task_id")))
		if err != nil || localID == uuid.Nil {
			return errors.New("task id is required")
		}
		task, err := s.d.CRM.GetCRMTask(ctx, job.OrganizationID, localID)
		if err != nil || task == nil {
			return err
		}
		link, lerr := s.d.Repo.GetLinkByLocal(ctx, job.OrganizationID, provider, models.CRMObjectTask, task.ID)
		if lerr != nil {
			return lerr
		}
		if link == nil {
			if xerr := s.PushTaskCreate(ctx, job.OrganizationID, task); xerr != nil {
				return xerr
			}
			return nil
		}
		statusStr := string(task.Status)
		upd := &models.UpdateCRMTask{
			Title:       &task.Title,
			Description: task.Description,
			Status:      &statusStr,
			DueDate:     task.DueDate,
			AssignedTo:  task.AssignedTo,
		}
		if xerr := s.PushTaskUpdate(ctx, job.OrganizationID, task, upd); xerr != nil {
			return xerr
		}
		return nil
	case models.CRMJobPushNote:
		if s.d.CRM == nil {
			return nil
		}
		localID, err := uuid.Parse(firstNonEmpty(str(job.Payload, "local_id"), str(job.Payload, "note_id")))
		if err != nil || localID == uuid.Nil {
			return errors.New("note id is required")
		}
		note, err := s.d.CRM.GetNote(ctx, job.OrganizationID, localID)
		if err != nil || note == nil {
			return err
		}
		link, lerr := s.d.Repo.GetLinkByLocal(ctx, job.OrganizationID, provider, models.CRMObjectNote, note.ID)
		if lerr != nil {
			return lerr
		}
		if link == nil {
			if xerr := s.PushNoteCreate(ctx, job.OrganizationID, note); xerr != nil {
				return xerr
			}
			return nil
		}
		if xerr := s.PushNoteUpdate(ctx, job.OrganizationID, note.ID, note.Content); xerr != nil {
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

func (s *Service) refreshFromWebhook(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, p map[string]any) error {
	extID, err := uuid.Parse(str(p, "external_id"))
	if err != nil || extID == uuid.Nil {
		return nil
	}
	client, xerr := s.clientWithTarget(ctx, orgID, *target.ConnectionID, target)
	if xerr != nil {
		return xerr
	}
	objType := str(p, "object_type")
	switch objType {
	case kindPerson:
		person, err := client.GetPerson(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := s.d.Repo.DeleteContactRecord(ctx, orgID, provider, extID.String()); derr != nil {
					return derr
				}
				s.notify(ctx, orgID, "", kindContact)
				return nil
			}
			return err
		}
		set, err := BuildPeopleMirrorSet(ctx, s.d.Repo, orgID, []Person{person})
		if err != nil {
			return err
		}
		if err := ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set); err != nil {
			return err
		}
		if person.DeletedAt != nil {
			s.notify(ctx, orgID, "", kindContact)
			return nil
		}
		settings, serr := s.d.Repo.GetSettings(ctx, orgID)
		if serr != nil {
			return serr
		}
		if settings != nil {
			for _, rec := range set.Contacts {
				if uerr := syncMappedContactFields(ctx, nil, s.d.Repo, settings, orgID, rec.ContactID, person); uerr != nil {
					return uerr
				}
				if herr := applyPersonExitRules(ctx, s.d.Holds, s.d.Suppress, settings, rec, person, rec.ContactID); herr != nil {
					return herr
				}
			}
		}
		s.notify(ctx, orgID, "", kindContact)
	case kindCompany:
		co, err := client.GetCompany(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := s.d.Repo.DeleteMirrored(ctx, orgID, provider, kindCompany, extID.String()); derr != nil {
					return derr
				}
				s.notify(ctx, orgID, "", kindCompany)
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
		if err := ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set); err != nil {
			return err
		}
		s.notify(ctx, orgID, "", kindCompany)
	case kindOpportunity:
		opp, err := client.GetOpportunity(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := s.d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectDeal, extID.String()); derr != nil {
					return derr
				}
				s.notify(ctx, orgID, "", "deal")
				return nil
			}
			return err
		}
		pipelineID, err := s.d.Repo.MirrorPipeline(ctx, orgID, provider, "twenty:default", "Twenty Pipeline", 0)
		if err != nil {
			return err
		}
		stageMap := map[string]uuid.UUID{}
		for idx, st := range []string{"NEW", "SCREENING", "MEETING", "PROPOSAL", "CUSTOMER"} {
			var meta map[string]any
			if st == "CUSTOMER" {
				meta = map[string]any{"closed": true, "won": true}
			}
			sid, serr := s.d.Repo.MirrorStage(ctx, orgID, pipelineID, provider, st, st, "#64748b", idx, meta)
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
				sid, serr := s.d.Repo.MirrorStage(ctx, orgID, pipelineID, provider, opp.Stage, opp.Stage, "#64748b", len(stageMap), nil)
				if serr != nil {
					return serr
				}
				if sid == uuid.Nil {
					return errors.New("Twenty custom stage mirror returned nil id")
				}
				stageMap[opp.Stage] = sid
			}
		}
		set, err := BuildOpportunityMirrorSet(ctx, s.d.Repo, orgID, pipelineID, stageMap, []Opportunity{opp})
		if err != nil {
			return err
		}
		var newContacts []uuid.UUID
		for _, dl := range set.Deals {
			_, created, merr := s.d.Repo.MirrorDealTx(ctx, nil, dl)
			if merr != nil {
				return merr
			}
			if created && dl.ContactID != nil {
				newContacts = append(newContacts, *dl.ContactID)
			}
		}
		for _, delID := range set.DeletedDeals {
			if derr := s.d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectDeal, delID); derr != nil {
				return derr
			}
		}
		if len(newContacts) > 0 && s.d.Holds != nil {
			settings, serr := s.d.Repo.GetSettings(ctx, orgID)
			if serr != nil {
				for _, cid := range newContacts {
					_ = s.d.Repo.EnqueueJob(ctx, &models.CRMSyncJob{
						OrganizationID: orgID,
						Provider:       provider,
						Kind:           "hold_lead_deal_created",
						DedupeKey:      "twenty:hold:deal:" + cid.String(),
						Subject:        "Hold lead after Twenty opportunity",
						Payload:        map[string]any{"contact_id": cid.String(), "reason": "Opportunity opened in Twenty"},
					})
				}
				return serr
			}
			if settings != nil && settings.Config.ExitRules.DealCreated {
				for _, cid := range newContacts {
					if _, herr := s.d.Holds.HoldLeadEverywhere(ctx, cid, nil, "Opportunity opened in Twenty", "crm"); herr != nil {
						_ = s.d.Repo.EnqueueJob(ctx, &models.CRMSyncJob{
							OrganizationID: orgID,
							Provider:       provider,
							Kind:           "hold_lead_deal_created",
							DedupeKey:      "twenty:hold:deal:" + cid.String(),
							Subject:        "Hold lead after Twenty opportunity",
							Payload:        map[string]any{"contact_id": cid.String(), "reason": "Opportunity opened in Twenty"},
						})
						return herr
					}
				}
			}
		}
		s.notify(ctx, orgID, "", "deal")
	case kindTask:
		task, err := client.GetTask(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := s.d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectTask, extID.String()); derr != nil {
					return derr
				}
				s.notify(ctx, orgID, "", kindTask)
				return nil
			}
			return err
		}
		actor, _ := s.d.Repo.FallbackActor(ctx, orgID)
		set, err := BuildTaskMirrorSet(ctx, s.d.Repo, s.d.Repo, orgID, target.Generation, actor, []Task{task})
		if err != nil {
			return err
		}
		if err := ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set); err != nil {
			return err
		}
		s.notify(ctx, orgID, "", kindTask)
	case kindNote:
		note, err := client.GetNote(ctx, extID)
		if err != nil {
			if isNotFound(err) {
				if derr := s.d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectNote, extID.String()); derr != nil {
					return derr
				}
				s.notify(ctx, orgID, "", kindNote)
				return nil
			}
			return err
		}
		actor, _ := s.d.Repo.FallbackActor(ctx, orgID)
		set, err := BuildNoteMirrorSet(ctx, s.d.Repo, s.d.Repo, orgID, target.Generation, actor, []Note{note})
		if err != nil {
			return err
		}
		if err := ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set); err != nil {
			return err
		}
		s.notify(ctx, orgID, "", kindNote)
	case "taskTarget":
		var parentTaskID uuid.UUID
		archiveTaskTarget := func() error {
			pid, _ := s.d.Repo.TwentyRelationParentByEdge(ctx, orgID, target.Generation, kindTaskTarget, extID)
			set := &MirrorWriteSet{ArchivedEdges: []ArchivedRelationEdge{{
				Generation: target.Generation, Kind: kindTaskTarget, EdgeRemoteID: extID,
			}}}
			if err := ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set); err != nil {
				return err
			}
			if pid != uuid.Nil {
				if err := s.reprojectTask(ctx, orgID, target.Generation, client, pid); err != nil {
					return err
				}
			}
			s.notify(ctx, orgID, "", kindTask)
			return nil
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
			OrganizationID: orgID, Generation: target.Generation, Kind: kindTaskTarget,
			ParentRemoteID: tt.TaskID, TargetKind: tkind, TargetRemoteID: tid,
			EdgeRemoteID: tt.ID, VersionDigest: VersionDigest(tt),
		}}}
		if err := ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set); err != nil {
			return err
		}
		if err := s.reprojectTask(ctx, orgID, target.Generation, client, parentTaskID); err != nil {
			return err
		}
		s.notify(ctx, orgID, "", kindTask)
	case "noteTarget":
		var parentNoteID uuid.UUID
		archiveNoteTarget := func() error {
			pid, _ := s.d.Repo.TwentyRelationParentByEdge(ctx, orgID, target.Generation, kindNoteTarget, extID)
			set := &MirrorWriteSet{ArchivedEdges: []ArchivedRelationEdge{{
				Generation: target.Generation, Kind: kindNoteTarget, EdgeRemoteID: extID,
			}}}
			if err := ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set); err != nil {
				return err
			}
			if pid != uuid.Nil {
				if err := s.reprojectNote(ctx, orgID, target.Generation, client, pid); err != nil {
					return err
				}
			}
			s.notify(ctx, orgID, "", kindNote)
			return nil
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
			OrganizationID: orgID, Generation: target.Generation, Kind: kindNoteTarget,
			ParentRemoteID: nt.NoteID, TargetKind: tkind, TargetRemoteID: tid,
			EdgeRemoteID: nt.ID, VersionDigest: VersionDigest(nt),
		}}}
		if err := ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set); err != nil {
			return err
		}
		if err := s.reprojectNote(ctx, orgID, target.Generation, client, parentNoteID); err != nil {
			return err
		}
		s.notify(ctx, orgID, "", kindNote)
	}
	return nil
}

func (s *Service) reprojectTask(ctx context.Context, orgID uuid.UUID, generation int64, client *Client, taskID uuid.UUID) error {
	if taskID == uuid.Nil {
		return nil
	}
	task, err := client.GetTask(ctx, taskID)
	if err != nil {
		if isNotFound(err) {
			return s.d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectTask, taskID.String())
		}
		return err
	}
	actor, _ := s.d.Repo.FallbackActor(ctx, orgID)
	set, err := BuildTaskMirrorSet(ctx, s.d.Repo, s.d.Repo, orgID, generation, actor, []Task{task})
	if err != nil {
		return err
	}
	return ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set)
}

func (s *Service) reprojectNote(ctx context.Context, orgID uuid.UUID, generation int64, client *Client, noteID uuid.UUID) error {
	if noteID == uuid.Nil {
		return nil
	}
	note, err := client.GetNote(ctx, noteID)
	if err != nil {
		if isNotFound(err) {
			return s.d.Repo.DeleteMirrored(ctx, orgID, provider, models.CRMObjectNote, noteID.String())
		}
		return err
	}
	actor, _ := s.d.Repo.FallbackActor(ctx, orgID)
	set, err := BuildNoteMirrorSet(ctx, s.d.Repo, s.d.Repo, orgID, generation, actor, []Note{note})
	if err != nil {
		return err
	}
	if len(set.DeferredNotes) > 0 {
		set.DeletedNotes = append(set.DeletedNotes, note.ID.String())
	}
	return ApplyMirrorSet(ctx, nil, s.d.Repo, orgID, set)
}

var backfillKinds = []struct{ flag, object string }{
	{"deals", models.CRMObjectDeal},
	{"tasks", models.CRMObjectTask},
	{"notes", models.CRMObjectNote},
}

func (s *Service) backfill(ctx context.Context, orgID uuid.UUID, p map[string]any) error {
	if s.d.CRM == nil {
		return nil
	}
	for _, k := range backfillKinds {
		if on, _ := p[k.flag].(bool); !on {
			continue
		}
		if done, _ := p["done_"+k.flag].(bool); done {
			continue
		}
		after, _ := uuid.Parse(str(p, "after_"+k.flag))
		ids, err := s.d.Repo.UnlinkedNative(ctx, orgID, k.object, after, backfillBatch)
		if err != nil {
			return err
		}
		for _, id := range ids {
			switch k.object {
			case models.CRMObjectDeal:
				deal, derr := s.d.CRM.GetDeal(ctx, orgID, id)
				if derr != nil {
					return derr
				}
				if deal != nil {
					if xerr := s.PushDealCreate(ctx, orgID, deal); xerr != nil {
						return xerr
					}
				}
			case models.CRMObjectTask:
				task, terr := s.d.CRM.GetCRMTask(ctx, orgID, id)
				if terr != nil {
					return terr
				}
				if task != nil && task.Status != models.CRMTaskStatusCancelled {
					if xerr := s.PushTaskCreate(ctx, orgID, task); xerr != nil {
						return xerr
					}
				}
			case models.CRMObjectNote:
				note, nerr := s.d.CRM.GetNote(ctx, orgID, id)
				if nerr != nil {
					return nerr
				}
				if note != nil {
					if xerr := s.PushNoteCreate(ctx, orgID, note); xerr != nil {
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
	s.notify(ctx, orgID, "", models.CRMObjectDeal, kindTask, kindNote)
	return nil
}
