// Package twenty contains Warmbly's Twenty CRM adapter.
package twenty

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
)

const verifiedRESTPrefix = "/rest"

// ErrPersonNotFound means exact-ID recovery found no provider record.
var ErrPersonNotFound = errors.New("Twenty person was not found")

// Client is the narrow read/write surface used by the adapter. Mutation
// methods will be added only after the corresponding provider contract is
// verified on supported editions.
type Client struct {
	rest *twentyrest.Client
}

// NewClient creates a client using the verified self-host route profile. The
// origin and token must come from the organization-owned connection.
func NewClient(origin, token string) (*Client, error) {
	return NewClientForWorkspace(origin, token, "", nil)
}

// NewClientForWorkspace creates a client scoped to a stable workspace key with
// an optional Redis-backed rate limiter.
func NewClientForWorkspace(origin, token, workspaceKey string, rc *cache.Cache) (*Client, error) {
	o, err := twentyrest.ParseOrigin(origin)
	if err != nil {
		return nil, err
	}
	rest, err := twentyrest.NewForWorkspace(o, token, workspaceKey, 15*time.Second, rc)
	if err != nil {
		return nil, err
	}
	return &Client{rest: rest}, nil
}

// Person is the normalized subset needed by Warmbly. Unknown provider fields
// remain outside this type and are never copied by default.
type Person struct {
	ID               uuid.UUID      `json:"id"`
	Name             PersonName     `json:"name"`
	Emails           PersonEmails   `json:"emails"`
	Phones           PersonPhones   `json:"phones"`
	CompanyID        *uuid.UUID     `json:"companyId,omitempty"`
	JobTitle         string         `json:"jobTitle,omitempty"`
	LinkedIn         *PersonLinks   `json:"linkedinLink,omitempty"`
	CreatedAt        *time.Time     `json:"createdAt,omitempty"`
	UpdatedAt        *time.Time     `json:"updatedAt,omitempty"`
	DeletedAt        *time.Time     `json:"deletedAt,omitempty"`
	CompanyIDPresent bool           `json:"-"`
	RawFields        map[string]any `json:"-"`
}

var corePersonKeys = map[string]struct{}{
	"id": {}, "name": {}, "emails": {}, "phones": {}, "companyId": {},
	"jobTitle": {}, "linkedinLink": {}, "createdAt": {}, "updatedAt": {}, "deletedAt": {},
}

// UnmarshalJSON populates standard Person fields plus non-standard custom fields into RawFields.
func (p *Person) UnmarshalJSON(data []byte) error {
	type personAlias Person
	var aux personAlias
	if err := json.Unmarshal(data, &aux); err != nil {
		return err
	}
	*p = Person(aux)
	var all map[string]any
	if err := json.Unmarshal(data, &all); err == nil && len(all) > 0 {
		_, p.CompanyIDPresent = all["companyId"]
		raw := make(map[string]any)
		for k, v := range all {
			if _, core := corePersonKeys[k]; !core {
				raw[k] = v
			}
		}
		if len(raw) > 0 {
			p.RawFields = raw
		}
	}
	return nil
}

// PersonCreate follows the People request schema in twenty.json. Composite
// fields stay nested so the request is valid on both cloud and self-hosted REST.
// ID is supplied only for a durable create reservation.
type PersonCreate struct {
	ID        *uuid.UUID    `json:"id,omitempty"`
	Name      PersonName    `json:"name,omitempty"`
	Emails    PersonEmails  `json:"emails,omitempty"`
	Phones    *PersonPhones `json:"phones,omitempty"`
	CompanyID *uuid.UUID    `json:"companyId,omitempty"`
	JobTitle  string        `json:"jobTitle,omitempty"`
}

type PersonUpdate struct {
	Name         *PersonName    `json:"name,omitempty"`
	Emails       *PersonEmails  `json:"emails,omitempty"`
	Phones       *PersonPhones  `json:"phones,omitempty"`
	CompanyID    *uuid.UUID     `json:"companyId,omitempty"`
	JobTitle     *string        `json:"jobTitle,omitempty"`
	CustomFields map[string]any `json:"-"`
}

