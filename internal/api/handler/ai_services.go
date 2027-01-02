package handler

import (
	"net/http"

	"github.com/gin-gonic/gin"
)

// AIServices names the outside services this instance's AI features use, so an
// app can say where content goes before it asks a person to allow it.
type AIServices struct {
	// Models are the services whose models read the content.
	Models []string `json:"models"`
	// Web are the services that search the web and read pages.
	Web []string `json:"web"`
}

// ListAIServices answers with empty lists for what the operator runs themselves.
func (h *Handler) ListAIServices(c *gin.Context) {
	c.JSON(http.StatusOK, h.AIServices)
}
