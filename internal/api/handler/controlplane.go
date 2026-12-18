package handler

import (
	"net/http"
	"strconv"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

func controlPlaneOrg(c *gin.Context) (uuid.UUID, bool) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return uuid.Nil, false
	}
	return *orgID, true
}

func controlPlaneActor(c *gin.Context) *uuid.UUID {
	if id, err := middleware.GetUserUUID(c); err == nil {
		return &id
	}
	return nil
}

func controlPlaneCampaignID(c *gin.Context) (uuid.UUID, bool) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		errx.Handle(c, errx.New(errx.BadRequest, "invalid campaign id"))
		return uuid.Nil, false
	}
	return id, true
}

func controlPlaneDraftID(c *gin.Context) (uuid.UUID, bool) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		errx.Handle(c, errx.New(errx.BadRequest, "invalid draft id"))
		return uuid.Nil, false
	}
	return id, true
}

func (h *Handler) GetControlPlaneSettings(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	campaignID, ok := controlPlaneCampaignID(c)
	if !ok {
		return
	}
	out, xerr := h.ControlPlaneService.Settings(c.Request.Context(), orgID, campaignID)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, out)
}

func (h *Handler) UpdateControlPlaneSettings(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	campaignID, ok := controlPlaneCampaignID(c)
	if !ok {
		return
	}
	var in models.ControlPlaneSettingsInput
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	out, xerr := h.ControlPlaneService.UpdateSettings(c.Request.Context(), orgID, campaignID, controlPlaneActor(c), &in)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityControlPlaneSettings, &campaignID, nil, map[string]string{"scope": "controlplane"})
	c.JSON(http.StatusOK, out)
}

func (h *Handler) ListControlPlaneDrafts(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	limit, _ := strconv.Atoi(c.DefaultQuery("limit", "2000"))
	out, xerr := h.ControlPlaneService.ListDrafts(c.Request.Context(), orgID, models.ControlPlaneDraftFilter{
		CampaignID: c.Query("campaign_id"), ReviewState: c.Query("review_state"),
		QualityState: c.Query("quality_state"), Search: c.Query("q"), Limit: limit,
	})
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": out})
}

func (h *Handler) CreateControlPlaneDraft(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	var in models.ControlPlaneDraftInput
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	out, xerr := h.ControlPlaneService.CreateDraft(c.Request.Context(), orgID, controlPlaneActor(c), &in)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionCreate, models.AuditEntityControlPlaneDraft, &out.ID, nil, map[string]string{
		"campaign_id": out.CampaignID.String(), "source": out.Source, "step_index": strconv.Itoa(out.StepIndex),
	})
	c.JSON(http.StatusOK, out)
}

func (h *Handler) GetControlPlaneDraft(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	id, ok := controlPlaneDraftID(c)
	if !ok {
		return
	}
	out, xerr := h.ControlPlaneService.GetDraft(c.Request.Context(), orgID, id)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, out)
}

func (h *Handler) UpdateControlPlaneDraft(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	id, ok := controlPlaneDraftID(c)
	if !ok {
		return
	}
	var in models.ControlPlaneDraftUpdate
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	out, xerr := h.ControlPlaneService.UpdateDraft(c.Request.Context(), orgID, controlPlaneActor(c), id, &in)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	meta := map[string]string{"campaign_id": out.CampaignID.String()}
	if out.CurrentRevision != nil {
		meta["revision_id"] = out.CurrentRevision.ID.String()
		meta["revision_no"] = strconv.Itoa(out.CurrentRevision.RevisionNo)
	}
	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityControlPlaneDraft, &out.ID, nil, meta)
	c.JSON(http.StatusOK, out)
}

