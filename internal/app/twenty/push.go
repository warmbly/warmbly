package twenty

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
	"github.com/warmbly/warmbly/internal/repository"
)

// CRMExternal implements Warmbly's crm.External write-through port for
// Twenty-owned workspaces. All mutations check scope, active target, and
// generation, and surface uncertain outcomes via crm_sync_pending rather than
// deleting pending local rows.
type CRMExternal struct {
	repo     repository.CRMProviderRepository
	conns    Connections
	cache    *cache.Cache
	realtime Realtime
}

func (e *CRMExternal) notify(ctx context.Context, orgID uuid.UUID, contactID string, objects ...string) {
	if e != nil && e.realtime != nil {
		e.realtime.PublishCRMSynced(ctx, orgID, objects, contactID)
	}
}

func (e *CRMExternal) targetOrigin(ctx context.Context, orgID uuid.UUID) string {
	if e == nil || e.repo == nil {
		return ""
	}
	target, err := e.repo.GetTwentyTarget(ctx, orgID)
	if err != nil || target == nil {
		return ""
	}
	return strings.TrimRight(strings.TrimSpace(target.Origin), "/")
}

func NewCRMExternal(repo repository.CRMProviderRepository, conns ...Connections) *CRMExternal {
	var c Connections
	if len(conns) > 0 {
		c = conns[0]
	}
	return &CRMExternal{repo: repo, conns: c}
}

func NewCRMExternalWithCache(repo repository.CRMProviderRepository, conns Connections, rc *cache.Cache) *CRMExternal {
	return &CRMExternal{repo: repo, conns: conns, cache: rc}
}

func (e *CRMExternal) Active(ctx context.Context, orgID uuid.UUID) bool {
	if e == nil || e.repo == nil {
		return false
	}
	row, err := e.repo.GetSettings(ctx, orgID)
	return err == nil && row != nil && row.Provider == provider
}

func (e *CRMExternal) activeClient(ctx context.Context, orgID uuid.UUID) (*Client, *models.TwentyTargetBinding, *errx.Error) {
	if e == nil || e.repo == nil || e.conns == nil {
		return nil, nil, errTargetUnavailable
	}
	row, err := e.repo.GetSettings(ctx, orgID)
	if err != nil || row == nil || row.Provider != provider || row.ConnectionID == nil {
		return nil, nil, errTargetUnavailable
	}
	target, err := e.repo.GetTwentyTarget(ctx, orgID)
	if err != nil || target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != *row.ConnectionID {
		return nil, nil, errTargetUnavailable
	}
	cfg, conn, err := e.conns.ConnectionConfig(ctx, orgID, *row.ConnectionID)
	if err != nil || conn == nil || conn.Provider != models.IntegrationTwenty {
		return nil, nil, errTargetUnavailable
	}
	origin, _ := cfg["origin"].(string)
	apiKey, _ := cfg["api_key"].(string)
	client, err := NewClientForWorkspace(origin, apiKey, workspaceBudgetKey(target, *row.ConnectionID), e.cache)
	if err != nil {
		return nil, nil, errTargetUnavailable
	}
	return client, target, nil
}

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

func (e *CRMExternal) resolveStageName(ctx context.Context, orgID, stageID uuid.UUID) (string, *errx.Error) {
	if stageID == uuid.Nil {
		return "", nil
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectStage, stageID)
	if err != nil {
		return "", errx.InternalError()
	}
	if link == nil || link.ExternalID == "" {
		return "", errx.New(errx.BadRequest, "selected stage is not supported by Twenty")
	}
	return link.ExternalID, nil
}

