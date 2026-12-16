package handler

import (
	"context"
	"net/http"
	"strconv"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

// BulkCampaignMax bounds one bulk campaign call.
const BulkCampaignMax = 100

// BulkLeadMax bounds one bulk lead hold call.
const BulkLeadMax = 500

type bulkCampaignRequest struct {
	CampaignIDs         []string `json:"campaign_ids" binding:"required"`
	AcknowledgeListRisk bool     `json:"acknowledge_list_risk"`
}

type bulkLeadHoldRequest struct {
	ContactIDs []string   `json:"contact_ids" binding:"required"`
	Until      *time.Time `json:"until"`
	Reason     string     `json:"reason"`
}

// bulkIDs parses and dedupes ids, refusing more than max and any the caller may not reach.
func bulkIDs(raw []string, field string, max int, allowed func(uuid.UUID) bool) ([]uuid.UUID, *errx.Error) {
	if len(raw) == 0 {
		return nil, errx.New(errx.BadRequest, field+" must name at least one id.")
	}
	if len(raw) > max {
		return nil, errx.New(errx.BadRequest, field+" can name at most "+strconv.Itoa(max)+" ids.")
	}
	out := make([]uuid.UUID, 0, len(raw))
	seen := make(map[uuid.UUID]struct{}, len(raw))
	for _, s := range raw {
		id, err := uuid.Parse(s)
		if err != nil {
			return nil, errx.ErrUuid
		}
		if _, dup := seen[id]; dup {
			continue
		}
		if allowed != nil && !allowed(id) {
			return nil, errx.New(errx.NotFound, "campaign not found")
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	return out, nil
}

// bulkCampaigns runs apply on each campaign and audits each success as the single route does, so webhooks fire per campaign.
func (h *Handler) bulkCampaigns(c *gin.Context, kind string, action models.AuditAction, apply func(ctx context.Context, orgID uuid.UUID, id uuid.UUID, req bulkCampaignRequest) *errx.Error) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrNoOrganization)
		return
	}
	var req bulkCampaignRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	ids, xerr := bulkIDs(req.CampaignIDs, "campaign_ids", BulkCampaignMax, func(id uuid.UUID) bool { return middleware.CampaignAllowed(c, id) })
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	res := h.runBulkMailboxes(c, ids, func(ctx context.Context, id uuid.UUID) *errx.Error {
		return apply(ctx, *orgID, id, req)
	})
	for _, r := range res.Results {
		if r.OK {
			id := r.ID
			h.auditOrg(c, action, models.AuditEntityCampaign, &id, nil, map[string]string{"bulk": kind})
		}
	}
	c.JSON(http.StatusOK, res)
}

// BulkStartCampaigns starts many campaigns through the single start path; a campaign already running answers in its row.
// POST /campaigns/bulk/start
func (h *Handler) BulkStartCampaigns(c *gin.Context) {
	h.bulkCampaigns(c, "start", models.AuditActionStart, func(ctx context.Context, orgID, id uuid.UUID, req bulkCampaignRequest) *errx.Error {
		if xerr := h.campaignPoolAllowed(c, orgID, id.String()); xerr != nil {
			return xerr
		}
		return h.CampaignService.StartCampaign(ctx, orgID, id.String(), models.StartCampaignOptions{AcknowledgeListRisk: req.AcknowledgeListRisk})
	})
}

// BulkStopCampaigns stops many campaigns; stopping is a state, so a retry converges.
// POST /campaigns/bulk/stop
func (h *Handler) BulkStopCampaigns(c *gin.Context) {
	h.bulkCampaigns(c, "stop", models.AuditActionStop, func(ctx context.Context, orgID, id uuid.UUID, _ bulkCampaignRequest) *errx.Error {
		return h.CampaignService.StopCampaign(ctx, orgID, id.String())
	})
}

// BulkDeleteCampaigns deletes many campaigns; one already gone answers not_found in its row.
// POST /campaigns/bulk/delete
func (h *Handler) BulkDeleteCampaigns(c *gin.Context) {
	h.bulkCampaigns(c, "delete", models.AuditActionDelete, func(ctx context.Context, orgID, id uuid.UUID, _ bulkCampaignRequest) *errx.Error {
		_, xerr := h.CampaignService.Delete(ctx, orgID, id.String())
		return xerr
	})
}

// bulkLeadHolds reads the request and runs apply on each of the campaign's leads.
func (h *Handler) bulkLeadHolds(c *gin.Context, kind string, action models.AuditAction, apply func(ctx context.Context, orgID, campaignID, contactID uuid.UUID, req bulkLeadHoldRequest) *errx.Error) {
	orgID, ok := requireOrgID(c)
	if !ok {
		return
	}
	campaignID, ok := parseUUIDParam(c, "id")
	if !ok {
		return
	}
	var req bulkLeadHoldRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	ids, xerr := bulkIDs(req.ContactIDs, "contact_ids", BulkLeadMax, nil)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	res := h.runBulkMailboxes(c, ids, func(ctx context.Context, id uuid.UUID) *errx.Error {
		return apply(ctx, orgID, campaignID, id, req)
	})
	if res.Succeeded > 0 {
		meta := bulkAuditMeta(kind, res)
		meta["campaign_id"] = campaignID.String()
		h.auditOrg(c, action, models.AuditEntityCampaignLead, nil, nil, meta)
	}
	c.JSON(http.StatusOK, res)
}

// BulkPauseCampaignLeads holds many leads of one campaign, as the single pause does; the hold is absolute, so a retry lands on the same rows.
// POST /campaigns/:id/leads/bulk/pause
func (h *Handler) BulkPauseCampaignLeads(c *gin.Context) {
	h.bulkLeadHolds(c, "pause", models.AuditActionPause, func(ctx context.Context, orgID, campaignID, contactID uuid.UUID, req bulkLeadHoldRequest) *errx.Error {
		_, xerr := h.CampaignService.PauseLead(ctx, orgID, campaignID, contactID, req.Until, req.Reason)
		return xerr
	})
}

// BulkResumeCampaignLeads lifts the hold on many leads of one campaign.
// POST /campaigns/:id/leads/bulk/resume
func (h *Handler) BulkResumeCampaignLeads(c *gin.Context) {
	h.bulkLeadHolds(c, "resume", models.AuditActionResume, func(ctx context.Context, orgID, campaignID, contactID uuid.UUID, _ bulkLeadHoldRequest) *errx.Error {
		return h.CampaignService.ResumeLead(ctx, orgID, campaignID, contactID)
	})
}
