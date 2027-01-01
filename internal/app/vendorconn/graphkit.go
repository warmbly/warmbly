package vendorconn

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/redis/go-redis/v9"
	"github.com/rs/zerolog/log"
	"golang.org/x/oauth2"

	"github.com/warmbly/warmbly/internal/app/mailboximport"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/pkg/mailvendor"
	"github.com/warmbly/warmbly/internal/repository"
)

const graphKitLabel = "GraphKit"

// Stable codes for the link.
const (
	ErrIDGraphKitUnavailable = "mailbox_vendor_graphkit_unavailable"
	ErrIDGraphKitNotLinked   = "mailbox_vendor_graphkit_not_linked"
)

var errGraphKitUnavailable = errx.NewWithIdentifier(errx.ServiceUnavailable, ErrIDGraphKitUnavailable,
	"Linking a GraphKit workspace is not available on this instance.")

// GraphKit is the store's GraphKit connection the link runs on.
type GraphKit interface {
	Enabled() bool
	API() graphkit.API
	EnsureAccount(ctx context.Context, orgID uuid.UUID) error
	EnsureMailboxAccount(ctx context.Context, orgID, id uuid.UUID) error
}

// WireGraphKit enables separate mailbox links through the instance store.
func (s *Service) WireGraphKit(g GraphKit) { s.gk = g }

func (s *Service) graphKitAvailable() bool {
	return s != nil && s.gk != nil && s.gk.Enabled() && s.gk.API() != nil
}

func (s *Service) linkedClient(ctx context.Context, c *models.VendorConnection) (linkedClient, error) {
	if c.GraphKitAccount {
		if !s.graphKitAvailable() {
			return linkedClient{}, errGraphKitUnavailable
		}
		return linkedClient{api: s.gk.API(), ext: graphkit.MailboxAccount(c.OrganizationID, c.ID)}, nil
	}
	api, err := s.Workspace.Mailboxes(ctx, c.OrganizationID)
	if err != nil {
		return linkedClient{}, err
	}
	if api == nil && s.graphKitAvailable() {
		api = s.gk.API()
	}
	if api == nil {
		return linkedClient{}, errGraphKitUnavailable
	}
	return linkedClient{api: api, ext: c.OrganizationID.String()}, nil
}

func graphKitKey(op string) string { return "vendor:graphkit:" + op + ":" + uuid.NewString() }

// LinkCatalog is the vendors connected by linking rather than by a key, first in the picker.
func (s *Service) LinkCatalog() []Vendor {
	if !s.graphKitAvailable() {
		return nil
	}
	return []Vendor{{ID: mailvendor.VendorGraphKit, Label: graphKitLabel, Website: "https://graphkit.com", Link: true, Fields: []VendorField{}}}
}

// linkedClient reads a linked workspace's mailboxes as a vendor client.
type linkedClient struct {
	api graphkit.MailboxLinkAPI
	ext string
}

func (c linkedClient) Vendor() string { return mailvendor.VendorGraphKit }

func (c linkedClient) Verify(ctx context.Context) error {
	l, err := c.api.GetMailboxLink(ctx, c.ext)
	if err != nil {
		return graphKitErr(err)
	}
	if l.Status != graphkit.MailboxLinkLinked {
		return mailvendor.ErrUnauthorized
	}
	return nil
}

func (c linkedClient) List(ctx context.Context) ([]mailvendor.Mailbox, error) {
	var out []mailvendor.Mailbox
	cursor := ""
	limit := 1000
	for len(out) < mailvendor.MaxMailboxes {
		page, err := c.api.ListLinkedMailboxes(ctx, c.ext, cursor, limit)
		if limit > 100 && graphkit.CodeOf(err) == graphkit.CodeInvalidRequest {
			// A rolling deployment can still serve the earlier page-size ceiling.
			limit = 100
			continue
		}
		if err != nil {
			return nil, graphKitErr(err)
		}
		for _, m := range page.Data {
			out = append(out, linkedMailbox(m))
		}
		if !page.Pagination.HasMore {
			break
		}
		if len(page.Data) == 0 || page.Pagination.NextCursor == "" || page.Pagination.NextCursor == cursor {
			return nil, errors.New("GraphKit returned an incomplete mailbox list")
		}
		cursor = page.Pagination.NextCursor
	}
	return out[:min(len(out), mailvendor.MaxMailboxes)], nil
}

