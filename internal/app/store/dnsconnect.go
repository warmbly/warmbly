package store

import (
	"context"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
)

// Existing domains whose DNS the customer hosts: which provider serves it, and the customer's own
// Cloudflare account, where GraphKit writes every record so nothing is added by hand.

const (
	CodeCloudflareTokenInvalid      = "cloudflare_token_invalid"
	CodeCloudflareZoneMissing       = "cloudflare_zone_missing"
	CodeCloudflareSignInUnavailable = "cloudflare_sign_in_unavailable"
	CodeCloudflareInUse             = "cloudflare_in_use"
	CodeConnectionUnchangeable      = "connection_unchangeable"
	// CodeCloudflareConnectRequired refuses adding by hand the records of a domain whose DNS is in
	// Cloudflare: the workspace connects its Cloudflare account and Warmbly writes them there.
	CodeCloudflareConnectRequired = "cloudflare_connect_required"
	// CodeConnectMethodUnavailable refuses records added by hand for any other domain: the
	// workspace changes the nameservers or connects the Cloudflare account that holds the DNS. Its
	// own code, so a client never reads it as a malformed domain.
	CodeConnectMethodUnavailable = "connect_method_unavailable"
)

// DNSProvider is who serves a domain's DNS. Connect is "cloudflare" when Warmbly can write the
// records there itself; HelpURL is the provider's guide to adding a record.
type DNSProvider struct {
	ID      string  `json:"id"`
	Name    string  `json:"name"`
	Connect *string `json:"connect"`
	HelpURL *string `json:"help_url"`
}

// RecordsCheck is the last public-DNS check of the records added by hand: ok, or how many are missing.
type RecordsCheck struct {
	Status    string     `json:"status"`
	Missing   int        `json:"missing"`
	CheckedAt *time.Time `json:"checked_at"`
}

// DomainLookup is a domain's DNS host before connecting it. ExistingID is set when the workspace has it already.
type DomainLookup struct {
	Domain            string       `json:"domain"`
	Nameservers       []string     `json:"nameservers"`
	DNSProvider       *DNSProvider `json:"dns_provider"`
	RecommendedMethod string       `json:"recommended_method"`
	ExistingID        *uuid.UUID   `json:"existing_id"`
}

// CloudflareAccount is a Cloudflare account the workspace connected; its token never leaves GraphKit.
type CloudflareAccount struct {
	ID          uuid.UUID `json:"id"`
	Kind        string    `json:"kind"`
	AccountName string    `json:"account_name"`
	Status      string    `json:"status"`
	CreatedAt   time.Time `json:"created_at"`
}

// ChangeConnectionRequest moves a connected domain to cloudflare (with CloudflareAccountID) or nameservers.
type ChangeConnectionRequest struct {
	Method              string     `json:"method"`
	CloudflareAccountID *uuid.UUID `json:"cloudflare_account_id"`
}

// CloudflareSignIn is where to send the browser to grant a Cloudflare account.
type CloudflareSignIn struct {
	AuthorizeURL string `json:"authorize_url"`
}

func providerView(p *graphkit.DNSProvider) *DNSProvider {
	if p == nil {
		return nil
	}
	return &DNSProvider{ID: p.ID, Name: p.Name, Connect: p.Connect, HelpURL: p.HelpURL}
}

func recordsCheckView(c *graphkit.RecordsCheck) *RecordsCheck {
	if c == nil {
		return nil
	}
	return &RecordsCheck{Status: c.Status, Missing: c.Missing, CheckedAt: c.CheckedAt}
}

// cloudflareAccountID is a GraphKit DNS connection's Warmbly id: stable and scoped to the workspace.
func cloudflareAccountID(orgID uuid.UUID, graphkitID string) uuid.UUID {
	return uuid.NewSHA1(orgID, []byte("dns-connection:"+graphkitID))
}

func cloudflareAccountView(orgID uuid.UUID, c graphkit.DNSConnection) CloudflareAccount {
	return CloudflareAccount{ID: cloudflareAccountID(orgID, c.ID), Kind: c.Kind, AccountName: c.AccountName, Status: c.Status, CreatedAt: c.CreatedAt}
}

func cleanDomainName(raw string) (string, error) {
	name := strings.ToLower(strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(raw), ".")))
	name = strings.TrimPrefix(name, "www.")
	if !domainRe.MatchString(name) {
		return "", itemsErr("Enter a domain name, like acme.com.")
	}
	return name, nil
}

