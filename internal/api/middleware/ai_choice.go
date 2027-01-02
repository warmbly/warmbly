package middleware

import (
	"strings"

	"github.com/gin-gonic/gin"

	"github.com/warmbly/warmbly/internal/pkg/aichoice"
)

// AIChoice skips the optional AI steps of a request sent with X-Warmbly-AI: off.
func AIChoice() gin.HandlerFunc {
	return func(c *gin.Context) {
		if strings.EqualFold(strings.TrimSpace(c.GetHeader(aichoice.Header)), "off") {
			c.Request = c.Request.WithContext(aichoice.Decline(c.Request.Context()))
		}
		c.Next()
	}
}
