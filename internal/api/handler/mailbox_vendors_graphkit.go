package handler

import (
	"html/template"
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

// StartGraphKitVendorLink is POST /emails/vendors/graphkit/link: GraphKit's page where the customer links a workspace.
func (h *Handler) StartGraphKitVendorLink(c *gin.Context) {
	orgID, _, ok := h.vendorsReady(c)
	if !ok {
		return
	}
	out, xerr := h.VendorConnService.StartGraphKitLink(c.Request.Context(), orgID)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, out)
}

func (h *Handler) StartGraphKitVendorAccount(c *gin.Context) {
	orgID, _, ok := h.vendorsReady(c)
	if !ok {
		return
	}
	var id uuid.UUID
	if raw, present := c.GetQuery("connection_id"); present {
		parsed, err := uuid.Parse(raw)
		if err != nil || parsed == uuid.Nil {
			errx.Handle(c, errx.ErrUuid)
			return
		}
		id = parsed
	}
	out, xerr := h.VendorConnService.StartGraphKitAccount(c.Request.Context(), orgID, id)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, out)
}

// PrepareGraphKitVendorLink opens a session for one GraphKit workspace without returning a browser token.
func (h *Handler) PrepareGraphKitVendorLink(c *gin.Context) {
	orgID, _, ok := h.vendorsReady(c)
	if !ok {
		return
	}
	var req struct {
		WorkspaceID uuid.UUID `json:"workspace_id"`
	}
	if err := c.ShouldBindJSON(&req); err != nil || req.WorkspaceID == uuid.Nil {
		errx.Handle(c, errx.ErrInvalid)
		return
	}
	out, xerr := h.VendorConnService.PrepareGraphKitLink(c.Request.Context(), orgID, req.WorkspaceID)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, out)
}

func (h *Handler) GraphKitVendorLinkProof(c *gin.Context) {
	c.Header("Cache-Control", "no-store")
	if !h.VendorConnService.GraphKitLinkPrepared(c.Request.Context(), c.Param("digest")) {
		errx.Handle(c, errx.ErrNotFound)
		return
	}
	c.JSON(http.StatusOK, gin.H{"prepared": true})
}

// CompleteGraphKitVendorLink records the linked workspace as a vendor account.
func (h *Handler) CompleteGraphKitVendorLink(c *gin.Context) {
	orgID, userID, ok := h.vendorsReady(c)
	if !ok {
		return
	}
	var req struct {
		SessionID string    `json:"session_id"`
		AccountID uuid.UUID `json:"mailbox_link_account"`
		AutoAdd   *bool     `json:"auto_add"`
	}
	if err := c.ShouldBindJSON(&req); err != nil || strings.TrimSpace(req.SessionID) == "" {
		errx.Handle(c, errx.ErrInvalid)
		return
	}
	conn, xerr := h.VendorConnService.CompleteGraphKitLink(c.Request.Context(), orgID, userID, req.AccountID, strings.TrimSpace(req.SessionID), req.AutoAdd)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionCreate, models.AuditEntityMailboxVendor, &conn.ID, nil, map[string]string{"vendor": conn.Vendor})
	c.JSON(http.StatusOK, conn)
}

// SetMailboxVendorAutoAdd is PUT /emails/vendors/:id/auto-add: import a linked workspace's new mailboxes as they appear.
func (h *Handler) SetMailboxVendorAutoAdd(c *gin.Context) {
	orgID, _, id, ok := h.vendorIDGuarded(c, false)
	if !ok {
		return
	}
	var req struct {
		Enabled *bool `json:"enabled"`
	}
	if err := c.ShouldBindJSON(&req); err != nil || req.Enabled == nil {
		errx.Handle(c, errx.ErrInvalid)
		return
	}
	conn, xerr := h.VendorConnService.SetAutoAdd(c.Request.Context(), orgID, id, *req.Enabled)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityMailboxVendor, &conn.ID, nil, map[string]string{"vendor": conn.Vendor})
	c.JSON(http.StatusOK, conn)
}

var graphKitSandboxPage = template.Must(template.New("link").Parse(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Connect Warmbly to GraphKit</title></head>
<body><h1>Connect Warmbly to GraphKit</h1>
<p>This is the development simulator's stand-in for GraphKit's approval page. Allowing links "Acme Outreach" and its sample mailboxes.</p>
<form method="post"><button name="decision" value="allow">Allow</button> <button name="decision" value="cancel">Cancel</button></form>
</body></html>`))

// GraphKitVendorSandboxLink is GET and POST /v1/emails/vendors/graphkit/sandbox/link/:session: the simulator's stand-in
// for GraphKit's approval page. It exists only on a development instance running the simulated GraphKit.
func (h *Handler) GraphKitVendorSandboxLink(c *gin.Context) {
	if h.VendorConnService == nil {
		c.Status(http.StatusNotFound)
		return
	}
	fake := h.VendorConnService.Sandbox()
	if fake == nil {
		c.Status(http.StatusNotFound)
		return
	}
	id := c.Param("session")
	if !fake.MailboxLinkSessionReturn(id) {
		c.String(http.StatusGone, "This link session is no longer pending.")
		return
	}
	// The form posts here and the answer redirects to the dashboard, so both are the page's only form targets.
	c.Header("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self' "+config.DashboardBaseURL(c.Request.Context()))
	if c.Request.Method == http.MethodGet {
		c.Header("Content-Type", "text/html; charset=utf-8")
		c.Status(http.StatusOK)
		_ = graphKitSandboxPage.Execute(c.Writer, nil)
		return
	}
	to, err := fake.DecideMailboxLink(id, c.PostForm("decision") == "allow")
	if err != nil {
		c.String(http.StatusConflict, "This link session could not be decided.")
		return
	}
	c.Redirect(http.StatusSeeOther, to)
}
