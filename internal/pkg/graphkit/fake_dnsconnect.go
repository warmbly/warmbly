package graphkit

import (
	"context"
	"net/http"
	"strings"
	"time"
)

// In the fake, a domain whose name contains "oncloudflare" has its DNS in Cloudflare, and every
// connected Cloudflare account holds it. An API token starting "bad" is refused, as Cloudflare would.

type fakeDNSConn struct {
	external string
	c        DNSConnection
}

func fakeLookupProvider(domain string) *DNSProvider {
	if !strings.Contains(domain, "oncloudflare") {
		return nil
	}
	cf, help := ConnectionCloudflare, "https://developers.cloudflare.com/dns/manage-dns-records/how-to/create-dns-records/"
	return &DNSProvider{ID: "cloudflare", Name: "Cloudflare", Connect: &cf, HelpURL: &help}
}

func (f *Fake) LookupDomain(_ context.Context, externalID, domain string) (*DomainLookup, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := f.refusedLocked(); err != nil {
		return nil, err
	}
	if f.accounts[externalID] == nil {
		return nil, fakeErr(http.StatusNotFound, CodeAccountNotFound, "no such account")
	}
	name := strings.ToLower(strings.TrimSpace(domain))
	if !fakeDomainRe.MatchString(name) {
		return nil, fakeErr(http.StatusBadRequest, CodeInvalidRequest, "domain is not a domain name")
	}
	out := &DomainLookup{Domain: name, Nameservers: []string{"ns1.registrar.example", "ns2.registrar.example"}, RecommendedMethod: ConnectionNameservers}
	if p := fakeLookupProvider(name); p != nil {
		out.Nameservers = []string{"kim.ns.cloudflare.com", "lou.ns.cloudflare.com"}
		out.DNSProvider, out.RecommendedMethod = p, ConnectionCloudflare
	}
	return out, nil
}

// connLocked is an active DNS connection of the account, or the error GraphKit answers.
func (f *Fake) dnsConnLocked(externalID, id string) (*fakeDNSConn, error) {
	c := f.dnsConns[id]
	if c == nil || c.external != externalID {
		return nil, fakeErr(http.StatusBadRequest, CodeInvalidRequest, "dns_connection_id names no DNS connection of this account")
	}
	if c.c.Status != "active" {
		return nil, fakeErr(http.StatusUnprocessableEntity, CodeInvalidRequest, "Cloudflare no longer accepts this connection; connect it again")
	}
	return c, nil
}

// moveToCloudflareLocked makes d a cloudflare connection: active at once, records written to the customer's zone.
func (f *Fake) moveToCloudflareLocked(d *fakeDomain, connID string, now time.Time) error {
	if !strings.Contains(d.d.Domain, "oncloudflare") {
		return fakeErr(http.StatusUnprocessableEntity, CodeInvalidRequest, "the Cloudflare account has no zone for "+d.d.Domain)
	}
	id := connID
	d.seenAt, d.movesAt = nil, nil
	d.d.Connection, d.d.ConnectionStatus, d.d.Status = ConnectionCloudflare, ConnectionActive, DomainActive
	d.d.ConnectionExpiresAt, d.d.ConnectionCheckedAt, d.d.DNSHost, d.d.DNSConnectionID = nil, &now, DNSHostCustomer, &id
	d.d.Nameservers = []string{"kim.ns.cloudflare.com", "lou.ns.cloudflare.com"}
	d.d.CurrentNameservers = append([]string{}, d.d.Nameservers...)
	d.d.DNSConflicts, d.d.RecordsCheck = []DNSConflict{}, nil
	d.d.DNSProvider = fakeLookupProvider(d.d.Domain)
	keep := []DNSRecord{}
	for _, r := range f.dns[d.d.ID] {
		if r.Purpose != "ownership" {
			keep = append(keep, r)
		}
	}
	f.dns[d.d.ID] = keep
	f.publishManagedLocked(d, now)
	return nil
}