func (e *CRMExternal) runDurableCreate(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, client *Client, kind, linkType string, localID uuid.UUID, extraMeta map[string]any, buildInput func(opID uuid.UUID) any) (uuid.UUID, *errx.Error) {
	rev := target.ConfigurationRevision
	if rev <= 0 {
		rev = 1
	}
	op, err := e.repo.PrepareTwentyOperation(ctx, orgID, target.Generation, rev, kind, localID)
	if err != nil {
		return uuid.Nil, errSyncPending
	}
	engine := &OperationEngine{Store: e.repo}
	var remoteID uuid.UUID
	switch op.State {
	case models.TwentyOperationCompleted:
		if op.ExternalID == nil || *op.ExternalID == uuid.Nil {
			return uuid.Nil, errSyncPending
		}
		remoteID = *op.ExternalID
	case models.TwentyOperationRemoteIdentified:
		if op.ExternalID == nil || *op.ExternalID == uuid.Nil {
			return uuid.Nil, errSyncPending
		}
		res, ierr := engine.Identify(ctx, op, *op.ExternalID)
		if ierr != nil || res.RemoteID == nil || *res.RemoteID == uuid.Nil {
			return uuid.Nil, errSyncPending
		}
		remoteID = *res.RemoteID
	case models.TwentyOperationDispatchedUnknown:
		res, rerr := engine.Reconcile(ctx, op, externalOpProvider{client: client})
		if rerr != nil || res == nil || res.RemoteID == nil || *res.RemoteID == uuid.Nil {
			return uuid.Nil, errSyncPending
		}
		remoteID = *res.RemoteID
	case models.TwentyOperationPrepared:
		res, derr := engine.DispatchUnknown(ctx, op, externalOpProvider{client: client}, buildInput(op.ID))
		if derr != nil {
			if isDefiniteNonCreate(derr) {
				return uuid.Nil, userError(derr)
			}
			return uuid.Nil, errSyncPending
		}
		if res == nil || res.RemoteID == nil || *res.RemoteID == uuid.Nil {
			return uuid.Nil, errSyncPending
		}
		remoteID = *res.RemoteID
	default:
		return uuid.Nil, errSyncPending
	}
	meta := map[string]any{"generation": target.Generation}
	for k, v := range extraMeta {
		meta[k] = v
	}
	if err := e.repo.UpsertLink(ctx, &models.CRMExternalLink{
		OrganizationID: orgID,
		Provider:       provider,
		ObjectType:     linkType,
		LocalID:        localID,
		ExternalID:     remoteID.String(),
		Meta:           meta,
	}); err != nil {
		return uuid.Nil, errSyncPending
	}
	return remoteID, nil
}

func (e *CRMExternal) enqueueReconcile(ctx context.Context, orgID uuid.UUID, kind string, localID uuid.UUID) {
	if e == nil || e.repo == nil || localID == uuid.Nil {
		return
	}
	jobKind := models.CRMJobPushDeal
	switch kind {
	case kindTask:
		jobKind = models.CRMJobPushTask
	case kindNote:
		jobKind = models.CRMJobPushNote
	}
	_ = e.repo.EnqueueJob(ctx, &models.CRMSyncJob{
		OrganizationID: orgID,
		Provider:       provider,
		Kind:           jobKind,
		DedupeKey:      "twenty:reconcile:" + kind + ":" + localID.String(),
		Subject:        "Reconcile " + kind,
		Payload:        map[string]any{"object_kind": kind, "local_id": localID.String()},
		NextAttemptAt:  time.Now().Add(15 * time.Second),
	})
}

