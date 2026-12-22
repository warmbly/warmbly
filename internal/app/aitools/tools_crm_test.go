package aitools

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/crm"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

type syncPendingCRMService struct {
	crm.CRMService
	note *models.ContactNote
	task *models.CRMTask
	deal *models.Deal
}

func (s *syncPendingCRMService) CreateNote(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, *models.CreateContactNote) (*models.ContactNote, *errx.Error) {
	return s.note, errx.NewWithIdentifier(errx.Conflict, "crm_sync_pending", "pending")
}

func (s *syncPendingCRMService) CreateCRMTask(context.Context, uuid.UUID, uuid.UUID, *models.CreateCRMTask) (*models.CRMTask, *errx.Error) {
	return s.task, errx.NewWithIdentifier(errx.Conflict, "crm_sync_pending", "pending")
}

func (s *syncPendingCRMService) CreateDeal(context.Context, uuid.UUID, *models.CreateDeal) (*models.Deal, *errx.Error) {
	return s.deal, errx.NewWithIdentifier(errx.Conflict, "crm_sync_pending", "pending")
}

func TestAIToolsCreateHandlesCRMSyncPending(t *testing.T) {
	orgID := uuid.New()
	userID := uuid.New()
	contactID := uuid.New()
	noteID := uuid.New()
	taskID := uuid.New()
	dealID := uuid.New()

	d := Deps{
		CRM: &syncPendingCRMService{
			note: &models.ContactNote{ID: noteID},
			task: &models.CRMTask{ID: taskID, Title: "Follow up"},
			deal: &models.Deal{ID: dealID, Name: "Enterprise"},
		},
	}
	inv := Invocation{OrgID: orgID, UserID: userID}

	for _, tc := range []struct {
		name string
		fn   func(context.Context, Invocation, json.RawMessage) (string, error)
		args string
		key  string
		want string
	}{
		{
			name: "addContactNote",
			fn:   d.addContactNote,
			args: `{"contact_id":"` + contactID.String() + `","body":"hello"}`,
			key:  "note_id",
			want: noteID.String(),
		},
		{
			name: "createTask",
			fn:   d.createTask,
			args: `{"title":"Follow up"}`,
			key:  "task_id",
			want: taskID.String(),
		},
		{
			name: "createDeal",
			fn:   d.createDeal,
			args: `{"name":"Enterprise","pipeline_id":"` + uuid.NewString() + `","stage_id":"` + uuid.NewString() + `"}`,
			key:  "deal_id",
			want: dealID.String(),
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out, err := tc.fn(context.Background(), inv, json.RawMessage(tc.args))
			if err != nil {
				t.Fatalf("%s failed: %v", tc.name, err)
			}
			var got map[string]any
			if err := json.Unmarshal([]byte(out), &got); err != nil {
				t.Fatalf("unmarshal: %v", err)
			}
			if got["ok"] != true || got["sync_pending"] != true || got[tc.key] != tc.want {
				t.Fatalf("unexpected result for %s: %v", tc.name, got)
			}
		})
	}
}
