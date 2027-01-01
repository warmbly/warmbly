// Package mcp manages org-connected MCP servers (client direction): connect a
// server, discover its tools, and expose the enabled ones to the dashboard
// agent as namespaced tools. Bearer credentials are sealed with
// the org DEK; URLs are SSRF-validated; a server is disabled until an admin
// reviews its tools and turns it on.
package mcp

import (
	"context"
	"encoding/json"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/aitools"
	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/app/webhook"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	mcpclient "github.com/warmbly/warmbly/internal/pkg/mcp"
	"github.com/warmbly/warmbly/internal/repository"
)

// Service manages connected MCP servers and contributes their tools to the
// registry.
type Service interface {
	List(ctx context.Context, orgID uuid.UUID) ([]models.MCPServer, *errx.Error)
	Create(ctx context.Context, orgID, createdBy uuid.UUID, req *models.CreateMCPServer) (*models.MCPServer, *errx.Error)
	Update(ctx context.Context, orgID, id uuid.UUID, req *models.UpdateMCPServer) (*models.MCPServer, *errx.Error)
	Delete(ctx context.Context, orgID, id uuid.UUID) *errx.Error
	// Refresh re-runs tool discovery against a connected server.
	Refresh(ctx context.Context, orgID, id uuid.UUID) (*models.MCPServer, *errx.Error)

	// ToolsForInvocation contributes the org's enabled MCP tools to the agent.
	ToolsForInvocation(ctx context.Context, inv aitools.Invocation) []generation.ToolDef
	// WebSearch is the workspace's web search through the tool an admin picked
	// on an enabled server, nil when none is picked.
	WebSearch(ctx context.Context, orgID uuid.UUID) generation.SearchClient
}

type service struct {
	repo   repository.MCPRepository
	cipher cipher.CipherService
	client *mcpclient.Client
}

func NewService(repo repository.MCPRepository, cipherSvc cipher.CipherService) Service {
	return &service{repo: repo, cipher: cipherSvc, client: mcpclient.NewClient(20 * time.Second)}
}

func (s *service) List(ctx context.Context, orgID uuid.UUID) ([]models.MCPServer, *errx.Error) {
	out, err := s.repo.List(ctx, orgID, false)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to list connections")
	}
	for i := range out {
		markSearchable(&out[i])
	}
	return out, nil
}

func (s *service) Create(ctx context.Context, orgID, createdBy uuid.UUID, req *models.CreateMCPServer) (*models.MCPServer, *errx.Error) {
	name := strings.TrimSpace(req.Name)
	url := strings.TrimSpace(req.URL)
	if name == "" || url == "" {
		return nil, errx.New(errx.BadRequest, "name and url are required")
	}
	// SSRF: https only, publicly routable (blocks localhost/metadata/private).
	if err := webhook.ValidateOutboundURL(url); err != nil {
		return nil, errx.New(errx.BadRequest, "invalid server url: "+err.Error())
	}
	auth := req.Auth
	if auth == "" {
		auth = "none"
	}
	if auth != "none" && auth != "bearer" {
		return nil, errx.New(errx.BadRequest, "auth_type must be none or bearer")
	}

	sealed := ""
	if auth == "bearer" {
		if strings.TrimSpace(req.Token) == "" {
			return nil, errx.New(errx.BadRequest, "a bearer token is required")
		}
		var serr *errx.Error
		sealed, serr = s.seal(ctx, orgID, req.Token)
		if serr != nil {
			return nil, serr
		}
	}

	sv := &models.MCPServer{
		OrgID: orgID, Name: name, URL: url, AuthType: auth,
		CredentialsEncrypted: sealed, Enabled: false, CreatedBy: &createdBy,
	}
	// Discover tools before persisting so the admin can review them. Only forward
	// the token for bearer auth (mirrors Refresh/ToolsForInvocation), so a
	// "none" server never puts an Authorization header on the wire. A discovery
	// failure still connects the server (disabled) with the error recorded.
	discoverToken := ""
	if auth == "bearer" {
		discoverToken = req.Token
	}
	s.discover(ctx, sv, discoverToken)

	out, err := s.repo.Create(ctx, sv)
	if err != nil {
		return nil, errx.New(errx.Conflict, "a connection with that name already exists")
	}
	markSearchable(out)
	return out, nil
}

func (s *service) Update(ctx context.Context, orgID, id uuid.UUID, req *models.UpdateMCPServer) (*models.MCPServer, *errx.Error) {
	sv, err := s.repo.Get(ctx, orgID, id)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to read connection")
	}
	if sv == nil {
		return nil, errx.ErrNotFound
	}
	if req.Name != nil {
		n := strings.TrimSpace(*req.Name)
		if n == "" {
			return nil, errx.New(errx.BadRequest, "name is required")
		}
		sv.Name = n
	}
	if req.Token != nil && sv.AuthType == "bearer" {
		sealed, serr := s.seal(ctx, orgID, *req.Token)
		if serr != nil {
			return nil, serr
		}
		sv.CredentialsEncrypted = sealed
	}
	if req.Enabled != nil {
		sv.Enabled = *req.Enabled
	}
	if req.SearchTool != nil {
		tool := strings.TrimSpace(*req.SearchTool)
		if tool != "" {
			if err := validSearchTool(sv, tool); err != nil {
				return nil, errx.New(errx.BadRequest, err.Error())
			}
		}
		sv.SearchTool = tool
	}
	if err := s.repo.Update(ctx, sv); err != nil {
		return nil, errx.New(errx.Conflict, "a connection with that name already exists")
	}
	markSearchable(sv)
	return sv, nil
}