func (h *Handler) ApproveControlPlaneDraft(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	id, ok := controlPlaneDraftID(c)
	if !ok {
		return
	}
	var in models.ControlPlaneApproveInput
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	if draft, derr := h.ControlPlaneService.GetDraft(c.Request.Context(), orgID, id); derr == nil && draft != nil && draft.CurrentRevision != nil && h.TypeSafe != nil {
		bodyHTML := ""
		if draft.CurrentRevision.BodyHTML != nil {
			bodyHTML = *draft.CurrentRevision.BodyHTML
		}
		verdict := h.copyJudgment(c.Request.Context(), orgID, analyzeTemplateRequest{
			Subject: draft.CurrentRevision.Subject, BodyHTML: bodyHTML, BodyPlain: draft.CurrentRevision.BodyText,
		})
		if verdict != nil && (verdict.ReadsAsBulk() || verdict.LacksClearAsk()) && !in.AcknowledgeWarnings {
			errx.JSON(c, errx.NewWithIdentifier(errx.BadRequest, "judge_blocked",
				"The copy judge blocked this revision: "+verdict.Summary()+". Edit it or acknowledge the warning."))
			return
		}
	}
	out, xerr := h.ControlPlaneService.Approve(c.Request.Context(), orgID, controlPlaneActor(c), id, &in)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	meta := map[string]string{"campaign_id": out.CampaignID.String()}
	if out.Approval != nil {
		meta["approval_id"] = out.Approval.ID.String()
		meta["fingerprint"] = out.Approval.ApprovalFingerprint
	}
	h.auditOrg(c, models.AuditActionApprove, models.AuditEntityControlPlaneDraft, &out.ID, nil, meta)
	c.JSON(http.StatusOK, out)
}

func (h *Handler) RejectControlPlaneDraft(c *gin.Context) {
	h.decideControlPlaneDraft(c, models.ControlPlaneRejected)
}

func (h *Handler) RequestControlPlaneRevision(c *gin.Context) {
	h.decideControlPlaneDraft(c, models.ControlPlaneRevisionRequested)
}

func (h *Handler) decideControlPlaneDraft(c *gin.Context, state string) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	id, ok := controlPlaneDraftID(c)
	if !ok {
		return
	}
	var in models.ControlPlaneRejectInput
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	out, xerr := h.ControlPlaneService.Decide(c.Request.Context(), orgID, controlPlaneActor(c), id, state, &in)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	action := models.AuditActionReject
	if state == models.ControlPlaneRevisionRequested {
		action = models.AuditActionRequestRevision
	}
	h.auditOrg(c, action, models.AuditEntityControlPlaneDraft, &out.ID, nil, map[string]string{
		"campaign_id": out.CampaignID.String(), "reason": in.Reason,
	})
	c.JSON(http.StatusOK, out)
}

func (h *Handler) GetControlPlaneEligibility(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	id, ok := controlPlaneDraftID(c)
	if !ok {
		return
	}
	out, xerr := h.ControlPlaneService.Eligibility(c.Request.Context(), orgID, id)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, out)
}

func (h *Handler) GetControlPlaneCoverage(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	campaignID, ok := controlPlaneCampaignID(c)
	if !ok {
		return
	}
	step, _ := strconv.Atoi(c.DefaultQuery("step_index", "1"))
	total, approved, xerr := h.ControlPlaneService.Coverage(c.Request.Context(), orgID, campaignID, step)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, gin.H{"step_index": step, "total": total, "approved": approved})
}

func (h *Handler) OverrideControlPlaneRisk(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	id, ok := controlPlaneDraftID(c)
	if !ok {
		return
	}
	var in models.ControlPlaneRiskOverrideInput
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	out, xerr := h.ControlPlaneService.RiskOverride(c.Request.Context(), orgID, controlPlaneActor(c), id, &in)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionCreate, models.AuditEntityControlPlaneRiskOverride, &out.ID, nil, map[string]string{
		"draft_id": out.DraftID.String(), "expires_at": out.ExpiresAt.Format(time.RFC3339), "reason": out.Reason,
	})
	c.JSON(http.StatusOK, out)
}