// LookupDomain names the DNS host of a domain the workspace is about to connect, and how to connect it.
func (s *Service) LookupDomain(ctx context.Context, orgID uuid.UUID, raw string) (*DomainLookup, error) {
	if err := s.requireBuyer(ctx, orgID); err != nil {
		return nil, err
	}
	name, err := cleanDomainName(raw)
	if err != nil {
		return nil, err
	}
	if err := s.ensureAccount(ctx, orgID); err != nil {
		return nil, err
	}
	g, gerr := s.api().LookupDomain(ctx, externalID(orgID), name)
	if gerr != nil {
		if graphkit.CodeOf(gerr) == graphkit.CodeInvalidRequest {
			return nil, itemsErr("Enter the domain itself, like acme.com, not a subdomain.")
		}
		return nil, s.upstream(ctx, "domain.lookup", gerr)
	}
	out := &DomainLookup{Domain: g.Domain, Nameservers: nonNil(g.Nameservers), DNSProvider: providerView(g.DNSProvider), RecommendedMethod: g.RecommendedMethod}
	if row, err := s.Repo.GetDomainByName(ctx, orgID, name); err == nil && row != nil {
		id := row.ID
		out.ExistingID = &id
	}
	return out, nil
}

// graphkitDNSConnection resolves a workspace's Cloudflare account id to GraphKit's.
func (s *Service) graphkitDNSConnection(ctx context.Context, orgID, id uuid.UUID) (string, error) {
	list, gerr := s.api().ListDNSConnections(ctx, externalID(orgID))
	if gerr != nil {
		return "", s.upstream(ctx, "dns_connection.list", gerr)
	}
	for _, c := range list {
		if cloudflareAccountID(orgID, c.ID) == id {
			return c.ID, nil
		}
	}
	return "", errx.NewWithIdentifier(errx.BadRequest, CodeCloudflareZoneMissing, "That Cloudflare account is no longer connected. Connect it again.")
}

// ChangeConnection moves a connected domain to the workspace's Cloudflare account, or to nameservers.
func (s *Service) ChangeConnection(ctx context.Context, orgID, id uuid.UUID, in ChangeConnectionRequest) (*Domain, error) {
	d, err := s.connectedDomain(ctx, orgID, id)
	if err != nil {
		return nil, err
	}
	gid := ""
	switch in.Method {
	case graphkit.ConnectionCloudflare:
		if in.CloudflareAccountID == nil {
			return nil, itemsErr("Pick the Cloudflare account that holds this domain.")
		}
		if gid, err = s.graphkitDNSConnection(ctx, orgID, *in.CloudflareAccountID); err != nil {
			return nil, err
		}
	case graphkit.ConnectionNameservers:
	default:
		return nil, itemsErr("Switch to Cloudflare or to nameservers.")
	}
	g, gerr := s.api().ChangeConnection(ctx, d.GraphKitDomainID, in.Method, gid, opKey("connection.change", d.ID))
	if gerr != nil {
		return nil, s.cloudflareErr(ctx, "domain.connection", d.Name, gerr)
	}
	row, err := s.upsertDomain(ctx, orgID, nil, g)
	if err != nil {
		return nil, err
	}
	if row == nil {
		return nil, unavailable()
	}
	return s.withDNS(ctx, row), nil
}

// ListCloudflareAccounts is the Cloudflare accounts the workspace connected.
func (s *Service) ListCloudflareAccounts(ctx context.Context, orgID uuid.UUID) ([]CloudflareAccount, error) {
	if err := s.requireManager(ctx, orgID); err != nil {
		return nil, err
	}
	if err := s.ensureAccount(ctx, orgID); err != nil {
		return nil, err
	}
	list, gerr := s.api().ListDNSConnections(ctx, externalID(orgID))
	if gerr != nil {
		return nil, s.upstream(ctx, "dns_connection.list", gerr)
	}
	out := make([]CloudflareAccount, 0, len(list))
	for _, c := range list {
		if c.Provider == "" || c.Provider == "cloudflare" {
			out = append(out, cloudflareAccountView(orgID, c))
		}
	}
	return out, nil
}

// ConnectCloudflareToken connects a Cloudflare account by a scoped API token.
func (s *Service) ConnectCloudflareToken(ctx context.Context, orgID uuid.UUID, token string) (*CloudflareAccount, error) {
	if err := s.requireManager(ctx, orgID); err != nil {
		return nil, err
	}
	token = strings.TrimSpace(token)
	if token == "" || len(token) > 512 {
		return nil, errx.NewWithIdentifier(errx.BadRequest, CodeCloudflareTokenInvalid, "Paste the API token Cloudflare showed you.")
	}
	if err := s.ensureAccount(ctx, orgID); err != nil {
		return nil, err
	}
	c, gerr := s.api().CreateDNSConnection(ctx, externalID(orgID), token, opKey("dns_connection", orgID))
	if gerr != nil {
		return nil, s.cloudflareErr(ctx, "dns_connection.create", "", gerr)
	}
	v := cloudflareAccountView(orgID, *c)
	return &v, nil
}