// MarshalJSON flattens CustomFields into the PATCH body while preserving core fields.
func (u PersonUpdate) MarshalJSON() ([]byte, error) {
	type personUpdateAlias PersonUpdate
	base, err := json.Marshal(personUpdateAlias(u))
	if err != nil || len(u.CustomFields) == 0 {
		return base, err
	}
	var out map[string]any
	if err := json.Unmarshal(base, &out); err != nil {
		return nil, err
	}
	if out == nil {
		out = make(map[string]any, len(u.CustomFields))
	}
	for k, v := range u.CustomFields {
		if _, core := corePersonKeys[k]; core || k == "" {
			continue
		}
		out[k] = v
	}
	return json.Marshal(out)
}

type PersonName struct {
	FirstName string `json:"firstName,omitempty"`
	LastName  string `json:"lastName,omitempty"`
}

type PersonEmails struct {
	PrimaryEmail     string   `json:"primaryEmail,omitempty"`
	AdditionalEmails []string `json:"additionalEmails,omitempty"`
}

type PersonPhones struct {
	PrimaryPhoneNumber      string        `json:"primaryPhoneNumber,omitempty"`
	PrimaryPhoneCountryCode string        `json:"primaryPhoneCountryCode,omitempty"`
	PrimaryPhoneCallingCode string        `json:"primaryPhoneCallingCode,omitempty"`
	AdditionalPhones        []PersonPhone `json:"additionalPhones,omitempty"`
}

type PersonPhone struct {
	Number      string `json:"number,omitempty"`
	CountryCode string `json:"countryCode,omitempty"`
	CallingCode string `json:"callingCode,omitempty"`
}

type PersonLinks struct {
	PrimaryLinkLabel string       `json:"primaryLinkLabel,omitempty"`
	PrimaryLinkURL   string       `json:"primaryLinkUrl,omitempty"`
	SecondaryLinks   []PersonLink `json:"secondaryLinks,omitempty"`
}

type PersonLink struct {
	URL   string `json:"url,omitempty"`
	Label string `json:"label,omitempty"`
}

// PeoplePage matches the observed paged envelope while keeping the provider's
// opaque cursor opaque to callers.
type PeoplePage struct {
	Data struct {
		People []Person `json:"people"`
	} `json:"data"`
	PageInfo   PageInfo `json:"pageInfo"`
	TotalCount *int     `json:"totalCount,omitempty"`
}

type PageInfo struct {
	HasNextPage     bool   `json:"hasNextPage"`
	HasPreviousPage bool   `json:"hasPreviousPage"`
	StartCursor     string `json:"startCursor,omitempty"`
	EndCursor       string `json:"endCursor,omitempty"`
}

// QueryOptions holds bounded REST list parameters.
type QueryOptions struct {
	Limit   int
	After   string
	Filter  string
	OrderBy string
	Fields  string
	ViewID  string
}

// Webhook describes a registered Twenty workspace webhook.
type Webhook struct {
	ID          uuid.UUID `json:"id"`
	TargetURL   string    `json:"targetUrl"`
	Operations  []string  `json:"operations"`
	Description string    `json:"description,omitempty"`
	Secret      string    `json:"secret,omitempty"`
}

// WebhookCreate is the payload for creating a Twenty workspace webhook.
type WebhookCreate struct {
	TargetURL   string     `json:"targetUrl"`
	Operations  []string   `json:"operations"`
	Description string     `json:"description,omitempty"`
	Secret      string     `json:"secret,omitempty"`
	RoleID      *uuid.UUID `json:"roleId,omitempty"`
}

// View describes a saved Twenty metadata view.
type View struct {
	ID               uuid.UUID `json:"id"`
	Name             string    `json:"name"`
	ObjectMetadataID uuid.UUID `json:"objectMetadataId"`
	Type             string    `json:"type,omitempty"`
}

// WorkspaceMember is the non-secret identity evidence returned by Twenty.
type WorkspaceMember struct {
	ID        uuid.UUID  `json:"id"`
	UserEmail string     `json:"userEmail"`
	UserID    uuid.UUID  `json:"userId"`
	Name      PersonName `json:"name,omitempty"`
	UpdatedAt *time.Time `json:"updatedAt,omitempty"`
}

type WorkspaceMembersPage struct {
	Data struct {
		WorkspaceMembers []WorkspaceMember `json:"workspaceMembers"`
	} `json:"data"`
	PageInfo   PageInfo `json:"pageInfo"`
	TotalCount *int     `json:"totalCount,omitempty"`
}