func (h *Handler) RevokeControlPlaneRisk(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	id, ok := controlPlaneDraftID(c)
	if !ok {
		return
	}
	if xerr := h.ControlPlaneService.RevokeRiskOverride(c.Request.Context(), orgID, controlPlaneActor(c), id); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionRevoke, models.AuditEntityControlPlaneRiskOverride, &id, nil, nil)
	c.Status(http.StatusNoContent)
}

func (h *Handler) BulkApproveControlPlaneDrafts(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	var in models.ControlPlaneBulkApproveInput
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	blocked := map[uuid.UUID]string{}
	allowed := make([]models.ControlPlaneBulkApproveItem, 0, len(in.Items))
	for _, item := range in.Items {
		if h.TypeSafe == nil {
			allowed = append(allowed, item)
			continue
		}
		draft, derr := h.ControlPlaneService.GetDraft(c.Request.Context(), orgID, item.DraftID)
		if derr != nil || draft == nil || draft.CurrentRevision == nil {
			allowed = append(allowed, item)
			continue
		}
		bodyHTML := ""
		if draft.CurrentRevision.BodyHTML != nil {
			bodyHTML = *draft.CurrentRevision.BodyHTML
		}
		verdict := h.copyJudgment(c.Request.Context(), orgID, analyzeTemplateRequest{
			Subject: draft.CurrentRevision.Subject, BodyHTML: bodyHTML, BodyPlain: draft.CurrentRevision.BodyText,
		})
		if verdict != nil && (verdict.ReadsAsBulk() || verdict.LacksClearAsk()) {
			blocked[item.DraftID] = "copy judge: " + verdict.Summary()
			continue
		}
		allowed = append(allowed, item)
	}
	byID := map[uuid.UUID]models.ControlPlaneBulkApproveResult{}
	if len(allowed) > 0 {
		res, xerr := h.ControlPlaneService.BulkApprove(c.Request.Context(), orgID, controlPlaneActor(c), &models.ControlPlaneBulkApproveInput{Items: allowed})
		if xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		for _, row := range res {
			byID[row.DraftID] = row
		}
	}
	out := make([]models.ControlPlaneBulkApproveResult, 0, len(in.Items))
	approved := 0
	for _, item := range in.Items {
		if reason, ok := blocked[item.DraftID]; ok {
			out = append(out, models.ControlPlaneBulkApproveResult{DraftID: item.DraftID, Status: "failed", Error: reason})
			continue
		}
		row := byID[item.DraftID]
		if row.Status == "approved" {
			approved++
		}
		out = append(out, row)
	}
	h.auditOrg(c, models.AuditActionApprove, models.AuditEntityControlPlaneDraft, nil, nil, map[string]string{
		"scope": "bulk", "requested": strconv.Itoa(len(out)), "approved": strconv.Itoa(approved),
	})
	c.JSON(http.StatusOK, gin.H{"data": out})
}

func (h *Handler) IngestControlPlaneDraft(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	var in models.ControlPlaneDraftInput
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	out, xerr := h.ControlPlaneService.Ingest(c.Request.Context(), orgID, controlPlaneActor(c), &in)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	status := http.StatusCreated
	if out.Duplicate {
		status = http.StatusOK
	}
	h.auditOrg(c, models.AuditActionImport, models.AuditEntityControlPlaneDraft, &out.Draft.ID, nil, map[string]string{
		"campaign_id": out.Draft.CampaignID.String(), "duplicate": strconv.FormatBool(out.Duplicate),
		"source_system": out.Draft.SourceSystem, "source_external_id": out.Draft.SourceExternalID,
	})
	c.JSON(status, out)
}

func (h *Handler) ListControlPlanePolicies(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	out, xerr := h.ControlPlaneService.ListPolicies(c.Request.Context(), orgID, c.Query("kind"))
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": out})
}

