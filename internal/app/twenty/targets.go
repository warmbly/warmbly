package twenty

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"

	"github.com/google/uuid"
)

// TaskTarget is a typed association between a Twenty task and one standard
// target. The API supports one target discriminator per row.
type TaskTarget struct {
	ID                  uuid.UUID  `json:"id"`
	TaskID              uuid.UUID  `json:"taskId"`
	TargetCompanyID     *uuid.UUID `json:"targetCompanyId,omitempty"`
	TargetOpportunityID *uuid.UUID `json:"targetOpportunityId,omitempty"`
	TargetPersonID      *uuid.UUID `json:"targetPersonId,omitempty"`
}

// TaskTargetWrite is the request body for creating or updating a taskTarget.
// Separating input from response prevents serializing a zero ID.
type TaskTargetWrite struct {
	TaskID              *uuid.UUID `json:"taskId,omitempty"`
	TargetCompanyID     *uuid.UUID `json:"targetCompanyId,omitempty"`
	TargetOpportunityID *uuid.UUID `json:"targetOpportunityId,omitempty"`
	TargetPersonID      *uuid.UUID `json:"targetPersonId,omitempty"`
}

// NoteTarget is separate from TaskTarget because Twenty exposes separate
// relation objects and unrelated targets must never be deleted together.
type NoteTarget struct {
	ID                  uuid.UUID  `json:"id"`
	NoteID              uuid.UUID  `json:"noteId"`
	TargetCompanyID     *uuid.UUID `json:"targetCompanyId,omitempty"`
	TargetOpportunityID *uuid.UUID `json:"targetOpportunityId,omitempty"`
	TargetPersonID      *uuid.UUID `json:"targetPersonId,omitempty"`
}

// NoteTargetWrite is the request body for creating or updating a noteTarget.
type NoteTargetWrite struct {
	NoteID              *uuid.UUID `json:"noteId,omitempty"`
	TargetCompanyID     *uuid.UUID `json:"targetCompanyId,omitempty"`
	TargetOpportunityID *uuid.UUID `json:"targetOpportunityId,omitempty"`
	TargetPersonID      *uuid.UUID `json:"targetPersonId,omitempty"`
}

func countTargetDiscriminators(company, opp, person *uuid.UUID) (uuid.UUID, int) {
	var id uuid.UUID
	var n int
	if company != nil && *company != uuid.Nil {
		id = *company
		n++
	}
	if opp != nil && *opp != uuid.Nil {
		id = *opp
		n++
	}
	if person != nil && *person != uuid.Nil {
		id = *person
		n++
	}
	return id, n
}

func (t TaskTarget) Validate() error {
	if t.TaskID == uuid.Nil {
		return errors.New("task target requires a taskId")
	}
	if _, n := countTargetDiscriminators(t.TargetCompanyID, t.TargetOpportunityID, t.TargetPersonID); n != 1 {
		return errors.New("task target requires exactly one target discriminator")
	}
	return nil
}

func (t NoteTarget) Validate() error {
	if t.NoteID == uuid.Nil {
		return errors.New("note target requires a noteId")
	}
	if _, n := countTargetDiscriminators(t.TargetCompanyID, t.TargetOpportunityID, t.TargetPersonID); n != 1 {
		return errors.New("note target requires exactly one target discriminator")
	}
	return nil
}

func (c *Client) GetTaskTarget(ctx context.Context, id uuid.UUID) (TaskTarget, error) {
	var out TaskTarget
	if err := c.getObject(ctx, "taskTarget", "taskTargets", id, &out); err != nil {
		return TaskTarget{}, err
	}
	return out, nil
}

func (c *Client) QueryTaskTargets(ctx context.Context, opts QueryOptions) (ObjectPage[TaskTarget], error) {
	var page ObjectPage[TaskTarget]
	info, total, err := c.listObjectWithOptions(ctx, descriptor("taskTarget", "taskTargets"), opts, &page.Data)
	page.PageInfo, page.TotalCount = info, total
	return page, err
}

func (c *Client) CreateTaskTarget(ctx context.Context, target TaskTarget) (TaskTarget, error) {
	if err := target.Validate(); err != nil {
		return TaskTarget{}, err
	}
	taskID := target.TaskID
	body := TaskTargetWrite{
		TaskID:              &taskID,
		TargetCompanyID:     target.TargetCompanyID,
		TargetOpportunityID: target.TargetOpportunityID,
		TargetPersonID:      target.TargetPersonID,
	}
	var out TaskTarget
	if err := c.createObject(ctx, "taskTarget", "taskTargets", body, uuid.Nil, &out); err != nil {
		return TaskTarget{}, err
	}
	if out.TaskID == uuid.Nil || out.targetID() == uuid.Nil {
		if readBack, rerr := c.GetTaskTarget(ctx, out.ID); rerr == nil {
			out = readBack
		}
	}
	return out, nil
}