func (e *CRMExternal) PushDealCreate(ctx context.Context, orgID uuid.UUID, deal *models.Deal) *errx.Error {
	if deal == nil {
		return errx.New(errx.BadRequest, "deal is required")
	}
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	stageName, xerr := e.resolveStageName(ctx, orgID, deal.StageID)
	if xerr != nil {
		return xerr
	}
	extraMeta := map[string]any{}
	var contactPtr *uuid.UUID
	if deal.ContactID != nil {
		extraMeta["contact_id"] = deal.ContactID.String()
		if link, _ := e.repo.GetLinkByLocal(ctx, orgID, provider, kindContact, *deal.ContactID); link != nil {
			if pid, perr := uuid.Parse(link.ExternalID); perr == nil && pid != uuid.Nil {
				contactPtr = &pid
			}
		}
	}
	var ownerPtr *uuid.UUID
	if deal.AssignedTo != nil {
		if ext, _ := e.repo.OwnerForUser(ctx, orgID, provider, *deal.AssignedTo); ext != "" {
			extraMeta["owner"] = ext
			if oid, oerr := uuid.Parse(ext); oerr == nil && oid != uuid.Nil {
				ownerPtr = &oid
			}
		}
	}
	_, xerr = e.runDurableCreate(ctx, orgID, target, client, kindOpportunity, models.CRMObjectDeal, deal.ID, extraMeta, func(opID uuid.UUID) any {
		input := OpportunityCreate{
			ID:             &opID,
			Name:           deal.Name,
			Stage:          stageName,
			PointOfContact: contactPtr,
			OwnerID:        ownerPtr,
		}
		if deal.ExpectedCloseDate != nil {
			input.CloseDate = deal.ExpectedCloseDate.UTC().Format("2006-01-02")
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
			e.enqueueReconcile(ctx, orgID, "deal", deal.ID)
		}
		return xerr
	}
	cid := ""
	if deal.ContactID != nil {
		cid = deal.ContactID.String()
	}
	e.notify(ctx, orgID, cid, "deal")
	return nil
}

func (e *CRMExternal) PushDealUpdate(ctx context.Context, orgID uuid.UUID, deal *models.Deal, upd *models.UpdateDeal) (*models.UpdateDeal, *errx.Error) {
	if deal == nil || upd == nil {
		return upd, nil
	}
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectDeal, deal.ID)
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
		if xerr := e.PushDealCreate(ctx, orgID, &merged); xerr != nil {
			return nil, xerr
		}
		return upd, nil
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return nil, errSyncPending
	}
	patch := OpportunityUpdate{Name: upd.Name}
	if upd.StageID != nil {
		stageName, xerr := e.resolveStageName(ctx, orgID, *upd.StageID)
		if xerr != nil {
			return nil, xerr
		}
		if stageName != "" {
			patch.Stage = &stageName
		}
	}
	if upd.ExpectedCloseDate != nil {
		cd := upd.ExpectedCloseDate.UTC().Format("2006-01-02")
		patch.CloseDate = &cd
	}
	if upd.AssignedTo != nil {
		ext, oerr := e.repo.OwnerForUser(ctx, orgID, provider, *upd.AssignedTo)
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
	}
	if upd.Value != nil {
		if micros, merr := MajorToMicros(*upd.Value); merr == nil {
			code := deal.Currency
			if upd.Currency != nil {
				code = *upd.Currency
			}
			code = strings.ToUpper(strings.TrimSpace(code))
			if len(code) != 3 {
				code = "USD"
			}
			patch.Amount = &CurrencyAmount{AmountMicros: micros, CurrencyCode: code}
		}
	}
	if _, err := client.UpdateOpportunity(ctx, extID, patch); err != nil {
		return nil, e.providerUserError(ctx, target.ConnectionID, err)
	}
	cid := ""
	if deal.ContactID != nil {
		cid = deal.ContactID.String()
	}
	e.notify(ctx, orgID, cid, "deal")
	return upd, nil
}

func (e *CRMExternal) providerUserError(ctx context.Context, connID *uuid.UUID, err error) *errx.Error {
	if connID != nil && *connID != uuid.Nil {
		markAuthError(ctx, e.conns, *connID, err)
	}
	return userError(err)
}

func (e *CRMExternal) PushDealDelete(ctx context.Context, orgID, dealID uuid.UUID) *errx.Error {
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectDeal, dealID)
	if err != nil || link == nil {
		return nil
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return nil
	}
	if err := client.DeleteOpportunity(ctx, extID); err != nil {
		return e.providerUserError(ctx, target.ConnectionID, err)
	}
	cid := linkMetaString(link, "contact_id")
	e.notify(ctx, orgID, cid, "deal")
	return nil
}

