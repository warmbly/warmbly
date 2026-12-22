package twenty

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"time"

	"github.com/google/uuid"
)

// Company is the normalized standard-object projection used by the adapter.
type Company struct {
	ID             uuid.UUID      `json:"id"`
	Name           string         `json:"name"`
	DomainName     *PersonLinks   `json:"domainName,omitempty"`
	AccountOwnerID *uuid.UUID     `json:"accountOwnerId,omitempty"`
	CreatedAt      *time.Time     `json:"createdAt,omitempty"`
	UpdatedAt      *time.Time     `json:"updatedAt,omitempty"`
	DeletedAt      *time.Time     `json:"deletedAt,omitempty"`
	RawFields      map[string]any `json:"-"`
}

type CompanyCreate struct {
	Name           string       `json:"name"`
	DomainName     *PersonLinks `json:"domainName,omitempty"`
	AccountOwnerID *uuid.UUID   `json:"accountOwnerId,omitempty"`
}

type CompanyUpdate struct {
	Name           *string      `json:"name,omitempty"`
	DomainName     *PersonLinks `json:"domainName,omitempty"`
	AccountOwnerID *uuid.UUID   `json:"accountOwnerId,omitempty"`
}

// Opportunity is a typed projection of Twenty's standard opportunity object.
type Opportunity struct {
	ID             uuid.UUID       `json:"id"`
	Name           string          `json:"name"`
	Stage          string          `json:"stage"`
	Amount         *CurrencyAmount `json:"amount,omitempty"`
	CloseDate      string          `json:"closeDate,omitempty"`
	CompanyID      *uuid.UUID      `json:"companyId,omitempty"`
	PointOfContact *uuid.UUID      `json:"pointOfContactId,omitempty"`
	OwnerID        *uuid.UUID      `json:"ownerId,omitempty"`
	CreatedAt      *time.Time      `json:"createdAt,omitempty"`
	UpdatedAt      *time.Time      `json:"updatedAt,omitempty"`
	DeletedAt      *time.Time      `json:"deletedAt,omitempty"`
}

type OpportunityCreate struct {
	ID             *uuid.UUID      `json:"id,omitempty"`
	Name           string          `json:"name"`
	Stage          string          `json:"stage,omitempty"`
	Amount         *CurrencyAmount `json:"amount,omitempty"`
	CloseDate      string          `json:"closeDate,omitempty"`
	CompanyID      *uuid.UUID      `json:"companyId,omitempty"`
	PointOfContact *uuid.UUID      `json:"pointOfContactId,omitempty"`
	OwnerID        *uuid.UUID      `json:"ownerId,omitempty"`
}

type OpportunityUpdate struct {
	Name           *string         `json:"name,omitempty"`
	Stage          *string         `json:"stage,omitempty"`
	Amount         *CurrencyAmount `json:"amount,omitempty"`
	CloseDate      *string         `json:"closeDate,omitempty"`
	CompanyID      *uuid.UUID      `json:"companyId,omitempty"`
	PointOfContact *uuid.UUID      `json:"pointOfContactId,omitempty"`
	OwnerID        *uuid.UUID      `json:"ownerId,omitempty"`
}

// Task is a typed projection of a Twenty task. Activity ownership remains with
// Twenty; Warmbly does not convert outreach events into tasks.
type Task struct {
	ID         uuid.UUID   `json:"id"`
	Title      string      `json:"title"`
	Body       *RichTextV2 `json:"bodyV2,omitempty"`
	DueAt      string      `json:"dueAt,omitempty"`
	Status     string      `json:"status,omitempty"`
	AssigneeID *uuid.UUID  `json:"assigneeId,omitempty"`
	CreatedAt  *time.Time  `json:"createdAt,omitempty"`
	UpdatedAt  *time.Time  `json:"updatedAt,omitempty"`
	DeletedAt  *time.Time  `json:"deletedAt,omitempty"`
}

type TaskCreate struct {
	ID         *uuid.UUID  `json:"id,omitempty"`
	Title      string      `json:"title"`
	Body       *RichTextV2 `json:"bodyV2,omitempty"`
	DueAt      string      `json:"dueAt,omitempty"`
	Status     string      `json:"status,omitempty"`
	AssigneeID *uuid.UUID  `json:"assigneeId,omitempty"`
}

type TaskUpdate struct {
	Title      *string     `json:"title,omitempty"`
	Body       *RichTextV2 `json:"bodyV2,omitempty"`
	DueAt      *string     `json:"dueAt,omitempty"`
	Status     *string     `json:"status,omitempty"`
	AssigneeID *uuid.UUID  `json:"assigneeId,omitempty"`
}

