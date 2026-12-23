package twenty

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
)

var errSyncPending = errx.NewWithIdentifier(errx.Conflict, "crm_sync_pending", "Twenty write outcome is pending verification; the local record was retained.")

type externalOpProvider struct{ client *Client }

func (p externalOpProvider) Create(ctx context.Context, kind string, input any) (uuid.UUID, error) {
	switch kind {
	case kindOpportunity:
		in, ok := input.(OpportunityCreate)
		if !ok {
			return uuid.Nil, errors.New("invalid opportunity create input")
		}
		out, err := p.client.CreateOpportunity(ctx, in)
		return out.ID, err
	case kindTask:
		in, ok := input.(TaskCreate)
		if !ok {
			return uuid.Nil, errors.New("invalid task create input")
		}
		out, err := p.client.CreateTask(ctx, in)
		return out.ID, err
	case kindNote:
		in, ok := input.(NoteCreate)
		if !ok {
			return uuid.Nil, errors.New("invalid note create input")
		}
		out, err := p.client.CreateNote(ctx, in)
		return out.ID, err
	default:
		return uuid.Nil, errors.New("unsupported Twenty create kind")
	}
}

func (p externalOpProvider) FindByOperation(ctx context.Context, kind string, opID uuid.UUID) (uuid.UUID, bool, error) {
	if opID == uuid.Nil {
		return uuid.Nil, false, errors.New("invalid operation id")
	}
	var err error
	var id uuid.UUID
	switch kind {
	case kindOpportunity:
		var out Opportunity
		out, err = p.client.GetOpportunity(ctx, opID)
		id = out.ID
	case kindTask:
		var out Task
		out, err = p.client.GetTask(ctx, opID)
		id = out.ID
	case kindNote:
		var out Note
		out, err = p.client.GetNote(ctx, opID)
		id = out.ID
	default:
		return uuid.Nil, false, errors.New("unsupported Twenty recovery kind")
	}
	if err != nil {
		var perr *twentyrest.Error
		if errors.As(err, &perr) && perr.Status == 404 {
			return uuid.Nil, false, nil
		}
		return uuid.Nil, false, err
	}
	if id != opID {
		return uuid.Nil, false, nil
	}
	return id, true, nil
}

func (s *Service) resolveStageName(ctx context.Context, orgID, stageID uuid.UUID) (string, *errx.Error) {
	if stageID == uuid.Nil {
		return "", nil
	}
	link, err := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectStage, stageID)
	if err != nil {
		return "", errx.InternalError()
	}
	if link == nil || link.ExternalID == "" {
		return "", errx.New(errx.BadRequest, "selected stage is not supported by Twenty")
	}
	return link.ExternalID, nil
}

func (s *Service) runDurableCreate(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, client *Client, kind, linkType string, localID uuid.UUID, extraMeta map[string]any, buildInput func(opID uuid.UUID) any) (uuid.UUID, bool, *errx.Error) {
	rev := target.ConfigurationRevision
	if rev <= 0 {
		rev = 1
	}
	op, err := s.d.Repo.PrepareTwentyOperation(ctx, orgID, target.Generation, rev, kind, localID)
	if err != nil {
		return uuid.Nil, false, errSyncPending
	}
	engine := &OperationEngine{Store: s.d.Repo}
	var remoteID uuid.UUID
	created := false
	switch op.State {
	case models.TwentyOperationCompleted:
		if op.ExternalID == nil || *op.ExternalID == uuid.Nil {
			return uuid.Nil, false, errSyncPending
		}
		remoteID = *op.ExternalID
	case models.TwentyOperationRemoteIdentified:
		if op.ExternalID == nil || *op.ExternalID == uuid.Nil {
			return uuid.Nil, false, errSyncPending
		}
		res, ierr := engine.Identify(ctx, op, *op.ExternalID)
		if ierr != nil || res.RemoteID == nil || *res.RemoteID == uuid.Nil {
			return uuid.Nil, false, errSyncPending
		}
		remoteID = *res.RemoteID
	case models.TwentyOperationDispatchedUnknown:
		res, rerr := engine.Reconcile(ctx, op, externalOpProvider{client: client})
		if rerr != nil || res == nil || res.RemoteID == nil || *res.RemoteID == uuid.Nil {
			return uuid.Nil, false, errSyncPending
		}
		remoteID = *res.RemoteID
	case models.TwentyOperationPrepared:
		res, derr := engine.DispatchUnknown(ctx, op, externalOpProvider{client: client}, buildInput(op.ID))
		if derr != nil {
			if isDefiniteNonCreate(derr) {
				return uuid.Nil, false, userError(derr)
			}
			return uuid.Nil, false, errSyncPending
		}
		if res == nil || res.RemoteID == nil || *res.RemoteID == uuid.Nil {
			return uuid.Nil, false, errSyncPending
		}
		remoteID = *res.RemoteID
		created = true
	default:
		return uuid.Nil, false, errSyncPending
	}
	meta := map[string]any{"generation": target.Generation}
	for k, v := range extraMeta {
		meta[k] = v
	}
	if err := s.d.Repo.UpsertLink(ctx, &models.CRMExternalLink{
		OrganizationID: orgID,
		Provider:       provider,
		ObjectType:     linkType,
		LocalID:        localID,
		ExternalID:     remoteID.String(),
		Meta:           meta,
	}); err != nil {
		return uuid.Nil, false, errSyncPending
	}
	return remoteID, created, nil
}

