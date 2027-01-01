package graphkit

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/url"
	"sync"
	"time"

	"github.com/google/uuid"
)

// Connect hands a partner key to an instance after the operator approves it at GraphKit, without pasting one.
// These calls take no Authorization and no Idempotency-Key; PKCE (S256) binds the code to whoever started the session.

// Error codes the connect calls answer with.
const (
	CodeInvalidGrant         = "invalid_grant"
	CodeConnectSessionClosed = "connect_session_closed"
)

// PartnerConnectInput starts a session; Mode is live or test.
type PartnerConnectInput struct {
	Name                string `json:"name"`
	InstanceURL         string `json:"instance_url"`
	ReturnURL           string `json:"return_url"`
	CodeChallenge       string `json:"code_challenge"`
	CodeChallengeMethod string `json:"code_challenge_method"`
	Mode                string `json:"mode"`
}

// PartnerConnectSession is a pending approval; URL is where the operator's browser goes.
type PartnerConnectSession struct {
	ID        string    `json:"id"`
	URL       string    `json:"url"`
	Status    string    `json:"status"`
	Mode      string    `json:"mode"`
	ExpiresAt time.Time `json:"expires_at"`
}

// PartnerConnectToken is the key an approved session issues, returned only by the token call.
type PartnerConnectToken struct {
	APIKey   string `json:"api_key"`
	Livemode bool   `json:"livemode"`
	Key      struct {
		ID   string `json:"id"`
		Name string `json:"name"`
	} `json:"key"`
	Organization struct {
		Name string `json:"name"`
	} `json:"organization"`
}

// PartnerConnectAPI is the connect flow.
type PartnerConnectAPI interface {
	CreateConnectSession(ctx context.Context, in PartnerConnectInput) (*PartnerConnectSession, error)
	ExchangeConnectCode(ctx context.Context, sessionID, code, verifier string) (*PartnerConnectToken, error)
}

// NewPartnerConnect is the connect flow at baseURL ("" is DefaultBaseURL). A retried token call could spend the code, so nothing retries.
func NewPartnerConnect(baseURL string, opts ...Option) PartnerConnectAPI {
	return &partnerConnectClient{c: New(baseURL, "", append([]Option{WithRetries(0, 0)}, opts...)...)}
}

type partnerConnectClient struct{ c *Client }

func (cc *partnerConnectClient) post(ctx context.Context, path string, in, out any) error {
	b, err := json.Marshal(in)
	if err != nil {
		return &Error{Code: CodeInvalidRequest, cause: err}
	}
	return cc.c.do(ctx, request{method: http.MethodPost, path: path, body: b, public: true}, out)
}

func (cc *partnerConnectClient) CreateConnectSession(ctx context.Context, in PartnerConnectInput) (*PartnerConnectSession, error) {
	var out PartnerConnectSession
	return ret(&out, cc.post(ctx, "/connect/sessions", in, &out))
}

func (cc *partnerConnectClient) ExchangeConnectCode(ctx context.Context, sessionID, code, verifier string) (*PartnerConnectToken, error) {
	var out PartnerConnectToken
	return ret(&out, cc.post(ctx, "/connect/sessions/"+esc(sessionID)+"/token", map[string]string{"code": code, "code_verifier": verifier}, &out))
}

// WarmblySocialGrant can only operate on the linked workspace's social accounts.
type WarmblySocialGrant struct {
	OrgID        uuid.UUID `json:"organization_id"`
	ConnectionID uuid.UUID `json:"connection_id"`
	WorkspaceID  uuid.UUID `json:"workspace_id"`
	Name         string    `json:"workspace_name"`
	AccountToken string    `json:"account_token"`
}

func (c *Client) ExchangeWarmblySocial(ctx context.Context, org uuid.UUID, origin, code, verifier string) (*WarmblySocialGrant, error) {
	var out WarmblySocialGrant
	return ret(&out, (&partnerConnectClient{c: c}).post(ctx, "/connect/warmbly/social", map[string]string{
		"organization_id": org.String(), "origin": origin, "code": code, "code_verifier": verifier,
	}, &out))
}

// CodeChallenge is the S256 challenge for a verifier.
func CodeChallenge(verifier string) string {
	sum := sha256.Sum256([]byte(verifier))
	return base64.RawURLEncoding.EncodeToString(sum[:])
}

// NewCodeVerifier is 64 random characters from the RFC 7636 alphabet.
func NewCodeVerifier() (string, error) {
	b := make([]byte, 48)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

// SimulatedPartnerConnect is the simulator's connect flow, shared by the whole process so a session started on one request finishes on the next.
// It approves at once: the session URL is the return URL carrying the code.
func SimulatedPartnerConnect() PartnerConnectAPI { return simulated }

var simulated = &fakePartnerConnect{sessions: map[string]*fakePartnerConnectSession{}}

type fakePartnerConnect struct {
	mu       sync.Mutex
	sessions map[string]*fakePartnerConnectSession
}

type fakePartnerConnectSession struct {
	code, challenge string
	expires         time.Time
	used            bool
}

func randomHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func (f *fakePartnerConnect) CreateConnectSession(_ context.Context, in PartnerConnectInput) (*PartnerConnectSession, error) {
	back, err := url.Parse(in.ReturnURL)
	if err != nil || (back.Scheme != "http" && back.Scheme != "https") || back.Host == "" {
		return nil, fakeErr(http.StatusBadRequest, CodeInvalidRequest, "return_url must be an http or https URL")
	}
	if in.CodeChallengeMethod != "S256" || in.CodeChallenge == "" {
		return nil, fakeErr(http.StatusBadRequest, CodeInvalidRequest, "code_challenge with method S256 is required")
	}
	mode := in.Mode
	if mode == "" {
		mode = "live"
	}
	id, code := "pcs_sim_"+randomHex(12), randomHex(16)
	expires := time.Now().Add(time.Hour)
	f.mu.Lock()
	f.sessions[id] = &fakePartnerConnectSession{code: code, challenge: in.CodeChallenge, expires: expires}
	f.mu.Unlock()
	q := back.Query()
	q.Set("graphkit_connect", id)
	q.Set("status", "approved")
	q.Set("code", code)
	back.RawQuery = q.Encode()
	return &PartnerConnectSession{ID: id, URL: back.String(), Status: "pending", Mode: mode, ExpiresAt: expires}, nil
}

func (f *fakePartnerConnect) ExchangeConnectCode(_ context.Context, sessionID, code, verifier string) (*PartnerConnectToken, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	s := f.sessions[sessionID]
	switch {
	case s == nil:
		return nil, fakeErr(http.StatusNotFound, CodeNotFound, "no such connect session")
	case s.used || time.Now().After(s.expires):
		return nil, fakeErr(http.StatusGone, CodeConnectSessionClosed, "this connect session is closed")
	case subtle.ConstantTimeCompare([]byte(code), []byte(s.code)) != 1 ||
		subtle.ConstantTimeCompare([]byte(CodeChallenge(verifier)), []byte(s.challenge)) != 1:
		return nil, fakeErr(http.StatusBadRequest, CodeInvalidGrant, "the code or verifier is wrong")
	}
	s.used = true
	out := &PartnerConnectToken{APIKey: "gk_test_sim_" + randomHex(16)}
	out.Key.ID, out.Key.Name = "key_sim_"+randomHex(6), "Warmbly (simulator)"
	out.Organization.Name = "Simulator"
	return out, nil
}
