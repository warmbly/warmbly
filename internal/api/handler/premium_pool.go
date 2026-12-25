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

func (h *Handler) premiumPoolOrg(c *gin.Context) (uuid.UUID, bool) {
	if h.PremiumPoolService == nil {
		errx.JSON(c, errx.NewWithIdentifier(errx.Conflict, "premium_pool_unavailable", "The Premium pool is not offered on this instance."))
		return uuid.Nil, false
	}
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.JSON(c, errx.New(errx.BadRequest, "no organization selected"))
		return uuid.Nil, false
	}
	return *orgID, true
}

// GetPremiumPool returns the workspace's Premium pool: size, slots, use and prices.
func (h *Handler) GetPremiumPool(c *gin.Context) {
	orgID, ok := h.premiumPoolOrg(c)
	if !ok {
		return
	}
	st, xerr := h.PremiumPoolService.Status(c.Request.Context(), orgID)
	if xerr != nil {
		errx.JSON(c, xerr)
		return
	}
	respondPremiumPoolStatus(c, st)
}

func respondPremiumPoolStatus(c *gin.Context, st *models.PremiumPoolStatus) {
	// Older dashboards always price extra blocks and render every size as a mailbox count.
	if c.Query("catalog") != "2" && st.Available {
		st.Available, st.Purchasable = false, false
		st.Reason = "Reload Billing to see the current Premium pool prices."
		st.Sizes = []models.PremiumPoolSizeOffer{}
		st.Block, st.BlockCents = models.PremiumPoolLegacyBlock, models.PremiumPoolLegacyBlockCents
	}
	c.JSON(http.StatusOK, st)
}

// PreviewPremiumPool prices a size change without making it.
func (h *Handler) PreviewPremiumPool(c *gin.Context) {
	orgID, ok := h.premiumPoolOrg(c)
	if !ok {
		return
	}
	size, err := strconv.Atoi(c.Query("size"))
	if err != nil {
		errx.JSON(c, errx.NewWithIdentifier(errx.BadRequest, "premium_pool_invalid_size", "size must be a whole number of mailboxes."))
		return
	}
	preview, xerr := h.PremiumPoolService.Preview(c.Request.Context(), orgID, size)
	if xerr != nil {
		errx.JSON(c, xerr)
		return
	}
	c.JSON(http.StatusOK, preview)
}

type setPremiumPoolRequest struct {
	Size                *int   `json:"size" binding:"required"`
	ExpectedChargeCents *int64 `json:"expected_charge_cents"`
}

// SetPremiumPool changes the workspace's Premium pool size and charges for it.
func (h *Handler) SetPremiumPool(c *gin.Context) {
	orgID, ok := h.premiumPoolOrg(c)
	if !ok {
		return
	}
	var req setPremiumPoolRequest
	if err := c.ShouldBindJSON(&req); err != nil || req.Size == nil {
		errx.JSON(c, errx.NewWithIdentifier(errx.BadRequest, "premium_pool_invalid_size", "size is required."))
		return
	}
	st, xerr := h.PremiumPoolService.SetSize(c.Request.Context(), orgID, *req.Size, req.ExpectedChargeCents)
	if xerr != nil {
		errx.JSON(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntitySubscription, nil, map[string]string{"premium_pool_size": strconv.Itoa(*req.Size)}, nil)
	respondPremiumPoolStatus(c, st)
}

type setPremiumPoolPreferenceRequest struct {
	Preference string `json:"preference" binding:"required"`
}

// SetEmailPremiumPoolPreference records whether a mailbox should take a Premium pool slot.
func (h *Handler) SetEmailPremiumPoolPreference(c *gin.Context) {
	orgID, ok := h.premiumPoolOrg(c)
	if !ok {
		return
	}
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		errx.JSON(c, errx.New(errx.BadRequest, "invalid mailbox id"))
		return
	}
	var req setPremiumPoolPreferenceRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.JSON(c, errx.NewWithIdentifier(errx.BadRequest, "invalid_premium_pool_preference", "Preference must be auto, prefer or never."))
		return
	}
	if xerr := h.PremiumPoolService.SetPreference(c.Request.Context(), orgID, id, req.Preference); xerr != nil {
		errx.JSON(c, xerr)
		return
	}
	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityEmailAccount, &id, map[string]string{"premium_pool_preference": req.Preference}, nil)
	c.JSON(http.StatusOK, gin.H{"id": id, "premium_pool_preference": req.Preference})
}

// AdminWarmupTiers is the operator's readout of the three warmup tiers and the traffic between them.
func (h *Handler) AdminWarmupTiers(c *gin.Context) {
	if h.PremiumPoolService == nil {
		errx.JSON(c, errx.New(errx.ServiceUnavailable, "warmup tiers are unavailable"))
		return
	}
	tiers, xerr := h.PremiumPoolService.Tiers(c.Request.Context())
	if xerr != nil {
		errx.JSON(c, xerr)
		return
	}
	c.JSON(http.StatusOK, tiers)
}
