package handler

import (
	"net/http"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

// maxGrantRecoveryBody bounds one sealed token; provider tokens are a few kilobytes.
const maxGrantRecoveryBody = 256 << 10

// InternalParkGrant keeps a refreshed mailbox token exactly as the worker sealed it; the consumer opens and stores it. A repeat converges on the newest token.
func (h *Handler) InternalParkGrant(c *gin.Context) {
	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, maxGrantRecoveryBody)
	var request models.GrantRecoveryRequest
	if c.ShouldBindJSON(&request) != nil || request.EmailID == uuid.Nil || request.SealedTokens == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": "email_id and sealed_tokens are required"})
		return
	}
	if !h.nodeMailbox(c, "worker.grant_recovery", http.StatusNotFound, uuid.Nil, request.EmailID) {
		return
	}
	if h.GrantRecovery == nil {
		c.Status(http.StatusServiceUnavailable)
		return
	}
	if err := h.GrantRecovery.ParkGrant(c.Request.Context(), request.EmailID, request.SealedTokens, request.ExpiresAt); err != nil {
		errx.JSON(c, errx.New(errx.Internal, err.Error()))
		return
	}
	c.Status(http.StatusNoContent)
}