// Note is an ordinary CRM note. Warmbly must not use this type for email,
// calendar, booking, reply, open, click, bounce, or unsubscribe activity.
type Note struct {
	ID        uuid.UUID   `json:"id"`
	Title     string      `json:"title"`
	Body      *RichTextV2 `json:"bodyV2,omitempty"`
	CreatedAt *time.Time  `json:"createdAt,omitempty"`
	UpdatedAt *time.Time  `json:"updatedAt,omitempty"`
	DeletedAt *time.Time  `json:"deletedAt,omitempty"`
}

type NoteCreate struct {
	ID    *uuid.UUID  `json:"id,omitempty"`
	Title string      `json:"title"`
	Body  *RichTextV2 `json:"bodyV2,omitempty"`
}

type NoteUpdate struct {
	Title *string     `json:"title,omitempty"`
	Body  *RichTextV2 `json:"bodyV2,omitempty"`
}

func (c *Client) GetCompany(ctx context.Context, id uuid.UUID) (Company, error) {
	var out Company
	if err := c.getObject(ctx, "company", "companies", id, &out); err != nil {
		return Company{}, err
	}
	return out, nil
}

func (c *Client) CreateCompany(ctx context.Context, input CompanyCreate) (Company, error) {
	var out Company
	if err := c.createObject(ctx, "company", "companies", input, uuid.Nil, &out); err != nil {
		return Company{}, err
	}
	return out, nil
}

func (c *Client) UpdateCompany(ctx context.Context, id uuid.UUID, input CompanyUpdate) (Company, error) {
	var out Company
	if err := c.updateObject(ctx, "company", "companies", id, input, &out); err != nil {
		return Company{}, err
	}
	return out, nil
}

func (c *Client) DeleteCompany(ctx context.Context, id uuid.UUID) error {
	return c.deleteObject(ctx, "company", "companies", id)
}
func (c *Client) RestoreCompany(ctx context.Context, id uuid.UUID) (Company, error) {
	var out Company
	if err := c.restoreObject(ctx, "company", "companies", id, &out); err != nil {
		return Company{}, err
	}
	return out, nil
}

func (c *Client) GetOpportunity(ctx context.Context, id uuid.UUID) (Opportunity, error) {
	var out Opportunity
	if err := c.getObject(ctx, "opportunity", "opportunities", id, &out); err != nil {
		return Opportunity{}, err
	}
	return out, nil
}
func (c *Client) CreateOpportunity(ctx context.Context, input OpportunityCreate) (Opportunity, error) {
	var out Opportunity
	expected := uuid.Nil
	if input.ID != nil {
		expected = *input.ID
	}
	if err := c.createObject(ctx, "opportunity", "opportunities", input, expected, &out); err != nil {
		return Opportunity{}, err
	}
	return out, nil
}
func (c *Client) UpdateOpportunity(ctx context.Context, id uuid.UUID, input OpportunityUpdate) (Opportunity, error) {
	var out Opportunity
	if err := c.updateObject(ctx, "opportunity", "opportunities", id, input, &out); err != nil {
		return Opportunity{}, err
	}
	return out, nil
}
func (c *Client) DeleteOpportunity(ctx context.Context, id uuid.UUID) error {
	return c.deleteObject(ctx, "opportunity", "opportunities", id)
}
func (c *Client) RestoreOpportunity(ctx context.Context, id uuid.UUID) (Opportunity, error) {
	var out Opportunity
	if err := c.restoreObject(ctx, "opportunity", "opportunities", id, &out); err != nil {
		return Opportunity{}, err
	}
	return out, nil
}

func (c *Client) GetTask(ctx context.Context, id uuid.UUID) (Task, error) {
	var out Task
	if err := c.getObject(ctx, "task", "tasks", id, &out); err != nil {
		return Task{}, err
	}
	return out, nil
}
func (c *Client) CreateTask(ctx context.Context, input TaskCreate) (Task, error) {
	var out Task
	expected := uuid.Nil
	if input.ID != nil {
		expected = *input.ID
	}
	if err := c.createObject(ctx, "task", "tasks", input, expected, &out); err != nil {
		return Task{}, err
	}
	return out, nil
}
func (c *Client) UpdateTask(ctx context.Context, id uuid.UUID, input TaskUpdate) (Task, error) {
	var out Task
	if err := c.updateObject(ctx, "task", "tasks", id, input, &out); err != nil {
		return Task{}, err
	}
	return out, nil
}
func (c *Client) DeleteTask(ctx context.Context, id uuid.UUID) error {
	return c.deleteObject(ctx, "task", "tasks", id)
}
func (c *Client) RestoreTask(ctx context.Context, id uuid.UUID) (Task, error) {
	var out Task
	if err := c.restoreObject(ctx, "task", "tasks", id, &out); err != nil {
		return Task{}, err
	}
	return out, nil
}