// Credentials is empty: a linked mailbox connects through a grant, never a password.
func (c linkedClient) Credentials(context.Context, mailvendor.Mailbox) (mailvendor.Credentials, error) {
	return mailvendor.Credentials{}, nil
}

func linkedMailbox(m graphkit.LinkedMailbox) mailvendor.Mailbox {
	provider := mailvendor.ProviderGoogle
	if m.Provider == graphkit.ProviderMicrosoft {
		provider = mailvendor.ProviderMicrosoft
	}
	domain := strings.ToLower(m.Domain)
	if at := strings.LastIndex(m.Email, "@"); domain == "" && at > 0 {
		domain = strings.ToLower(m.Email[at+1:])
	}
	return mailvendor.Mailbox{
		ID: m.ID, Email: strings.ToLower(m.Email), FirstName: m.FirstName, LastName: m.LastName, Domain: domain,
		Provider: provider, Status: m.Status, Admin: m.IsAdmin,
		// A connection GraphKit can only offer by password is not one it is still working on.
		Authorizing: !m.Connection.Ready && m.Connection.Method != graphkit.ConnectPassword,
		NoAccess:    !m.Connection.Ready && m.Connection.Method == graphkit.ConnectPassword,
		Created:     m.CreatedAt,
	}
}

// graphKitErr maps a GraphKit answer to the vendor errors the connection already reports.
func graphKitErr(err error) error {
	ge, ok := graphkit.AsError(err)
	if !ok {
		return err
	}
	switch {
	case ge.Code == graphkit.CodeMailboxLinkMissing, ge.Code == graphkit.CodeAccountNotFound:
		return mailvendor.ErrUnauthorized
	case ge.Status == http.StatusTooManyRequests:
		return mailvendor.ErrRateLimited
	case ge.Status == http.StatusNotFound:
		return mailvendor.ErrNotFound
	}
	return err
}

// LinkStart is GraphKit's approval page for linking a workspace.
type LinkStart struct {
	URL       string    `json:"url"`
	ExpiresAt time.Time `json:"expires_at"`
	// SessionID is GraphKit's id for this approval, so an app without a trusted return can complete it.
	SessionID string     `json:"session_id,omitempty"`
	AccountID *uuid.UUID `json:"mailbox_link_account,omitempty"`
}

func (s *Service) ensureGraphKitAccount(ctx context.Context, orgID uuid.UUID) *errx.Error {
	if api, err := s.Workspace.Mailboxes(ctx, orgID); err != nil || api != nil || !s.graphKitAvailable() {
		return errGraphKitUnavailable
	}
	if err := s.gk.EnsureAccount(ctx, orgID); err != nil {
		log.Warn().Err(err).Str("org_id", orgID.String()).Msg("vendor connection: opening the GraphKit account failed")
		return vendorError(graphKitLabel, err)
	}
	return nil
}

// StartGraphKitAccount opens an independent consent page. Only an explicit retry reuses an account.
func (s *Service) StartGraphKitAccount(ctx context.Context, orgID, id uuid.UUID) (*LinkStart, *errx.Error) {
	if !s.graphKitAvailable() {
		return nil, errGraphKitUnavailable
	}
	if id == uuid.Nil {
		id = uuid.New()
	} else {
		c, xerr := s.get(ctx, orgID, id)
		if xerr != nil {
			return nil, xerr
		}
		if !c.GraphKitAccount || c.AgencyConnectionID != nil {
			return nil, errx.ErrNotFound
		}
	}
	if err := s.gk.EnsureMailboxAccount(ctx, orgID, id); err != nil {
		return nil, vendorError(graphKitLabel, err)
	}
	return s.startLink(ctx, graphkit.MailboxAccount(orgID, id), &id)
}

// StartGraphKitLink opens the original organization-wide link.
func (s *Service) StartGraphKitLink(ctx context.Context, orgID uuid.UUID) (*LinkStart, *errx.Error) {
	if xerr := s.ensureGraphKitAccount(ctx, orgID); xerr != nil {
		return nil, xerr
	}
	return s.startLink(ctx, orgID.String(), nil)
}

