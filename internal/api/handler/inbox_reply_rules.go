package handler

import (
	"net/url"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

func (h *Handler) authorizeInboxReplies(c *gin.Context, orgID uuid.UUID, req *models.UpdateOrganizationRequest) *errx.Error {
	rules := req.InboxReplyRules
	if rules == nil {
		return nil
	}
	for _, text := range []*string{&rules.Interested, &rules.Details, &rules.Meeting} {
		*text = strings.TrimSpace(*text)
		if utf8.RuneCountInString(*text) > 2000 || strings.IndexFunc(*text, func(r rune) bool {
			return unicode.IsControl(r) && r != '\n' && r != '\r' && r != '\t'
		}) >= 0 {
			return errx.New(errx.BadRequest, "Use up to 2,000 characters of plain text per automatic reply.")
		}
	}
	rules.BookingURL = strings.TrimSpace(rules.BookingURL)
	if (rules.Meeting == "") != (rules.BookingURL == "") {
		return errx.New(errx.BadRequest, "Provide both a meeting reply and a booking link.")
	}
	if rules.BookingURL != "" {
		u, err := url.Parse(rules.BookingURL)
		if err != nil || len(rules.BookingURL) > 2048 || u.Scheme != "https" || u.Hostname() == "" || u.User != nil ||
			strings.IndexFunc(rules.BookingURL, unicode.IsSpace) >= 0 || strings.ContainsRune(rules.BookingURL, '\\') {
			return errx.New(errx.BadRequest, "Use an HTTPS booking link without embedded credentials.")
		}
	}
	if (rules.StageID == nil) != (rules.PipelineID == nil) || !rules.Active() && rules.StageID != nil {
		return errx.New(errx.BadRequest, "Choose a pipeline and a stage for an active reply rule.")
	}
	if !rules.Active() {
		return nil
	}
	userID, err := middleware.GetUserUUID(c)
	if err != nil || middleware.IsScopeRestricted(c) {
		return errx.ErrUnauthorized
	}
	member, xerr := h.OrganizationService.GetMembership(c.Request.Context(), orgID, userID)
	if xerr != nil {
		return xerr
	}
	if !rules.CanAuthorize(member) {
		return errx.New(errx.Forbidden, "Automatic replies require workspace-wide inbox and AI access. Updating deals also requires contact access.")
	}
	if rules.StageID != nil {
		pipeline, xerr := h.CRMService.GetPipeline(c.Request.Context(), orgID, *rules.PipelineID)
		if xerr != nil {
			return xerr
		}
		if !rules.HasStage(pipeline) {
			return errx.New(errx.BadRequest, "Choose an open stage in a Warmbly pipeline.")
		}
	}
	req.InboxReplyAuthorizedBy = &userID
	return nil
}
