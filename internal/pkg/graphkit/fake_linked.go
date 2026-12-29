package graphkit

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"slices"
	"sort"
	"strings"
	"time"
)

const (
	// fakeLinkedReadyAfter is how long the sandbox takes to authorize the mail account on its second Workspace.
	fakeLinkedReadyAfter = 45 * time.Second
	// fakeLinkedNewAfter is when the sandbox workspace "buys" one more mailbox, for watching it join on its own.
	fakeLinkedNewAfter = 3 * time.Minute
	// FakeLinkedWorkspace names the workspace every sandbox mailbox link connects.
	FakeLinkedWorkspace = "Acme Outreach"
)

// fakeLinkedScopes are the only scopes a linked mailbox's token may carry, and its default.
var fakeLinkedScopes = []string{
	"https://mail.google.com/",
	"https://www.googleapis.com/auth/gmail.settings.basic",
}

type fakeLinked struct {
	links    map[string]*fakeMailboxLink
	sessions map[string]*fakeLink
}

type fakeMailboxLink struct {
	name      string
	linkedAt  time.Time
	mailboxes []*fakeLinkedMailbox
}

type fakeLinkedMailbox struct {
	m LinkedMailbox
	// readyAt and appearAt are when an authorizing mailbox turns ready and a later mailbox shows up; zero is already.
	readyAt  time.Time
	appearAt time.Time
}

func newFakeLinked() *fakeLinked {
	return &fakeLinked{links: map[string]*fakeMailboxLink{}, sessions: map[string]*fakeLink{}}
}

// SetMailboxLinkPage makes mailbox link session URLs point at a stand-in consent page served by the caller.
func (f *Fake) SetMailboxLinkPage(url func(sessionID string) string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.mailboxLinkPage = url
}

// MailboxLinkSessionReturn reports whether a mailbox link session is still pending, for the stand-in consent page.
func (f *Fake) MailboxLinkSessionReturn(sessionID string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	l := f.linked.sessions[sessionID]
	return l != nil && l.s.Status == LinkPending && f.now().Before(l.s.ExpiresAt)
}

// DecideMailboxLink is the stand-in consent page's Allow or Cancel; it returns the URL to send the browser to.
func (f *Fake) DecideMailboxLink(sessionID string, approve bool) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	l := f.linked.sessions[sessionID]
	now := f.now().UTC()
	if l == nil {
		return "", fakeErr(http.StatusNotFound, CodeNotFound, "no such link session")
	}
	if l.s.Status != LinkPending || !now.Before(l.s.ExpiresAt) {
		return "", fakeErr(http.StatusConflict, CodeStateConflict, "this link session is no longer pending")
	}
	status := LinkCancelled
	if approve {
		status = LinkLinked
		f.linked.links[l.external] = f.sampleLinkLocked(now)
		l.s.Workspace = &WorkspaceName{Name: FakeLinkedWorkspace}
		f.emitLocked(EventMailboxLinkUpdated, l.external, f.mailboxLinkViewLocked(l.external))
	}
	l.s.Status = status
	sep := "?"
	if strings.Contains(l.returnURL, "?") {
		sep = "&"
	}
	return l.returnURL + sep + "mailbox_link_session=" + l.s.ID + "&status=" + status, nil
}

// RevokeMailboxLink is the customer disconnecting the partner from GraphKit's Connected apps.
func (f *Fake) RevokeMailboxLink(externalID string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.linked.links[externalID] != nil {
		delete(f.linked.links, externalID)
		f.emitLocked(EventMailboxLinkUpdated, externalID, f.mailboxLinkViewLocked(externalID))
	}
}