func (s *Service) startLink(ctx context.Context, ext string, accountID *uuid.UUID) (*LinkStart, *errx.Error) {
	back := strings.TrimRight(config.DashboardBaseURL(ctx), "/") + "/app/emails"
	if accountID != nil {
		back += "?mailbox_link_account=" + accountID.String()
	}
	ls, err := s.gk.API().CreateMailboxLinkSession(ctx, ext, back, graphKitKey("link"))
	if err != nil {
		return nil, vendorError(graphKitLabel, graphKitErr(err))
	}
	return &LinkStart{URL: ls.URL, ExpiresAt: ls.ExpiresAt, SessionID: ls.ID, AccountID: accountID}, nil
}

type PreparedLink struct {
	SessionID      string    `json:"session_id"`
	OrganizationID uuid.UUID `json:"organization_id"`
	WorkspaceID    uuid.UUID `json:"workspace_id"`
	ExpiresAt      time.Time `json:"expires_at"`
}

func (s *Service) PrepareGraphKitLink(ctx context.Context, orgID, workspaceID uuid.UUID) (*PreparedLink, *errx.Error) {
	api, pair, err := s.Workspace.MailboxLink(ctx, orgID)
	if err != nil {
		return nil, errGraphKitUnavailable
	}
	if pair != nil && pair.WorkspaceID != workspaceID {
		return nil, errx.New(errx.Conflict, "Choose the GraphKit workspace paired with this Warmbly workspace.")
	}
	if api == nil {
		if xerr := s.ensureGraphKitAccount(ctx, orgID); xerr != nil {
			return nil, xerr
		}
		api = s.gk.API()
	}
	ls, err := api.PrepareMailboxLinkSession(ctx, orgID.String(), workspaceID.String(), graphKitKey("prepare"))
	if err != nil {
		return nil, vendorError(graphKitLabel, graphKitErr(err))
	}
	if ls.Status != graphkit.LinkPending || !strings.HasPrefix(ls.ID, "mls_") || ls.URL != "" || !ls.ExpiresAt.After(time.Now()) {
		return nil, errGraphKitUnavailable
	}
	// GraphKit can verify the issuing instance even when the agent uses two independent MCP credentials.
	digest := sha256.Sum256([]byte(ls.ID + ":" + orgID.String() + ":" + workspaceID.String()))
	if s.cache == nil || s.cache.Set(ctx, "graphkit_link:"+hex.EncodeToString(digest[:]), "1", time.Until(ls.ExpiresAt)).Err() != nil {
		return nil, errGraphKitUnavailable
	}
	return &PreparedLink{SessionID: ls.ID, OrganizationID: orgID, WorkspaceID: workspaceID, ExpiresAt: ls.ExpiresAt}, nil
}

// GraphKitLinkPrepared only attests to a recent request. It cannot grant access or reveal account details.
func (s *Service) GraphKitLinkPrepared(ctx context.Context, digest string) bool {
	if s.cache == nil || len(digest) != sha256.Size*2 {
		return false
	}
	if _, err := hex.DecodeString(digest); err != nil {
		return false
	}
	return s.cache.Exists(ctx, "graphkit_link:"+digest).Val() == 1
}