// GetWorkspaceMember reads one workspace member by UUID.
func (c *Client) GetWorkspaceMember(ctx context.Context, id uuid.UUID) (WorkspaceMember, error) {
	var out WorkspaceMember
	if err := c.getObject(ctx, "workspaceMember", "workspaceMembers", id, &out); err != nil {
		return WorkspaceMember{}, err
	}
	return out, nil
}

// ListWorkspaceMembers reads bounded workspace identity evidence.
func (c *Client) ListWorkspaceMembers(ctx context.Context, limit int, after string) (WorkspaceMembersPage, error) {
	var page WorkspaceMembersPage
	info, total, err := c.listObjectWithOptions(ctx, descriptor("workspaceMember", "workspaceMembers"), QueryOptions{Limit: limit, After: after}, &page.Data.WorkspaceMembers)
	if err != nil {
		return WorkspaceMembersPage{}, err
	}
	page.PageInfo, page.TotalCount = info, total
	for _, m := range page.Data.WorkspaceMembers {
		if m.ID == uuid.Nil {
			return WorkspaceMembersPage{}, errors.New("Twenty workspaceMember response did not contain an id")
		}
	}
	return page, nil
}

// ListMetadata performs a bounded read against the observed metadata REST
// profile using the strict metadata page decoder.
func (c *Client) ListMetadata(ctx context.Context, limit int, after string) (MetadataPage, error) {
	if limit < 0 || limit > 200 {
		return MetadataPage{}, errors.New("Twenty metadata limit must be between 1 and 200")
	}
	if limit == 0 {
		limit = 60
	}
	q := url.Values{"limit": {itoa(limit)}}
	if after != "" {
		q.Set("starting_after", after)
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "GET", verifiedRESTPrefix+"/metadata/objects", q, nil, &raw); err != nil {
		return MetadataPage{}, err
	}
	return DecodeMetadataPage(raw, after)
}

// GetPerson reads one verified People record by UUID.
func (c *Client) GetPerson(ctx context.Context, id uuid.UUID) (Person, error) {
	if id == uuid.Nil {
		return Person{}, errors.New("person id is required")
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "GET", verifiedRESTPrefix+"/people/"+id.String(), nil, nil, &raw); err != nil {
		var providerErr *twentyrest.Error
		if errors.As(err, &providerErr) && providerErr.Category == twentyrest.CategoryNotFound {
			return Person{}, ErrPersonNotFound
		}
		return Person{}, err
	}
	var person Person
	if err := decodeRecord(raw, descriptor("person", "people").ReadKey, id, &person); err != nil {
		return Person{}, err
	}
	return person, nil
}

// CreatePerson creates one Person. Callers must persist an operation identity
// before invoking this method and must reconcile ambiguous failures before retry.
func (c *Client) CreatePerson(ctx context.Context, input PersonCreate) (Person, error) {
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "POST", verifiedRESTPrefix+"/people", nil, input, &raw); err != nil {
		return Person{}, err
	}
	var person Person
	var expected uuid.UUID
	if input.ID != nil {
		expected = *input.ID
	}
	if err := decodeRecord(raw, descriptor("person", "people").CreateKey, expected, &person); err != nil {
		return Person{}, err
	}
	return person, nil
}

// UpsertPersonNative invokes Twenty's POST /people?upsert=true. Callers must
// only use this when primary-email conflict semantics and restore policy are
// explicitly approved; it does not enforce an expected UUID.
func (c *Client) UpsertPersonNative(ctx context.Context, input PersonCreate) (Person, error) {
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "POST", verifiedRESTPrefix+"/people", url.Values{"upsert": {"true"}}, input, &raw); err != nil {
		return Person{}, err
	}
	var person Person
	if err := decodeRecord(raw, descriptor("person", "people").CreateKey, uuid.Nil, &person); err != nil {
		return Person{}, err
	}
	return person, nil
}

// UpdatePerson updates one Person by UUID.
func (c *Client) UpdatePerson(ctx context.Context, id uuid.UUID, input PersonUpdate) (Person, error) {
	if id == uuid.Nil {
		return Person{}, errors.New("person id is required")
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "PATCH", verifiedRESTPrefix+"/people/"+id.String(), nil, input, &raw); err != nil {
		return Person{}, err
	}
	var person Person
	if err := decodeRecord(raw, descriptor("person", "people").UpdateKey, id, &person); err != nil {
		return Person{}, err
	}
	return person, nil
}

