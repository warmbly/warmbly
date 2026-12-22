package handler

import (
	"net/http"
	"strconv"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

func (h *Handler) MarkExternalReply(c *gin.Context) {
	org, campaign, contact, ok := leadHoldParams(c)
	if !ok {
		return
	}
	change := models.ExternalReplyChange{OrganizationID: org, CampaignID: campaign, ContactIDs: []uuid.UUID{contact}}
	if err := c.ShouldBindJSON(&change.Input); err != nil {
		errx.JSON(c, errx.InvalidBody(err))
		return
	}
	h.changeExternalReplies(c, change)
}

func (h *Handler) BulkMarkExternalReplies(c *gin.Context) {
	org, ok := requireOrgID(c)
	if !ok {
		return
	}
	campaign, ok := parseUUIDParam(c, "id")
	if !ok {
		return
	}
	var req struct {
		models.ExternalReplyInput
		ContactIDs []string `json:"contact_ids" binding:"required"`
	}
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.JSON(c, errx.InvalidBody(err))
		return
	}
	ids, xerr := bulkIDs(req.ContactIDs, "contact_ids", BulkLeadMax, nil)
	if xerr != nil {
		errx.JSON(c, xerr)
		return
	}
	h.changeExternalReplies(c, models.ExternalReplyChange{OrganizationID: org, CampaignID: campaign, ContactIDs: ids, Input: req.ExternalReplyInput})
}

func (h *Handler) UndoExternalReply(c *gin.Context) {
	org, campaign, contact, ok := leadHoldParams(c)
	if !ok {
		return
	}
	reply, ok := parseUUIDParam(c, "replyId")
	if !ok {
		return
	}
	h.changeExternalReplies(c, models.ExternalReplyChange{OrganizationID: org, CampaignID: campaign, ContactIDs: []uuid.UUID{contact}, UndoID: &reply})
}

func (h *Handler) changeExternalReplies(c *gin.Context, change models.ExternalReplyChange) {
	if !middleware.CampaignAllowed(c, change.CampaignID) {
		errx.JSON(c, errx.ErrNotFound)
		return
	}
	userID, err := middleware.GetUserUUID(c)
	if err != nil || userID == uuid.Nil {
		errx.JSON(c, errx.ErrUnauthorized)
		return
	}
	change.UserID = userID
	if change.UndoID == nil && change.Input.StopScope == "" {
		change.Input.StopScope = "campaign"
	}
	change.Restricted = middleware.IsScopeRestricted(c)
	changed, xerr := h.CampaignService.ChangeExternalReplies(c.Request.Context(), change)
	if xerr != nil {
		errx.JSON(c, xerr)
		return
	}
	if changed > 0 {
		kind := "external_reply"
		if change.UndoID != nil {
			kind = "undo_external_reply"
		}
		var id *uuid.UUID
		if len(change.ContactIDs) == 1 {
			id = &change.ContactIDs[0]
		}
		h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityCampaignLead, id, nil, map[string]string{
			"campaign_id": change.CampaignID.String(), "action": kind, "count": strconv.Itoa(changed), "source": change.Input.Source, "stop_scope": change.Input.StopScope,
		})
	}
	c.JSON(http.StatusOK, gin.H{"changed": changed})
}
