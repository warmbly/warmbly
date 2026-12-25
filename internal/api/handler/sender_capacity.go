package handler

import (
	"net/http"
	"slices"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

func (h *Handler) SenderCapacity(c *gin.Context) {
	org := middleware.GetOrganizationID(c)
	if org == nil {
		errx.JSON(c, errx.ErrNoOrganization)
		return
	}
	var in models.CapacityQuery
	if err := c.ShouldBindQuery(&in); err != nil {
		errx.JSON(c, errx.New(errx.BadRequest, "Check the allocation settings."))
		return
	}
	if in.CampaignID != "" {
		id, err := uuid.Parse(in.CampaignID)
		if err != nil || !middleware.CampaignAllowed(c, id) {
			errx.JSON(c, errx.ErrNotFound)
			return
		}
	}
	if in.AccountID != "" {
		id, err := uuid.Parse(in.AccountID)
		if err != nil || !middleware.EmailAccountAllowed(c, id) {
			errx.JSON(c, errx.ErrNotFound)
			return
		}
	}
	out, xerr := h.CampaignService.SenderCapacity(c.Request.Context(), *org, in)
	if xerr != nil {
		errx.JSON(c, xerr)
		return
	}
	out.Senders = slices.DeleteFunc(out.Senders, func(a models.SenderDay) bool { return !middleware.EmailAccountAllowed(c, a.AccountID) })
	unrestricted := middleware.AllowedCampaigns(c) == nil
	for i := range out.Senders {
		a := &out.Senders[i]
		a.Campaigns = slices.DeleteFunc(a.Campaigns, func(row models.SenderCampaign) bool { return !middleware.CampaignAllowed(c, row.CampaignID) })
		a.Queue = slices.DeleteFunc(a.Queue, func(row models.SenderAction) bool { return !middleware.CampaignAllowed(c, row.CampaignID) })
		// Only describe the whole campaign pool to users who can see it.
		if unrestricted && a.Reason == "" {
			switch {
			case len(a.Campaigns) == 0:
				a.Reason = "No active campaigns use this mailbox."
			case len(a.Queue) == 0:
				a.Reason = "No more eligible sends today."
			}
		}
	}
	c.JSON(http.StatusOK, out)
}