func (c *Client) GetNote(ctx context.Context, id uuid.UUID) (Note, error) {
	var out Note
	if err := c.getObject(ctx, "note", "notes", id, &out); err != nil {
		return Note{}, err
	}
	return out, nil
}
func (c *Client) CreateNote(ctx context.Context, input NoteCreate) (Note, error) {
	var out Note
	expected := uuid.Nil
	if input.ID != nil {
		expected = *input.ID
	}
	if err := c.createObject(ctx, "note", "notes", input, expected, &out); err != nil {
		return Note{}, err
	}
	return out, nil
}
func (c *Client) UpdateNote(ctx context.Context, id uuid.UUID, input NoteUpdate) (Note, error) {
	var out Note
	if err := c.updateObject(ctx, "note", "notes", id, input, &out); err != nil {
		return Note{}, err
	}
	return out, nil
}
func (c *Client) DeleteNote(ctx context.Context, id uuid.UUID) error {
	return c.deleteObject(ctx, "note", "notes", id)
}
func (c *Client) RestoreNote(ctx context.Context, id uuid.UUID) (Note, error) {
	var out Note
	if err := c.restoreObject(ctx, "note", "notes", id, &out); err != nil {
		return Note{}, err
	}
	return out, nil
}

func (c *Client) getObject(ctx context.Context, object, collection string, id uuid.UUID, out any) error {
	d := descriptor(object, collection)
	if !d.allows(verbRead) {
		return errors.New("Twenty read operation is not allowed for this object")
	}
	if id == uuid.Nil {
		return errors.New(collection + " id is required")
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, http.MethodGet, verifiedRESTPrefix+"/"+collection+"/"+id.String(), nil, nil, &raw); err != nil {
		return err
	}
	return decodeRecord(raw, d.ReadKey, id, out)
}

func (c *Client) createObject(ctx context.Context, object, collection string, input any, expected uuid.UUID, out any) error {
	d := descriptor(object, collection)
	if !d.allows(verbCreate) {
		return errors.New("Twenty create operation is not allowed for this object")
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, http.MethodPost, verifiedRESTPrefix+"/"+collection, nil, input, &raw); err != nil {
		return err
	}
	return decodeRecord(raw, d.CreateKey, expected, out)
}

func (c *Client) updateObject(ctx context.Context, object, collection string, id uuid.UUID, input, out any) error {
	d := descriptor(object, collection)
	if !d.allows(verbUpdate) {
		return errors.New("Twenty update operation is not allowed for this object")
	}
	if id == uuid.Nil {
		return fmt.Errorf("%s id is required", collection)
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, http.MethodPatch, verifiedRESTPrefix+"/"+collection+"/"+id.String(), nil, input, &raw); err != nil {
		return err
	}
	return decodeRecord(raw, d.UpdateKey, id, out)
}

func (c *Client) deleteObject(ctx context.Context, object, collection string, id uuid.UUID) error {
	d := descriptor(object, collection)
	if !d.allows(verbDelete) {
		return errors.New("Twenty delete operation is not allowed for this object")
	}
	if id == uuid.Nil {
		return fmt.Errorf("%s id is required", collection)
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, http.MethodDelete, verifiedRESTPrefix+"/"+collection+"/"+id.String(), url.Values{"soft_delete": {"true"}}, nil, &raw); err != nil {
		return err
	}
	return decodeID(raw, d.DeleteKey, id)
}

func (c *Client) restoreObject(ctx context.Context, object, collection string, id uuid.UUID, out any) error {
	d := descriptor(object, collection)
	if !d.allows(verbRestore) {
		return errors.New("Twenty restore operation is not allowed for this object")
	}
	if id == uuid.Nil {
		return fmt.Errorf("%s id is required", collection)
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, http.MethodPatch, verifiedRESTPrefix+"/"+collection+"/"+id.String()+"/restore", nil, map[string]any{}, &raw); err != nil {
		return err
	}
	return decodeRecord(raw, d.RestoreKey, id, out)
}