// DeletePerson archives one Person. Permanent deletion is never selected.
func (c *Client) DeletePerson(ctx context.Context, id uuid.UUID) error {
	if id == uuid.Nil {
		return errors.New("person id is required")
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "DELETE", verifiedRESTPrefix+"/people/"+id.String(), url.Values{"soft_delete": {"true"}}, nil, &raw); err != nil {
		return err
	}
	return decodeID(raw, descriptor("person", "people").DeleteKey, id)
}

// RestorePerson invokes the documented restore route.
func (c *Client) RestorePerson(ctx context.Context, id uuid.UUID) (Person, error) {
	if id == uuid.Nil {
		return Person{}, errors.New("person id is required")
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "PATCH", verifiedRESTPrefix+"/people/"+id.String()+"/restore", nil, map[string]any{}, &raw); err != nil {
		return Person{}, err
	}
	var person Person
	if err := decodeRecord(raw, descriptor("person", "people").RestoreKey, id, &person); err != nil {
		return Person{}, err
	}
	return person, nil
}

// ListPeople performs a bounded read against the verified REST profile.
func (c *Client) ListPeople(ctx context.Context, limit int, after string) (PeoplePage, error) {
	return c.QueryPeople(ctx, QueryOptions{Limit: limit, After: after})
}

// QueryPeople reads a typed People page with optional filter, order_by, and cursor.
func (c *Client) QueryPeople(ctx context.Context, opts QueryOptions) (PeoplePage, error) {
	var page PeoplePage
	info, total, err := c.listObjectWithOptions(ctx, descriptor("person", "people"), opts, &page.Data.People)
	if err != nil {
		return PeoplePage{}, err
	}
	page.PageInfo, page.TotalCount = info, total
	for _, person := range page.Data.People {
		if err := validatePersonID(person, uuid.Nil); err != nil {
			return PeoplePage{}, err
		}
	}
	return page, nil
}

// ListCompanies returns a typed page and keeps the provider cursor opaque.
func (c *Client) ListCompanies(ctx context.Context, limit int, after string) (ObjectPage[Company], error) {
	return c.QueryCompanies(ctx, QueryOptions{Limit: limit, After: after})
}

func (c *Client) QueryCompanies(ctx context.Context, opts QueryOptions) (ObjectPage[Company], error) {
	var page ObjectPage[Company]
	info, total, err := c.listObjectWithOptions(ctx, descriptor("company", "companies"), opts, &page.Data)
	page.PageInfo, page.TotalCount = info, total
	return page, err
}

// ListOpportunities returns a typed page and keeps the provider cursor opaque.
func (c *Client) ListOpportunities(ctx context.Context, limit int, after string) (ObjectPage[Opportunity], error) {
	return c.QueryOpportunities(ctx, QueryOptions{Limit: limit, After: after})
}

func (c *Client) QueryOpportunities(ctx context.Context, opts QueryOptions) (ObjectPage[Opportunity], error) {
	var page ObjectPage[Opportunity]
	info, total, err := c.listObjectWithOptions(ctx, descriptor("opportunity", "opportunities"), opts, &page.Data)
	page.PageInfo, page.TotalCount = info, total
	return page, err
}

// ListTasks returns a typed page and keeps the provider cursor opaque.
func (c *Client) ListTasks(ctx context.Context, limit int, after string) (ObjectPage[Task], error) {
	return c.QueryTasks(ctx, QueryOptions{Limit: limit, After: after})
}

func (c *Client) QueryTasks(ctx context.Context, opts QueryOptions) (ObjectPage[Task], error) {
	var page ObjectPage[Task]
	info, total, err := c.listObjectWithOptions(ctx, descriptor("task", "tasks"), opts, &page.Data)
	page.PageInfo, page.TotalCount = info, total
	return page, err
}

// ListNotes returns a typed page and keeps the provider cursor opaque.
func (c *Client) ListNotes(ctx context.Context, limit int, after string) (ObjectPage[Note], error) {
	return c.QueryNotes(ctx, QueryOptions{Limit: limit, After: after})
}

func (c *Client) QueryNotes(ctx context.Context, opts QueryOptions) (ObjectPage[Note], error) {
	var page ObjectPage[Note]
	info, total, err := c.listObjectWithOptions(ctx, descriptor("note", "notes"), opts, &page.Data)
	page.PageInfo, page.TotalCount = info, total
	return page, err
}

