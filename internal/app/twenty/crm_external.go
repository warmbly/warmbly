package twenty

import (
	"context"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// CRMExternal implements Warmbly's crm.External write-through port for
// Twenty-owned workspaces. All mutations check scope, active target, and
// generation, and surface uncertain outcomes via crm_sync_pending rather than
// deleting pending local rows.
type CRMExternal struct {
	repo  repository.CRMProviderRepository
	conns ConnectionReader
}

func NewCRMExternal(repo repository.CRMProviderRepository, conns ...ConnectionReader) *CRMExternal {
	var c ConnectionReader
	if len(conns) > 0 {
		c = conns[0]
	}
	return &CRMExternal{repo: repo, conns: c}
}

func (e *CRMExternal) Active(ctx context.Context, orgID uuid.UUID) bool {
	if e == nil || e.repo == nil {
		return false
	}
	row, err := e.repo.GetSettings(ctx, orgID)
	return err == nil && row != nil && row.Provider == models.CRMProviderTwenty && row.ConnectionID != nil
}

func (e *CRMExternal) activeClient(ctx context.Context, orgID uuid.UUID) (*Client, *models.TwentyTargetBinding, *errx.Error) {
	if e == nil || e.repo == nil || e.conns == nil {
		return nil, nil, errTwentyTargetUnavailable
	}
	row, err := e.repo.GetSettings(ctx, orgID)
	if err != nil || row == nil || row.Provider != models.CRMProviderTwenty || row.ConnectionID == nil {
		return nil, nil, errTwentyTargetUnavailable
	}
	target, err := e.repo.GetTwentyTarget(ctx, orgID)
	if err != nil || target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != *row.ConnectionID {
		return nil, nil, errTwentyTargetUnavailable
	}
	cfg, conn, err := e.conns.ConnectionConfig(ctx, orgID, *row.ConnectionID)
	if err != nil || conn == nil || conn.Provider != models.IntegrationTwenty {
		return nil, nil, errTwentyTargetUnavailable
	}
	origin, _ := cfg["origin"].(string)
	apiKey, _ := cfg["api_key"].(string)
	client, err := NewClient(origin, apiKey)
	if err != nil {
		return nil, nil, errTwentyTargetUnavailable
	}
	return client, target, nil
}

var errTwentySyncPending = errx.NewWithIdentifier(errx.Conflict, "crm_sync_pending", "Twenty write outcome is pending verification; the local record was retained.")

func (e *CRMExternal) PushDealCreate(ctx context.Context, orgID uuid.UUID, deal *models.Deal) *errx.Error {
	if deal == nil {
		return errx.New(errx.BadRequest, "deal is required")
	}
	client, target, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	input := OpportunityCreate{Name: deal.Name}
	if deal.Value != nil {
		if micros, merr := MajorToMicros(*deal.Value); merr == nil {
			code := deal.Currency
			if len(code) != 3 {
				code = "USD"
			}
			input.Amount = &CurrencyAmount{AmountMicros: micros, CurrencyCode: code}
		}
	}
	if deal.ContactID != nil {
		if link, _ := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, "contact", *deal.ContactID); link != nil {
			if pid, perr := uuid.Parse(link.ExternalID); perr == nil && pid != uuid.Nil {
				input.PointOfContact = &pid
			}
		}
	}
	if deal.AssignedTo != nil {
		if ext, _ := e.repo.OwnerForUser(ctx, orgID, models.CRMProviderTwenty, *deal.AssignedTo); ext != "" {
			if oid, oerr := uuid.Parse(ext); oerr == nil && oid != uuid.Nil {
				input.OwnerID = &oid
			}
		}
	}
	created, err := client.CreateOpportunity(ctx, input)
	if err != nil {
		return errTwentySyncPending
	}
	_ = e.repo.UpsertLink(ctx, &models.CRMExternalLink{
		OrganizationID: orgID,
		Provider:       models.CRMProviderTwenty,
		ObjectType:     models.CRMObjectDeal,
		LocalID:        deal.ID,
		ExternalID:     created.ID.String(),
		Meta:           map[string]any{"generation": target.Generation},
	})
	return nil
}

