package handler

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"strconv"
	"sync/atomic"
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
	// ContactIDs is required unless expected_holds is sent, which then names the leads on its own.
	ContactIDs []string   `json:"contact_ids"`
	Until      *time.Time `json:"until"`
	Reason     string     `json:"reason"`
	// ExpectedHolds, when present, names the reviewed effective hold of exactly the leads written.
	ExpectedHolds []bulkExpectedLeadHold `json:"expected_holds"`
}

// bulkExpectedLeadHold is one lead's reviewed effective hold; hold must be present, null meaning none.
type bulkExpectedLeadHold struct {
	ContactID string          `json:"contact_id"`
	Hold      json.RawMessage `json:"hold"`
}

type bulkLeadHoldReadRequest struct {
	ContactIDs []string `json:"contact_ids" binding:"required"`
}

// bulkLeadHoldRead is one requested contact: lead false when it is not a lead of the campaign, hold absent when free.
type bulkLeadHoldRead struct {
	ContactID string           `json:"contact_id"`
	Lead      bool             `json:"lead"`
	Hold      *models.LeadHold `json:"hold,omitempty"`
}

type bulkLeadHoldReadResponse struct {
	CampaignID string             `json:"campaign_id"`
	Results    []bulkLeadHoldRead `json:"results"`
}

// errBulkContactIDsRequired is the refusal an unguarded write without contact_ids has always answered.
var errBulkContactIDsRequired = errx.New(errx.BadRequest, "The request body is missing or has invalid fields: \"contact_ids\" is required.")

// bulkExpectedHoldIDs takes the lead ids, in order, from expected_holds sent without contact_ids; nothing is deduped silently.
func bulkExpectedHoldIDs(entries []bulkExpectedLeadHold) ([]uuid.UUID, *errx.Error) {
	if len(entries) == 0 {
		return nil, errx.New(errx.BadRequest, "expected_holds must name at least one lead.")
	}
	if len(entries) > BulkLeadMax {
		return nil, errx.New(errx.BadRequest, "expected_holds can name at most "+strconv.Itoa(BulkLeadMax)+" leads.")
	}
	ids := make([]uuid.UUID, 0, len(entries))
	seen := make(map[uuid.UUID]struct{}, len(entries))
	for _, e := range entries {
		id, err := uuid.Parse(e.ContactID)
		if err != nil {
			return nil, errx.New(errx.BadRequest, "expected_holds contact_id must be a valid id")
		}
		if _, dup := seen[id]; dup {
			return nil, errx.New(errx.BadRequest, "expected_holds names a contact more than once")
		}
		seen[id] = struct{}{}
		ids = append(ids, id)
	}
	return ids, nil
}

