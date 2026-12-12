package store

import (
	"context"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/repository"
)

// One-click connect: the operator approves at GraphKit and the key comes back to this instance, never through the browser.

// ConnectAttempts remembers started connects across replicas, the PKCE verifier sealed under the instance key.
type ConnectAttempts interface {
	PutConnectAttempt(ctx context.Context, a repository.StoreConnectAttempt) error
	// ClaimConnectAttempt marks an open attempt used and returns it; nil when none is open under that id.
	ClaimConnectAttempt(ctx context.Context, sessionID string) (*repository.StoreConnectAttempt, error)
	// ReleaseConnectAttempt reopens a claimed attempt after an exchange GraphKit never answered.
	ReleaseConnectAttempt(ctx context.Context, sessionID string) error
}

// Codes the connect flow answers with.
const (
	CodeConnectReturnURL   = "graphkit_return_url_invalid"
	CodeConnectNotFound    = "graphkit_connect_not_found"
	CodeConnectClosed      = "graphkit_connect_closed"
	CodeConnectNotApproved = "graphkit_connect_not_approved"
	CodeConnectRejected    = "graphkit_connect_rejected"
)

const (
	connectAttemptTTL = time.Hour
	connectCallBudget = 20 * time.Second
)

var (
	errConnectReturnURL = errx.NewWithIdentifier(errx.BadRequest, CodeConnectReturnURL,
		"The return address must be an http or https URL on the admin panel's own origin.")
	errConnectMode     = errx.NewWithIdentifier(errx.BadRequest, "invalid_body", "The mode must be live or test.")
	errConnectNotFound = errx.NewWithIdentifier(errx.NotFound, CodeConnectNotFound,
		"This GraphKit connection was not started here, or by another admin. Start it again from the admin panel.")
	errConnectClosed = errx.NewWithIdentifier(errx.Conflict, CodeConnectClosed,
		"This GraphKit connection expired or was already used. Start it again from the admin panel.")
	errConnectNotApproved = errx.NewWithIdentifier(errx.Conflict, CodeConnectNotApproved,
		"GraphKit has not approved this connection yet.")
	errConnectRejected = errx.NewWithIdentifier(errx.BadRequest, CodeConnectRejected,
		"GraphKit did not accept the approval code. Start the connection again from the admin panel.")
)

// ConnectStartInput is where GraphKit sends the browser back, and which kind of key to issue.
type ConnectStartInput struct {
	ReturnURL string `json:"return_url"`
	// Mode is live (the default) or test, a sandbox key.
	Mode string `json:"mode"`
	// APIURL is the GraphKit API to connect to; empty is the default, fake the simulator in development.
	APIURL string `json:"api_url"`
}

// ConnectStart is where to send the operator's browser.
type ConnectStart struct {
	URL            string    `json:"url"`
	ConnectSession string    `json:"connect_session"`
	Mode           string    `json:"mode"`
	ExpiresAt      time.Time `json:"expires_at"`
}

// ConnectCompleteInput is what GraphKit appended to the return address.
type ConnectCompleteInput struct {
	ConnectSession string `json:"connect_session"`
	Code           string `json:"code"`
}

func (s *Service) connectAttempts() ConnectAttempts {
	repo, _ := s.connectionSettings()
	a, _ := repo.(ConnectAttempts)
	return a
}

func connectClient(apiURL string) graphkit.PartnerConnectAPI {
	if strings.EqualFold(apiURL, graphkit.FakeURL) {
		return graphkit.SimulatedPartnerConnect()
	}
	return graphkit.NewPartnerConnect(apiURL)
}

// instanceURL is what GraphKit shows the operator as the instance asking: the dashboard, else the API.
func instanceURL() string {
	if v := strings.TrimRight(strings.TrimSpace(os.Getenv("APP_URL")), "/"); v != "" {
		return v
	}
	return config.BackendPublicURL()
}

// checkReturnURL accepts an http or https address, on origin when the browser named one.
func checkReturnURL(raw, origin string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" || u.User != nil || u.Fragment != "" {
		return errConnectReturnURL
	}
	if origin != "" && !strings.EqualFold(u.Scheme+"://"+u.Host, strings.TrimRight(origin, "/")) {
		return errConnectReturnURL
	}
	return nil
}