var errSyncRetryUnavailable = errx.NewWithIdentifier(errx.ServiceUnavailable, "crm_sync_retry_unavailable", "Twenty sync is pending and could not be queued for retry; please retry.")

func (s *Service) enqueueReconcile(ctx context.Context, orgID uuid.UUID, kind string, localID uuid.UUID) error {
	if s == nil || s.d.Repo == nil || localID == uuid.Nil {
		return errors.New("twenty: reconcile enqueue unavailable")
	}
	jobKind := models.CRMJobPushDeal
	switch kind {
	case kindTask:
		jobKind = models.CRMJobPushTask
	case kindNote:
		jobKind = models.CRMJobPushNote
	}
	rctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if err := s.d.Repo.EnqueueJob(rctx, &models.CRMSyncJob{
		OrganizationID: orgID,
		Provider:       provider,
		Kind:           jobKind,
		DedupeKey:      "twenty:reconcile:" + kind + ":" + localID.String(),
		Subject:        "Reconcile " + kind,
		Payload:        map[string]any{"object_kind": kind, "local_id": localID.String()},
		NextAttemptAt:  time.Now().Add(15 * time.Second),
	}); err != nil {
		log.Warn().Err(err).Str("org_id", orgID.String()).Str("kind", kind).Str("local_id", localID.String()).Msg("twenty: could not enqueue reconcile job")
		return err
	}
	return nil
}

// resolveMissingLinkBeforeDelete prevents deleting local records while a
// durable create may have succeeded remotely without yet writing the external link.
func (s *Service) resolveMissingLinkBeforeDelete(ctx context.Context, client *Client, target *models.TwentyTargetBinding, orgID uuid.UUID, opKind, linkType string, localID uuid.UUID) (*models.CRMExternalLink, *errx.Error) {
	op, err := s.d.Repo.FindLatestTwentyOperation(ctx, orgID, opKind, localID)
	if err != nil {
		return nil, errx.InternalError()
	}
	if op == nil {
		return nil, nil
	}
	switch op.State {
	case models.TwentyOperationPrepared, models.TwentyOperationNeedsReview:
		if op.ExternalID == nil || *op.ExternalID == uuid.Nil {
			return nil, nil
		}
		return &models.CRMExternalLink{
			OrganizationID: orgID,
			Provider:       provider,
			ObjectType:     linkType,
			LocalID:        localID,
			ExternalID:     op.ExternalID.String(),
		}, nil
	case models.TwentyOperationCompleted, models.TwentyOperationRemoteIdentified:
		if op.ExternalID == nil || *op.ExternalID == uuid.Nil {
			return nil, errSyncPending
		}
		return &models.CRMExternalLink{
			OrganizationID: orgID,
			Provider:       provider,
			ObjectType:     linkType,
			LocalID:        localID,
			ExternalID:     op.ExternalID.String(),
		}, nil
	case models.TwentyOperationDispatchedUnknown:
		engine := &OperationEngine{Store: s.d.Repo}
		res, rerr := engine.Reconcile(ctx, op, externalOpProvider{client: client})
		if rerr == nil && res != nil && res.RemoteID != nil && *res.RemoteID != uuid.Nil {
			return &models.CRMExternalLink{
				OrganizationID: orgID,
				Provider:       provider,
				ObjectType:     linkType,
				LocalID:        localID,
				ExternalID:     res.RemoteID.String(),
			}, nil
		}
		// Only treat as absent when Reconcile actually checked Twenty and moved the
		// operation to needs_review; claim contention leaves op.State dispatched_unknown.
		if errors.Is(rerr, ErrOperationNeedsReview) && op.State == models.TwentyOperationNeedsReview && (res == nil || res.RemoteID == nil || *res.RemoteID == uuid.Nil) {
			return nil, nil
		}
		return nil, errSyncPending
	}
	return nil, nil
}

func (s *Service) ensureTaskTargetLink(ctx context.Context, orgID uuid.UUID, generation int64, taskRemoteID, targetRemoteID uuid.UUID, targetKind string, client *Client) error {
	existing, err := s.d.Repo.ListTwentyRelationLinks(ctx, orgID, generation, kindTaskTarget, taskRemoteID)
	if err != nil {
		return err
	}
	for _, rel := range existing {
		if rel.TargetKind == targetKind && rel.TargetRemoteID == targetRemoteID {
			return nil
		}
	}
	req := TaskTarget{TaskID: taskRemoteID}
	switch targetKind {
	case kindPerson:
		req.TargetPersonID = &targetRemoteID
	case kindOpportunity:
		req.TargetOpportunityID = &targetRemoteID
	default:
		return nil
	}
	edge, err := client.CreateTaskTarget(ctx, req)
	if err != nil {
		return err
	}
	return s.d.Repo.UpsertTwentyRelationLink(ctx, &models.TwentyRelationLink{
		OrganizationID: orgID,
		Generation:     generation,
		Kind:           kindTaskTarget,
		ParentRemoteID: taskRemoteID,
		TargetKind:     targetKind,
		TargetRemoteID: targetRemoteID,
		EdgeRemoteID:   edge.ID,
		Owned:          true,
	})
}

