package handler

import (
	"errors"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/app/graphkitworkspace"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// Only the first-party OAuth exchange can install a reciprocal credential.
func (h *Handler) GraphKitWorkspace(c *gin.Context) {
	orgID, appID, grantID := middleware.GetOrganizationID(c), middleware.GetOAuthApplicationID(c), middleware.GetOAuthGrantID(c)
	userID, err := middleware.GetUserUUID(c)
	member := middleware.GetAuthMember(c)
	if h.GraphKitWorkspaceService == nil || orgID == nil || appID == nil || grantID == nil || err != nil || member == nil || member.IsRestricted() ||
		*appID != models.GraphKitWorkspaceApplicationID || !models.GraphKitScopesMatch(*appID, middleware.GetAPIKeyPermissions(c)) {
		errx.Handle(c, errx.ErrForbidden)
		return
	}
	c.Header("Cache-Control", "no-store")
	ctx := c.Request.Context()
	if c.Request.Method == http.MethodGet {
		plan, err := h.GraphKitWorkspaceService.Repo.PlanForGrant(ctx, *orgID, *grantID)
		if err != nil {
			errx.Handle(c, errx.InternalError())
			return
		}
		c.JSON(http.StatusOK, plan)
		return
	}
	var in graphkitworkspace.Binding
	if c.ShouldBindJSON(&in) != nil {
		errx.Handle(c, errx.ErrInvalid)
		return
	}
	switch err := h.GraphKitWorkspaceService.Bind(ctx, *orgID, userID, *grantID, in); {
	case errors.Is(err, graphkitworkspace.ErrBinding):
		errx.Handle(c, errx.ErrInvalid)
	case errors.Is(err, repository.ErrGraphKitWorkspaceConflict):
		errx.Handle(c, errx.New(errx.Conflict, err.Error()))
	case err != nil:
		errx.Handle(c, errx.InternalError())
	default:
		h.auditOrg(c, models.AuditActionConnect, models.AuditEntityIntegration, &in.ConnectionID, nil, map[string]string{"graphkit_workspace_id": in.WorkspaceID.String()})
		c.JSON(http.StatusOK, gin.H{"connection_id": in.ConnectionID, "workspace_id": in.WorkspaceID})
	}
}

type graphKitConnection struct {
	Connected           bool       `json:"connected"`
	ConnectedAt         *time.Time `json:"connected_at,omitempty"`
	WorkspaceID         uuid.UUID  `json:"workspace_id,omitzero"`
	WorkspaceName       string     `json:"workspace_name,omitempty"`
	Tools               bool       `json:"tools"`
	Social              bool       `json:"social"`
	SocialPaused        bool       `json:"social_paused,omitempty"`
	Mailboxes           bool       `json:"mailboxes"`
	CanLinkSocial       bool       `json:"can_link_social"`
	CanLinkMailboxes    bool       `json:"can_link_mailboxes"`
	CanConnect          bool       `json:"can_connect"`
	CanLinkSocialOnly   bool       `json:"can_link_social_only"`
	SocialOnly          bool       `json:"social_only"`
	SocialWorkspaceName string     `json:"social_workspace_name,omitempty"`
	SocialSettingsURL   string     `json:"social_settings_url,omitempty"`
	Reason              string     `json:"reason,omitempty"`
	ConnectURL          string     `json:"connect_url,omitempty"`
}

// Match GraphKit's issuer syntax locally. GraphKit checks DNS and discovery before redirecting.
var graphKitOrigin = regexp.MustCompile(`^https://([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$`)

func graphKitPublicOrigin(raw string) bool {
	return len(raw) <= 253+len("https://") && graphKitOrigin.MatchString(raw) &&
		!strings.HasSuffix(raw, ".local") && !strings.HasSuffix(raw, ".localhost") && !strings.HasSuffix(raw, ".internal")
}

// GraphKitConnection returns a non-secret start URL and the current member's access.
func (h *Handler) GraphKitConnection(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	userID, err := middleware.GetUserUUID(c)
	if h.GraphKitWorkspaceService == nil || orgID == nil || err != nil {
		errx.Handle(c, errx.ErrForbidden)
		return
	}
	member, xerr := h.callerMember(c)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	ctx := c.Request.Context()
	row, err := h.GraphKitWorkspaceService.Repo.Get(ctx, *orgID)
	if err != nil {
		errx.Handle(c, errx.InternalError())
		return
	}
	plan, err := h.GraphKitWorkspaceService.Repo.Plan(ctx, *orgID)
	if err != nil {
		errx.Handle(c, errx.InternalError())
		return
	}
	issuer := publicAPIBaseURL(c)
	q := url.Values{"issuer": {issuer}, "organizationId": {orgID.String()}}
	out := graphKitConnection{CanLinkSocial: plan.Social, CanLinkMailboxes: plan.Mailboxes}
	if origin := graphkitworkspace.DashboardOrigin(ctx); origin != "" && member != nil && !member.IsRestricted() &&
		member.HasPermission(models.PermManageEmails) && member.HasPermission(models.PermManageBilling) {
		out.SocialSettingsURL = origin + "/app/settings/social"
		out.CanLinkSocialOnly = plan.Available && plan.Social && (row == nil || !row.Social)
	}
	if row != nil {
		q.Set("workspaceId", row.WorkspaceID.String())
		out.WorkspaceName, out.WorkspaceID, out.ConnectedAt = row.Name, row.WorkspaceID, row.ConnectedAt
		out.Connected, out.Tools = row.Active, row.Active && row.UserID == userID
		out.Social, out.Mailboxes = row.Active && row.Social, row.Active && row.Mailboxes
		out.SocialPaused = row.Social && !row.Active
	}
	if !plan.Social {
		social, readErr := h.GraphKitWorkspaceService.Repo.Social(ctx, *orgID)
		if readErr != nil {
			errx.Handle(c, errx.InternalError())
			return
		}
		if social != nil && social.SocialOnly {
			out.SocialOnly, out.SocialWorkspaceName = social.Active, social.Name
			out.SocialPaused = !social.Active
		}
	}
	switch {
	case !plan.Available:
		out.Reason = "unavailable"
	case row != nil && row.Retired:
		out.Reason = "disconnecting"
	case row != nil && row.UserID != userID:
		out.Reason = "other_member"
	case !models.CanUseGraphKitWorkspace(member, models.GraphKitWorkspaceScopes&^models.APIPermSendCampaigns):
		out.Reason = "role"
	case !graphKitPublicOrigin(issuer) || !graphKitPublicOrigin(strings.TrimRight(os.Getenv("APP_URL"), "/")):
		out.Reason = "public_https_required"
	default:
		out.CanConnect = true
		out.ConnectURL = "https://app.graphkit.com/connect/warmbly?" + q.Encode()
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusOK, out)
}

func (h *Handler) graphKitSocialCaller(c *gin.Context) (uuid.UUID, uuid.UUID, bool) {
	c.Header("Cache-Control", "no-store")
	if h.GraphKitWorkspaceService == nil || middleware.IsScopeRestricted(c) {
		errx.Handle(c, errx.ErrForbidden)
		return uuid.Nil, uuid.Nil, false
	}
	return h.socialCaller(c)
}

// A private dashboard can link just social accounts without exposing its API.
func (h *Handler) GraphKitSocialLink(c *gin.Context) {
	org, user, ok := h.graphKitSocialCaller(c)
	if !ok {
		return
	}
	start, err := h.GraphKitWorkspaceService.StartSocial(c.Request.Context(), org, user)
	if err != nil {
		graphKitLinkError(c, err)
		return
	}
	c.JSON(http.StatusOK, start)
}

func (h *Handler) CompleteGraphKitSocialLink(c *gin.Context) {
	org, user, ok := h.graphKitSocialCaller(c)
	if !ok {
		return
	}
	var in struct {
		Challenge string `json:"challenge"`
		Code      string `json:"code"`
	}
	if !bindSocial(c, &in) {
		return
	}
	if err := h.GraphKitWorkspaceService.CompleteSocial(c.Request.Context(), org, user, in.Challenge, in.Code); err != nil {
		graphKitLinkError(c, err)
		return
	}
	h.auditOrg(c, models.AuditActionConnect, models.AuditEntitySocialLink, &org, map[string]string{"mode": "linked"}, nil)
	h.GetSocialStatus(c)
}

func graphKitLinkError(c *gin.Context, err error) {
	switch {
	case errors.Is(err, graphkitworkspace.ErrBinding):
		errx.Handle(c, errx.New(errx.BadRequest, "Start a new social account link from the same Warmbly workspace."))
	case errors.Is(err, repository.ErrGraphKitWorkspaceConflict):
		errx.Handle(c, errx.New(errx.Conflict, "Check the existing social account connection before linking again."))
	default:
		socialError(c, err)
	}
}