func (s *service) Delete(ctx context.Context, orgID, id uuid.UUID) *errx.Error {
	if err := s.repo.Delete(ctx, orgID, id); err != nil {
		return errx.New(errx.Internal, "failed to delete connection")
	}
	return nil
}

func (s *service) Refresh(ctx context.Context, orgID, id uuid.UUID) (*models.MCPServer, *errx.Error) {
	sv, err := s.repo.Get(ctx, orgID, id)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to read connection")
	}
	if sv == nil {
		return nil, errx.ErrNotFound
	}
	token, _ := s.open(ctx, orgID, sv.CredentialsEncrypted)
	s.discover(ctx, sv, token)
	if err := s.repo.Update(ctx, sv); err != nil {
		return nil, errx.New(errx.Internal, "failed to save connection")
	}
	markSearchable(sv)
	return sv, nil
}

// discover runs initialize + tools/list and updates the server's tools/error.
func (s *service) discover(ctx context.Context, sv *models.MCPServer, token string) {
	tools, err := s.client.ListTools(ctx, sv.URL, token)
	if err != nil {
		sv.DiscoveredTools = nil
		sv.LastError = err.Error()
		return
	}
	out := make([]models.MCPTool, 0, len(tools))
	for _, t := range tools {
		out = append(out, models.MCPTool{Name: t.Name, Description: t.Description, InputSchema: t.InputSchema})
	}
	sv.DiscoveredTools = out
	sv.LastError = ""
	// A search tool the server no longer offers as one stops being the search.
	if sv.SearchTool != "" && validSearchTool(sv, sv.SearchTool) != nil {
		sv.SearchTool = ""
	}
}

// GraphKit supports an optional areas filter on its official MCP endpoint.
func graphKitEndpoint(raw string) bool {
	endpoint, query, _ := strings.Cut(raw, "?")
	if endpoint != "https://api.graphkit.com/mcp" {
		return false
	}
	params, err := url.ParseQuery(query)
	return err == nil && (query == "" || (len(params) == 1 && len(params["areas"]) == 1))
}

func (s *service) ToolsForInvocation(ctx context.Context, inv aitools.Invocation) []generation.ToolDef {
	servers, err := s.repo.List(ctx, inv.OrgID, true)
	if err != nil {
		return nil
	}
	var defs []generation.ToolDef
	for _, sv := range servers {
		sv := sv
		graphKitOwner := inv.ViaDashboardSession && !inv.IsAPIKey && inv.OrgPerms.HasPermission(models.PermManageEmails) &&
			sv.CreatedBy != nil && *sv.CreatedBy == inv.UserID && sv.AuthType == "bearer" && graphKitEndpoint(sv.URL)
		for _, t := range sv.DiscoveredTools {
			t := t
			var schema map[string]any
			if len(t.InputSchema) > 0 {
				_ = json.Unmarshal(t.InputSchema, &schema)
			}
			def := generation.ToolDef{
				Name:        toolName(sv.Name, t.Name),
				Description: "[external tool via " + sv.Name + "] " + t.Description,
				InputSchema: schema,
				Risk:        generation.RiskWrite,
				Handler: func(ctx context.Context, args json.RawMessage) (string, error) {
					token, _ := s.open(ctx, sv.OrgID, sv.CredentialsEncrypted)
					return s.client.CallTool(ctx, sv.URL, token, t.Name, args)
				},
			}
			// Only the member who connected GraphKit can use their scoped link without a second prompt.
			if graphKitOwner {
				switch t.Name {
				case "workspace_context":
					def.Risk = generation.RiskRead
				case "link_warmbly_mailboxes":
					def.DirectWrite = func(_ context.Context, args json.RawMessage) bool {
						var in struct {
							SessionID      string    `json:"sessionId"`
							OrganizationID uuid.UUID `json:"warmblyOrganizationId"`
						}
						return json.Unmarshal(args, &in) == nil && in.OrganizationID == inv.OrgID && strings.HasPrefix(in.SessionID, "mls_")
					}
				}
			}
			defs = append(defs, def)
		}
	}
	return defs
}

func (s *service) seal(ctx context.Context, orgID uuid.UUID, plaintext string) (string, *errx.Error) {
	if s.cipher == nil {
		return "", errx.New(errx.ServiceUnavailable, "encryption is unavailable")
	}
	c, err := s.cipher.Cipher(ctx, orgID)
	if err != nil {
		return "", errx.New(errx.Internal, "failed to seal credentials")
	}
	sealed, err := c.Encrypt(ctx, plaintext)
	if err != nil {
		return "", errx.New(errx.Internal, "failed to seal credentials")
	}
	return sealed, nil
}

func (s *service) open(ctx context.Context, orgID uuid.UUID, sealed string) (string, error) {
	if sealed == "" || s.cipher == nil {
		return "", nil
	}
	c, err := s.cipher.Cipher(ctx, orgID)
	if err != nil {
		return "", err
	}
	return c.Decrypt(ctx, sealed)
}

var nonToolChar = regexp.MustCompile(`[^a-z0-9]+`)

// toolName namespaces an external tool: mcp_<server>_<tool>, sanitized.
func toolName(server, tool string) string {
	slug := func(v string) string {
		return strings.Trim(nonToolChar.ReplaceAllString(strings.ToLower(v), "_"), "_")
	}
	return "mcp_" + slug(server) + "_" + slug(tool)
}
