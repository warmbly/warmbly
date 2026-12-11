package vendorconn

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"golang.org/x/oauth2"

	"github.com/warmbly/warmbly/internal/app/mailboximport"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/pkg/mailvendor"
)

// A linked GraphKit workspace is a vendor connection with no key: the customer approves the link on GraphKit, and
// its Google mailboxes connect with tokens GraphKit mints under Warmbly's Gmail-only service account.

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
}

// WireGraphKit attaches the store's GraphKit connection; without it the GraphKit vendor is not offered.
func (s *Service) WireGraphKit(g GraphKit) { s.gk = g }

func (s *Service) graphKitAvailable() bool {
	return s != nil && s.gk != nil && s.gk.Enabled() && s.gk.API() != nil
}

func graphKitExt(orgID uuid.UUID) string { return orgID.String() }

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
	for len(out) < mailvendor.MaxMailboxes {
		page, err := c.api.ListLinkedMailboxes(ctx, c.ext, cursor, 100)
		if err != nil {
			return nil, graphKitErr(err)
		}
		for _, m := range page.Data {
			out = append(out, linkedMailbox(m))
		}
		if !page.Pagination.HasMore || page.Pagination.NextCursor == "" {
			break
		}
		cursor = page.Pagination.NextCursor
	}
	return out, nil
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
}

// StartGraphKitLink opens GraphKit's page where the customer picks a workspace and approves Warmbly.
func (s *Service) StartGraphKitLink(ctx context.Context, orgID uuid.UUID) (*LinkStart, *errx.Error) {
	if !s.graphKitAvailable() {
		return nil, errGraphKitUnavailable
	}
	if err := s.gk.EnsureAccount(ctx, orgID); err != nil {
		log.Warn().Err(err).Str("org_id", orgID.String()).Msg("vendor connection: opening the GraphKit account failed")
		return nil, vendorError(graphKitLabel, err)
	}
	// GraphKit appends mailbox_link_session and status to the return address.
	back := strings.TrimRight(config.DashboardBaseURL(ctx), "/") + "/app/emails"
	ls, err := s.gk.API().CreateMailboxLinkSession(ctx, graphKitExt(orgID), back, graphKitKey("link"))
	if err != nil {
		return nil, vendorError(graphKitLabel, graphKitErr(err))
	}
	return &LinkStart{URL: ls.URL, ExpiresAt: ls.ExpiresAt}, nil
}

// CompleteGraphKitLink reads the link session back and records the linked workspace as a vendor connection;
// repeating it changes nothing. The session is read under the workspace's own account, so another's is not found.
func (s *Service) CompleteGraphKitLink(ctx context.Context, orgID, userID uuid.UUID, sessionID string) (*models.VendorConnection, *errx.Error) {
	if !s.graphKitAvailable() {
		return nil, errGraphKitUnavailable
	}
	if !strings.HasPrefix(sessionID, "mls_") || len(sessionID) > 100 {
		return nil, errx.ErrNotFound
	}
	ls, err := s.gk.API().GetMailboxLinkSession(ctx, graphKitExt(orgID), sessionID)
	if err != nil {
		if ge, ok := graphkit.AsError(err); ok && ge.Status == http.StatusNotFound {
			return nil, errx.ErrNotFound
		}
		return nil, vendorError(graphKitLabel, graphKitErr(err))
	}
	if ls.Status != graphkit.LinkLinked {
		return nil, errx.NewWithIdentifier(errx.BadRequest, ErrIDGraphKitNotLinked, "The GraphKit workspace was not linked. Link it again to import its mailboxes.")
	}
	label := graphKitLabel
	if ls.Workspace != nil && strings.TrimSpace(ls.Workspace.Name) != "" {
		label = ls.Workspace.Name
	}
	if c, xerr := s.graphKitConnection(ctx, orgID); xerr != nil {
		return nil, xerr
	} else if c != nil {
		if _, err := s.repo.Update(ctx, orgID, c.ID, cleanLabel(label, c.Vendor), ""); err != nil {
			return nil, errx.InternalError()
		}
		_ = s.repo.SetStatus(ctx, c.ID, "active", "")
		s.forget(c.ID)
		return s.get(ctx, orgID, c.ID)
	}
	c := &models.VendorConnection{ID: uuid.New(), OrganizationID: orgID, Vendor: mailvendor.VendorGraphKit,
		Label: cleanLabel(label, mailvendor.VendorGraphKit), AutoAdd: true}
	if err := s.repo.Create(ctx, c, userID); err != nil {
		return nil, errx.InternalError()
	}
	return s.get(ctx, orgID, c.ID)
}

// graphKitConnection is the workspace's linked GraphKit connection, nil when it has none.
func (s *Service) graphKitConnection(ctx context.Context, orgID uuid.UUID) (*models.VendorConnection, *errx.Error) {
	list, err := s.repo.List(ctx, orgID)
	if err != nil {
		return nil, errx.InternalError()
	}
	for i := range list {
		if list[i].Vendor == mailvendor.VendorGraphKit {
			return &list[i], nil
		}
	}
	return nil, nil
}