func (s *Service) PushDealCreate(ctx context.Context, orgID uuid.UUID, deal *models.Deal) *errx.Error {
	_, xerr := s.pushDealCreate(ctx, orgID, deal)
	return xerr
}

func (s *Service) pushDealCreate(ctx context.Context, orgID uuid.UUID, deal *models.Deal) (bool, *errx.Error) {
	if deal == nil {
		return false, errx.New(errx.BadRequest, "deal is required")
	}
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return false, xerr
	}
	stageName, xerr := s.resolveStageName(ctx, orgID, deal.StageID)
	if xerr != nil {
		return false, xerr
	}
	extraMeta := map[string]any{}
	var contactPtr *uuid.UUID
	if deal.ContactID != nil {
		extraMeta["contact_id"] = deal.ContactID.String()
		link, lerr := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, kindContact, *deal.ContactID)
		if lerr != nil {
			return false, errx.New(errx.ServiceUnavailable, "temporary error resolving Twenty contact link; please retry")
		}
		if link != nil {
			if pid, perr := uuid.Parse(link.ExternalID); perr == nil && pid != uuid.Nil {
				contactPtr = &pid
			}
		}
	}
	var ownerPtr *uuid.UUID
	if deal.AssignedTo != nil {
		ext, oerr := s.d.Repo.OwnerForUser(ctx, orgID, provider, *deal.AssignedTo)
		if oerr != nil {
			return false, errx.New(errx.ServiceUnavailable, "temporary error resolving Twenty owner mapping; please retry")
		}
		if ext != "" {
			extraMeta["owner"] = ext
			if oid, perr := uuid.Parse(ext); perr == nil && oid != uuid.Nil {
				ownerPtr = &oid
			}
		}
	}
	_, created, xerr := s.runDurableCreate(ctx, orgID, target, client, kindOpportunity, models.CRMObjectDeal, deal.ID, extraMeta, func(opID uuid.UUID) any {
		input := OpportunityCreate{
			ID:             &opID,
			Name:           deal.Name,
			Stage:          stageName,
			PointOfContact: contactPtr,
			OwnerID:        ownerPtr,
		}
		if deal.ExpectedCloseDate != nil {
			input.CloseDate = deal.ExpectedCloseDate.UTC().Format(time.RFC3339)
		}
		if deal.Value != nil {
			if micros, merr := MajorToMicros(*deal.Value); merr == nil {
				code := strings.ToUpper(strings.TrimSpace(deal.Currency))
				if len(code) != 3 {
					code = "USD"
				}
				input.Amount = &CurrencyAmount{AmountMicros: micros, CurrencyCode: code}
			}
		}
		return input
	})
	if xerr != nil {
		if xerr.Identifier == "crm_sync_pending" {
			if err := s.enqueueReconcile(ctx, orgID, "deal", deal.ID); err != nil {
				return false, errSyncRetryUnavailable
			}
		}
		return false, xerr
	}
	cid := ""
	if deal.ContactID != nil {
		cid = deal.ContactID.String()
	}
	s.notify(ctx, orgID, cid, models.CRMObjectDeal)
	return created, nil
}