// CompleteGraphKitLink only records a current link read under the caller's own partner account.
func (s *Service) CompleteGraphKitLink(ctx context.Context, orgID, userID, accountID uuid.UUID, sessionID string, autoAdd *bool) (*models.VendorConnection, *errx.Error) {
	if !strings.HasPrefix(sessionID, "mls_") || len(sessionID) > 100 {
		return nil, errx.ErrNotFound
	}
	var api graphkit.API
	var pair *repository.GraphKitWorkspace
	ext := orgID.String()
	if accountID != uuid.Nil {
		ext = graphkit.MailboxAccount(orgID, accountID)
	} else {
		var err error
		api, pair, err = s.Workspace.MailboxLink(ctx, orgID)
		if err != nil {
			return nil, errGraphKitUnavailable
		}
	}
	if api == nil {
		if !s.graphKitAvailable() {
			return nil, errGraphKitUnavailable
		}
		api = s.gk.API()
	}
	ls, err := api.GetMailboxLinkSession(ctx, ext, sessionID)
	if ge, ok := graphkit.AsError(err); ok && ge.Status == http.StatusNotFound && pair != nil && !pair.Mailboxes && s.graphKitAvailable() {
		// A separate browser link may have started while the paired mailbox service was off.
		api, pair = s.gk.API(), nil
		ls, err = api.GetMailboxLinkSession(ctx, ext, sessionID)
	}
	if err != nil {
		if ge, ok := graphkit.AsError(err); ok && ge.Status == http.StatusNotFound {
			return nil, errx.ErrNotFound
		}
		return nil, vendorError(graphKitLabel, graphKitErr(err))
	}
	if ls.ID != sessionID || ls.Status != graphkit.LinkLinked || (ls.Current != nil && !*ls.Current) {
		return nil, errx.NewWithIdentifier(errx.BadRequest, ErrIDGraphKitNotLinked, "The GraphKit workspace was not linked. Link it again to import its mailboxes.")
	}
	if ls.Current == nil {
		// An older GraphKit server reports the live link separately.
		current, err := api.GetMailboxLink(ctx, ext)
		if err != nil {
			return nil, vendorError(graphKitLabel, graphKitErr(err))
		}
		if current.Status != graphkit.MailboxLinkLinked {
			return nil, errx.NewWithIdentifier(errx.BadRequest, ErrIDGraphKitNotLinked, "Link this GraphKit workspace again to import its mailboxes.")
		}
		ls.Workspace = current.Workspace
	}
	label := graphKitLabel
	if ls.Workspace != nil && strings.TrimSpace(ls.Workspace.Name) != "" {
		label = ls.Workspace.Name
	}
	id, err := s.repo.SaveGraphKitLink(ctx, orgID, userID, accountID, pair, cleanLabel(label, mailvendor.VendorGraphKit), autoAdd == nil || *autoAdd)
	if errors.Is(err, repository.ErrGraphKitWorkspaceConflict) {
		return nil, errx.New(errx.Conflict, "Check the current GraphKit link before linking again.")
	}
	if err != nil {
		return nil, errx.InternalError()
	}
	s.forget(id)
	return s.get(ctx, orgID, id)
}

// unlinkGraphKit ends the link at GraphKit before the connection is forgotten here.
func (s *Service) unlinkGraphKit(ctx context.Context, c *models.VendorConnection) *errx.Error {
	if !c.GraphKitAccount {
		if handled, err := s.Workspace.Unlink(ctx, c.OrganizationID, repository.GraphKitMailboxes, graphKitKey("unlink")); handled {
			if err != nil {
				return vendorError(graphKitLabel, graphKitErr(err))
			}
			return nil
		}
	}
	if !s.graphKitAvailable() {
		if c.GraphKitAccount {
			return errGraphKitUnavailable
		}
		return nil
	}
	client, err := s.linkedClient(ctx, c)
	if err != nil {
		return errGraphKitUnavailable
	}
	if err := client.api.DeleteMailboxLink(ctx, client.ext, graphKitKey("unlink")); err != nil {
		if ge, ok := graphkit.AsError(err); ok && (ge.Status == http.StatusNotFound || ge.Code == graphkit.CodeMailboxLinkMissing) {
			return nil
		}
		return vendorError(graphKitLabel, graphKitErr(err))
	}
	return nil
}

// SetAutoAdd turns importing a linked workspace's new mailboxes on or off.
func (s *Service) SetAutoAdd(ctx context.Context, orgID, id uuid.UUID, on bool) (*models.VendorConnection, *errx.Error) {
	c, xerr := s.get(ctx, orgID, id)
	if xerr != nil {
		return nil, xerr
	}
	if c.Vendor != mailvendor.VendorGraphKit {
		return nil, errx.NewWithIdentifier(errx.BadRequest, ErrIDVendorCannot, labelOf(c.Vendor)+" accounts import new mailboxes only when you pick them.")
	}
	if _, err := s.repo.SetAutoAdd(ctx, orgID, id, on); err != nil {
		return nil, errx.InternalError()
	}
	if on {
		go s.autoAdd(context.WithoutCancel(ctx), c.ID, orgID)
	}
	return s.get(ctx, orgID, id)
}