func (h *Handler) CreateControlPlanePolicy(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	var in models.ControlPlanePolicyInput
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	out, xerr := h.ControlPlaneService.CreatePolicy(c.Request.Context(), orgID, controlPlaneActor(c), &in)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionCreate, models.AuditEntityControlPlanePolicy, &out.ID, nil, map[string]string{
		"kind": out.Kind, "name": out.Name, "version": strconv.Itoa(out.Version),
	})
	c.JSON(http.StatusCreated, out)
}

func (h *Handler) PublishControlPlaneArtifact(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	var in models.ControlPlaneArtifactInput
	if err := c.ShouldBindJSON(&in); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	out, xerr := h.ControlPlaneService.PublishArtifact(c.Request.Context(), orgID, controlPlaneActor(c), &in)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionCreate, models.AuditEntityControlPlaneArtifact, &out.Artifact.ID, nil, nil)
	c.JSON(http.StatusCreated, out)
}

func (h *Handler) RevokeControlPlaneArtifact(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	id, err := uuid.Parse(c.Param("artifactId"))
	if err != nil {
		errx.Handle(c, errx.New(errx.BadRequest, "invalid artifact id"))
		return
	}
	actor := controlPlaneActor(c)
	if actor == nil {
		errx.Handle(c, errx.ErrForbidden)
		return
	}
	if xerr := h.ControlPlaneService.RevokeArtifact(c.Request.Context(), orgID, *actor, id); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionRevoke, models.AuditEntityControlPlaneArtifact, &id, nil, nil)
	c.Status(http.StatusNoContent)
}

func (h *Handler) PublicControlPlaneArtifact(c *gin.Context) {
	art, xerr := h.ControlPlaneService.ArtifactByToken(c.Request.Context(), c.Param("token"))
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	if art == nil {
		c.Status(http.StatusNotFound)
		return
	}
	c.Header("Content-Security-Policy", "sandbox; default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'")
	c.Header("X-Robots-Tag", "noindex, nofollow")
	c.Header("Referrer-Policy", "no-referrer")
	c.Header("Cache-Control", "no-store")
	c.Header("X-Content-Type-Options", "nosniff")
	c.Data(http.StatusOK, "text/html; charset=utf-8", []byte(art.HTML))
}

func (h *Handler) GetControlPlaneMetrics(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	campaignID, ok := controlPlaneCampaignID(c)
	if !ok {
		return
	}
	window, _ := strconv.Atoi(c.DefaultQuery("window_days", "30"))
	out, xerr := h.ControlPlaneService.Metrics(c.Request.Context(), orgID, campaignID, window)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, out)
}

func (h *Handler) EvaluateControlPlaneDraft(c *gin.Context) {
	orgID, ok := controlPlaneOrg(c)
	if !ok {
		return
	}
	id, ok := controlPlaneDraftID(c)
	if !ok {
		return
	}
	draft, xerr := h.ControlPlaneService.GetDraft(c.Request.Context(), orgID, id)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	if draft.CurrentRevision == nil {
		errx.Handle(c, errx.New(errx.Conflict, "draft has no current revision"))
		return
	}
	bodyHTML := ""
	if draft.CurrentRevision.BodyHTML != nil {
		bodyHTML = *draft.CurrentRevision.BodyHTML
	}
	verdict := h.copyJudgment(c.Request.Context(), orgID, analyzeTemplateRequest{
		Subject: draft.CurrentRevision.Subject, BodyHTML: bodyHTML, BodyPlain: draft.CurrentRevision.BodyText,
	})
	if verdict == nil {
		errx.Handle(c, errx.New(errx.ServiceUnavailable, "copy judge is not available"))
		return
	}
	c.JSON(http.StatusOK, gin.H{
		"verdict": verdict.Summary(), "reads_as": verdict.ReadsAs, "personalization": verdict.Personalization,
		"ask": verdict.Ask, "spam_claim": verdict.SpamClaim, "confidence": verdict.Confidence,
		"blocked": verdict.ReadsAsBulk() || verdict.LacksClearAsk(),
	})
}