func (s *Service) PushDealUpdate(ctx context.Context, orgID uuid.UUID, deal *models.Deal, upd *models.UpdateDeal) (*models.UpdateDeal, *errx.Error) {
	if deal == nil || upd == nil {
		return upd, nil
	}
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	link, err := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectDeal, deal.ID)
	if err != nil {
		return nil, errx.InternalError()
	}
	if link == nil {
		merged := *deal
		if upd.Name != nil {
			merged.Name = *upd.Name
		}
		if upd.Value != nil {
			merged.Value = upd.Value
		}
		if upd.Currency != nil {
			merged.Currency = *upd.Currency
		}
		if upd.StageID != nil {
			merged.StageID = *upd.StageID
		}
		if upd.AssignedTo != nil {
			merged.AssignedTo = upd.AssignedTo
		}
		if upd.ContactID != nil {
			merged.ContactID = upd.ContactID
		}
		if upd.ExpectedCloseDate != nil {
			merged.ExpectedCloseDate = upd.ExpectedCloseDate
		}
		if upd.LostReason != nil {
			merged.LostReason = upd.LostReason
		}
		if upd.Status != nil {
			merged.Status = models.DealStatus(*upd.Status)
		}
		created, xerr := s.pushDealCreate(ctx, orgID, &merged)
		if xerr != nil {
			return nil, xerr
		}
		if created {
			return upd, nil
		}
		link, err = s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectDeal, deal.ID)
		if err != nil {
			return nil, errx.InternalError()
		}
		if link == nil {
			return upd, nil
		}
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return nil, errSyncPending
	}
	patch := OpportunityUpdate{Name: upd.Name}
	hasPatch := upd.Name != nil
	if upd.StageID != nil {
		stageName, xerr := s.resolveStageName(ctx, orgID, *upd.StageID)
		if xerr != nil {
			return nil, xerr
		}
		if stageName != "" {
			patch.Stage = &stageName
			hasPatch = true
		}
	} else if upd.Status != nil {
		switch models.DealStatus(*upd.Status) {
		case models.DealStatusWon:
			st := "CUSTOMER"
			patch.Stage = &st
			hasPatch = true
		case models.DealStatusOpen:
			opp, gerr := client.GetOpportunity(ctx, extID)
			if gerr != nil {
				return nil, userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, gerr)
			}
			if strings.EqualFold(strings.TrimSpace(opp.Stage), "CUSTOMER") || deal.Status != models.DealStatusOpen {
				st := "NEW"
				patch.Stage = &st
				hasPatch = true
			}
		case models.DealStatusLost:
			return nil, errx.New(errx.BadRequest, "Twenty opportunities cannot be marked lost via status alone; move to a lost stage in Twenty")
		default:
			return nil, errx.New(errx.BadRequest, "unsupported deal status for Twenty")
		}
	}
	if upd.ContactID != nil {
		clink, cerr := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, kindContact, *upd.ContactID)
		if cerr != nil {
			return nil, errx.InternalError()
		}
		if clink != nil {
			if pid, perr := uuid.Parse(clink.ExternalID); perr == nil && pid != uuid.Nil {
				patch.PointOfContact = &pid
				hasPatch = true
			}
		}
	}
	if upd.ExpectedCloseDate != nil {
		cd := upd.ExpectedCloseDate.UTC().Format(time.RFC3339)
		patch.CloseDate = &cd
		hasPatch = true
	}
	if upd.AssignedTo != nil {
		ext, oerr := s.d.Repo.OwnerForUser(ctx, orgID, provider, *upd.AssignedTo)
		if oerr != nil {
			return nil, errx.InternalError()
		}
		if ext == "" {
			return nil, errx.NewWithIdentifier(errx.BadRequest, "crm_owner_unmapped",
				"That member is not a Twenty user yet. Match them to a Twenty member in Integrations > Twenty.")
		}
		oid, perr := uuid.Parse(ext)
		if perr != nil || oid == uuid.Nil {
			return nil, errx.NewWithIdentifier(errx.BadRequest, "crm_owner_unmapped",
				"That member is not a Twenty user yet. Match them to a Twenty member in Integrations > Twenty.")
		}
		patch.OwnerID = &oid
		hasPatch = true
	}
	if upd.Value != nil || upd.Currency != nil {
		val := upd.Value
		if val == nil {
			val = deal.Value
		}
		if val != nil {
			if micros, merr := MajorToMicros(*val); merr == nil {
				code := deal.Currency
				if upd.Currency != nil {
					code = *upd.Currency
				}
				code = strings.ToUpper(strings.TrimSpace(code))
				if len(code) != 3 {
					code = "USD"
				}
				patch.Amount = &CurrencyAmount{AmountMicros: micros, CurrencyCode: code}
				hasPatch = true
			}
		}
	}
	if hasPatch {
		if _, err := client.UpdateOpportunity(ctx, extID, patch); err != nil {
			return nil, userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, err)
		}
	}
	cid := ""
	if upd.ContactID != nil {
		cid = upd.ContactID.String()
	} else if deal.ContactID != nil {
		cid = deal.ContactID.String()
	}
	s.notify(ctx, orgID, cid, "deal")
	return upd, nil
}

func (s *Service) PushDealDelete(ctx context.Context, orgID, dealID uuid.UUID) *errx.Error {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectDeal, dealID)
	if err != nil {
		return errx.InternalError()
	}
	if link == nil {
		var derr *errx.Error
		link, derr = s.resolveMissingLinkBeforeDelete(ctx, client, target, orgID, kindOpportunity, models.CRMObjectDeal, dealID)
		if derr != nil {
			return derr
		}
		if link == nil {
			return nil
		}
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return nil
	}
	if err := client.DeleteOpportunity(ctx, extID); err != nil {
		return userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, err)
	}
	_ = s.d.Repo.DeleteLinkByLocal(ctx, orgID, provider, models.CRMObjectDeal, dealID)
	cid := linkMetaString(link, "contact_id")
	s.notify(ctx, orgID, cid, "deal")
	return nil
}

func (s *Service) PushTaskCreate(ctx context.Context, orgID uuid.UUID, task *models.CRMTask) *errx.Error {
	_, xerr := s.pushTaskCreate(ctx, orgID, task)
	return xerr
}

