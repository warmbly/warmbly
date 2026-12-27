package handler

import (
	"errors"
	"io"
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

func (h *Handler) CreateSequence(c *gin.Context) {
	switch c.DefaultQuery("link", "false") {
	case "true":
		h.createSequence(c, true)
	case "false":
		h.createSequence(c, false)
	default:
		errx.Handle(c, errx.New(errx.BadRequest, "link must be true or false."))
	}
}

// A distinct path prevents an older server from silently creating a detached step.
func (h *Handler) AppendSequence(c *gin.Context) {
	h.createSequence(c, true)
}

func (h *Handler) createSequence(c *gin.Context, link bool) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	id := c.Param("id")

	// The body is optional: the same fields as PATCH, applied to the new step.
	var data models.UpdateSequence
	if err := c.ShouldBindJSON(&data); err != nil && !errors.Is(err, io.EOF) {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	if xerr := restrictedStepAllowed(c, &data); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	if xerr := h.restrictedPoolAllowed(c, *orgID, id); xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	var resp *models.Sequence
	var err *errx.Error
	if link {
		resp, err = h.SequenceService.Append(c.Request.Context(), orgID.String(), id, &data)
	} else {
		resp, err = h.SequenceService.Create(c.Request.Context(), orgID.String(), id)
	}
	if err != nil {
		errx.Handle(c, err)
		return
	}
	if !link && data != (models.UpdateSequence{}) {
		updated, uerr := h.SequenceService.Update(c.Request.Context(), orgID.String(), id, resp.ID.String(), &data)
		if uerr != nil {
			// A refused body leaves no blank step behind.
			_ = h.SequenceService.Delete(c.Request.Context(), orgID.String(), id, resp.ID.String())
			errx.Handle(c, uerr)
			return
		}
		resp = updated
	}

	h.auditOrg(c, models.AuditActionCreate, models.AuditEntitySequence, &resp.ID, nil, map[string]string{"campaign_id": id})

	c.JSON(http.StatusOK, resp)
}

func (h *Handler) GetSequences(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	id := c.Param("id")

	resp, err := h.SequenceService.Get(c.Request.Context(), orgID.String(), id)
	if err != nil {
		errx.Handle(c, err)
		return
	}

	c.JSON(http.StatusOK, resp)
}

func (h *Handler) UpdateSequence(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	id := c.Param("id")
	sequenceID := c.Param("sid")

	var data models.UpdateSequence

	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	if xerr := restrictedStepAllowed(c, &data); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	if xerr := h.restrictedPoolAllowed(c, *orgID, id); xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	resp, err := h.SequenceService.Update(c.Request.Context(), orgID.String(), id, sequenceID, &data)
	if err != nil {
		errx.Handle(c, err)
		return
	}

	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntitySequence, &resp.ID, nil, map[string]string{"campaign_id": id})

	c.JSON(http.StatusOK, resp)
}

// PatchSequenceLayout persists only the canvas coordinates of a campaign's
// steps so a teammate's arrangement "sticks" across visits. Like the automation
// layout endpoint it is written continuously as steps are dragged (the live
// cursor/drag stream is the realtime half), so it is deliberately NOT audited
// and does not bump updated_at: a reposition is cosmetic and must not spam the
// audit log or read as a content change. Retries are naturally safe (positions
// are last-write-wins), so no Idempotency-Key is required.
func (h *Handler) PatchSequenceLayout(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}
	id := c.Param("id")

	var data models.SequenceLayout
	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	if len(data.Positions) > 1000 {
		errx.JSON(c, errx.New(errx.BadRequest, "too many positions"))
		return
	}
	if err := h.SequenceService.UpdateLayout(c.Request.Context(), orgID.String(), id, data.Positions); err != nil {
		errx.Handle(c, err)
		return
	}
	c.JSON(http.StatusOK, gin.H{"ok": true})
}

// ReorderSteps puts a campaign's steps in the order given. The body names every
// step once, so a retry writes the same result. It changes what contacts receive, so it is audited.
func (h *Handler) ReorderSteps(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	id := c.Param("id")

	var body struct {
		StepIDs []string `json:"step_ids"`
	}
	if err := c.ShouldBindJSON(&body); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	if len(body.StepIDs) == 0 {
		errx.Handle(c, errx.ErrSequenceOrder)
		return
	}
	if xerr := h.restrictedPoolAllowed(c, *orgID, id); xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	resp, err := h.SequenceService.ReorderSteps(c.Request.Context(), orgID.String(), id, body.StepIDs)
	if err != nil {
		errx.Handle(c, err)
		return
	}

	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntitySequence, &resp.ID, nil, map[string]string{
		"campaign_id": id,
		"order":       strings.Join(body.StepIDs, ","),
	})

	c.JSON(http.StatusOK, resp)
}

func (h *Handler) DeleteSequence(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	id := c.Param("id")
	sequenceID := c.Param("sid")

	if xerr := h.restrictedPoolAllowed(c, *orgID, id); xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	if err := h.SequenceService.Delete(c.Request.Context(), orgID.String(), id, sequenceID); err != nil {
		errx.Handle(c, err)
		return
	}

	if sid, perr := uuid.Parse(sequenceID); perr == nil {
		h.auditOrg(c, models.AuditActionDelete, models.AuditEntitySequence, &sid, nil, map[string]string{"campaign_id": id})
	} else {
		h.auditOrg(c, models.AuditActionDelete, models.AuditEntitySequence, nil, nil, map[string]string{"campaign_id": id})
	}

	c.Status(http.StatusOK)
}