// authorizeLinked gets a linked mailbox onto a grant: GraphKit has authorized Warmbly on its domain, so a Google
// one mints through GraphKit and a Microsoft one through this instance's consented app. Pending until then.
func (s *Service) authorizeLinked(ctx context.Context, r mailboximport.VendorAuthorizeRequest, c *models.VendorConnection) DomainAuthorization {
	client, xerr := s.client(ctx, c)
	if xerr != nil {
		return DomainAuthorization{Pending: true, Vendor: graphKitLabel}
	}
	list, err := s.listed(ctx, c, client)
	if err != nil {
		if errors.Is(err, mailvendor.ErrUnauthorized) {
			return DomainAuthorization{Message: s.failed(ctx, c, err).Message}
		}
		return DomainAuthorization{Pending: true, Vendor: graphKitLabel}
	}
	var m *mailvendor.Mailbox
	for i := range list {
		if list[i].ID == r.VendorMailboxID || (r.VendorMailboxID == "" && strings.EqualFold(list[i].Email, r.Email)) {
			m = &list[i]
			break
		}
	}
	if m == nil {
		return DomainAuthorization{Message: c.Label + " at GraphKit no longer has this mailbox."}
	}
	switch m.Status {
	case graphkit.MailboxActive, graphkit.MailboxCancelling:
	case graphkit.MailboxProvisioning:
		return DomainAuthorization{Pending: true, Vendor: graphKitLabel, Stage: "setting up",
			Note: "GraphKit is still setting this mailbox up. It connects on its own once it is ready."}
	default:
		return DomainAuthorization{Message: "This mailbox is " + m.Status + " at GraphKit, so it cannot be connected."}
	}
	if m.NoAccess {
		return DomainAuthorization{Message: "GraphKit cannot authorize Warmbly on this mailbox's domain, so it cannot connect through the link. Connect it with its own sign-in instead."}
	}
	if m.Authorizing {
		note := "GraphKit is authorizing Warmbly in this domain's Google Workspace. It connects on its own once that is done."
		if r.Provider == models.GrantProviderMicrosoft {
			note = "GraphKit is approving Warmbly's app in this domain's Microsoft 365 tenant. It connects on its own once that is done."
		}
		return DomainAuthorization{Pending: true, Vendor: graphKitLabel, Stage: "authorizing", Note: note, Domain: true}
	}
	if r.Provider == models.GrantProviderMicrosoft && !strings.EqualFold(m.Provider, mailvendor.ProviderMicrosoft) {
		return DomainAuthorization{}
	}
	if s.grants == nil {
		return DomainAuthorization{}
	}
	g, gerr := s.grants.BrokeredGrant(ctx, r.OrgID, r.UserID, c.ID, r.Provider, r.Email)
	if gerr != nil {
		switch {
		case gerr.ResponseCode() == "microsoft_tenant_consent_required":
			return DomainAuthorization{Pending: true, Vendor: graphKitLabel, Stage: "consent", Domain: true,
				Note: "Waiting for this domain's Microsoft 365 tenant to approve Warmbly's app. GraphKit asks for it; it connects on its own once approved."}
		case gerr.Code == errx.Internal || gerr.Code == errx.ServiceUnavailable:
			return DomainAuthorization{Pending: true, Vendor: graphKitLabel}
		}
		return DomainAuthorization{Message: gerr.Message}
	}
	return DomainAuthorization{GrantID: &g.ID}
}

// LinkedGoogleToken uses the same vendor connection during import and subsequent token refreshes.
func (s *Service) LinkedGoogleToken(ctx context.Context, orgID, id uuid.UUID, email string, scopes []string) (*oauth2.Token, error) {
	c, xerr := s.get(ctx, orgID, id)
	if xerr != nil {
		return nil, xerr
	}
	if c.Vendor != mailvendor.VendorGraphKit || c.Status != "active" {
		return nil, mailvendor.ErrUnauthorized
	}
	if !gmailOnly(scopes) {
		return nil, errors.New("a linked GraphKit mailbox grants Gmail access only")
	}
	client, err := s.linkedClient(ctx, c)
	if err != nil {
		return nil, err
	}
	list, err := s.listed(ctx, c, client)
	if err != nil {
		return nil, err
	}
	for _, m := range list {
		if !strings.EqualFold(m.Email, strings.TrimSpace(email)) || m.Provider != mailvendor.ProviderGoogle {
			continue
		}
		tok, err := client.api.LinkedMailboxAccessToken(ctx, client.ext, m.ID, nil, graphKitKey("token"))
		if err != nil {
			return nil, err
		}
		return &oauth2.Token{AccessToken: tok.AccessToken, TokenType: "Bearer", Expiry: tok.ExpiresAt}, nil
	}
	return nil, mailvendor.ErrNotFound
}