func (c *Client) UpdateTaskTarget(ctx context.Context, id uuid.UUID, target TaskTarget) (TaskTarget, error) {
	if err := c.targetID(id, "task target"); err != nil {
		return TaskTarget{}, err
	}
	if _, n := countTargetDiscriminators(target.TargetCompanyID, target.TargetOpportunityID, target.TargetPersonID); n > 1 {
		return TaskTarget{}, errors.New("task target update cannot specify multiple target discriminators")
	}
	body := TaskTargetWrite{
		TargetCompanyID:     target.TargetCompanyID,
		TargetOpportunityID: target.TargetOpportunityID,
		TargetPersonID:      target.TargetPersonID,
	}
	if target.TaskID != uuid.Nil {
		tid := target.TaskID
		body.TaskID = &tid
	}
	var out TaskTarget
	if err := c.updateObject(ctx, "taskTarget", "taskTargets", id, body, &out); err != nil {
		return TaskTarget{}, err
	}
	return out, nil
}

// DeleteTaskTarget performs explicit soft archive (?soft_delete=true) and validates the returned ID.
func (c *Client) DeleteTaskTarget(ctx context.Context, id uuid.UUID) error {
	return c.deleteObject(ctx, "taskTarget", "taskTargets", id)
}

func (c *Client) RestoreTaskTarget(ctx context.Context, id uuid.UUID) (TaskTarget, error) {
	var out TaskTarget
	if err := c.restoreObject(ctx, "taskTarget", "taskTargets", id, &out); err != nil {
		return TaskTarget{}, err
	}
	return out, nil
}

func (c *Client) GetNoteTarget(ctx context.Context, id uuid.UUID) (NoteTarget, error) {
	var out NoteTarget
	if err := c.getObject(ctx, "noteTarget", "noteTargets", id, &out); err != nil {
		return NoteTarget{}, err
	}
	return out, nil
}

func (c *Client) QueryNoteTargets(ctx context.Context, opts QueryOptions) (ObjectPage[NoteTarget], error) {
	var page ObjectPage[NoteTarget]
	info, total, err := c.listObjectWithOptions(ctx, descriptor("noteTarget", "noteTargets"), opts, &page.Data)
	page.PageInfo, page.TotalCount = info, total
	return page, err
}

func (c *Client) CreateNoteTarget(ctx context.Context, target NoteTarget) (NoteTarget, error) {
	if err := target.Validate(); err != nil {
		return NoteTarget{}, err
	}
	noteID := target.NoteID
	body := NoteTargetWrite{
		NoteID:              &noteID,
		TargetCompanyID:     target.TargetCompanyID,
		TargetOpportunityID: target.TargetOpportunityID,
		TargetPersonID:      target.TargetPersonID,
	}
	var out NoteTarget
	if err := c.createObject(ctx, "noteTarget", "noteTargets", body, uuid.Nil, &out); err != nil {
		return NoteTarget{}, err
	}
	if out.NoteID == uuid.Nil || out.targetID() == uuid.Nil {
		if readBack, rerr := c.GetNoteTarget(ctx, out.ID); rerr == nil {
			out = readBack
		}
	}
	return out, nil
}

func (c *Client) UpdateNoteTarget(ctx context.Context, id uuid.UUID, target NoteTarget) (NoteTarget, error) {
	if err := c.targetID(id, "note target"); err != nil {
		return NoteTarget{}, err
	}
	if _, n := countTargetDiscriminators(target.TargetCompanyID, target.TargetOpportunityID, target.TargetPersonID); n > 1 {
		return NoteTarget{}, errors.New("note target update cannot specify multiple target discriminators")
	}
	body := NoteTargetWrite{
		TargetCompanyID:     target.TargetCompanyID,
		TargetOpportunityID: target.TargetOpportunityID,
		TargetPersonID:      target.TargetPersonID,
	}
	if target.NoteID != uuid.Nil {
		nid := target.NoteID
		body.NoteID = &nid
	}
	var out NoteTarget
	if err := c.updateObject(ctx, "noteTarget", "noteTargets", id, body, &out); err != nil {
		return NoteTarget{}, err
	}
	return out, nil
}

// DeleteNoteTarget performs explicit soft archive (?soft_delete=true) and validates the returned ID.
func (c *Client) DeleteNoteTarget(ctx context.Context, id uuid.UUID) error {
	return c.deleteObject(ctx, "noteTarget", "noteTargets", id)
}

func (c *Client) RestoreNoteTarget(ctx context.Context, id uuid.UUID) (NoteTarget, error) {
	var out NoteTarget
	if err := c.restoreObject(ctx, "noteTarget", "noteTargets", id, &out); err != nil {
		return NoteTarget{}, err
	}
	return out, nil
}

func (t TaskTarget) targetID() uuid.UUID {
	id, _ := countTargetDiscriminators(t.TargetCompanyID, t.TargetOpportunityID, t.TargetPersonID)
	return id
}

func (t NoteTarget) targetID() uuid.UUID {
	id, _ := countTargetDiscriminators(t.TargetCompanyID, t.TargetOpportunityID, t.TargetPersonID)
	return id
}

func (c *Client) targetID(id uuid.UUID, kind string) error {
	if id == uuid.Nil {
		return fmt.Errorf("%s id is required", kind)
	}
	return nil
}

// keep unused imports from failing if refactored
var _ = http.MethodGet
var _ = url.Values{}
var _ = json.RawMessage{}