func (e *CRMExternal) PushDealUpdate(ctx context.Context, orgID uuid.UUID, deal *models.Deal, upd *models.UpdateDeal) (*models.UpdateDeal, *errx.Error) {
	if deal == nil || upd == nil {
		return upd, nil
	}
	client, _, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, models.CRMObjectDeal, deal.ID)
	if err != nil || link == nil {
		return nil, errx.New(errx.NotFound, "deal is not linked to a Twenty opportunity")
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return nil, errTwentySyncPending
	}
	patch := OpportunityUpdate{Name: upd.Name}
	if upd.Value != nil {
		if micros, merr := MajorToMicros(*upd.Value); merr == nil {
			code := deal.Currency
			if len(code) != 3 {
				code = "USD"
			}
			patch.Amount = &CurrencyAmount{AmountMicros: micros, CurrencyCode: code}
		}
	}
	if _, err := client.UpdateOpportunity(ctx, extID, patch); err != nil {
		return nil, providerError(err)
	}
	return upd, nil
}

func (e *CRMExternal) PushDealDelete(ctx context.Context, orgID, dealID uuid.UUID) *errx.Error {
	client, _, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, models.CRMObjectDeal, dealID)
	if err != nil || link == nil {
		return nil
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return nil
	}
	if err := client.DeleteOpportunity(ctx, extID); err != nil {
		return providerError(err)
	}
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
	input := TaskCreate{Title: task.Title, Status: "TODO"}
	if task.Description != nil {
		input.Body = &RichTextV2{Markdown: *task.Description}
	}
	if task.DueDate != nil {
		input.DueAt = task.DueDate.UTC().Format("2006-01-02T15:04:05Z")
	}
	if task.AssignedTo != nil {
		if ext, _ := e.repo.OwnerForUser(ctx, orgID, models.CRMProviderTwenty, *task.AssignedTo); ext != "" {
			if oid, oerr := uuid.Parse(ext); oerr == nil && oid != uuid.Nil {
				input.AssigneeID = &oid
			}
		}
	}
	created, err := client.CreateTask(ctx, input)
	if err != nil {
		return errTwentySyncPending
	}
	_ = e.repo.UpsertLink(ctx, &models.CRMExternalLink{
		OrganizationID: orgID,
		Provider:       models.CRMProviderTwenty,
		ObjectType:     models.CRMObjectTask,
		LocalID:        task.ID,
		ExternalID:     created.ID.String(),
		Meta:           map[string]any{"generation": target.Generation},
	})
	if task.ContactID != nil {
		if link, _ := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, "contact", *task.ContactID); link != nil {
			if pid, perr := uuid.Parse(link.ExternalID); perr == nil && pid != uuid.Nil {
				if edge, eerr := client.CreateTaskTarget(ctx, TaskTarget{TaskID: created.ID, TargetPersonID: &pid}); eerr == nil {
					_ = e.repo.UpsertTwentyRelationLink(ctx, &models.TwentyRelationLink{
						OrganizationID: orgID,
						Generation:     target.Generation,
						Kind:           "task_target",
						ParentRemoteID: created.ID,
						TargetKind:     "person",
						TargetRemoteID: pid,
						EdgeRemoteID:   edge.ID,
						Owned:          true,
					})
				}
			}
		}
	}
	return nil
}

func (e *CRMExternal) PushTaskUpdate(ctx context.Context, orgID uuid.UUID, task *models.CRMTask, upd *models.UpdateCRMTask) *errx.Error {
	if task == nil || upd == nil {
		return nil
	}
	client, _, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, models.CRMObjectTask, task.ID)
	if err != nil || link == nil {
		return errx.New(errx.NotFound, "task is not linked to Twenty")
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return errTwentySyncPending
	}
	patch := TaskUpdate{Title: upd.Title}
	if upd.Description != nil {
		patch.Body = &RichTextV2{Markdown: *upd.Description}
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
		}
	}
	if _, err := client.UpdateTask(ctx, extID, patch); err != nil {
		return providerError(err)
	}
	return nil
}