func (e *CRMExternal) PushTaskCreate(ctx context.Context, orgID uuid.UUID, task *models.CRMTask) *errx.Error {
	if task == nil {
		return errx.New(errx.BadRequest, "task is required")
	}
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	extraMeta := map[string]any{}
	var assigneePtr *uuid.UUID
	if task.AssignedTo != nil {
		if ext, _ := e.repo.OwnerForUser(ctx, orgID, provider, *task.AssignedTo); ext != "" {
			extraMeta["owner"] = ext
			if oid, oerr := uuid.Parse(ext); oerr == nil && oid != uuid.Nil {
				assigneePtr = &oid
			}
		}
	}
	createdID, xerr := e.runDurableCreate(ctx, orgID, target, client, kindTask, models.CRMObjectTask, task.ID, extraMeta, func(opID uuid.UUID) any {
		input := TaskCreate{ID: &opID, Title: task.Title, Status: "TODO", AssigneeID: assigneePtr}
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
			e.enqueueReconcile(ctx, orgID, kindTask, task.ID)
		}
		return xerr
	}
	if task.ContactID != nil {
		link, lerr := e.repo.GetLinkByLocal(ctx, orgID, provider, kindContact, *task.ContactID)
		if lerr != nil {
			e.enqueueReconcile(ctx, orgID, kindTask, task.ID)
			return errSyncPending
		}
		if link != nil {
			if pid, perr := uuid.Parse(link.ExternalID); perr == nil && pid != uuid.Nil {
				existing, _ := e.repo.ListTwentyRelationLinks(ctx, orgID, target.Generation, kindTaskTarget, createdID)
				alreadyLinked := false
				for _, rel := range existing {
					if rel.TargetKind == kindPerson && rel.TargetRemoteID == pid {
						alreadyLinked = true
						break
					}
				}
				if !alreadyLinked {
					edge, eerr := client.CreateTaskTarget(ctx, TaskTarget{TaskID: createdID, TargetPersonID: &pid})
					if eerr != nil {
						e.enqueueReconcile(ctx, orgID, kindTask, task.ID)
						return errSyncPending
					}
					if rerr := e.repo.UpsertTwentyRelationLink(ctx, &models.TwentyRelationLink{
						OrganizationID: orgID,
						Generation:     target.Generation,
						Kind:           kindTaskTarget,
						ParentRemoteID: createdID,
						TargetKind:     kindPerson,
						TargetRemoteID: pid,
						EdgeRemoteID:   edge.ID,
						Owned:          true,
					}); rerr != nil {
						e.enqueueReconcile(ctx, orgID, kindTask, task.ID)
						return errSyncPending
					}
				}
			}
		}
	}
	cid := ""
	if task.ContactID != nil {
		cid = task.ContactID.String()
	}
	e.notify(ctx, orgID, cid, kindTask)
	return nil
}

func (e *CRMExternal) PushTaskUpdate(ctx context.Context, orgID uuid.UUID, task *models.CRMTask, upd *models.UpdateCRMTask) *errx.Error {
	if task == nil || upd == nil {
		return nil
	}
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectTask, task.ID)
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
		return e.PushTaskCreate(ctx, orgID, &merged)
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return errSyncPending
	}
	patch := TaskUpdate{Title: upd.Title}
	if upd.Description != nil {
		patch.Body = &RichTextV2{Markdown: *upd.Description}
	}
	if upd.DueDate != nil {
		due := upd.DueDate.UTC().Format("2006-01-02T15:04:05Z")
		patch.DueAt = &due
	}
	if upd.AssignedTo != nil {
		ext, oerr := e.repo.OwnerForUser(ctx, orgID, provider, *upd.AssignedTo)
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
	}
	if upd.Status != nil {
		switch models.CRMTaskStatus(*upd.Status) {
		case models.CRMTaskStatusInProgress:
			s := "IN_PROGRESS"
			patch.Status = &s
		case models.CRMTaskStatusCompleted:
			s := "DONE"
			patch.Status = &s
		case models.CRMTaskStatusPending:
			s := "TODO"
			patch.Status = &s
		case models.CRMTaskStatusCancelled:
			return errx.New(errx.BadRequest, "Twenty tasks do not support cancelled status")
		default:
			return errx.New(errx.BadRequest, "unsupported task status for Twenty")
		}
	}
	if _, err := client.UpdateTask(ctx, extID, patch); err != nil {
		return e.providerUserError(ctx, target.ConnectionID, err)
	}
	cid := ""
	if task.ContactID != nil {
		cid = task.ContactID.String()
	}
	e.notify(ctx, orgID, cid, kindTask)
	return nil
}

func (e *CRMExternal) PushTasksBulk(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID, status, _ *string) *errx.Error {
	client, target, xerr := e.activeClient(ctx, orgID)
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
		link, err := e.repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectTask, id)
		if err != nil {
			return errx.InternalError()
		}
		if link == nil {
			continue
		}
		if extID, perr := uuid.Parse(link.ExternalID); perr == nil && extID != uuid.Nil {
			if _, uerr := client.UpdateTask(ctx, extID, TaskUpdate{Status: &mapped}); uerr != nil {
				return e.providerUserError(ctx, target.ConnectionID, uerr)
			}
		}
	}
	e.notify(ctx, orgID, "", kindTask)
	return nil
}

