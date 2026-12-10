package mailvendor

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Zapmail: https://docs.zapmail.ai/llms.txt
// Calls are scoped by workspace and by service provider, so the client reads every workspace for both providers.
type zapmail struct {
	t          *transport
	workspaces workspaceCache
	cache      credCache
	domains    domainProvider
	// domainIDs remembers a workspace's domain ids by name, for the OAuth calls that take them.
	domainIDs domainProvider
}

// zapmailProviders are the service providers Zapmail lists separately.
var zapmailProviders = []string{"GOOGLE", "MICROSOFT"}

const (
	zapmailPageSize = 100
	// zapmailPerSecond is the documented general limit.
	zapmailPerSecond = 5
)

func newZapmail(vals map[string]string, o options) *zapmail {
	key := vals[FieldAPIKey]
	auth := func(h http.Header) { h.Set("x-auth-zapmail", key) }
	return &zapmail{t: newTransport(VendorZapmail, "https://api.zapmail.ai/api", o, auth, zapmailPerSecond)}
}

func (c *zapmail) Vendor() string { return VendorZapmail }

// zapmailEnvelope is Zapmail's wrapper; it can carry an error status inside an HTTP 200.
type zapmailEnvelope struct {
	Status int `json:"status"`
}

func (e zapmailEnvelope) err() error {
	if e.Status == 0 || (e.Status >= 200 && e.Status <= 299) {
		return nil
	}
	return statusErr(VendorZapmail, e.Status)
}

func (c *zapmail) header(ws, provider string) http.Header {
	h := http.Header{}
	if ws != "" {
		h.Set("x-workspace-key", ws)
	}
	if provider != "" {
		h.Set("x-service-provider", provider)
	}
	return h
}

// zapmailWorkspace is one workspace in GET /v2/workspaces.
type zapmailWorkspace struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

// listWorkspaces pages through GET /v2/workspaces. Each page returns the key's current workspace apart,
// left out of workspaces (https://docs.zapmail.ai/list-workspaces-33940339e0.md), so it is added once.
func (c *zapmail) listWorkspaces(ctx context.Context) ([]workspace, error) {
	var out []workspace
	seen := make(map[string]bool)
	add := func(w *zapmailWorkspace) {
		if w != nil && w.ID != "" && !seen[w.ID] {
			seen[w.ID] = true
			out = append(out, workspace{ID: w.ID, Name: w.Name})
		}
	}
	for page := 1; page <= maxPages; page++ {
		var res struct {
			zapmailEnvelope
			Data struct {
				NextPage         int                `json:"nextPage"`
				TotalPages       int                `json:"totalPages"`
				CurrentWorkspace *zapmailWorkspace  `json:"currentWorkspace"`
				Workspaces       []zapmailWorkspace `json:"workspaces"`
			} `json:"data"`
		}
		q := url.Values{"page": {strconv.Itoa(page)}, "limit": {strconv.Itoa(zapmailPageSize)}}
		if err := c.t.do(ctx, call{method: http.MethodGet, path: "/v2/workspaces", query: q}, &res); err != nil {
			return nil, err
		}
		if err := res.err(); err != nil {
			return nil, err
		}
		add(res.Data.CurrentWorkspace)
		for i := range res.Data.Workspaces {
			add(&res.Data.Workspaces[i])
		}
		more := res.Data.TotalPages > page || (res.Data.TotalPages == 0 && res.Data.NextPage > page)
		if len(res.Data.Workspaces) == 0 || !more {
			break
		}
	}
	return out, nil
}

// all is every workspace the key reaches; with none listed, calls go to the key's primary workspace.
func (c *zapmail) all(ctx context.Context) ([]workspace, error) {
	wss, err := c.workspaces.get(ctx, c.listWorkspaces)
	if err != nil {
		return nil, err
	}
	if len(wss) == 0 {
		return []workspace{{}}, nil
	}
	return wss, nil
}

// Verify reads the workspace list, which checks the key.
func (c *zapmail) Verify(ctx context.Context) error {
	_, err := c.listWorkspaces(ctx)
	return err
}

type zapmailMailbox struct {
	ID          string  `json:"id"`
	Username    string  `json:"username"`
	Email       string  `json:"email"`
	FirstName   string  `json:"firstName"`
	LastName    string  `json:"lastName"`
	Password    string  `json:"password"`
	AppPassword *string `json:"appPassword"`
	Status      string  `json:"status"`
	Domain      string  `json:"domain"`
	// ProfilePicture is null until one is set on the mailbox.
	ProfilePicture *string `json:"profilePicture"`
}

