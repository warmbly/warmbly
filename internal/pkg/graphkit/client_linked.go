package graphkit

import (
	"context"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
)

// Each additional link has a partner account scoped to the organization and vendor row.
func MailboxAccount(orgID, id uuid.UUID) string {
	return orgID.String() + ":mailbox:" + id.String()
}

func ParseMailboxAccount(ext string) (uuid.UUID, uuid.UUID, bool) {
	org, account, ok := strings.Cut(ext, ":mailbox:")
	if !ok {
		return uuid.Nil, uuid.Nil, false
	}
	orgID, err := uuid.Parse(org)
	id, parseErr := uuid.Parse(account)
	return orgID, id, err == nil && parseErr == nil && orgID != uuid.Nil && id != uuid.Nil && MailboxAccount(orgID, id) == ext
}

// MailboxLinkAPI is the linked-workspace mailboxes section of the partner contract: a customer links their
// own GraphKit workspace, and its mailboxes connect with tokens GraphKit mints under the partner's mail account.
type MailboxLinkAPI interface {
	CreateMailboxLinkSession(ctx context.Context, externalID, returnURL, key string) (*LinkSession, error)
	PrepareMailboxLinkSession(ctx context.Context, externalID, workspaceID, key string) (*LinkSession, error)
	GetMailboxLinkSession(ctx context.Context, externalID, id string) (*LinkSession, error)
	GetMailboxLink(ctx context.Context, externalID string) (*MailboxLink, error)
	// DeleteMailboxLink ends the link; the mailboxes stay in the customer's GraphKit workspace.
	DeleteMailboxLink(ctx context.Context, externalID, key string) error
	ListLinkedMailboxes(ctx context.Context, externalID, cursor string, limit int) (*Page[LinkedMailbox], error)
	LinkedMailboxAccessToken(ctx context.Context, externalID, mailboxID string, scopes []string, key string) (*AccessToken, error)
	LinkedMailboxPhoto(ctx context.Context, externalID, mailboxID string) ([]byte, string, error)
}

// Mailbox link states.
const (
	MailboxLinkNone   = "none"
	MailboxLinkLinked = "linked"
)

// CodeMailboxLinkMissing is a linked-mailbox call on an account with no linked workspace.
const CodeMailboxLinkMissing = "mailbox_link_missing"

// MailboxLink is whether an account has a linked workspace for mailboxes.
type MailboxLink struct {
	Status    string         `json:"status"`
	Workspace *WorkspaceName `json:"workspace"`
	LinkedAt  *time.Time     `json:"linked_at"`
}

// LinkedMailbox is a mailbox of the linked workspace.
type LinkedMailbox struct {
	ID         string     `json:"id"`
	DomainID   string     `json:"domain_id"`
	Domain     string     `json:"domain"`
	Email      string     `json:"email"`
	Provider   string     `json:"provider"`
	Status     string     `json:"status"`
	FirstName  string     `json:"first_name"`
	LastName   string     `json:"last_name"`
	IsAdmin    bool       `json:"is_admin"`
	PhotoURL   *string    `json:"photo_url"`
	CreatedAt  time.Time  `json:"created_at"`
	Connection Connection `json:"connection"`
}

func linkedPath(externalID string, parts ...string) string {
	p := "/accounts/" + esc(externalID)
	for _, s := range parts {
		p += "/" + esc(s)
	}
	return p
}

func (c *Client) DisconnectWorkspace(ctx context.Context, externalID, key string) error {
	return c.send(ctx, http.MethodDelete, linkedPath(externalID, "warmbly"), nil, key, nil)
}

func (c *Client) CreateMailboxLinkSession(ctx context.Context, externalID, returnURL, key string) (*LinkSession, error) {
	var out LinkSession
	in := map[string]string{"return_url": returnURL}
	return ret(&out, c.send(ctx, http.MethodPost, linkedPath(externalID, "mailbox-link-sessions"), in, key, &out))
}

func (c *Client) PrepareMailboxLinkSession(ctx context.Context, externalID, workspaceID, key string) (*LinkSession, error) {
	var out LinkSession
	in := map[string]string{"workspace_id": workspaceID}
	return ret(&out, c.send(ctx, http.MethodPost, linkedPath(externalID, "mailbox-link-sessions"), in, key, &out))
}

func (c *Client) GetMailboxLinkSession(ctx context.Context, externalID, id string) (*LinkSession, error) {
	var out LinkSession
	return ret(&out, c.get(ctx, linkedPath(externalID, "mailbox-link-sessions", id), nil, &out))
}

func (c *Client) GetMailboxLink(ctx context.Context, externalID string) (*MailboxLink, error) {
	var out MailboxLink
	return ret(&out, c.get(ctx, linkedPath(externalID, "mailbox-link"), nil, &out))
}

func (c *Client) DeleteMailboxLink(ctx context.Context, externalID, key string) error {
	return c.send(ctx, http.MethodDelete, linkedPath(externalID, "mailbox-link"), nil, key, nil)
}

func (c *Client) ListLinkedMailboxes(ctx context.Context, externalID, cursor string, limit int) (*Page[LinkedMailbox], error) {
	var out Page[LinkedMailbox]
	return ret(&out, c.get(ctx, linkedPath(externalID, "linked-mailboxes"), pageQuery(cursor, limit), &out))
}

func (c *Client) LinkedMailboxAccessToken(ctx context.Context, externalID, mailboxID string, scopes []string, key string) (*AccessToken, error) {
	body := map[string]any{}
	if len(scopes) > 0 {
		body["scopes"] = scopes
	}
	var out AccessToken
	return ret(&out, c.send(ctx, http.MethodPost, linkedPath(externalID, "linked-mailboxes", mailboxID, "access-token"), body, key, &out))
}

func (c *Client) LinkedMailboxPhoto(ctx context.Context, externalID, mailboxID string) ([]byte, string, error) {
	var raw rawBody
	if err := c.do(ctx, request{method: http.MethodGet, path: linkedPath(externalID, "linked-mailboxes", mailboxID, "photo")}, &raw); err != nil {
		return nil, "", err
	}
	return raw.data, raw.contentType, nil
}
