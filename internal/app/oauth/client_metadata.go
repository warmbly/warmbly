package oauth

import (
	"context"
	"encoding/json"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/safehttp"
)

// A client ID metadata document identifies a public client without a registration round trip.
func (s *Service) metadataClient(ctx context.Context, id string, req AuthorizeRequest, cached *models.OAuthApplication) (*models.OAuthApplication, error) {
	if cached != nil {
		if !cached.DynamicallyRegistered || !cached.IsPublic || cached.OrganizationID != uuid.Nil || !cached.Usable() {
			return nil, errUnauthorizedClient("unknown, disabled or suspended client")
		}
		if time.Since(cached.UpdatedAt) < time.Hour {
			return cached, nil
		}
	}
	if req.ClientIP == "" {
		return nil, errInvalidRequest("Review the current client details before approving.")
	}
	if req.CodeChallengeMethod != "S256" || strings.TrimSpace(req.CodeChallenge) == "" {
		return nil, errInvalidRequest("public clients require a code_challenge with S256")
	}
	u, err := url.Parse(id)
	if err != nil || len(id) > 2048 || u.Scheme != "https" || u.User != nil || strings.ContainsAny(id, "?#") ||
		!strings.Contains(u.Hostname(), ".") || net.ParseIP(u.Hostname()) != nil || (u.Port() != "" && u.Port() != "443") ||
		strings.Trim(u.Path, "/") == "" {
		return nil, errInvalidClientMetadata("client_id must be a public HTTPS document URL")
	}
	if err := s.checkDCRRate(ctx, req.ClientIP); err != nil {
		return nil, err
	}
	app, err := fetchMetadataClient(ctx, id)
	if err != nil {
		return nil, err
	}
	if !redirectAllowed(app, req.RedirectURI) {
		return nil, errInvalidRequest("redirect_uri does not match the client metadata")
	}
	if err := s.repo.UpsertMetadataClient(ctx, app); err != nil {
		return nil, errServer("could not save client metadata")
	}
	return app, nil
}

func fetchMetadataClient(ctx context.Context, id string) (*models.OAuthApplication, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, id, nil)
	if err != nil {
		return nil, errInvalidClientMetadata("invalid client metadata URL")
	}
	req.Header.Set("Accept", "application/json")
	client := safehttp.PublicClient(5 * time.Second)
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	defer client.CloseIdleConnections()
	resp, err := client.Do(req)
	if err != nil {
		return nil, errInvalidClientMetadata("could not retrieve the client metadata document")
	}
	defer func() { _ = resp.Body.Close() }()
	mimeType, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if resp.StatusCode != http.StatusOK || (mimeType != "application/json" && mimeType != "application/oauth-client-metadata+json") {
		return nil, errInvalidClientMetadata("the client metadata URL must serve JSON directly")
	}
	const limit = 64 << 10
	body, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	var doc struct {
		DCRRequest
		ClientID string `json:"client_id"`
	}
	if err != nil || len(body) > limit || json.Unmarshal(body, &doc) != nil || doc.ClientID != id {
		return nil, errInvalidClientMetadata("expected client metadata with a matching client_id")
	}
	if (doc.TokenEndpointAuthMethod != "" && doc.TokenEndpointAuthMethod != "none") ||
		(len(doc.GrantTypes) > 0 && !slices.Contains(doc.GrantTypes, "authorization_code")) ||
		(len(doc.ResponseTypes) > 0 && !slices.Contains(doc.ResponseTypes, "code")) {
		return nil, errInvalidClientMetadata("a public authorization code client is required")
	}
	uris, err := validateDCRRedirectURIs(doc.RedirectURIs)
	if err != nil {
		return nil, err
	}
	scopes := MCPRegistrableScopes()
	if strings.TrimSpace(doc.Scope) != "" {
		requested, unknown := ParseScopes(doc.Scope)
		if len(unknown) != 0 || requested&^scopes != 0 {
			return nil, errInvalidClientMetadata("unsupported scope in client metadata")
		}
		scopes = requested
	}
	return &models.OAuthApplication{
		Name: dcrClientName(doc.ClientName), ClientID: id, RedirectURIs: uris, Scopes: scopes,
		IsPublic: true, DynamicallyRegistered: true,
	}, nil
}