func (s *Service) pushTaskCreate(ctx context.Context, orgID uuid.UUID, task *models.CRMTask) (bool, *errx.Error) {
	if task == nil {
		return false, errx.New(errx.BadRequest, "task is required")
	}
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return false, xerr
	}
	extraMeta := map[string]any{}
	var assigneePtr *uuid.UUID
	if task.AssignedTo != nil {
		ext, oerr := s.d.Repo.OwnerForUser(ctx, orgID, provider, *task.AssignedTo)
		if oerr != nil {
			return false, errx.New(errx.ServiceUnavailable, "temporary error resolving Twenty owner mapping; please retry")
		}
		if ext != "" {
			extraMeta["owner"] = ext
			if oid, perr := uuid.Parse(ext); perr == nil && oid != uuid.Nil {
				assigneePtr = &oid
			}
		}
	}
	taskStatus := "TODO"
	if task.Status != "" {
		switch task.Status {
		case models.CRMTaskStatusPending:
			taskStatus = "TODO"
		case models.CRMTaskStatusInProgress:
			taskStatus = "IN_PROGRESS"
		case models.CRMTaskStatusCompleted:
			taskStatus = "DONE"
		case models.CRMTaskStatusCancelled:
			return false, errx.New(errx.BadRequest, "Twenty tasks do not support cancelled status")
		default:
			return false, errx.New(errx.BadRequest, "unsupported task status for Twenty")
		}
	}
	createdID, created, xerr := s.runDurableCreate(ctx, orgID, target, client, kindTask, models.CRMObjectTask, task.ID, extraMeta, func(opID uuid.UUID) any {
		input := TaskCreate{ID: &opID, Title: task.Title, Status: taskStatus, AssigneeID: assigneePtr}
		if task.Description != nil {
			input.Body = &RichTextV2{Markdown: *task.Description}
		}
		if task.DueDate != nil {
			input.DueAt = task.DueDate.UTC().Format("2006-01-02T15:04:05Z")
		}
		return input
	})
	if xerr != nil {
		if xerr.Identifier == "crm_sync_pending" {
			if err := s.enqueueReconcile(ctx, orgID, kindTask, task.ID); err != nil {
				return false, errSyncRetryUnavailable
			}
		}
		return false, xerr
	}
	if task.ContactID != nil {
		link, lerr := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, kindContact, *task.ContactID)
		if lerr != nil {
			if err := s.enqueueReconcile(ctx, orgID, kindTask, task.ID); err != nil {
				return false, errSyncRetryUnavailable
			}
			return false, errSyncPending
		}
		if link != nil {
			if pid, perr := uuid.Parse(link.ExternalID); perr == nil && pid != uuid.Nil {
				if err := s.ensureTaskTargetLink(ctx, orgID, target.Generation, createdID, pid, kindPerson, client); err != nil {
					if rerr := s.enqueueReconcile(ctx, orgID, kindTask, task.ID); rerr != nil {
						return false, errSyncRetryUnavailable
					}
					return false, errSyncPending
				}
			}
		}
	}
	if task.DealID != nil {
		link, lerr := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectDeal, *task.DealID)
		if lerr != nil {
			if err := s.enqueueReconcile(ctx, orgID, kindTask, task.ID); err != nil {
				return false, errSyncRetryUnavailable
			}
			return false, errSyncPending
		}
		if link != nil {
			if did, perr := uuid.Parse(link.ExternalID); perr == nil && did != uuid.Nil {
				if err := s.ensureTaskTargetLink(ctx, orgID, target.Generation, createdID, did, kindOpportunity, client); err != nil {
					if rerr := s.enqueueReconcile(ctx, orgID, kindTask, task.ID); rerr != nil {
						return false, errSyncRetryUnavailable
					}
					return false, errSyncPending
				}
			}
		}
	}
	cid := ""
	if task.ContactID != nil {
		cid = task.ContactID.String()
	}
	s.notify(ctx, orgID, cid, kindTask)
	return created, nil
}

