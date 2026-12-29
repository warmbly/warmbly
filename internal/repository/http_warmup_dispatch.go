package repository

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/nodeauth"
)

type WorkerWarmupDispatch interface {
	WarmupDispatch(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, uuid.UUID, bool, *models.SendEmailResult) (*WarmupDispatchState, error)
}

type WorkerBodyDispatch interface {
	InspectBodyDispatch(context.Context, uuid.UUID, uuid.UUID, uuid.UUID) (*WarmupDispatchState, error)
}

func (r *httpSyncContextRepository) InspectBodyDispatch(ctx context.Context, task, mailbox, worker uuid.UUID) (*WarmupDispatchState, error) {
	return r.dispatch(ctx, task, mailbox, worker, uuid.Nil, false, nil, true)
}

func (r *httpSyncContextRepository) WarmupDispatch(ctx context.Context, task, mailbox, worker, nonce uuid.UUID, start bool, result *models.SendEmailResult) (*WarmupDispatchState, error) {
	return r.dispatch(ctx, task, mailbox, worker, nonce, start, result, false)
}

func (r *httpSyncContextRepository) dispatch(ctx context.Context, task, mailbox, worker, nonce uuid.UUID, start bool, result *models.SendEmailResult, withBody bool) (*WarmupDispatchState, error) {
	raw, err := json.Marshal(struct {
		TaskID    uuid.UUID               `json:"task_id"`
		MailboxID uuid.UUID               `json:"mailbox_id"`
		WorkerID  uuid.UUID               `json:"worker_id"`
		Nonce     uuid.UUID               `json:"nonce"`
		Start     bool                    `json:"start"`
		Result    *models.SendEmailResult `json:"result,omitempty"`
		WithBody  bool                    `json:"with_body,omitempty"`
	}{task, mailbox, worker, nonce, start, result, withBody})
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, r.baseURL+"/api/v1/internal/worker/warmup-dispatch", bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	nodeauth.Authorize(req, r.token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := r.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound && !start && result == nil && !withBody {
		return &WarmupDispatchState{State: "legacy"}, nil
	}
	if result != nil && resp.StatusCode == http.StatusNoContent {
		return nil, nil
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("warmup dispatch authority unavailable: status %d", resp.StatusCode)
	}
	out := &WarmupDispatchState{}
	if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
		return nil, err
	}
	return out, nil
}
