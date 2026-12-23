package crm

import (
	"context"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

type failingExternal struct {
	err error
}

func (e *failingExternal) Active(context.Context, uuid.UUID) bool { return false }
func (e *failingExternal) ActiveChecked(context.Context, uuid.UUID) (bool, error) {
	return false, e.err
}
func (e *failingExternal) PushDealCreate(context.Context, uuid.UUID, *models.Deal) *errx.Error {
	return nil
}
func (e *failingExternal) PushDealUpdate(context.Context, uuid.UUID, *models.Deal, *models.UpdateDeal) (*models.UpdateDeal, *errx.Error) {
	return nil, nil
}
func (e *failingExternal) PushDealDelete(context.Context, uuid.UUID, uuid.UUID) *errx.Error {
	return nil
}
func (e *failingExternal) PushTaskCreate(context.Context, uuid.UUID, *models.CRMTask) *errx.Error {
	return nil
}
func (e *failingExternal) PushTaskUpdate(context.Context, uuid.UUID, *models.CRMTask, *models.UpdateCRMTask) *errx.Error {
	return nil
}
func (e *failingExternal) PushTasksBulk(context.Context, uuid.UUID, []uuid.UUID, *string, *string) *errx.Error {
	return nil
}
func (e *failingExternal) PushTasksDelete(context.Context, uuid.UUID, []uuid.UUID) *errx.Error {
	return nil
}
func (e *failingExternal) PushNoteCreate(context.Context, uuid.UUID, *models.ContactNote) *errx.Error {
	return nil
}
func (e *failingExternal) PushNoteUpdate(context.Context, uuid.UUID, uuid.UUID, string) *errx.Error {
	return nil
}
func (e *failingExternal) PushNoteDelete(context.Context, uuid.UUID, uuid.UUID) *errx.Error {
	return nil
}
func (e *failingExternal) TaskTypes(context.Context, uuid.UUID) []models.CRMTaskType { return nil }
func (e *failingExternal) DecorateDeals(context.Context, uuid.UUID, []models.Deal)   {}
func (e *failingExternal) DecorateTasks(context.Context, uuid.UUID, []models.CRMTask) {
}
func (e *failingExternal) DecorateNotes(context.Context, uuid.UUID, []models.ContactNote) {}
func (e *failingExternal) DecoratePipelines(context.Context, uuid.UUID, []models.Pipeline) {
}
func (e *failingExternal) PipelinesManaged() *errx.Error { return nil }
func (e *failingExternal) TaskTypesManaged() *errx.Error { return nil }

type pendingExternal struct {
	failingExternal
	pending *errx.Error
}

func (e *pendingExternal) ActiveChecked(context.Context, uuid.UUID) (bool, error) { return true, nil }
func (e *pendingExternal) PushDealUpdate(context.Context, uuid.UUID, *models.Deal, *models.UpdateDeal) (*models.UpdateDeal, *errx.Error) {
	return nil, e.pending
}
func (e *pendingExternal) PushTaskUpdate(context.Context, uuid.UUID, *models.CRMTask, *models.UpdateCRMTask) *errx.Error {
	return e.pending
}

type fakeCRMRepo struct {
	repository.CRMRepository
	deal         *models.Deal
	task         *models.CRMTask
	updatedDeals int
	updatedTasks int
}

func (r *fakeCRMRepo) GetDeal(context.Context, uuid.UUID, uuid.UUID) (*models.Deal, error) {
	return r.deal, nil
}
func (r *fakeCRMRepo) UpdateDeal(_ context.Context, _ uuid.UUID, _ uuid.UUID, _ *models.UpdateDeal) (*models.Deal, error) {
	r.updatedDeals++
	return r.deal, nil
}
func (r *fakeCRMRepo) GetCRMTask(context.Context, uuid.UUID, uuid.UUID) (*models.CRMTask, error) {
	return r.task, nil
}
func (r *fakeCRMRepo) UpdateCRMTask(_ context.Context, _ uuid.UUID, _ uuid.UUID, _ *models.UpdateCRMTask) (*models.CRMTask, error) {
	r.updatedTasks++
	return r.task, nil
}
func (r *fakeCRMRepo) RecordActivity(context.Context, uuid.UUID, uuid.UUID, *uuid.UUID, models.ActivityType, map[string]interface{}) error {
	return nil
}

func TestCRMServiceFailsClosedOnSettingsError(t *testing.T) {
	svc := NewService(&fakeCRMRepo{})
	svc.AddExternal(&failingExternal{err: errors.New("db unavailable")})
	orgID := uuid.New()
	id := uuid.New()

	if _, xerr := svc.ListDeals(context.Background(), orgID, nil, nil, nil, 10, nil); xerr == nil || xerr.Code != errx.Internal {
		t.Fatalf("expected ListDeals internal error, got %v", xerr)
	}
	if xerr := svc.DeleteDeal(context.Background(), orgID, id); xerr == nil || xerr.Code != errx.Internal {
		t.Fatalf("expected DeleteDeal internal error, got %v", xerr)
	}
	if _, xerr := svc.ListPipelines(context.Background(), orgID); xerr == nil || xerr.Code != errx.Internal {
		t.Fatalf("expected ListPipelines internal error, got %v", xerr)
	}
	if xerr := svc.DeleteCRMTask(context.Background(), orgID, id); xerr == nil || xerr.Code != errx.Internal {
		t.Fatalf("expected DeleteCRMTask internal error, got %v", xerr)
	}
}

func TestCRMServicePersistsUpdatesOnSyncPending(t *testing.T) {
	orgID := uuid.New()
	dealID := uuid.New()
	taskID := uuid.New()
	repo := &fakeCRMRepo{
		deal: &models.Deal{ID: dealID, OrganizationID: orgID, StageID: uuid.New()},
		task: &models.CRMTask{ID: taskID, OrganizationID: orgID},
	}
	svc := NewService(repo)
	svc.AddExternal(&pendingExternal{
		pending: errx.NewWithIdentifier(errx.Conflict, "crm_sync_pending", "pending"),
	})

	name := "Updated Deal"
	deal, xerr := svc.UpdateDeal(context.Background(), orgID, dealID, nil, &models.UpdateDeal{Name: &name})
	if deal == nil || xerr == nil || xerr.Identifier != "crm_sync_pending" || repo.updatedDeals != 1 {
		t.Fatalf("expected persisted deal with crm_sync_pending, got deal=%+v err=%v updated=%d", deal, xerr, repo.updatedDeals)
	}

	title := "Updated Task"
	task, xerr := svc.UpdateCRMTask(context.Background(), orgID, taskID, nil, &models.UpdateCRMTask{Title: &title})
	if task == nil || xerr == nil || xerr.Identifier != "crm_sync_pending" || repo.updatedTasks != 1 {
		t.Fatalf("expected persisted task with crm_sync_pending, got task=%+v err=%v updated=%d", task, xerr, repo.updatedTasks)
	}
}

func TestCRMServiceRetainsUpdatesOnSyncRetryUnavailable(t *testing.T) {
	orgID := uuid.New()
	dealID := uuid.New()
	taskID := uuid.New()
	repo := &fakeCRMRepo{
		deal: &models.Deal{ID: dealID, OrganizationID: orgID, StageID: uuid.New()},
		task: &models.CRMTask{ID: taskID, OrganizationID: orgID},
	}
	svc := NewService(repo)
	svc.AddExternal(&pendingExternal{
		pending: errx.NewWithIdentifier(errx.ServiceUnavailable, "crm_sync_retry_unavailable", "retry unavailable"),
	})

	name := "Updated Deal"
	deal, xerr := svc.UpdateDeal(context.Background(), orgID, dealID, nil, &models.UpdateDeal{Name: &name})
	if deal == nil || xerr == nil || xerr.Identifier != "crm_sync_retry_unavailable" || repo.updatedDeals != 1 {
		t.Fatalf("expected persisted deal with crm_sync_retry_unavailable, got deal=%+v err=%v updated=%d", deal, xerr, repo.updatedDeals)
	}

	title := "Updated Task"
	task, xerr := svc.UpdateCRMTask(context.Background(), orgID, taskID, nil, &models.UpdateCRMTask{Title: &title})
	if task == nil || xerr == nil || xerr.Identifier != "crm_sync_retry_unavailable" || repo.updatedTasks != 1 {
		t.Fatalf("expected persisted task with crm_sync_retry_unavailable, got task=%+v err=%v updated=%d", task, xerr, repo.updatedTasks)
	}
}