func (s *Service) PushTaskUpdate(ctx context.Context, orgID uuid.UUID, task *models.CRMTask, upd *models.UpdateCRMTask) *errx.Error {
	if task == nil || upd == nil {
		return nil
	}
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectTask, task.ID)
	if err != nil {
		return errx.InternalError()
	}
	if link == nil {
		merged := *task
		if upd.Title != nil {
			merged.Title = *upd.Title
		}
		if upd.Description != nil {
			merged.Description = upd.Description
		}
		if upd.DueDate != nil {
			merged.DueDate = upd.DueDate
		}
		if upd.AssignedTo != nil {
			merged.AssignedTo = upd.AssignedTo
		}
		if upd.Status != nil {
			merged.Status = models.CRMTaskStatus(*upd.Status)
		}
		if upd.Priority != nil {
			merged.Priority = models.CRMTaskPriority(*upd.Priority)
		}
		created, xerr := s.pushTaskCreate(ctx, orgID, &merged)
		if xerr != nil {
			return xerr
		}
		if created {
			return nil
		}
		link, err = s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectTask, task.ID)
		if err != nil {
			return errx.InternalError()
		}
		if link == nil {
			return nil
		}
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return errSyncPending
	}
	patch := TaskUpdate{Title: upd.Title}
	hasPatch := upd.Title != nil
	if upd.Description != nil {
		patch.Body = &RichTextV2{Markdown: *upd.Description}
		hasPatch = true
	}
	if upd.DueDate != nil {
		due := upd.DueDate.UTC().Format("2006-01-02T15:04:05Z")
		patch.DueAt = &due
		hasPatch = true
	}
	if upd.AssignedTo != nil {
		ext, oerr := s.d.Repo.OwnerForUser(ctx, orgID, provider, *upd.AssignedTo)
		if oerr != nil {
			return errx.InternalError()
		}
		if ext == "" {
			return errx.NewWithIdentifier(errx.BadRequest, "crm_owner_unmapped",
				"That member is not a Twenty user yet. Match them to a Twenty member in Integrations > Twenty.")
		}
		oid, perr := uuid.Parse(ext)
		if perr != nil || oid == uuid.Nil {
			return errx.NewWithIdentifier(errx.BadRequest, "crm_owner_unmapped",
				"That member is not a Twenty user yet. Match them to a Twenty member in Integrations > Twenty.")
		}
		patch.AssigneeID = &oid
		hasPatch = true
	}
	if upd.Status != nil {
		switch models.CRMTaskStatus(*upd.Status) {
		case models.CRMTaskStatusInProgress:
			st := "IN_PROGRESS"
			patch.Status = &st
		case models.CRMTaskStatusCompleted:
			st := "DONE"
			patch.Status = &st
		case models.CRMTaskStatusPending:
			st := "TODO"
			patch.Status = &st
		case models.CRMTaskStatusCancelled:
			return errx.New(errx.BadRequest, "Twenty tasks do not support cancelled status")
		default:
			return errx.New(errx.BadRequest, "unsupported task status for Twenty")
		}
		hasPatch = true
	}
	if hasPatch {
		if _, err := client.UpdateTask(ctx, extID, patch); err != nil {
			return userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, err)
		}
	}
	cid := ""
	if task.ContactID != nil {
		cid = task.ContactID.String()
	}
	s.notify(ctx, orgID, cid, kindTask)
	return nil
}

func (s *Service) PushTasksBulk(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID, status, _ *string) *errx.Error {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	if status == nil {
		return nil
	}
	var mapped string
	switch models.CRMTaskStatus(*status) {
	case models.CRMTaskStatusInProgress:
		mapped = "IN_PROGRESS"
	case models.CRMTaskStatusCompleted:
		mapped = "DONE"
	case models.CRMTaskStatusPending:
		mapped = "TODO"
	case models.CRMTaskStatusCancelled:
		return errx.New(errx.BadRequest, "Twenty tasks do not support cancelled status")
	default:
		return errx.New(errx.BadRequest, "unsupported task status for Twenty")
	}
	for _, id := range ids {
		link, err := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectTask, id)
		if err != nil {
			return errx.InternalError()
		}
		if link == nil {
			continue
		}
		if extID, perr := uuid.Parse(link.ExternalID); perr == nil && extID != uuid.Nil {
			if _, uerr := client.UpdateTask(ctx, extID, TaskUpdate{Status: &mapped}); uerr != nil {
				return userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, uerr)
			}
		}
	}
	s.notify(ctx, orgID, "", kindTask)
	return nil
}

func (s *Service) PushTasksDelete(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) *errx.Error {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	for _, id := range ids {
		link, err := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectTask, id)
		if err != nil {
			return errx.InternalError()
		}
		if link == nil {
			var derr *errx.Error
			link, derr = s.resolveMissingLinkBeforeDelete(ctx, client, target, orgID, kindTask, models.CRMObjectTask, id)
			if derr != nil {
				return derr
			}
			if link == nil {
				continue
			}
		}
		if extID, perr := uuid.Parse(link.ExternalID); perr == nil && extID != uuid.Nil {
			if derr := client.DeleteTask(ctx, extID); derr != nil {
				return userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, derr)
			}
			_ = s.d.Repo.DeleteLinkByLocal(ctx, orgID, provider, models.CRMObjectTask, id)
		}
	}
	s.notify(ctx, orgID, "", kindTask)
	return nil
}