func (m zapmailMailbox) credentials() Credentials {
	cr := Credentials{Password: m.Password}
	if m.AppPassword != nil {
		cr.AppPassword = *m.AppPassword
	}
	return cr
}

func (m zapmailMailbox) email() string {
	if m.Email != "" {
		return m.Email
	}
	if m.Username != "" && m.Domain != "" {
		return m.Username + "@" + m.Domain
	}
	return ""
}

// List pages through every workspace's mailboxes, once per service provider; ids carry their workspace.
func (c *zapmail) List(ctx context.Context) ([]Mailbox, error) {
	wss, err := c.all(ctx)
	if err != nil {
		return nil, err
	}
	var out []Mailbox
	seen := make(map[string]bool)
	err = eachWorkspace(wss, func(ws workspace) error {
		for _, provider := range zapmailProviders {
			for page := 1; page <= maxPages; page++ {
				var res struct {
					zapmailEnvelope
					Data struct {
						CurrentPage int `json:"currentPage"`
						NextPage    int `json:"nextPage"`
						TotalPages  int `json:"totalPages"`
						Domains     []struct {
							Domain    string           `json:"domain"`
							Mailboxes []zapmailMailbox `json:"mailboxes"`
						} `json:"domains"`
					} `json:"data"`
				}
				q := url.Values{"page": {strconv.Itoa(page)}, "limit": {strconv.Itoa(zapmailPageSize)}}
				if err := c.t.do(ctx, call{method: http.MethodGet, path: "/v2/mailboxes/list", query: q, header: c.header(ws.ID, provider)}, &res); err != nil {
					return err
				}
				if err := res.err(); err != nil {
					return err
				}
				for _, d := range res.Data.Domains {
					for _, m := range d.Mailboxes {
						id := scoped(ws.ID, m.ID)
						if m.ID == "" || seen[id] {
							continue
						}
						seen[id] = true
						c.cache.put(id, m.credentials())
						out = append(out, Mailbox{
							ID:        id,
							Email:     m.email(),
							FirstName: m.FirstName,
							LastName:  m.LastName,
							Domain:    firstNonEmpty(m.Domain, d.Domain),
							Provider:  normalizeProvider(provider),
							Picture:   deref(m.ProfilePicture),
							Status:    m.Status,
							Workspace: ws.Name,
						})
						if len(out) >= MaxMailboxes {
							return errStop
						}
					}
				}
				more := res.Data.TotalPages > page || (res.Data.TotalPages == 0 && res.Data.NextPage > page)
				if len(res.Data.Domains) == 0 || !more {
					break
				}
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// Credentials comes from List's cache, else from the mailbox detail endpoint in the mailbox's workspace.
func (c *zapmail) Credentials(ctx context.Context, m Mailbox) (Credentials, error) {
	if cr, ok := c.cache.get(m.ID); ok {
		return cr, nil
	}
	ws, id := unscoped(m.ID)
	if id == "" {
		return Credentials{}, vendorErr(VendorZapmail, 0, "mailbox id is required", ErrNotFound)
	}
	provider := ""
	switch m.Provider {
	case ProviderGoogle:
		provider = "GOOGLE"
	case ProviderMicrosoft:
		provider = "MICROSOFT"
	}
	if ws != "" {
		return c.detail(ctx, ws, provider, id)
	}
	wss, err := c.all(ctx)
	if err != nil {
		return Credentials{}, err
	}
	return findCredentials(VendorZapmail, wss, func(w workspace) (Credentials, error) {
		return c.detail(ctx, w.ID, provider, id)
	})
}

func (c *zapmail) detail(ctx context.Context, ws, provider, id string) (Credentials, error) {
	var res struct {
		zapmailEnvelope
		Data struct {
			Mailbox *zapmailMailbox `json:"mailbox"`
		} `json:"data"`
	}
	q := url.Values{"id": {id}}
	if err := c.t.do(ctx, call{method: http.MethodGet, path: "/v2/mailboxes", query: q, header: c.header(ws, provider)}, &res); err != nil {
		return Credentials{}, err
	}
	if err := res.err(); err != nil {
		return Credentials{}, err
	}
	if res.Data.Mailbox == nil {
		return Credentials{}, vendorErr(VendorZapmail, http.StatusOK, "not found", ErrNotFound)
	}
	return res.Data.Mailbox.credentials(), nil
}

// domainProvider remembers which service provider listed a domain, for the header its later calls send.
type domainProvider struct {
	mu sync.Mutex
	m  map[string]string
}

func (p *domainProvider) put(id, provider string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.m == nil {
		p.m = make(map[string]string)
	}
	p.m[id] = provider
}

func (p *domainProvider) get(id string) string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.m[id]
}

func (c *zapmail) DomainCapabilities() DomainCapabilities {
	return DomainCapabilities{Forwarding: true, ForwardingRemove: true, DNS: true, DNSTypes: allDNSTypes()}
}

// Domains pages through GET /v2/domains in every workspace, once per service provider; ids carry their workspace.
func (c *zapmail) Domains(ctx context.Context) ([]Domain, error) {
	wss, err := c.all(ctx)
	if err != nil {
		return nil, err
	}
	var out []Domain
	seen := make(map[string]bool)
	err = eachWorkspace(wss, func(ws workspace) error {
		for _, provider := range zapmailProviders {
			for page := 1; page <= maxPages; page++ {
				var res struct {
					zapmailEnvelope
					Data struct {
						NextPage   int `json:"nextPage"`
						TotalPages int `json:"totalPages"`
						Domains    []struct {
							ID        string  `json:"id"`
							Domain    string  `json:"domain"`
							ForwardTo *string `json:"forwardTo"`
						} `json:"domains"`
					} `json:"data"`
				}
				q := url.Values{"page": {strconv.Itoa(page)}, "limit": {strconv.Itoa(zapmailPageSize)}}
				if err := c.t.do(ctx, call{method: http.MethodGet, path: "/v2/domains", query: q, header: c.header(ws.ID, provider)}, &res); err != nil {
					return err
				}
				if err := res.err(); err != nil {
					return err
				}
				for _, d := range res.Data.Domains {
					id := scoped(ws.ID, d.ID)
					if d.ID == "" || seen[id] {
						continue
					}
					seen[id] = true
					c.domains.put(id, provider)
					dom := Domain{ID: id, Name: d.Domain}
					if d.ForwardTo != nil {
						dom.Forwarding = *d.ForwardTo
					}
					out = append(out, dom)
					if len(out) >= MaxDomains {
						return errStop
					}
				}
				more := res.Data.TotalPages > page || (res.Data.TotalPages == 0 && res.Data.NextPage > page)
				if len(res.Data.Domains) == 0 || !more {
					break
				}
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// zapmailDomain is a listed domain's workspace, vendor id and the headers its calls send.
func (c *zapmail) zapmailDomain(d Domain) (id string, h http.Header, err error) {
	ws, id := unscoped(d.ID)
	if id == "" {
		return "", nil, invalid(VendorZapmail, "domain id is required")
	}
	h = c.header(ws, c.domains.get(d.ID))
	// The remove-forwarding page names the workspace header x-workspace-id, so both are sent.
	if ws != "" {
		h.Set("x-workspace-id", ws)
	}
	return id, h, nil
}

// SetForwarding calls POST /v2/domains/forwarding, or POST /v2/domains/remove-forwarding for an empty target.
func (c *zapmail) SetForwarding(ctx context.Context, d Domain, target string) error {
	target, err := forwardingTarget(VendorZapmail, target, c.DomainCapabilities())
	if err != nil {
		return err
	}
	id, h, err := c.zapmailDomain(d)
	if err != nil {
		return err
	}
	var cl call
	if target == "" {
		cl = call{method: http.MethodPost, path: "/v2/domains/remove-forwarding", body: map[string]any{"domainId": id}, header: h}
	} else {
		// contains and tagIds are filters that widen the target set, so they are left out: only this domain changes.
		cl = call{method: http.MethodPost, path: "/v2/domains/forwarding", body: map[string]any{"domainIds": []string{id}, "forwardTo": target}, header: h}
	}
	var res zapmailEnvelope
	if err := c.t.do(ctx, cl, &res); err != nil {
		return err
	}
	return res.err()
}

// UpsertDNSRecord reads GET /v2/dns/, then writes through POST, PUT or DELETE /v2/dns. Zapmail takes no TTL.
func (c *zapmail) UpsertDNSRecord(ctx context.Context, d Domain, r DNSRecord) error {
	r, domain, err := prepareRecord(VendorZapmail, d, r, c.DomainCapabilities())
	if err != nil {
		return err
	}
	id, h, err := c.zapmailDomain(d)
	if err != nil {
		return err
	}
	var list struct {
		zapmailEnvelope
		Data struct {
			Records []struct {
				ID         string `json:"id"`
				RecordType string `json:"recordType"`
				Value      string `json:"value"`
				Host       string `json:"host"`
			} `json:"records"`
		} `json:"data"`
	}
	if err := c.t.do(ctx, call{method: http.MethodGet, path: "/v2/dns/", query: url.Values{"id": {id}}, header: h}, &list); err != nil {
		return err
	}
	if err := list.err(); err != nil {
		return err
	}
	existing := make([]existingRecord, len(list.Data.Records))
	for i, e := range list.Data.Records {
		existing[i] = existingRecord{ID: e.ID, Type: e.RecordType, Name: absoluteHost(e.Host, domain), Value: e.Value}
	}
	p := planUpsert(existing, r)
	if p.noop {
		return nil
	}
	if err := needIDs(VendorZapmail, existing, p); err != nil {
		return err
	}
	host := relativeHost(r.Name, domain)
	var cl call
	if p.update >= 0 {
		// The documented body also names a zoneId, which no documented response carries; it is left out.
		cl = call{method: http.MethodPut, path: "/v2/dns", header: h, body: map[string]any{
			"assignedDomainId": id, "dnsRecordId": existing[p.update].ID,
			"host": host, "value": r.Value, "recordType": r.Type,
		}}
	} else {
		cl = call{method: http.MethodPost, path: "/v2/dns", header: h, body: map[string]any{
			"assignedDomainId": id,
			"records":          []map[string]string{{"host": host, "value": r.Value, "recordType": r.Type}},
		}}
	}
	var res zapmailEnvelope
	if err := c.t.do(ctx, cl, &res); err != nil {
		return err
	}
	if err := res.err(); err != nil {
		return err
	}
	for _, idx := range p.remove {
		q := url.Values{"id": {existing[idx].ID}, "assignedDomainId": {id}}
		res = zapmailEnvelope{}
		if err := c.t.do(ctx, call{method: http.MethodDelete, path: "/v2/dns", query: q, header: h}, &res); err != nil {
			return err
		}
		if err := res.err(); err != nil {
			return err
		}
	}
	return nil
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

// zapmailConsentBudget is custom-oauth's documented per-mailbox limit.
const (
	zapmailConsentBudget = 3
	zapmailConsentWindow = 7 * 24 * time.Hour
)

// domainID resolves a Google domain's Zapmail id in a workspace through GET /v2/domains?contains=.
func (c *zapmail) domainID(ctx context.Context, ws, name string) (string, error) {
	name = strings.ToLower(strings.TrimSpace(name))
	if name == "" {
		return "", invalid(VendorZapmail, "domain is required")
	}
	if id := c.domainIDs.get(ws + scopeSep + name); id != "" {
		return id, nil
	}
	for page := 1; page <= maxPages; page++ {
		var res struct {
			zapmailEnvelope
			Data struct {
				NextPage   int `json:"nextPage"`
				TotalPages int `json:"totalPages"`
				Domains    []struct {
					ID     string `json:"id"`
					Domain string `json:"domain"`
				} `json:"domains"`
			} `json:"data"`
		}
		q := url.Values{"contains": {name}, "page": {strconv.Itoa(page)}, "limit": {strconv.Itoa(zapmailPageSize)}}
		if err := c.t.do(ctx, call{method: http.MethodGet, path: "/v2/domains", query: q, header: c.header(ws, "GOOGLE")}, &res); err != nil {
			return "", err
		}
		if err := res.err(); err != nil {
			return "", err
		}
		for _, d := range res.Data.Domains {
			if d.ID != "" && strings.EqualFold(d.Domain, name) {
				c.domainIDs.put(ws+scopeSep+name, d.ID)
				return d.ID, nil
			}
		}
		more := res.Data.TotalPages > page || (res.Data.TotalPages == 0 && res.Data.NextPage > page)
		if len(res.Data.Domains) == 0 || !more {
			break
		}
	}
	return "", vendorErr(VendorZapmail, http.StatusOK, "domain not found", ErrNotFound)
}

// TrustApp calls POST /v2/domains/add-client-id, which Zapmail queues with no status to read.
func (c *zapmail) TrustApp(ctx context.Context, a AppTrust) (string, error) {
	ws, _ := unscoped(a.Mailbox.ID)
	if a.Domain == "" || a.ClientID == "" || a.AppName == "" {
		return "", invalid(VendorZapmail, "domain, client id and app name are required")
	}
	id, err := c.domainID(ctx, ws, a.Domain)
	if err != nil {
		return "", err
	}
	var res zapmailEnvelope
	body := map[string]any{"domainIds": []string{id}, "clientId": a.ClientID, "app": a.AppName}
	if err := c.t.do(ctx, call{method: http.MethodPost, path: "/v2/domains/add-client-id", body: body, header: c.header(ws, "GOOGLE")}, &res); err != nil {
		return "", err
	}
	if err := res.err(); err != nil {
		return "", err
	}
	return scoped(ws, id), nil
}

// TrustStatus is complete once accepted: Zapmail publishes no status, and custom-oauth adds a missing client itself.
func (c *zapmail) TrustStatus(_ context.Context, requestID string) (AuthorizationStatus, error) {
	if _, id := unscoped(requestID); id == "" {
		return AuthorizationStatus{}, invalid(VendorZapmail, "request id is required")
	}
	return AuthorizationStatus{State: AuthorizationCompleted}, nil
}

// RequestConsent calls POST /v2/mailboxes/custom-oauth for one mailbox; its export id is the request.
func (c *zapmail) RequestConsent(ctx context.Context, r ConsentRequest) (string, error) {
	ws, mailboxID := unscoped(r.Mailbox.ID)
	if mailboxID == "" || r.URL == "" || r.ClientID == "" || r.AppName == "" {
		return "", invalid(VendorZapmail, "mailbox, consent url, client id and app name are required")
	}
	domain := r.Mailbox.Domain
	if at := strings.LastIndex(r.Mailbox.Email, "@"); domain == "" && at > 0 {
		domain = r.Mailbox.Email[at+1:]
	}
	domainID, err := c.domainID(ctx, ws, domain)
	if err != nil {
		return "", err
	}
	body := map[string]any{"google": map[string]any{
		"appName":            r.AppName,
		"clientId":           r.ClientID,
		"mailboxesPerDomain": map[string]any{domainID: []map[string]string{{"mailboxId": mailboxID, "oauthLink": r.URL}}},
	}}
	var res struct {
		zapmailEnvelope
		Data struct {
			ExportID json.Number `json:"exportId"`
		} `json:"data"`
	}
	if err := c.t.do(ctx, call{method: http.MethodPost, path: "/v2/mailboxes/custom-oauth", body: body, header: c.header(ws, "GOOGLE"), once: true}, &res); err != nil {
		return "", err
	}
	if err := res.err(); err != nil {
		return "", err
	}
	if res.Data.ExportID == "" {
		return "", vendorErr(VendorZapmail, http.StatusOK, "no export id", nil)
	}
	return scoped(ws, res.Data.ExportID.String()), nil
}

// ConsentStatus reads GET /v2/exports/status for the export a RequestConsent opened.
func (c *zapmail) ConsentStatus(ctx context.Context, requestID string) (AuthorizationStatus, error) {
	ws, id := unscoped(requestID)
	if id == "" {
		return AuthorizationStatus{}, invalid(VendorZapmail, "request id is required")
	}
	var res struct {
		zapmailEnvelope
		Data struct {
			Status        string `json:"status"`
			FailureReason any    `json:"failure_reason"`
		} `json:"data"`
	}
	if err := c.t.do(ctx, call{method: http.MethodGet, path: "/v2/exports/status", query: url.Values{"exportId": {id}}, header: c.header(ws, "")}, &res); err != nil {
		return AuthorizationStatus{}, err
	}
	if err := res.err(); err != nil {
		return AuthorizationStatus{}, err
	}
	reason, _ := res.Data.FailureReason.(string)
	switch st := strings.ToLower(strings.TrimSpace(res.Data.Status)); st {
	case "completed", "complete", "success", "succeeded", "done":
		return AuthorizationStatus{State: AuthorizationCompleted}, nil
	case "failed", "failure", "error", "errored", "cancelled", "canceled":
		return AuthorizationStatus{State: AuthorizationFailed, Reason: reason}, nil
	default:
		return AuthorizationStatus{State: AuthorizationPending, Stage: st}, nil
	}
}

// ConsentBudget is custom-oauth's documented three requests per mailbox in seven days.
func (c *zapmail) ConsentBudget() (int, time.Duration) {
	return zapmailConsentBudget, zapmailConsentWindow
}
