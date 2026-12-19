package handler

import (
	"io"
	"net/http"

	"github.com/gin-gonic/gin"
)

// PartnerClick accepts only the marketing site's plain-text link key, without credentials.
func (h *Handler) PartnerClick(c *gin.Context) {
	origin := c.GetHeader("Origin")
	if origin != "https://warmbly.com" && origin != "https://www.warmbly.com" {
		c.Status(http.StatusForbidden)
		return
	}
	c.Header("Access-Control-Allow-Origin", origin)
	c.Header("Vary", "Origin")
	key, err := io.ReadAll(http.MaxBytesReader(c.Writer, c.Request.Body, 255))
	if err != nil {
		c.Status(http.StatusBadRequest)
		return
	}
	id, err := h.PartnerProgram.RecordClick(c.Request.Context(), string(key))
	if err != nil || id == "" {
		c.Status(http.StatusNoContent)
		return
	}
	c.JSON(http.StatusOK, gin.H{"clickId": id})
}