func (s *Service) PushNoteCreate(ctx context.Context, orgID uuid.UUID, note *models.ContactNote) *errx.Error {
	if note == nil {
		return errx.New(errx.BadRequest, "note is required")
	}
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	extraMeta := map[string]any{}
	if note.ContactID != uuid.Nil {
		extraMeta["contact_id"] = note.ContactID.String()
	}
	createdID, _, xerr := s.runDurableCreate(ctx, orgID, target, client, kindNote, models.CRMObjectNote, note.ID, extraMeta, func(opID uuid.UUID) any {
		return NoteCreate{ID: &opID, Title: "Note", Body: &RichTextV2{Markdown: note.Content}}
	})
	if xerr != nil {
		if xerr.Identifier == "crm_sync_pending" {
			if err := s.enqueueReconcile(ctx, orgID, kindNote, note.ID); err != nil {
				return errSyncRetryUnavailable
			}
		}
		return xerr
	}
	link, lerr := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, kindContact, note.ContactID)
	if lerr != nil {
		if err := s.enqueueReconcile(ctx, orgID, kindNote, note.ID); err != nil {
			return errSyncRetryUnavailable
		}
		return errSyncPending
	}
	if link != nil {
		if pid, perr := uuid.Parse(link.ExternalID); perr == nil && pid != uuid.Nil {
			existing, lerr := s.d.Repo.ListTwentyRelationLinks(ctx, orgID, target.Generation, kindNoteTarget, createdID)
			if lerr != nil {
				if err := s.enqueueReconcile(ctx, orgID, kindNote, note.ID); err != nil {
					return errSyncRetryUnavailable
				}
				return errSyncPending
			}
			alreadyLinked := false
			for _, rel := range existing {
				if rel.TargetKind == kindPerson && rel.TargetRemoteID == pid {
					alreadyLinked = true
					break
				}
			}
			if !alreadyLinked {
				edge, eerr := client.CreateNoteTarget(ctx, NoteTarget{NoteID: createdID, TargetPersonID: &pid})
				if eerr != nil {
					if err := s.enqueueReconcile(ctx, orgID, kindNote, note.ID); err != nil {
						return errSyncRetryUnavailable
					}
					return errSyncPending
				}
				if rerr := s.d.Repo.UpsertTwentyRelationLink(ctx, &models.TwentyRelationLink{
					OrganizationID: orgID,
					Generation:     target.Generation,
					Kind:           kindNoteTarget,
					ParentRemoteID: createdID,
					TargetKind:     kindPerson,
					TargetRemoteID: pid,
					EdgeRemoteID:   edge.ID,
					Owned:          true,
				}); rerr != nil {
					if err := s.enqueueReconcile(ctx, orgID, kindNote, note.ID); err != nil {
						return errSyncRetryUnavailable
					}
					return errSyncPending
				}
			}
		}
	}
	s.notify(ctx, orgID, note.ContactID.String(), kindNote)
	return nil
}

func (s *Service) PushNoteUpdate(ctx context.Context, orgID, noteID uuid.UUID, content string) *errx.Error {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectNote, noteID)
	if err != nil {
		return errx.InternalError()
	}
	if link == nil {
		return errx.New(errx.NotFound, "note is not linked to Twenty")
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return errSyncPending
	}
	if _, err := client.UpdateNote(ctx, extID, NoteUpdate{Body: &RichTextV2{Markdown: content}}); err != nil {
		return userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, err)
	}
	s.notify(ctx, orgID, linkMetaString(link, "contact_id"), kindNote)
	return nil
}

func (s *Service) PushNoteDelete(ctx context.Context, orgID, noteID uuid.UUID) *errx.Error {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := s.d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectNote, noteID)
	if err != nil {
		return errx.InternalError()
	}
	if link == nil {
		var derr *errx.Error
		link, derr = s.resolveMissingLinkBeforeDelete(ctx, client, target, orgID, kindNote, models.CRMObjectNote, noteID)
		if derr != nil {
			return derr
		}
		if link == nil {
			return nil
		}
	}
	if extID, perr := uuid.Parse(link.ExternalID); perr == nil && extID != uuid.Nil {
		if err := client.DeleteNote(ctx, extID); err != nil {
			return userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, err)
		}
		_ = s.d.Repo.DeleteLinkByLocal(ctx, orgID, provider, models.CRMObjectNote, noteID)
	}
	s.notify(ctx, orgID, linkMetaString(link, "contact_id"), kindNote)
	return nil
}

func (*Service) TaskTypes(context.Context, uuid.UUID) []models.CRMTaskType { return nil }

func linkMetaString(l *models.CRMExternalLink, key string) string {
	if l == nil || l.Meta == nil {
		return ""
	}
	v, _ := l.Meta[key].(string)
	return strings.TrimSpace(v)
}

func (s *Service) ownerNames(ctx context.Context, orgID uuid.UUID) map[string]string {
	out := map[string]string{}
	if s == nil || s.d.Repo == nil {
		return out
	}
	owners, err := s.d.Repo.ListOwners(ctx, orgID, provider)
	if err != nil {
		return out
	}
	for _, o := range owners {
		if name := o.DisplayName(); o.ExternalID != "" && name != "" {
			out[o.ExternalID] = name
		}
	}
	return out
}