func (f *Fake) ChangeConnection(_ context.Context, domainID, method, dnsConnectionID, key string) (*Domain, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return replay(f, key, "connection:"+domainID, map[string]string{"method": method, "dns_connection_id": dnsConnectionID}, func() (*Domain, error) {
		d, err := f.existingLocked(domainID)
		if err != nil {
			return nil, err
		}
		now := f.now().UTC()
		switch method {
		case ConnectionCloudflare:
			if d.d.Connection != ConnectionManual && (d.d.Connection != ConnectionNameservers || d.d.ConnectionStatus == ConnectionActive) {
				return nil, fakeErr(http.StatusConflict, CodeStateConflict, "this connection cannot move to cloudflare")
			}
			if _, err := f.dnsConnLocked(d.external, dnsConnectionID); err != nil {
				return nil, err
			}
			if err := f.moveToCloudflareLocked(d, dnsConnectionID, now); err != nil {
				return nil, err
			}
			f.emitLocked(EventDomainConnected, d.external, d.d)
		case ConnectionNameservers:
			if d.d.Connection != ConnectionManual {
				return nil, fakeErr(http.StatusConflict, CodeStateConflict, "only a manual connection can move to nameservers")
			}
			d.d.Connection, d.d.Status, d.d.RecordsCheck = ConnectionNameservers, DomainConnecting, nil
			f.startConnectionLocked(d, now)
			f.emitLocked(EventDomainUpdated, d.external, d.d)
		default:
			return nil, fakeErr(http.StatusBadRequest, CodeInvalidRequest, "method is cloudflare or nameservers")
		}
		return cloneJSON(d.d), nil
	})
}

func (f *Fake) ListDNSConnections(_ context.Context, externalID string) ([]DNSConnection, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := f.refusedLocked(); err != nil {
		return nil, err
	}
	if f.accounts[externalID] == nil {
		return nil, fakeErr(http.StatusNotFound, CodeAccountNotFound, "no such account")
	}
	out := []DNSConnection{}
	for _, c := range f.dnsConns {
		if c.external == externalID {
			out = append(out, c.c)
		}
	}
	return out, nil
}

func (f *Fake) CreateDNSConnection(_ context.Context, externalID, apiToken, key string) (*DNSConnection, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return replay(f, key, "dns-connection:"+externalID, map[string]string{"api_token": apiToken}, func() (*DNSConnection, error) {
		if f.accounts[externalID] == nil {
			return nil, fakeErr(http.StatusNotFound, CodeAccountNotFound, "no such account")
		}
		token := strings.TrimSpace(apiToken)
		if len(token) < 20 || strings.HasPrefix(token, "bad") {
			return nil, fakeErr(http.StatusUnprocessableEntity, CodeInvalidRequest, "Cloudflare refused the token")
		}
		now := f.now().UTC()
		c := &fakeDNSConn{external: externalID, c: DNSConnection{ID: f.id("dnsc"), Provider: "cloudflare", Kind: "api_token",
			AccountName: "Sandbox Cloudflare account", Status: "active", LastVerifiedAt: &now, CreatedAt: now}}
		f.dnsConns[c.c.ID] = c
		out := c.c
		return &out, nil
	})
}

// StartDNSOAuth is unavailable in the fake, as in a GraphKit environment without a Cloudflare OAuth app.
func (f *Fake) StartDNSOAuth(_ context.Context, externalID, _, _ string) (*OAuthStart, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := f.refusedLocked(); err != nil {
		return nil, err
	}
	if f.accounts[externalID] == nil {
		return nil, fakeErr(http.StatusNotFound, CodeAccountNotFound, "no such account")
	}
	return nil, fakeErr(http.StatusConflict, CodeStateConflict, "Cloudflare sign-in is not available; use an API token")
}

func (f *Fake) DeleteDNSConnection(_ context.Context, externalID, connectionID, key string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	_, err := replay(f, key, "dns-connection-delete:"+connectionID, nil, func() (*struct{}, error) {
		c := f.dnsConns[connectionID]
		if c == nil || c.external != externalID {
			return nil, fakeErr(http.StatusNotFound, CodeNotFound, "no such DNS connection")
		}
		var using []string
		for _, d := range f.domains {
			if d.d.DNSConnectionID != nil && *d.d.DNSConnectionID == connectionID && d.d.Status != DomainRemoved {
				using = append(using, d.d.Domain)
			}
		}
		if len(using) > 0 {
			return nil, fakeErrDetails(http.StatusConflict, CodeStateConflict, "domains are connected through this account", map[string]any{"domains": using})
		}
		delete(f.dnsConns, connectionID)
		return &struct{}{}, nil
	})
	return err
}
