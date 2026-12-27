package handler

import (
	"encoding/json"
	"errors"
	"net/http"
	"strconv"

	"github.com/gin-gonic/gin"
	"github.com/warmbly/warmbly/internal/app/aitools"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

func (h *Handler) autonomyManager(c *gin.Context) (aitools.Invocation, bool) {
	inv, xerr := h.jwtInvocation(c)
	if xerr != nil {
		errx.JSON(c, xerr)
		return inv, false
	}
	if !inv.ViaDashboardSession || !inv.OrgPerms.HasPermission(models.PermManageSettings) {
		errx.JSON(c, errx.New(errx.Forbidden, "Workspace settings access required."))
		return inv, false
	}
	if h.AITools == nil || h.AITools.Autonomy == nil {
		errx.JSON(c, errx.New(errx.ServiceUnavailable, "Agent controls are unavailable."))
		return inv, false
	}
	return inv, true
}

func (h *Handler) AgentAutonomy(c *gin.Context) {
	inv, ok := h.autonomyManager(c)
	if !ok {
		return
	}
	repo := h.AITools.Autonomy
	ctx := c.Request.Context()
	p, err := repo.Policy(ctx, inv.OrgID)
	if err != nil {
		errx.JSON(c, errx.New(errx.Internal, "Could not read agent settings."))
		return
	}
	ids, err := repo.Identities(ctx, inv.OrgID)
	if err != nil {
		errx.JSON(c, errx.New(errx.Internal, "Could not read agents."))
		return
	}
	recent, err := repo.Recent(ctx, inv.OrgID)
	if err != nil {
		errx.JSON(c, errx.New(errx.Internal, "Could not read agent history."))
		return
	}
	reserved, err := repo.MonthReserved(ctx, inv.OrgID)
	if err != nil {
		errx.JSON(c, errx.New(errx.Internal, "Could not read agent budget."))
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": gin.H{"org_id": inv.OrgID, "policy": p, "identities": ids, "recent": recent, "reserved_micros": reserved}})
}

func (h *Handler) SaveAgentAutonomy(c *gin.Context) {
	inv, ok := h.autonomyManager(c)
	if !ok {
		return
	}
	var body struct {
		OrgID  string             `json:"org_id"`
		Policy models.AgentPolicy `json:"policy"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(c.Writer, c.Request.Body, 256<<10))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&body) != nil || body.OrgID != inv.OrgID.String() {
		errx.JSON(c, errx.New(errx.BadRequest, "Check the workspace and settings, then try again."))
		return
	}
	if err := body.Policy.Validate(); err != nil {
		errx.JSON(c, errx.New(errx.BadRequest, err.Error()))
		return
	}
	ctx := c.Request.Context()
	p, err := h.AITools.Autonomy.Save(ctx, inv.OrgID, inv.UserID, body.Policy)
	if errors.Is(err, repository.ErrAgentPolicyChanged) {
		errx.JSON(c, errx.New(errx.Conflict, err.Error()))
		return
	}
	if err != nil {
		errx.JSON(c, errx.New(errx.Internal, "Could not save agent settings."))
		return
	}
	if h.AuditService != nil {
		h.AuditService.LogAction(ctx, inv.OrgID, inv.UserID, models.AuditActionUpdate, models.AuditEntityAIToolPolicy, nil, inv.IP, inv.UserAgent, nil, map[string]string{"mode": p.Mode, "paused": strconv.FormatBool(p.Paused), "revision": strconv.FormatInt(p.Revision, 10), "monthly_micros": strconv.FormatInt(p.MonthlyMicros, 10)})
	}
	c.JSON(http.StatusOK, gin.H{"data": p})
}