func (e *CRMExternal) PushTasksDelete(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) *errx.Error {
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	for _, id := range ids {
		link, err := e.repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectTask, id)
		if err != nil {
			return errx.InternalError()
		}
		if link == nil {
			continue
		}
		if extID, perr := uuid.Parse(link.ExternalID); perr == nil && extID != uuid.Nil {
			if derr := client.DeleteTask(ctx, extID); derr != nil {
				return e.providerUserError(ctx, target.ConnectionID, derr)
			}
		}
	}
	e.notify(ctx, orgID, "", kindTask)
	return nil
}

func (e *CRMExternal) PushNoteCreate(ctx context.Context, orgID uuid.UUID, note *models.ContactNote) *errx.Error {
	if note == nil {
		return errx.New(errx.BadRequest, "note is required")
	}
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	extraMeta := map[string]any{}
	if note.ContactID != uuid.Nil {
		extraMeta["contact_id"] = note.ContactID.String()
	}
	createdID, xerr := e.runDurableCreate(ctx, orgID, target, client, kindNote, models.CRMObjectNote, note.ID, extraMeta, func(opID uuid.UUID) any {
		return NoteCreate{ID: &opID, Title: "Note", Body: &RichTextV2{Markdown: note.Content}}
	})
	if xerr != nil {
		if xerr.Identifier == "crm_sync_pending" {
			e.enqueueReconcile(ctx, orgID, kindNote, note.ID)
		}
		return xerr
	}
	link, lerr := e.repo.GetLinkByLocal(ctx, orgID, provider, kindContact, note.ContactID)
	if lerr != nil {
		e.enqueueReconcile(ctx, orgID, kindNote, note.ID)
		return errSyncPending
	}
	if link != nil {
		if pid, perr := uuid.Parse(link.ExternalID); perr == nil && pid != uuid.Nil {
			existing, _ := e.repo.ListTwentyRelationLinks(ctx, orgID, target.Generation, kindNoteTarget, createdID)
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
					e.enqueueReconcile(ctx, orgID, kindNote, note.ID)
					return errSyncPending
				}
				if rerr := e.repo.UpsertTwentyRelationLink(ctx, &models.TwentyRelationLink{
					OrganizationID: orgID,
					Generation:     target.Generation,
					Kind:           kindNoteTarget,
					ParentRemoteID: createdID,
					TargetKind:     kindPerson,
					TargetRemoteID: pid,
					EdgeRemoteID:   edge.ID,
					Owned:          true,
				}); rerr != nil {
					e.enqueueReconcile(ctx, orgID, kindNote, note.ID)
					return errSyncPending
				}
			}
		}
	}
	e.notify(ctx, orgID, note.ContactID.String(), kindNote)
	return nil
}

func (e *CRMExternal) PushNoteUpdate(ctx context.Context, orgID, noteID uuid.UUID, content string) *errx.Error {
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectNote, noteID)
	if err != nil || link == nil {
		return errx.New(errx.NotFound, "note is not linked to Twenty")
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return errSyncPending
	}
	if _, err := client.UpdateNote(ctx, extID, NoteUpdate{Body: &RichTextV2{Markdown: content}}); err != nil {
		return e.providerUserError(ctx, target.ConnectionID, err)
	}
	e.notify(ctx, orgID, linkMetaString(link, "contact_id"), kindNote)
	return nil
}

func (e *CRMExternal) PushNoteDelete(ctx context.Context, orgID, noteID uuid.UUID) *errx.Error {
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectNote, noteID)
	if err != nil || link == nil {
		return nil
	}
	if extID, perr := uuid.Parse(link.ExternalID); perr == nil && extID != uuid.Nil {
		if err := client.DeleteNote(ctx, extID); err != nil {
			return e.providerUserError(ctx, target.ConnectionID, err)
		}
	}
	e.notify(ctx, orgID, linkMetaString(link, "contact_id"), kindNote)
	return nil
}
func (*CRMExternal) TaskTypes(context.Context, uuid.UUID) []models.CRMTaskType { return nil }

func linkMetaString(l *models.CRMExternalLink, key string) string {
	if l == nil || l.Meta == nil {
		return ""
	}
	v, _ := l.Meta[key].(string)
	return strings.TrimSpace(v)
}