// ObjectPage is the common shape for standard object list operations.
type ObjectPage[T any] struct {
	Data       []T
	PageInfo   PageInfo
	TotalCount *int
}

func (c *Client) listObjectWithOptions(ctx context.Context, d operationDescriptor, opts QueryOptions, out any) (PageInfo, *int, error) {
	if !d.allows(verbList) {
		return PageInfo{}, nil, errors.New("Twenty list operation is not allowed for this object")
	}
	limit := opts.Limit
	if limit < 0 || limit > 200 {
		return PageInfo{}, nil, errors.New("Twenty query limit must be between 1 and 200")
	}
	if limit == 0 {
		limit = 60
	}
	q := url.Values{"limit": {itoa(limit)}}
	if opts.After != "" {
		q.Set("starting_after", opts.After)
	}
	if opts.Filter != "" {
		q.Set("filter", opts.Filter)
	}
	if opts.OrderBy != "" {
		q.Set("order_by", opts.OrderBy)
	}
	if opts.Fields != "" {
		q.Set("fields", opts.Fields)
	}
	if opts.ViewID != "" {
		q.Set("view_id", opts.ViewID)
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "GET", verifiedRESTPrefix+"/"+d.Collection, q, nil, &raw); err != nil {
		return PageInfo{}, nil, err
	}
	return decodeCollection(raw, d.CollectionKey, limit, out)
}

func checkProviderErrors(raw []byte) error {
	var env struct {
		Errors json.RawMessage `json:"errors"`
	}
	if json.Unmarshal(raw, &env) == nil && hasProviderErrors(env.Errors) {
		return errors.New("Twenty response contained provider errors")
	}
	return nil
}

// ListWebhooks lists workspace webhooks via Twenty's metadata webhook endpoint.
func (c *Client) ListWebhooks(ctx context.Context) ([]Webhook, error) {
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "GET", verifiedRESTPrefix+"/metadata/webhooks", url.Values{"limit": {"100"}}, nil, &raw); err != nil {
		return nil, err
	}
	if err := checkProviderErrors(raw); err != nil {
		return nil, err
	}
	var direct []Webhook
	if json.Unmarshal(raw, &direct) == nil && direct != nil {
		return direct, nil
	}
	var env struct {
		Data json.RawMessage `json:"data"`
	}
	if err := json.Unmarshal(raw, &env); err != nil || len(bytes.TrimSpace(env.Data)) == 0 {
		return nil, errors.New("Twenty webhook list response did not contain a valid envelope")
	}
	var list []Webhook
	if json.Unmarshal(env.Data, &list) == nil && list != nil {
		return list, nil
	}
	var nested struct {
		Webhooks []Webhook `json:"webhooks"`
	}
	if err := json.Unmarshal(env.Data, &nested); err == nil && nested.Webhooks != nil {
		return nested.Webhooks, nil
	}
	return nil, errors.New("Twenty webhook list response did not contain a webhook array")
}

// CreateWebhook registers one workspace webhook in Twenty.
func (c *Client) CreateWebhook(ctx context.Context, input WebhookCreate) (Webhook, error) {
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "POST", verifiedRESTPrefix+"/metadata/webhooks", nil, input, &raw); err != nil {
		return Webhook{}, err
	}
	if err := checkProviderErrors(raw); err != nil {
		return Webhook{}, err
	}
	var out Webhook
	if json.Unmarshal(raw, &out) == nil && out.ID != uuid.Nil {
		return out, nil
	}
	var env struct {
		Data json.RawMessage `json:"data"`
	}
	if json.Unmarshal(raw, &env) == nil && len(bytes.TrimSpace(env.Data)) > 0 {
		if json.Unmarshal(env.Data, &out) == nil && out.ID != uuid.Nil {
			return out, nil
		}
		var nested struct {
			Webhook       *Webhook `json:"webhook"`
			CreateWebhook *Webhook `json:"createWebhook"`
		}
		if json.Unmarshal(env.Data, &nested) == nil {
			if nested.CreateWebhook != nil && nested.CreateWebhook.ID != uuid.Nil {
				return *nested.CreateWebhook, nil
			}
			if nested.Webhook != nil && nested.Webhook.ID != uuid.Nil {
				return *nested.Webhook, nil
			}
		}
	}
	return Webhook{}, errors.New("Twenty webhook create response did not contain a valid webhook id")
}