// bulkExpectedHolds parses expected_holds, which must name every id once and nothing else; all checks run before any write.
func bulkExpectedHolds(entries []bulkExpectedLeadHold, ids []uuid.UUID) (map[uuid.UUID]*models.LeadHold, *errx.Error) {
	out := make(map[uuid.UUID]*models.LeadHold, len(entries))
	for _, e := range entries {
		id, err := uuid.Parse(e.ContactID)
		if err != nil {
			return nil, errx.New(errx.BadRequest, "expected_holds contact_id must be a valid id")
		}
		if _, dup := out[id]; dup {
			return nil, errx.New(errx.BadRequest, "expected_holds names a contact more than once")
		}
		raw := bytes.TrimSpace(e.Hold)
		if len(raw) == 0 {
			return nil, errx.New(errx.BadRequest, "expected_holds hold is required; send null for a lead with no hold")
		}
		if bytes.Equal(raw, []byte("null")) {
			out[id] = nil
			continue
		}
		var h expectedLeadHold
		if err := json.Unmarshal(raw, &h); err != nil {
			return nil, errx.New(errx.BadRequest, "expected_holds hold must be a hold as the holds read answers it, or null")
		}
		if h.Since == nil {
			return nil, errx.New(errx.BadRequest, "expected_holds hold.since is required")
		}
		out[id] = &models.LeadHold{Since: *h.Since, Until: h.Until, Reason: h.Reason, Source: h.Source}
	}
	if len(out) != len(ids) {
		return nil, errx.New(errx.BadRequest, "expected_holds must name exactly the contact_ids")
	}
	for _, id := range ids {
		if _, ok := out[id]; !ok {
			return nil, errx.New(errx.BadRequest, "expected_holds must name exactly the contact_ids")
		}
	}
	return out, nil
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

// leadHoldApply changes one lead; expected is its reviewed hold when guarded. It reports whether it changed anything.
type leadHoldApply func(ctx context.Context, orgID, campaignID, contactID uuid.UUID, req bulkLeadHoldRequest, guarded bool, expected *models.LeadHold) (bool, *errx.Error)

// BulkGetCampaignLeadHolds reads the effective hold of many leads of one campaign in one query, writing nothing.
// POST /campaigns/:id/leads/bulk/holds
func (h *Handler) BulkGetCampaignLeadHolds(c *gin.Context) {
	orgID, ok := requireOrgID(c)
	if !ok {
		return
	}
	campaignID, ok := parseUUIDParam(c, "id")
	if !ok {
		return
	}
	var req bulkLeadHoldReadRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	ids, xerr := bulkIDs(req.ContactIDs, "contact_ids", BulkLeadMax, nil)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	holds, xerr := h.CampaignService.GetEffectiveLeadHolds(c.Request.Context(), orgID, campaignID, ids)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	res := bulkLeadHoldReadResponse{CampaignID: campaignID.String(), Results: make([]bulkLeadHoldRead, len(ids))}
	for i, id := range ids {
		hold, lead := holds[id]
		res.Results[i] = bulkLeadHoldRead{ContactID: id.String(), Lead: lead, Hold: hold}
	}
	c.JSON(http.StatusOK, res)
}

// bulkLeadHolds reads the request and runs apply on each of the campaign's leads.
func (h *Handler) bulkLeadHolds(c *gin.Context, kind string, action models.AuditAction, apply leadHoldApply) {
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
	guarded := req.ExpectedHolds != nil
	var ids []uuid.UUID
	var xerr *errx.Error
	switch {
	case req.ContactIDs != nil:
		ids, xerr = bulkIDs(req.ContactIDs, "contact_ids", BulkLeadMax, nil)
	case guarded:
		ids, xerr = bulkExpectedHoldIDs(req.ExpectedHolds)
	default:
		xerr = errBulkContactIDsRequired
	}
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	var expected map[uuid.UUID]*models.LeadHold
	if guarded {
		if expected, xerr = bulkExpectedHolds(req.ExpectedHolds, ids); xerr != nil {
			errx.Handle(c, xerr)
			return
		}
	}
	var changed atomic.Int64
	res := h.runBulkMailboxes(c, ids, func(ctx context.Context, id uuid.UUID) *errx.Error {
		did, xerr := apply(ctx, orgID, campaignID, id, req, guarded, expected[id])
		if did {
			changed.Add(1)
		}
		return xerr
	})
	// Guarded rows that found nothing to change succeed without being audited as changes.
	if (!guarded && res.Succeeded > 0) || changed.Load() > 0 {
		meta := bulkAuditMeta(kind, res)
		meta["campaign_id"] = campaignID.String()
		if guarded {
			meta["guarded"] = "true"
			meta["changed"] = strconv.FormatInt(changed.Load(), 10)
		}
		h.auditOrg(c, action, models.AuditEntityCampaignLead, nil, nil, meta)
	}
	c.JSON(http.StatusOK, res)
}

// BulkPauseCampaignLeads holds many leads of one campaign, as the single pause does; the hold is absolute, so a retry lands on the same rows.
// With expected_holds a lead is written only while its effective hold is exactly the reviewed one; a retry of a landed write answers lead_hold_changed or lead_already_held.
// POST /campaigns/:id/leads/bulk/pause
func (h *Handler) BulkPauseCampaignLeads(c *gin.Context) {
	h.bulkLeadHolds(c, "pause", models.AuditActionPause, func(ctx context.Context, orgID, campaignID, contactID uuid.UUID, req bulkLeadHoldRequest, guarded bool, expected *models.LeadHold) (bool, *errx.Error) {
		if guarded {
			_, xerr := h.CampaignService.PauseLeadIfHoldIs(ctx, orgID, campaignID, contactID, expected, req.Until, req.Reason)
			return xerr == nil, xerr
		}
		_, xerr := h.CampaignService.PauseLead(ctx, orgID, campaignID, contactID, req.Until, req.Reason)
		return xerr == nil, xerr
	})
}

// BulkResumeCampaignLeads lifts the hold on many leads of one campaign.
// With expected_holds only each reviewed ordinary hold is lifted; a lead reviewed as free succeeds only while it is still free.
// POST /campaigns/:id/leads/bulk/resume
func (h *Handler) BulkResumeCampaignLeads(c *gin.Context) {
	h.bulkLeadHolds(c, "resume", models.AuditActionResume, func(ctx context.Context, orgID, campaignID, contactID uuid.UUID, _ bulkLeadHoldRequest, guarded bool, expected *models.LeadHold) (bool, *errx.Error) {
		if guarded {
			return h.CampaignService.ResumeLeadIfHoldIs(ctx, orgID, campaignID, contactID, expected)
		}
		xerr := h.CampaignService.ResumeLead(ctx, orgID, campaignID, contactID)
		return xerr == nil, xerr
	})
}