func (s *Service) DecorateDeals(ctx context.Context, orgID uuid.UUID, deals []models.Deal) {
	if s == nil || s.d.Repo == nil || len(deals) == 0 {
		return
	}
	ids := make([]uuid.UUID, len(deals))
	for i := range deals {
		ids[i] = deals[i].ID
	}
	links, err := s.d.Repo.LinksForLocal(ctx, orgID, provider, models.CRMObjectDeal, ids)
	if err != nil {
		return
	}
	origin := s.targetOrigin(ctx, orgID)
	ownerNames := s.ownerNames(ctx, orgID)
	for i := range deals {
		if l, ok := links[deals[i].ID]; ok {
			ref := &models.CRMExternalRef{
				Provider:   provider,
				ExternalID: l.ExternalID,
				SyncedAt:   l.SyncedAt,
			}
			if origin != "" {
				ref.URL = origin + "/object/opportunity/" + l.ExternalID
			}
			if deals[i].AssignedTo == nil {
				if extOwner := linkMetaString(&l, "owner"); extOwner != "" {
					ref.OwnerName = ownerNames[extOwner]
				}
			}
			deals[i].External = ref
		}
	}
}

func (s *Service) DecorateTasks(ctx context.Context, orgID uuid.UUID, tasks []models.CRMTask) {
	if s == nil || s.d.Repo == nil || len(tasks) == 0 {
		return
	}
	ids := make([]uuid.UUID, len(tasks))
	for i := range tasks {
		ids[i] = tasks[i].ID
	}
	links, err := s.d.Repo.LinksForLocal(ctx, orgID, provider, models.CRMObjectTask, ids)
	if err != nil {
		return
	}
	origin := s.targetOrigin(ctx, orgID)
	ownerNames := s.ownerNames(ctx, orgID)
	for i := range tasks {
		if l, ok := links[tasks[i].ID]; ok {
			ref := &models.CRMExternalRef{
				Provider:   provider,
				ExternalID: l.ExternalID,
				SyncedAt:   l.SyncedAt,
			}
			if origin != "" {
				ref.URL = origin + "/object/task/" + l.ExternalID
			}
			if tasks[i].AssignedTo == nil {
				if extOwner := linkMetaString(&l, "owner"); extOwner != "" {
					ref.OwnerName = ownerNames[extOwner]
				}
			}
			tasks[i].External = ref
		}
	}
}

func (s *Service) DecorateNotes(ctx context.Context, orgID uuid.UUID, notes []models.ContactNote) {
	if s == nil || s.d.Repo == nil || len(notes) == 0 {
		return
	}
	ids := make([]uuid.UUID, len(notes))
	for i := range notes {
		ids[i] = notes[i].ID
	}
	links, err := s.d.Repo.LinksForLocal(ctx, orgID, provider, models.CRMObjectNote, ids)
	if err != nil {
		return
	}
	origin := s.targetOrigin(ctx, orgID)
	for i := range notes {
		if l, ok := links[notes[i].ID]; ok {
			ref := &models.CRMExternalRef{
				Provider:   provider,
				ExternalID: l.ExternalID,
				SyncedAt:   l.SyncedAt,
			}
			if origin != "" {
				ref.URL = origin + "/object/note/" + l.ExternalID
			}
			notes[i].External = ref
		}
	}
}

func (s *Service) DecoratePipelines(ctx context.Context, orgID uuid.UUID, pipes []models.Pipeline) {
	if s == nil || s.d.Repo == nil || len(pipes) == 0 {
		return
	}
	ids := make([]uuid.UUID, 0, len(pipes))
	var stageIDs []uuid.UUID
	for _, p := range pipes {
		ids = append(ids, p.ID)
		for _, st := range p.Stages {
			stageIDs = append(stageIDs, st.ID)
		}
	}
	links, err := s.d.Repo.LinksForLocal(ctx, orgID, provider, models.CRMObjectPipeline, ids)
	if err != nil {
		return
	}
	slinks, _ := s.d.Repo.LinksForLocal(ctx, orgID, provider, models.CRMObjectStage, stageIDs)
	origin := s.targetOrigin(ctx, orgID)
	for i := range pipes {
		if l, ok := links[pipes[i].ID]; ok {
			ref := &models.CRMExternalRef{
				Provider:   provider,
				ExternalID: l.ExternalID,
				SyncedAt:   l.SyncedAt,
			}
			if origin != "" {
				ref.URL = origin + "/objects/opportunities"
			}
			pipes[i].External = ref
		}
		for j := range pipes[i].Stages {
			if l, ok := slinks[pipes[i].Stages[j].ID]; ok {
				if closed, ok := l.Meta["closed"].(bool); ok {
					pipes[i].Stages[j].Closed = closed
				}
				if won, ok := l.Meta["won"].(bool); ok {
					pipes[i].Stages[j].Won = won
				}
			}
		}
	}
}

func (*Service) PipelinesManaged() *errx.Error {
	return errx.NewWithIdentifier(errx.Conflict, "crm_managed_externally",
		"Pipelines are managed in Twenty. Edit them there and they update here within minutes.")
}

func (*Service) TaskTypesManaged() *errx.Error {
	return errx.NewWithIdentifier(errx.Conflict, "crm_managed_externally",
		"Task types are managed in Twenty while Twenty is your CRM.")
}