func (e *CRMExternal) PushTasksBulk(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID, status, _ *string) *errx.Error {
	client, _, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	if status == nil {
		return nil
	}
	mapped := "TODO"
	switch models.CRMTaskStatus(*status) {
	case models.CRMTaskStatusInProgress:
		mapped = "IN_PROGRESS"
	case models.CRMTaskStatusCompleted:
		mapped = "DONE"
	}
	for _, id := range ids {
		link, err := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, models.CRMObjectTask, id)
		if err != nil || link == nil {
			continue
		}
		if extID, perr := uuid.Parse(link.ExternalID); perr == nil && extID != uuid.Nil {
			_, _ = client.UpdateTask(ctx, extID, TaskUpdate{Status: &mapped})
		}
	}
	return nil
}

func (e *CRMExternal) PushTasksDelete(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) *errx.Error {
	client, _, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	for _, id := range ids {
		link, err := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, models.CRMObjectTask, id)
		if err != nil || link == nil {
			continue
		}
		if extID, perr := uuid.Parse(link.ExternalID); perr == nil && extID != uuid.Nil {
			_ = client.DeleteTask(ctx, extID)
		}
	}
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
	created, err := client.CreateNote(ctx, NoteCreate{Title: "Note", Body: &RichTextV2{Markdown: note.Content}})
	if err != nil {
		return errTwentySyncPending
	}
	_ = e.repo.UpsertLink(ctx, &models.CRMExternalLink{
		OrganizationID: orgID,
		Provider:       models.CRMProviderTwenty,
		ObjectType:     models.CRMObjectNote,
		LocalID:        note.ID,
		ExternalID:     created.ID.String(),
		Meta:           map[string]any{"generation": target.Generation},
	})
	if link, _ := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, "contact", note.ContactID); link != nil {
		if pid, perr := uuid.Parse(link.ExternalID); perr == nil && pid != uuid.Nil {
			if edge, eerr := client.CreateNoteTarget(ctx, NoteTarget{NoteID: created.ID, TargetPersonID: &pid}); eerr == nil {
				_ = e.repo.UpsertTwentyRelationLink(ctx, &models.TwentyRelationLink{
					OrganizationID: orgID,
					Generation:     target.Generation,
					Kind:           "note_target",
					ParentRemoteID: created.ID,
					TargetKind:     "person",
					TargetRemoteID: pid,
					EdgeRemoteID:   edge.ID,
					Owned:          true,
				})
			}
		}
	}
	return nil
}

func (e *CRMExternal) PushNoteUpdate(ctx context.Context, orgID, noteID uuid.UUID, content string) *errx.Error {
	client, _, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, models.CRMObjectNote, noteID)
	if err != nil || link == nil {
		return errx.New(errx.NotFound, "note is not linked to Twenty")
	}
	extID, perr := uuid.Parse(link.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return errTwentySyncPending
	}
	if _, err := client.UpdateNote(ctx, extID, NoteUpdate{Body: &RichTextV2{Markdown: content}}); err != nil {
		return providerError(err)
	}
	return nil
}

func (e *CRMExternal) PushNoteDelete(ctx context.Context, orgID, noteID uuid.UUID) *errx.Error {
	client, _, xerr := e.activeClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	link, err := e.repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, models.CRMObjectNote, noteID)
	if err != nil || link == nil {
		return nil
	}
	if extID, perr := uuid.Parse(link.ExternalID); perr == nil && extID != uuid.Nil {
		if err := client.DeleteNote(ctx, extID); err != nil {
			return providerError(err)
		}
	}
	return nil
}
func (*CRMExternal) TaskTypes(context.Context, uuid.UUID) []models.CRMTaskType       { return nil }
func (*CRMExternal) DecorateDeals(context.Context, uuid.UUID, []models.Deal)         {}
func (*CRMExternal) DecorateTasks(context.Context, uuid.UUID, []models.CRMTask)      {}
func (*CRMExternal) DecorateNotes(context.Context, uuid.UUID, []models.ContactNote)  {}
func (*CRMExternal) DecoratePipelines(context.Context, uuid.UUID, []models.Pipeline) {}
func (*CRMExternal) PipelinesManaged() *errx.Error                                   { return errTwentyCRMDisabled }
func (*CRMExternal) TaskTypesManaged() *errx.Error                                   { return errTwentyCRMDisabled }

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