// unlinkGraphKit ends the link at GraphKit before the connection is forgotten here.
func (s *Service) unlinkGraphKit(ctx context.Context, orgID uuid.UUID) *errx.Error {
	if !s.graphKitAvailable() {
		return nil
	}
	if err := s.gk.API().DeleteMailboxLink(ctx, graphKitExt(orgID), graphKitKey("unlink")); err != nil {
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
	g, gerr := s.grants.BrokeredGrant(ctx, r.OrgID, r.UserID, r.Provider, r.Email)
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

// LinkedGoogleToken mints a token for a Google mailbox of the workspace's linked GraphKit workspace; handled is
// false when the address is not one, so the next broker is asked.
func (s *Service) LinkedGoogleToken(ctx context.Context, orgID uuid.UUID, email string, scopes []string) (*oauth2.Token, bool, error) {
	if !s.graphKitAvailable() {
		return nil, false, nil
	}
	c, xerr := s.graphKitConnection(ctx, orgID)
	if xerr != nil {
		return nil, true, xerr
	}
	if c == nil {
		return nil, false, nil
	}
	ext := graphKitExt(orgID)
	list, err := s.listed(ctx, c, linkedClient{api: s.gk.API(), ext: ext})
	if err != nil {
		return nil, true, err
	}
	email = strings.ToLower(strings.TrimSpace(email))
	for _, m := range list {
		if m.Email != email || m.Provider != mailvendor.ProviderGoogle {
			continue
		}
		if !gmailOnly(scopes) {
			return nil, true, errors.New("a linked GraphKit mailbox grants Gmail access only")
		}
		// GraphKit's default pair (full Gmail and basic settings) covers every Gmail scope Warmbly asks for.
		tok, err := s.gk.API().LinkedMailboxAccessToken(ctx, ext, m.ID, nil, graphKitKey("token"))
		if err != nil {
			return nil, true, err
		}
		return &oauth2.Token{AccessToken: tok.AccessToken, TokenType: "Bearer", Expiry: tok.ExpiresAt}, true, nil
	}
	return nil, false, nil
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
	c, xerr := s.graphKitConnection(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	if c == nil {
		return nil
	}
	s.lists.Delete(c.ID)
	switch ev.Type {
	case graphkit.EventMailboxLinkUpdated:
		var l graphkit.MailboxLink
		if err := json.Unmarshal(ev.Data, &l); err != nil {
			log.Warn().Err(err).Str("event_id", ev.ID).Msg("vendor connection: skipping an unreadable mailbox_link event")
			return nil
		}
		if l.Status != graphkit.MailboxLinkLinked {
			s.forget(c.ID)
			return s.repo.SetStatus(ctx, c.ID, "invalid", "This GraphKit workspace is no longer linked. Link it again to keep its mailboxes up to date.")
		}
		return s.repo.SetStatus(ctx, c.ID, "active", "")
	case graphkit.EventLinkedMailboxUpdated:
		if c.AutoAdd && c.Status == "active" {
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
		if !s.graphKitAvailable() {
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
	if s.cache == nil || s.importer == nil || !s.graphKitAvailable() {
		return
	}
	c, xerr := s.get(ctx, orgID, id)
	if xerr != nil || !c.AutoAdd || c.Status != "active" || c.CreatedBy == nil {
		return
	}
	raw, err := s.listed(ctx, c, linkedClient{api: s.gk.API(), ext: graphKitExt(orgID)})
	if err != nil {
		return
	}
	// Only mailboxes created after the link are new; the ones there at linking were offered in the picker.
	fresh := make(map[string]bool, len(raw))
	for _, m := range raw {
		fresh[m.ID] = m.Created.After(c.CreatedAt)
	}
	boxes, xerr := s.Mailboxes(ctx, orgID, id)
	if xerr != nil {
		return
	}
	var pick []string
	for _, m := range boxes {
		if !fresh[m.ID] || m.Connected || m.Admin || (m.Status != graphkit.MailboxActive && m.Status != graphkit.MailboxProvisioning) {
			continue
		}
		ok, err := s.cache.SetNX(ctx, "graphkit_auto_add:"+orgID.String()+":"+m.ID, "1", autoAddWindow).Result()
		if err != nil || !ok {
			continue
		}
		pick = append(pick, m.ID)
	}
	if len(pick) == 0 {
		return
	}
	imp, _, xerr := s.ImportPicked(ctx, orgID, *c.CreatedBy, id, ImportInput{MailboxIDs: pick, SkipConnected: true,
		Options: models.MailboxImportOptions{OnExisting: "skip"}})
	if xerr != nil {
		log.Warn().Str("org_id", orgID.String()).Str("code", xerr.ResponseCode()).Msg("vendor connection: importing new GraphKit mailboxes failed")
		return
	}
	log.Info().Str("org_id", orgID.String()).Str("import_id", imp.ID.String()).Int("mailboxes", len(pick)).Msg("vendor connection: importing new GraphKit mailboxes")
}

// Sandbox is the simulated GraphKit on a development instance, whose link page the backend stands in for; nil otherwise.
func (s *Service) Sandbox() *graphkit.Fake {
	if !config.DevEnv() || !s.graphKitAvailable() {
		return nil
	}
	f, _ := s.gk.API().(*graphkit.Fake)
	return f
}