// sampleLinkLocked is the sandbox workspace: two Google Workspaces, one still being authorized, and a Microsoft 365 tenant.
func (f *Fake) sampleLinkLocked(now time.Time) *fakeMailboxLink {
	mk := func(local, domain, provider, first, last string, admin bool) *fakeLinkedMailbox {
		method := ConnectToken
		if provider == ProviderMicrosoft {
			method = ConnectDelegation
		}
		return &fakeLinkedMailbox{m: LinkedMailbox{
			ID: f.id("mbx"), DomainID: "dom_" + strings.ReplaceAll(domain, ".", "_"), Domain: domain, Email: local + "@" + domain,
			Provider: provider, Status: MailboxActive, FirstName: first, LastName: last, IsAdmin: admin, CreatedAt: now,
			Connection: Connection{Method: method, Ready: true},
		}}
	}
	l := &fakeMailboxLink{name: FakeLinkedWorkspace, linkedAt: now}
	l.mailboxes = []*fakeLinkedMailbox{
		mk("ada", "acmeoutreach.co", ProviderGoogle, "Ada", "Lovelace", false),
		mk("grace", "acmeoutreach.co", ProviderGoogle, "Grace", "Hopper", false),
		mk("admin", "acmeoutreach.co", ProviderGoogle, "Acme", "Admin", true),
		mk("ada", "tryacme.io", ProviderGoogle, "Ada", "Lovelace", false),
		mk("linus", "acmehq.net", ProviderMicrosoft, "Linus", "Torvalds", false),
	}
	pending := l.mailboxes[3]
	pending.m.Connection.Ready, pending.readyAt = false, now.Add(fakeLinkedReadyAfter)
	later := mk("maya", "tryacme.io", ProviderGoogle, "Maya", "Angelou", false)
	later.appearAt = now.Add(fakeLinkedNewAfter)
	l.mailboxes = append(l.mailboxes, later)
	return l
}

func (f *Fake) mailboxLinkViewLocked(externalID string) MailboxLink {
	l := f.linked.links[externalID]
	if l == nil {
		return MailboxLink{Status: MailboxLinkNone}
	}
	at := l.linkedAt
	return MailboxLink{Status: MailboxLinkLinked, Workspace: &WorkspaceName{Name: l.name}, LinkedAt: &at}
}

// advanceLinkedLocked turns authorizing mailboxes ready and shows later ones once their time comes.
func (f *Fake) advanceLinkedLocked(now time.Time) []Event {
	var out []Event
	ext := make([]string, 0, len(f.linked.links))
	for e := range f.linked.links {
		ext = append(ext, e)
	}
	sort.Strings(ext)
	for _, e := range ext {
		for _, m := range f.linked.links[e].mailboxes {
			changed := false
			if !m.appearAt.IsZero() && !now.Before(m.appearAt) {
				m.appearAt, m.m.CreatedAt, changed = time.Time{}, now, true
			}
			if m.appearAt.IsZero() && !m.readyAt.IsZero() && !now.Before(m.readyAt) {
				m.readyAt, m.m.Connection.Ready, changed = time.Time{}, true, true
			}
			if changed {
				out = append(out, f.emitLocked(EventLinkedMailboxUpdated, e, m.m))
			}
		}
	}
	return out
}

func (f *Fake) mailboxLinkLocked(externalID string) (*fakeMailboxLink, error) {
	if err := f.socialAccountLocked(externalID); err != nil {
		return nil, err
	}
	l := f.linked.links[externalID]
	if l == nil {
		return nil, fakeErr(http.StatusConflict, CodeMailboxLinkMissing, "no workspace is linked for mailboxes")
	}
	return l, nil
}

func (f *Fake) linkedMailboxLocked(externalID, id string) (*fakeLinkedMailbox, error) {
	l, err := f.mailboxLinkLocked(externalID)
	if err != nil {
		return nil, err
	}
	for _, m := range l.mailboxes {
		if m.m.ID == id && m.appearAt.IsZero() {
			return m, nil
		}
	}
	return nil, fakeErr(http.StatusNotFound, CodeNotFound, "no such mailbox in the linked workspace")
}

func (f *Fake) CreateMailboxLinkSession(_ context.Context, externalID, returnURL, key string) (*LinkSession, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return replay(f, key, "mailbox-link:"+externalID, returnURL, func() (*LinkSession, error) {
		if err := f.socialAccountLocked(externalID); err != nil {
			return nil, err
		}
		if !strings.HasPrefix(returnURL, "https://") && !strings.HasPrefix(returnURL, "http://") {
			return nil, fakeErrDetails(http.StatusBadRequest, CodeInvalidRequest, "return_url must be an absolute URL", map[string]any{"fields": []string{"return_url"}})
		}
		id := f.id("mls")
		u := "https://app.graphkit.com/partner-link/" + id
		if f.mailboxLinkPage != nil {
			u = f.mailboxLinkPage(id)
		}
		l := &fakeLink{external: externalID, returnURL: returnURL,
			s: LinkSession{ID: id, URL: u, Status: LinkPending, ExpiresAt: f.now().UTC().Add(fakeLinkTTL)}}
		f.linked.sessions[id] = l
		return cloneJSON(l.s), nil
	})
}