func gmailOnly(scopes []string) bool {
	for _, sc := range scopes {
		if sc != "https://mail.google.com/" && !strings.HasPrefix(sc, "https://www.googleapis.com/auth/gmail.") {
			return false
		}
	}
	return true
}

// ApplyLinkedEvent is GraphKit's mailbox_link.* and linked_mailbox.* webhooks: the link ending marks the
// connection unlinked, and a mailbox appearing or turning ready refreshes the list and imports it when asked to.
func (s *Service) ApplyLinkedEvent(ctx context.Context, orgID uuid.UUID, ev graphkit.Event) error {
	if ev.AccountExternalID == nil {
		return nil
	}
	var c *models.VendorConnection
	if org, id, ok := graphkit.ParseMailboxAccount(*ev.AccountExternalID); ok {
		if org != orgID {
			return nil
		}
		conn, err := s.repo.Get(ctx, orgID, id)
		if err != nil {
			return err
		}
		if conn == nil || !conn.GraphKitAccount {
			return nil
		}
		c = conn
	} else {
		if _, ok, err := s.Workspace.AcceptEvent(ctx, orgID, ev, repository.GraphKitMailboxes); err != nil || !ok {
			return err
		}
		list, err := s.repo.List(ctx, orgID)
		if err != nil {
			return err
		}
		for i := range list {
			if list[i].Vendor == mailvendor.VendorGraphKit && !list[i].GraphKitAccount && list[i].Status == "active" {
				c = &list[i]
				break
			}
		}
	}
	if c == nil || c.Status != "active" {
		return nil
	}
	s.lists.Delete(c.ID)
	switch ev.Type {
	case graphkit.EventMailboxLinkUpdated:
		// Webhooks can arrive after a later link was completed.
		client, err := s.linkedClient(ctx, c)
		if err != nil {
			return err
		}
		link, err := client.api.GetMailboxLink(ctx, client.ext)
		if err != nil {
			return err
		}
		if link.Status != graphkit.MailboxLinkLinked {
			s.forget(c.ID)
			_, err = s.repo.SetStatus(ctx, c, "invalid", "This GraphKit workspace is no longer linked. Link it again to keep its mailboxes up to date.")
		}
		return err
	case graphkit.EventLinkedMailboxUpdated:
		if c.AutoAdd {
			go s.autoAdd(context.WithoutCancel(ctx), c.ID, orgID)
		}
	}
	return nil
}

// autoAddWindow keeps one mailbox from being imported again while an earlier import of it is still at work.
const autoAddWindow = 6 * time.Hour

// StartGraphKitAutoAdd imports new mailboxes of linked workspaces that asked for it, in case a webhook was missed.
func (s *Service) StartGraphKitAutoAdd(ctx context.Context) {
	jobrun.Loop(ctx, "graphkit_vendor_auto_add", 10*time.Minute, false, func(ctx context.Context) error {
		if !s.graphKitAvailable() && s.Workspace == nil {
			return nil
		}
		list, err := s.repo.AutoAddConnections(ctx, mailvendor.VendorGraphKit, 200)
		if err != nil {
			return err
		}
		for _, c := range list {
			s.autoAdd(ctx, c.ID, c.OrganizationID)
		}
		return nil
	})
}