// StartConnect opens a GraphKit connect session for an admin and remembers it; origin is the browser's Origin, "" when it sent none.
func (s *Service) StartConnect(ctx context.Context, in ConnectStartInput, origin string, by uuid.UUID) (*ConnectStart, error) {
	if s.envOwned() {
		return nil, errConfiguredByEnv
	}
	repo, _ := s.connectionSettings()
	attempts := s.connectAttempts()
	if repo == nil || !repo.CanSeal() || attempts == nil {
		return nil, errSealingMissing
	}
	mode := strings.ToLower(strings.TrimSpace(in.Mode))
	switch mode {
	case "":
		mode = "live"
	case "live", "test":
	default:
		return nil, errConnectMode
	}
	if err := checkReturnURL(in.ReturnURL, origin); err != nil {
		return nil, err
	}
	apiURL, err := normalizeURL(in.APIURL)
	if err != nil {
		return nil, err
	}
	verifier, err := graphkit.NewCodeVerifier()
	if err != nil {
		return nil, err
	}
	cctx, cancel := context.WithTimeout(ctx, connectCallBudget)
	defer cancel()
	sess, err := connectClient(apiURL).CreateConnectSession(cctx, graphkit.PartnerConnectInput{
		Name: "Warmbly", InstanceURL: instanceURL(), ReturnURL: strings.TrimSpace(in.ReturnURL),
		CodeChallenge: graphkit.CodeChallenge(verifier), CodeChallengeMethod: "S256", Mode: mode,
	})
	if err != nil {
		logUpstream("connection.connect.start", err)
		return nil, errNoAnswer
	}
	expires := s.now().Add(connectAttemptTTL)
	if !sess.ExpiresAt.IsZero() && sess.ExpiresAt.Before(expires) {
		expires = sess.ExpiresAt
	}
	if err := attempts.PutConnectAttempt(ctx, repository.StoreConnectAttempt{
		SessionID: sess.ID, Verifier: verifier, Mode: mode, APIURL: apiURL, StartedBy: by, ExpiresAt: expires,
	}); err != nil {
		return nil, err
	}
	return &ConnectStart{URL: sess.URL, ConnectSession: sess.ID, Mode: mode, ExpiresAt: expires}, nil
}

// CompleteConnect exchanges an approved session's code for a key, then saves it as a manual save would and registers the webhook.
func (s *Service) CompleteConnect(ctx context.Context, in ConnectCompleteInput, by uuid.UUID) (*ConnectionView, error) {
	if s.envOwned() {
		return nil, errConfiguredByEnv
	}
	repo, _ := s.connectionSettings()
	attempts := s.connectAttempts()
	if repo == nil || !repo.CanSeal() || attempts == nil {
		return nil, errSealingMissing
	}
	id, code := strings.TrimSpace(in.ConnectSession), strings.TrimSpace(in.Code)
	if id == "" || code == "" {
		return nil, errConnectRejected
	}
	a, err := attempts.ClaimConnectAttempt(ctx, id)
	if err != nil {
		return nil, err
	}
	if a == nil {
		return nil, errConnectClosed
	}
	if a.StartedBy != by {
		// Someone else's attempt stays open for them.
		_ = attempts.ReleaseConnectAttempt(ctx, id)
		return nil, errConnectNotFound
	}
	cctx, cancel := context.WithTimeout(ctx, connectCallBudget)
	defer cancel()
	tok, err := connectClient(a.APIURL).ExchangeConnectCode(cctx, id, code, a.Verifier)
	if err != nil {
		return nil, s.exchangeError(ctx, attempts, id, err)
	}
	stored, err := repo.GetConnection(ctx)
	if err != nil {
		return nil, err
	}
	cfg := config.GraphKit{APIURL: a.APIURL, APIKey: strings.TrimSpace(tok.APIKey)}
	if cfg.APIKey == "" {
		return nil, errKeyRejected
	}
	view, err := s.saveChecked(ctx, repo, cfg, stored, false, by)
	if err != nil {
		return nil, err
	}
	view.Organization = tok.Organization.Name
	return view, nil
}

func (s *Service) exchangeError(ctx context.Context, attempts ConnectAttempts, id string, err error) error {
	logUpstream("connection.connect.token", err)
	ge, ok := graphkit.AsError(err)
	switch {
	case !ok || ge.Status == 0 || ge.Status >= 500 || ge.Status == http.StatusTooManyRequests:
		// GraphKit never took the code; the same return can be tried again.
		_ = attempts.ReleaseConnectAttempt(context.WithoutCancel(ctx), id)
		return errNoAnswer
	case ge.Code == graphkit.CodeStateConflict:
		_ = attempts.ReleaseConnectAttempt(context.WithoutCancel(ctx), id)
		return errConnectNotApproved
	case ge.Code == graphkit.CodeConnectSessionClosed || ge.Status == http.StatusGone:
		return errConnectClosed
	case ge.Status == http.StatusNotFound:
		return errConnectNotFound
	}
	return errConnectRejected
}