// UpdateWebhook updates an existing workspace webhook in Twenty by UUID.
func (c *Client) UpdateWebhook(ctx context.Context, id uuid.UUID, input WebhookCreate) (Webhook, error) {
	if id == uuid.Nil {
		return Webhook{}, errors.New("webhook id is required")
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "PATCH", verifiedRESTPrefix+"/metadata/webhooks/"+id.String(), nil, input, &raw); err != nil {
		return Webhook{}, err
	}
	if err := checkProviderErrors(raw); err != nil {
		return Webhook{}, err
	}
	var out Webhook
	if json.Unmarshal(raw, &out) == nil && out.ID != uuid.Nil {
		return out, nil
	}
	var env struct {
		Data json.RawMessage `json:"data"`
	}
	if json.Unmarshal(raw, &env) == nil && len(bytes.TrimSpace(env.Data)) > 0 {
		if json.Unmarshal(env.Data, &out) == nil && out.ID != uuid.Nil {
			return out, nil
		}
		var nested struct {
			Webhook       *Webhook `json:"webhook"`
			UpdateWebhook *Webhook `json:"updateWebhook"`
		}
		if json.Unmarshal(env.Data, &nested) == nil {
			if nested.UpdateWebhook != nil && nested.UpdateWebhook.ID != uuid.Nil {
				return *nested.UpdateWebhook, nil
			}
			if nested.Webhook != nil && nested.Webhook.ID != uuid.Nil {
				return *nested.Webhook, nil
			}
		}
	}
	return Webhook{ID: id, TargetURL: input.TargetURL, Operations: input.Operations, Description: input.Description, Secret: input.Secret}, nil
}

// DeleteWebhook deletes one workspace webhook in Twenty by UUID.
func (c *Client) DeleteWebhook(ctx context.Context, id uuid.UUID) error {
	if id == uuid.Nil {
		return errors.New("webhook id is required")
	}
	return c.rest.Do(ctx, "DELETE", verifiedRESTPrefix+"/metadata/webhooks/"+id.String(), nil, nil, nil)
}

// WorkspaceRole describes a Twenty workspace role returned by metadata GraphQL.
type WorkspaceRole struct {
	ID    uuid.UUID `json:"id"`
	Label string    `json:"label"`
}

// ListRoles queries Twenty's metadata GraphQL endpoint for workspace roles.
func (c *Client) ListRoles(ctx context.Context) ([]WorkspaceRole, error) {
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "POST", "/metadata", nil, map[string]any{
		"query": `query { getRoles { id label } }`,
	}, &raw); err != nil {
		return nil, err
	}
	if err := checkProviderErrors(raw); err != nil {
		return nil, err
	}
	var env struct {
		Data *struct {
			GetRoles []WorkspaceRole `json:"getRoles"`
		} `json:"data"`
	}
	if err := json.Unmarshal(raw, &env); err != nil || env.Data == nil || env.Data.GetRoles == nil {
		return nil, errors.New("Twenty role response did not contain data.getRoles")
	}
	out := make([]WorkspaceRole, 0, len(env.Data.GetRoles))
	for _, r := range env.Data.GetRoles {
		if r.ID != uuid.Nil {
			out = append(out, r)
		}
	}
	return out, nil
}

// ListRoleIDs queries Twenty's metadata GraphQL endpoint for workspace role IDs.
func (c *Client) ListRoleIDs(ctx context.Context) ([]uuid.UUID, error) {
	roles, err := c.ListRoles(ctx)
	if err != nil {
		return nil, err
	}
	out := make([]uuid.UUID, 0, len(roles))
	for _, r := range roles {
		out = append(out, r.ID)
	}
	return out, nil
}

// ListViews lists saved Twenty views for one objectMetadataId.
func (c *Client) ListViews(ctx context.Context, objectMetadataID uuid.UUID) ([]View, error) {
	q := url.Values{"limit": {"100"}}
	if objectMetadataID != uuid.Nil {
		q.Set("objectMetadataId", objectMetadataID.String())
	}
	var raw json.RawMessage
	if err := c.rest.Do(ctx, "GET", verifiedRESTPrefix+"/metadata/views", q, nil, &raw); err != nil {
		return nil, err
	}
	if err := checkProviderErrors(raw); err != nil {
		return nil, err
	}
	var env struct {
		Data []View `json:"data"`
	}
	if err := json.Unmarshal(raw, &env); err == nil && env.Data != nil {
		return env.Data, nil
	}
	var list []View
	if err := json.Unmarshal(raw, &list); err == nil && list != nil {
		return list, nil
	}
	return nil, errors.New("Twenty views response did not contain a view array")
}

