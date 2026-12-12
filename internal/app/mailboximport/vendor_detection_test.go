package mailboximport

import (
	"context"
	"errors"
	"net"
	"net/http"
	"sync/atomic"
	"testing"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhost"
	"github.com/warmbly/warmbly/internal/pkg/mailvendor"
	"github.com/warmbly/warmbly/internal/repository"
)

// downResolver is DNS that times out, as a resolver does while its upstream is unreachable.
type downResolver struct{ calls *atomic.Int32 }

func (r downResolver) LookupMX(_ context.Context, name string) ([]*net.MX, error) {
	r.calls.Add(1)
	return nil, &net.DNSError{Err: "i/o timeout", Name: name, IsTimeout: true}
}

func (r downResolver) LookupSRV(_ context.Context, _, _, name string) (string, []*net.SRV, error) {
	r.calls.Add(1)
	return "", nil, &net.DNSError{Err: "i/o timeout", Name: name, IsTimeout: true}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func resolveVendor(t *testing.T, provider string, fields map[models.MailboxImportField]string, signin bool) (payload, string, int32) {
	t.Helper()
	calls := &atomic.Int32{}
	offline := &http.Client{Transport: roundTripFunc(func(*http.Request) (*http.Response, error) { return nil, errors.New("offline") })}
	det := mailhost.NewDetector(downResolver{calls}, offline, nil).WithoutISPDB()
	svc := &Service{vendors: &fakeVendors{fields: fields, linked: map[uuid.UUID]string{}}, detector: det, google: func() bool { return signin }}
	conn := uuid.New()
	w := repository.ImportWorkRow{OrgID: uuid.New(), Email: "seif@acme.io", Line: 1}
	p, cause, _ := svc.resolveVendorRow(context.Background(), w, payload{VendorConnectionID: &conn, VendorMailboxID: "ws:m1", VendorProvider: provider})
	return p, cause, calls.Load()
}

// A vendor that names Google needs no DNS: a lookup that fails for a moment no longer reads as "Mail servers not found".
func TestVendorRowTakesTheVendorsProvider(t *testing.T) {
	p, cause, calls := resolveVendor(t, mailvendor.ProviderGoogle, map[models.MailboxImportField]string{models.ImportFieldAppPassword: "abcd efgh ijkl mnop"}, false)
	if cause != "" || calls != 0 {
		t.Fatalf("cause = %q, dns calls = %d", cause, calls)
	}
	if p.MailHost != string(mailhost.GoogleWorkspace) || p.SMTP == nil || p.SMTP.Host != "smtp.gmail.com" || p.IMAP == nil || p.IMAP.Host != "imap.gmail.com" {
		t.Fatalf("payload = %+v smtp = %+v imap = %+v", p, p.SMTP, p.IMAP)
	}

	if p, cause, calls = resolveVendor(t, mailvendor.ProviderMicrosoft, map[models.MailboxImportField]string{models.ImportFieldPassword: "pw"}, false); cause != causeMicrosoftSignin || calls != 0 || p.MailHost != string(mailhost.Microsoft365) {
		t.Fatalf("microsoft cause = %q, dns calls = %d, host = %q", cause, calls, p.MailHost)
	}
}

// With no app password, a Google row waits on sign-in where it is offered, else asks for an app password.
func TestVendorGoogleRowWithoutAppPassword(t *testing.T) {
	account := map[models.MailboxImportField]string{models.ImportFieldPassword: "account-pw"}
	if _, cause, _ := resolveVendor(t, mailvendor.ProviderGoogle, account, true); cause != causeGoogleSignin {
		t.Fatalf("with sign-in: cause = %q", cause)
	}
	if _, cause, _ := resolveVendor(t, mailvendor.ProviderGoogle, account, false); cause != "google_app_password_required" {
		t.Fatalf("without sign-in: cause = %q", cause)
	}
}

// A vendor that names no provider still asks DNS, and a domain DNS cannot place stays unknown.
func TestVendorRowWithoutProviderAsksDNS(t *testing.T) {
	if _, cause, calls := resolveVendor(t, "", map[models.MailboxImportField]string{models.ImportFieldPassword: "pw"}, false); cause != causeUnknownServers || calls == 0 {
		t.Fatalf("cause = %q, dns calls = %d", cause, calls)
	}
}