func (f *Fake) PrepareMailboxLinkSession(context.Context, string, string, string) (*LinkSession, error) {
	return nil, fakeErr(http.StatusBadRequest, CodeInvalidRequest, "Linking a specific workspace requires a live GraphKit connection.")
}

func (f *Fake) GetMailboxLinkSession(_ context.Context, externalID, id string) (*LinkSession, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := f.socialAccountLocked(externalID); err != nil {
		return nil, err
	}
	l := f.linked.sessions[id]
	if l == nil || l.external != externalID {
		return nil, fakeErr(http.StatusNotFound, CodeNotFound, "no such link session")
	}
	if l.s.Status == LinkPending && !f.now().Before(l.s.ExpiresAt) {
		l.s.Status = LinkExpired
	}
	out := l.s
	out.URL = ""
	return &out, nil
}

func (f *Fake) GetMailboxLink(_ context.Context, externalID string) (*MailboxLink, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := f.socialAccountLocked(externalID); err != nil {
		return nil, err
	}
	out := f.mailboxLinkViewLocked(externalID)
	return &out, nil
}

func (f *Fake) DeleteMailboxLink(_ context.Context, externalID, key string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	_, err := replay(f, key, "mailbox-unlink:"+externalID, nil, func() (*struct{}, error) {
		if err := f.socialAccountLocked(externalID); err != nil {
			return nil, err
		}
		if f.linked.links[externalID] != nil {
			delete(f.linked.links, externalID)
			f.emitLocked(EventMailboxLinkUpdated, externalID, f.mailboxLinkViewLocked(externalID))
		}
		return &struct{}{}, nil
	})
	return err
}

func (f *Fake) ListLinkedMailboxes(_ context.Context, externalID, _ string, _ int) (*Page[LinkedMailbox], error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	l, err := f.mailboxLinkLocked(externalID)
	if err != nil {
		return nil, err
	}
	out := &Page[LinkedMailbox]{}
	for _, m := range l.mailboxes {
		if m.appearAt.IsZero() {
			out.Data = append(out.Data, m.m)
		}
	}
	return out, nil
}

func (f *Fake) LinkedMailboxAccessToken(_ context.Context, externalID, mailboxID string, scopes []string, key string) (*AccessToken, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return replay(f, key, "linked-token:"+externalID+":"+mailboxID, scopes, func() (*AccessToken, error) {
		m, err := f.linkedMailboxLocked(externalID, mailboxID)
		if err != nil {
			return nil, err
		}
		if m.m.Provider != ProviderGoogle || m.m.Status != MailboxActive || !m.m.Connection.Ready {
			return nil, fakeErr(http.StatusConflict, CodeCredentialsUnavailable, "no token for this mailbox")
		}
		if len(scopes) == 0 {
			scopes = fakeLinkedScopes
		}
		for _, sc := range scopes {
			if !slices.Contains(fakeLinkedScopes, sc) {
				return nil, fakeErrDetails(http.StatusBadRequest, CodeInvalidRequest, "scope not allowed", map[string]any{"allowed": fakeLinkedScopes})
			}
		}
		sum := sha256.Sum256([]byte(key + mailboxID))
		return &AccessToken{AccessToken: "sandbox-token-" + hex.EncodeToString(sum[:12]), TokenType: "Bearer",
			ExpiresAt: f.now().UTC().Add(time.Hour), Scopes: append([]string(nil), scopes...)}, nil
	})
}

func (f *Fake) LinkedMailboxPhoto(_ context.Context, externalID, mailboxID string) ([]byte, string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	m, err := f.linkedMailboxLocked(externalID, mailboxID)
	if err != nil {
		return nil, "", err
	}
	if m.m.PhotoURL == nil {
		return nil, "", fakeErr(http.StatusNotFound, CodeNotFound, "no photo")
	}
	return append([]byte{}, fakePhoto...), "image/png", nil
}