// StartCloudflareSignIn returns Cloudflare's consent page; the browser comes back to returnTo, a dashboard path.
func (s *Service) StartCloudflareSignIn(ctx context.Context, orgID uuid.UUID, returnTo string) (*CloudflareSignIn, error) {
	if err := s.requireManager(ctx, orgID); err != nil {
		return nil, err
	}
	if !strings.HasPrefix(returnTo, "/app/") || strings.HasPrefix(returnTo, "//") || strings.ContainsAny(returnTo, "\\\r\n") {
		returnTo = "/app/emails/domains?tab=purchased"
	}
	if err := s.ensureAccount(ctx, orgID); err != nil {
		return nil, err
	}
	o, gerr := s.api().StartDNSOAuth(ctx, externalID(orgID), config.AppBaseURL()+returnTo, opKey("dns_connection.oauth", orgID))
	if gerr != nil {
		return nil, s.cloudflareErr(ctx, "dns_connection.oauth", "", gerr)
	}
	return &CloudflareSignIn{AuthorizeURL: o.AuthorizeURL}, nil
}

// DisconnectCloudflare removes a Cloudflare account no domain is connected through.
func (s *Service) DisconnectCloudflare(ctx context.Context, orgID, id uuid.UUID) error {
	if !s.Enabled() {
		return errDisabled
	}
	gid, err := s.graphkitDNSConnection(ctx, orgID, id)
	if err != nil {
		return err
	}
	if gerr := s.api().DeleteDNSConnection(ctx, externalID(orgID), gid, opKey("dns_connection.delete", id)); gerr != nil && graphkit.CodeOf(gerr) != graphkit.CodeNotFound {
		return s.cloudflareErr(ctx, "dns_connection.delete", "", gerr)
	}
	return nil
}

// cloudflareErr words GraphKit's refusals of a Cloudflare connection; the rest go through upstream.
func (s *Service) cloudflareErr(ctx context.Context, op, domain string, err error) error {
	ge, ok := graphkit.AsError(err)
	if !ok {
		return s.upstream(ctx, op, err)
	}
	id := func(code errx.Code, ident, msg string) *errx.Error { return errx.NewWithIdentifier(code, ident, msg) }
	switch {
	case op == "dns_connection.create" && ge.Code == graphkit.CodeInvalidRequest:
		logUpstream(op, err)
		return id(errx.Unprocessable, CodeCloudflareTokenInvalid,
			"Cloudflare didn't accept this token. Create one from the \"Edit zone DNS\" template with Zone: Read and DNS: Edit, then paste it again.")
	case op == "dns_connection.oauth" && ge.Code == graphkit.CodeStateConflict:
		logUpstream(op, err)
		return id(errx.Conflict, CodeCloudflareSignInUnavailable, "Signing in with Cloudflare isn't available right now. Connect with an API token instead.")
	case op == "dns_connection.delete" && ge.Code == graphkit.CodeStateConflict:
		logUpstream(op, err)
		return id(errx.Conflict, CodeCloudflareInUse, "A domain is still connected through this Cloudflare account. Remove that domain first.")
	case op == "domain.connection" && ge.Code == graphkit.CodeStateConflict:
		logUpstream(op, err)
		return id(errx.Conflict, CodeConnectionUnchangeable, "This domain can't switch that way now. Refresh and try again.")
	case (op == "domain.connection" || op == "domain.connect") && ge.Code == graphkit.CodeDomainNotReady:
		logUpstream(op, err)
		return id(errx.Conflict, CodeDomainNotReady, domainOr(domain)+" isn't active in that Cloudflare account yet. Finish adding it in Cloudflare, then try again.")
	case (op == "domain.connection" || op == "domain.connect") && ge.Code == graphkit.CodeInvalidRequest && ge.Status == http.StatusUnprocessableEntity:
		logUpstream(op, err)
		return id(errx.Unprocessable, CodeCloudflareZoneMissing,
			"That Cloudflare account doesn't hold "+domainOr(domain)+", or its token can't edit it. Check the token covers this zone.")
	}
	return s.upstream(ctx, op, err)
}

func domainOr(name string) string {
	if name == "" {
		return "this domain"
	}
	return name
}