func (e *CRMExternal) ownerNames(ctx context.Context, orgID uuid.UUID) map[string]string {
	out := map[string]string{}
	if e == nil || e.repo == nil {
		return out
	}
	owners, err := e.repo.ListOwners(ctx, orgID, provider)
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

func (e *CRMExternal) DecorateDeals(ctx context.Context, orgID uuid.UUID, deals []models.Deal) {
	if e == nil || e.repo == nil || len(deals) == 0 {
		return
	}
	ids := make([]uuid.UUID, len(deals))
	for i := range deals {
		ids[i] = deals[i].ID
	}
	links, err := e.repo.LinksForLocal(ctx, orgID, provider, models.CRMObjectDeal, ids)
	if err != nil {
		return
	}
	origin := e.targetOrigin(ctx, orgID)
	ownerNames := e.ownerNames(ctx, orgID)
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

func (e *CRMExternal) DecorateTasks(ctx context.Context, orgID uuid.UUID, tasks []models.CRMTask) {
	if e == nil || e.repo == nil || len(tasks) == 0 {
		return
	}
	ids := make([]uuid.UUID, len(tasks))
	for i := range tasks {
		ids[i] = tasks[i].ID
	}
	links, err := e.repo.LinksForLocal(ctx, orgID, provider, models.CRMObjectTask, ids)
	if err != nil {
		return
	}
	origin := e.targetOrigin(ctx, orgID)
	ownerNames := e.ownerNames(ctx, orgID)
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

func (e *CRMExternal) DecorateNotes(ctx context.Context, orgID uuid.UUID, notes []models.ContactNote) {
	if e == nil || e.repo == nil || len(notes) == 0 {
		return
	}
	ids := make([]uuid.UUID, len(notes))
	for i := range notes {
		ids[i] = notes[i].ID
	}
	links, err := e.repo.LinksForLocal(ctx, orgID, provider, models.CRMObjectNote, ids)
	if err != nil {
		return
	}
	origin := e.targetOrigin(ctx, orgID)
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

func (e *CRMExternal) DecoratePipelines(ctx context.Context, orgID uuid.UUID, pipes []models.Pipeline) {
	if e == nil || e.repo == nil || len(pipes) == 0 {
		return
	}
	ids := make([]uuid.UUID, 0, len(pipes))
	for _, p := range pipes {
		ids = append(ids, p.ID)
	}
	links, err := e.repo.LinksForLocal(ctx, orgID, provider, models.CRMObjectPipeline, ids)
	if err != nil {
		return
	}
	origin := e.targetOrigin(ctx, orgID)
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
	}
}
func (*CRMExternal) PipelinesManaged() *errx.Error {
	return errx.NewWithIdentifier(errx.Conflict, "crm_managed_externally",
		"Pipelines are managed in Twenty. Edit them there and they update here within minutes.")
}

func (*CRMExternal) TaskTypesManaged() *errx.Error {
	return errx.NewWithIdentifier(errx.Conflict, "crm_managed_externally",
		"Task types are managed in Twenty while Twenty is your CRM.")
}

var _ interface {
	Active(context.Context, uuid.UUID) bool
	PushDealCreate(context.Context, uuid.UUID, *models.Deal) *errx.Error
	PushDealUpdate(context.Context, uuid.UUID, *models.Deal, *models.UpdateDeal) (*models.UpdateDeal, *errx.Error)
	PushDealDelete(context.Context, uuid.UUID, uuid.UUID) *errx.Error
	PushTaskCreate(context.Context, uuid.UUID, *models.CRMTask) *errx.Error
	PushTaskUpdate(context.Context, uuid.UUID, *models.CRMTask, *models.UpdateCRMTask) *errx.Error
	PushTasksBulk(context.Context, uuid.UUID, []uuid.UUID, *string, *string) *errx.Error
	PushTasksDelete(context.Context, uuid.UUID, []uuid.UUID) *errx.Error
	PushNoteCreate(context.Context, uuid.UUID, *models.ContactNote) *errx.Error
	PushNoteUpdate(context.Context, uuid.UUID, uuid.UUID, string) *errx.Error
	PushNoteDelete(context.Context, uuid.UUID, uuid.UUID) *errx.Error
	TaskTypes(context.Context, uuid.UUID) []models.CRMTaskType
	DecorateDeals(context.Context, uuid.UUID, []models.Deal)
	DecorateTasks(context.Context, uuid.UUID, []models.CRMTask)
	DecorateNotes(context.Context, uuid.UUID, []models.ContactNote)
	DecoratePipelines(context.Context, uuid.UUID, []models.Pipeline)
	PipelinesManaged() *errx.Error
	TaskTypesManaged() *errx.Error
} = (*CRMExternal)(nil)