const maxPeopleLookupPages = 5

// FindPersonByPrimaryEmail uses exact primary-email equality filter first,
// falling back to a bounded cursor walk only when filtering is unsupported,
// and refuses ambiguity without ever matching secondary addresses.
func (c *Client) FindPersonByPrimaryEmail(ctx context.Context, email string) (*Person, error) {
	want := NormalizeEmail(email)
	if want == "" {
		return nil, errors.New("email is required")
	}
	filter := FormatPrimaryEmailFilter(want)
	var matches []Person
	seenIDs := make(map[uuid.UUID]struct{})
	seenCursors := make(map[string]struct{})
	after := ""
	for pageNo := 0; pageNo < maxPeopleLookupPages; pageNo++ {
		page, err := c.QueryPeople(ctx, QueryOptions{Limit: 20, After: after, Filter: filter, OrderBy: "id[AscNullsFirst]"})
		if err != nil {
			var providerErr *twentyrest.Error
			if pageNo == 0 && errors.As(err, &providerErr) && providerErr.Category == twentyrest.CategoryValidation {
				return c.findPersonByPrimaryEmailScan(ctx, want)
			}
			return nil, err
		}
		for _, person := range page.Data.People {
			if _, seen := seenIDs[person.ID]; seen {
				return nil, errors.New("Twenty people lookup returned a repeated record")
			}
			seenIDs[person.ID] = struct{}{}
			if NormalizeEmail(person.Emails.PrimaryEmail) == want {
				matches = append(matches, person)
				if len(matches) > 1 {
					return nil, errors.New("multiple Twenty people match the primary email")
				}
			}
		}
		if !page.PageInfo.HasNextPage {
			break
		}
		if _, seen := seenCursors[page.PageInfo.EndCursor]; seen {
			return nil, errors.New("Twenty people pagination did not make progress")
		}
		after = page.PageInfo.EndCursor
		seenCursors[after] = struct{}{}
		if pageNo == maxPeopleLookupPages-1 {
			return nil, errors.New("Twenty people lookup exceeded its pagination bound")
		}
	}
	return MatchPersonEmail(want, matches)
}

func (c *Client) findPersonByPrimaryEmailScan(ctx context.Context, want string) (*Person, error) {
	var people []Person
	seenIDs := make(map[uuid.UUID]struct{})
	seenCursors := make(map[string]struct{})
	after := ""
	for pageNo := 0; pageNo < maxPeopleLookupPages; pageNo++ {
		page, err := c.ListPeople(ctx, 200, after)
		if err != nil {
			return nil, err
		}
		for _, person := range page.Data.People {
			if _, seen := seenIDs[person.ID]; seen {
				return nil, errors.New("Twenty people lookup returned a repeated record")
			}
			seenIDs[person.ID] = struct{}{}
			people = append(people, person)
		}
		if !page.PageInfo.HasNextPage {
			break
		}
		if _, seen := seenCursors[page.PageInfo.EndCursor]; seen {
			return nil, errors.New("Twenty people pagination did not make progress")
		}
		after = page.PageInfo.EndCursor
		seenCursors[after] = struct{}{}
		if pageNo == maxPeopleLookupPages-1 {
			return nil, errors.New("Twenty people lookup exceeded its pagination bound")
		}
	}
	return MatchPersonEmail(want, people)
}

// FormatPrimaryEmailFilter formats a Twenty REST filter for exact primaryEmail equality.
func FormatPrimaryEmailFilter(email string) string {
	escaped := strings.ReplaceAll(strings.ReplaceAll(NormalizeEmail(email), `\`, `\\`), `"`, `\"`)
	return `emails.primaryEmail[eq]:"` + escaped + `"`
}

func validatePersonID(person Person, expected uuid.UUID) error {
	if person.ID == uuid.Nil {
		return errors.New("Twenty response did not contain a person id")
	}
	if expected != uuid.Nil && person.ID != expected {
		return errors.New("Twenty response person id did not match the requested record")
	}
	return nil
}

func itoa(value int) string {
	if value < 0 {
		return "0"
	}
	return strconv.Itoa(value)
}