// autoAdd imports the linked workspace's mailboxes created since the link, leaving out the admin mailbox.
func (s *Service) autoAdd(ctx context.Context, id, orgID uuid.UUID) {
	if s.cache == nil || s.importer == nil {
		return
	}
	c, xerr := s.get(ctx, orgID, id)
	if xerr != nil || c.Vendor != mailvendor.VendorGraphKit || !c.AutoAdd || c.Status != "active" || c.CreatedBy == nil {
		return
	}
	client, err := s.linkedClient(ctx, c)
	if err != nil {
		return
	}
	link, err := client.api.GetMailboxLink(ctx, client.ext)
	if err != nil || link == nil || link.Status != graphkit.MailboxLinkLinked || link.LinkedAt == nil {
		return
	}
	// A restored vendor row can predate the current authorization.
	since := c.CreatedAt
	if link.LinkedAt.After(since) {
		since = *link.LinkedAt
	}
	boxes, xerr := s.listMailboxes(ctx, c, client, false, false)
	if xerr != nil {
		return
	}
	excluded, err := s.repo.GraphKitAutoAddExclusions(ctx, orgID, id)
	if err != nil {
		log.Warn().Err(err).Str("org_id", orgID.String()).Msg("vendor connection: reading GraphKit auto-add exclusions failed")
		return
	}
	var candidates []mailboximport.ListRow
	for _, m := range boxes {
		if m.ID == "" || !m.Created.After(since) || excluded[m.ID] || m.Connected || m.ImportID != nil || m.Admin || (m.Status != graphkit.MailboxActive && m.Status != graphkit.MailboxProvisioning) {
			continue
		}
		candidates = append(candidates, vendorImportRow(c, m))
	}
	if len(candidates) == 0 {
		return
	}
	// GraphKit may have replaced the upstream link while we were paging through its inventory.
	current, err := client.api.GetMailboxLink(ctx, client.ext)
	if err != nil || current == nil || current.Status != graphkit.MailboxLinkLinked || current.LinkedAt == nil || !current.LinkedAt.Equal(*link.LinkedAt) {
		return
	}
	rows, keys := s.claimAutoAdd(ctx, c, candidates)
	if len(rows) == 0 {
		return
	}
	imp, xerr := s.importer.CreateFromList(ctx, mailboximport.ListInput{
		OrgID: orgID, UserID: *c.CreatedBy, Source: "vendor", Vendor: c.Vendor, Label: c.Label,
		Rows: rows, AutoAddRevision: &c.UpdatedAt, Options: models.MailboxImportOptions{OnExisting: "skip"},
	})
	if xerr != nil {
		_ = s.cache.Del(ctx, keys...)
		log.Warn().Str("org_id", orgID.String()).Str("code", xerr.ResponseCode()).Msg("vendor connection: importing new GraphKit mailboxes failed")
		return
	}
	log.Info().Str("org_id", orgID.String()).Str("import_id", imp.ID.String()).Int("mailboxes", len(rows)).Msg("vendor connection: importing new GraphKit mailboxes")
}

func (s *Service) claimAutoAdd(ctx context.Context, c *models.VendorConnection, candidates []mailboximport.ListRow) ([]mailboximport.ListRow, []string) {
	prefix := "graphkit_auto_add:" + c.ID.String() + ":" + c.UpdatedAt.UTC().Format(time.RFC3339Nano) + ":"
	var rows []mailboximport.ListRow
	var keys []string
	for len(candidates) > 0 && len(rows) < config.MailboxImportMaxRows {
		n := min(len(candidates), config.MailboxImportMaxRows-len(rows))
		pipe := s.cache.Pipeline()
		claims := make([]*redis.BoolCmd, n)
		for i, row := range candidates[:n] {
			claims[i] = pipe.SetNX(ctx, prefix+row.VendorMailboxID, "1", autoAddWindow)
		}
		_, err := pipe.Exec(ctx)
		for i, claim := range claims {
			if claim.Err() == nil && claim.Val() {
				rows = append(rows, candidates[i])
				keys = append(keys, prefix+candidates[i].VendorMailboxID)
			}
		}
		if err != nil {
			break
		}
		candidates = candidates[n:]
	}
	return rows, keys
}

// Sandbox is the simulated GraphKit on a development instance, whose link page the backend stands in for; nil otherwise.
func (s *Service) Sandbox() *graphkit.Fake {
	if !config.DevEnv() || !s.graphKitAvailable() {
		return nil
	}
	f, _ := s.gk.API().(*graphkit.Fake)
	return f
}
