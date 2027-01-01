package handler

import (
	"context"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/app/emailsend"
	"github.com/warmbly/warmbly/internal/app/unibox"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
	"github.com/warmbly/warmbly/internal/pkg/mailquote"
)

// uniboxReadTimeout bounds an interactive unibox read, connection wait and body load included.
const uniboxReadTimeout = 30 * time.Second

// boundUniboxRead puts the interactive read deadline on the request context; defer the returned cancel.
func boundUniboxRead(c *gin.Context) context.CancelFunc {
	ctx, cancel := context.WithTimeout(c.Request.Context(), uniboxReadTimeout)
	c.Request = c.Request.WithContext(ctx)
	return cancel
}

// gateUnibox enforces feature access for any unibox endpoint that
// needs an org context. Returns true when the caller is allowed.
func (h *Handler) gateUnibox(c *gin.Context) bool {
	if h.FeatureGateService == nil {
		return true
	}
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		return true
	}
	canUse, _ := h.FeatureGateService.CanUseUnibox(c.Request.Context(), *orgID)
	if !canUse {
		errx.Handle(c, errx.New(errx.Forbidden, "Unibox requires an active trial or paid subscription"))
		return false
	}
	return true
}

func invalidUniboxFilter(msg string) *errx.Error {
	return errx.NewWithIdentifier(errx.BadRequest, "invalid_filter", msg)
}

// parseUniboxTime reads YYYY-MM-DD as UTC midnight (dateOnly) or an RFC 3339
// instant; a query string decodes an unescaped "+" offset to a space.
func parseUniboxTime(raw string) (t time.Time, dateOnly bool, ok bool) {
	raw = strings.TrimSpace(raw)
	if d, err := time.ParseInLocation(time.DateOnly, raw, time.UTC); err == nil {
		return d, true, true
	}
	if ts, err := time.Parse(time.RFC3339Nano, strings.Replace(raw, " ", "+", 1)); err == nil {
		return ts, false, true
	}
	return time.Time{}, false, false
}

// parseUniboxWindow turns since/until into [since, before). A date-only until
// keeps that whole UTC day; an RFC 3339 until is the exclusive instant.
func parseUniboxWindow(sinceRaw, untilRaw string) (since, before *time.Time, xerr *errx.Error) {
	if sinceRaw != "" {
		t, _, ok := parseUniboxTime(sinceRaw)
		if !ok {
			return nil, nil, invalidUniboxFilter("since must be a date (YYYY-MM-DD) or an RFC 3339 timestamp.")
		}
		since = &t
	}
	if untilRaw != "" {
		t, dateOnly, ok := parseUniboxTime(untilRaw)
		if !ok {
			return nil, nil, invalidUniboxFilter("until must be a date (YYYY-MM-DD) or an RFC 3339 timestamp.")
		}
		if dateOnly {
			t = t.AddDate(0, 0, 1)
		}
		before = &t
	}
	return since, before, nil
}

// parseUniboxCampaigns merges campaign_id and the comma-separated campaign_ids
// into one distinct list; anything that is not a UUID refuses the request.
func parseUniboxCampaigns(one, many string) ([]uuid.UUID, *errx.Error) {
	var ids []uuid.UUID
	add := func(raw, msg string) *errx.Error {
		id, err := uuid.Parse(strings.TrimSpace(raw))
		if err != nil {
			return invalidUniboxFilter(msg)
		}
		if !slices.Contains(ids, id) {
			ids = append(ids, id)
		}
		return nil
	}
	if strings.TrimSpace(one) != "" {
		if xerr := add(one, "campaign_id must be a UUID."); xerr != nil {
			return nil, xerr
		}
	}
	if strings.TrimSpace(many) != "" {
		for _, raw := range strings.Split(many, ",") {
			if xerr := add(raw, "campaign_ids must be a comma-separated list of UUIDs."); xerr != nil {
				return nil, xerr
			}
		}
	}
	return ids, nil
}

func (h *Handler) GetUniboxIncoming(c *gin.Context) {
	h.getUniboxIncoming(c, c.Query("waiting_on_me"), c.Query("no_campaign"))
}

// Clients use this route when they require filtering even during a rolling upgrade.
func (h *Handler) GetUniboxWaitingOnMe(c *gin.Context) {
	h.getUniboxIncoming(c, "true", c.Query("no_campaign"))
}

// GetUniboxOutsideCampaigns requires the no_campaign filter the same way.
func (h *Handler) GetUniboxOutsideCampaigns(c *gin.Context) {
	h.getUniboxIncoming(c, c.Query("waiting_on_me"), "true")
}

// GetUniboxThreadIDs names every conversation the list would show for the same filters.
// GET /unibox/thread-ids
func (h *Handler) GetUniboxThreadIDs(c *gin.Context) {
	defer boundUniboxRead(c)()

	orgID, params, ok := h.uniboxSearchRequest(c, c.Query("waiting_on_me"), c.Query("no_campaign"))
	if !ok {
		return
	}
	resp, xerr := h.UniboxService.SearchThreadIDs(c.Request.Context(), orgID, params)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, resp)
}

func (h *Handler) getUniboxIncoming(c *gin.Context, waiting, noCampaign string) {
	defer boundUniboxRead(c)()

	orgID, params, ok := h.uniboxSearchRequest(c, waiting, noCampaign)
	if !ok {
		return
	}
	resp, xerr := h.UniboxService.Search(c.Request.Context(), orgID, params)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	for i := range resp.Data {
		if id := resp.Data[i].CampaignID; id != nil && !middleware.CampaignAllowed(c, *id) {
			resp.Data[i].CampaignID = nil
		}
	}
	c.JSON(http.StatusOK, resp)
}

// uniboxSearchRequest reads the list filters, held to the caller's grants. When
// ok is false the refusal is already written.
func (h *Handler) uniboxSearchRequest(c *gin.Context, waiting, noCampaign string) (org uuid.UUID, params *models.MailSearchParams, ok bool) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	// Check if organization can use unibox (active free trial or paid subscription)
	if !h.gateUnibox(c) {
		return
	}

	// Build search params from query
	params = &models.MailSearchParams{
		Cursor: c.Query("cursor"),
	}

	// Parse limit
	if limitStr := c.Query("limit"); limitStr != "" {
		if l, err := strconv.Atoi(limitStr); err == nil {
			params.PageSize = l
		}
	}

	// Parse sender filter
	if from := c.Query("from"); from != "" {
		params.Sender = &from
	}

	// Address filter: conversations with this person in either direction
	// (they sent it or we sent it to them). Powers the compose history panel.
	if address := c.Query("address"); address != "" {
		params.Address = &address
	}

	// Direction: "sent" = messages from the org's own mailboxes,
	// "received" = everything else. Absent = both.
	if direction := c.Query("direction"); direction == "sent" || direction == "received" {
		params.Direction = &direction
	}

	// Folder scope. Absent = every working folder (spam, trash and archive
	// stay out); an unknown value is a 400 rather than silently widening the
	// result.
	if folder := c.Query("folder"); folder != "" {
		if !models.ValidFolder(folder) {
			errx.Handle(c, errx.ErrUniboxFolder)
			return
		}
		params.Folder = &folder
	}

	// All mail and reference reads ask for filed conversations back.
	if c.Query("include_archived") == "true" {
		v := true
		params.IncludeArchived = &v
	}

	// Parse subject filter
	if subject := c.Query("subject"); subject != "" {
		params.Subject = &subject
	}

	switch c.Query("sort") {
	case "", "newest":
	case "oldest":
		params.OldestFirst = true
	default:
		errx.Handle(c, invalidUniboxFilter("sort must be newest or oldest."))
		return
	}

	// Older clients use unseen=true for unread and unseen=false for no filter.
	switch state := c.Query("read_state"); state {
	case "read", "unread":
		unseen := state == "unread"
		params.Unseen = &unseen
	case "":
		if c.Query("unseen") == "true" {
			unseen := true
			params.Unseen = &unseen
		}
	default:
		errx.Handle(c, invalidUniboxFilter("read_state must be read or unread."))
		return
	}

	// Snoozed scope. snoozed=true → only snoozed; snoozed=any → no
	// filter; absent → default behaviour (exclude snoozed). The "any"
	// value is supplied by admin debug tooling, not the dashboard.
	switch c.Query("snoozed") {
	case "true":
		v := true
		params.Snoozed = &v
	case "any":
		v := false
		params.Snoozed = &v
	}

	if c.Query("awaiting_reply") == "true" {
		v := true
		params.AwaitingReply = &v
	}

	switch waiting {
	case "true":
		if (params.Folder != nil && *params.Folder != models.FolderInbox) || params.IncludeArchived != nil ||
			params.Direction != nil || params.Subject != nil || params.Sender != nil || params.Address != nil || params.AwaitingReply != nil {
			errx.Handle(c, invalidUniboxFilter("waiting_on_me is for Inbox or mailbox views without a message search."))
			return
		}
		params.WaitingOnMe = true
	case "", "false":
	default:
		errx.Handle(c, invalidUniboxFilter("waiting_on_me must be true or false."))
		return
	}

	if c.Query("agent_drafts") == "true" {
		v := true
		params.AgentDraft = &v
	}

	since, before, xerr := parseUniboxWindow(c.Query("since"), c.Query("until"))
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	params.Since, params.Before = since, before

	if raw := strings.TrimSpace(c.Query("contact_id")); raw != "" {
		id, err := uuid.Parse(raw)
		if err != nil {
			errx.Handle(c, invalidUniboxFilter("contact_id must be a UUID."))
			return
		}
		params.ContactID = &id
	}
	if params.CampaignIDs, xerr = parseUniboxCampaigns(c.Query("campaign_id"), c.Query("campaign_ids")); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	switch noCampaign {
	case "true":
		if len(params.CampaignIDs) > 0 {
			errx.Handle(c, invalidUniboxFilter("no_campaign cannot be combined with campaign_id or campaign_ids."))
			return
		}
		params.NoCampaign = true
	case "", "false":
	default:
		errx.Handle(c, invalidUniboxFilter("no_campaign must be true or false."))
		return
	}

	// Parse email account filter. Accepts either:
	//   - email_id=<uuid>          single account (legacy)
	//   - email_ids=<uuid>,<uuid>  comma-separated list (used by the
	//                              tag/multi-account filter sheet)
	// Invalid UUIDs are silently dropped; an empty resulting list
	// behaves the same as "no account filter".
	collectAccountIDs := func(raw string) {
		for _, s := range strings.Split(raw, ",") {
			s = strings.TrimSpace(s)
			if s == "" {
				continue
			}
			if id, err := uuid.Parse(s); err == nil {
				params.EmailAccountIDs = append(params.EmailAccountIDs, id)
			}
		}
	}
	if v := c.Query("email_id"); v != "" {
		collectAccountIDs(v)
	}
	if v := c.Query("email_ids"); v != "" {
		collectAccountIDs(v)
	}

	// Mailbox-tag filter: tag_ids=<uuid>,<uuid>, resolved against the
	// workspace's tags in SQL. Invalid UUIDs are dropped like email_ids.
	if v := c.Query("tag_ids"); v != "" {
		for _, s := range strings.Split(v, ",") {
			if id, err := uuid.Parse(strings.TrimSpace(s)); err == nil {
				params.TagIDs = append(params.TagIDs, id)
			}
		}
	}

	// Uncategorized: threads carrying no conversation labels at all.
	if c.Query("uncategorized") == "true" {
		v := true
		params.Uncategorized = &v
	}

	// automated=true lists only conversations no person wrote in, false leaves
	// them out; absent is both.
	switch c.Query("automated") {
	case "true":
		v := true
		params.Automated = &v
	case "false":
		v := false
		params.Automated = &v
	}

	// Conversation-label filter: category_ids=<uuid>,<uuid>. A thread
	// matches if it carries any of the listed labels. Invalid UUIDs are
	// dropped, matching the email_ids behaviour.
	if v := c.Query("category_ids"); v != "" {
		for _, s := range strings.Split(v, ",") {
			s = strings.TrimSpace(s)
			if s == "" {
				continue
			}
			if id, err := uuid.Parse(s); err == nil {
				params.CategoryIDs = append(params.CategoryIDs, id)
			}
		}
	}

	scoped, xerr := allowedMailboxFilter(c, params.EmailAccountIDs)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	params.EmailAccountIDs = scoped
	params.AllowedMailboxes = restrictedMailboxes(c)
	for _, id := range params.CampaignIDs {
		if !middleware.CampaignAllowed(c, id) {
			errx.Handle(c, unibox.ErrSearchCampaignNotFound)
			return
		}
	}

	return *orgID, params, true
}

func (h *Handler) uniboxMessageAccess(c *gin.Context) (uuid.UUID, uuid.UUID, bool) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrUser)
		return uuid.Nil, uuid.Nil, false
	}
	if !h.gateUnibox(c) {
		return uuid.Nil, uuid.Nil, false
	}
	mid, err := uuid.Parse(c.Param("id"))
	if err != nil {
		errx.Handle(c, errx.ErrUser)
		return uuid.Nil, uuid.Nil, false
	}
	if xerr := h.uniboxMessagesAllowed(c, *orgID, []uuid.UUID{mid}, nil); xerr != nil {
		errx.Handle(c, xerr)
		return uuid.Nil, uuid.Nil, false
	}
	return *orgID, mid, true
}

func (h *Handler) GetUniboxEmail(c *gin.Context) {
	defer boundUniboxRead(c)()
	orgID, mid, ok := h.uniboxMessageAccess(c)
	if !ok {
		return
	}

	get := h.UniboxService.GetByID
	if middleware.IsScopeRestricted(c) || c.Query("mark_seen") == "false" {
		get = h.UniboxService.Peek
	}
	resp, xerr := get(c.Request.Context(), orgID, mid)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, resp)
}

// A distinct route keeps previews read-only even when an older server handles the request.
func (h *Handler) GetUniboxReplyHistory(c *gin.Context) {
	defer boundUniboxRead(c)()
	orgID, mid, ok := h.uniboxMessageAccess(c)
	if !ok {
		return
	}
	ctx := c.Request.Context()
	src, complete, xerr := h.UniboxService.ReplyQuoteSource(ctx, orgID, mid)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	if xerr := mailboxAllowed(c, src.EmailID); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	if !complete {
		c.JSON(http.StatusOK, models.ReplyHistory{Messages: []models.ReplyHistoryMessage{}, Notice: "unavailable"})
		return
	}
	c.JSON(http.StatusOK, h.UniboxService.ReplyHistory(ctx, orgID, src))
}

func (h *Handler) GetUniboxThread(c *gin.Context) {
	defer boundUniboxRead(c)()

	// Org-scoped: the inbox list is org-wide, so the thread view must be too.
	// Otherwise a non-owner member sees the conversation in the list but an
	// empty thread when they open it — the messages are keyed to the mailbox
	// owner's user_id, not theirs.
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrUser)
		return
	}

	// Check if organization can use unibox
	if h.FeatureGateService != nil {
		canUse, _ := h.FeatureGateService.CanUseUnibox(c.Request.Context(), *orgID)
		if !canUse {
			errx.Handle(c, errx.New(errx.Forbidden, "Unibox requires an active trial or paid subscription"))
			return
		}
	}

	// email_id is optional. When omitted, the thread is read across every
	// mailbox in the organization — the natural unified-inbox view where the
	// caller only knows the thread.
	var eid uuid.UUID
	emailID := c.Query("email")
	if emailID == "" {
		emailID = c.Query("email_id")
	}
	if emailID != "" {
		parsed, err := uuid.Parse(emailID)
		if err != nil {
			errx.Handle(c, errx.ErrUuid)
			return
		}
		if xerr := mailboxAllowed(c, parsed); xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		eid = parsed
	}

	threadID := c.Query("id")
	if threadID == "" {
		threadID = c.Query("thread_id")
	}
	if threadID == "" {
		errx.Handle(c, errx.New(errx.BadRequest, "thread_id is required"))
		return
	}
	cursor := c.Query("cursor")
	limit := c.Query("limit")

	resp, xerr := h.UniboxService.GetByThreadWithin(
		c.Request.Context(),
		*orgID, eid,
		threadID, limit, cursor, restrictedMailboxes(c),
	)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	keepAllowedMessages(c, resp)

	c.JSON(http.StatusOK, resp)
}

// GetUniboxThreadLabels returns the conversation labels on a thread.
// GET /unibox/thread/labels?thread_id=<id>
func (h *Handler) GetUniboxThreadLabels(c *gin.Context) {
	defer boundUniboxRead(c)()

	if !h.gateUnibox(c) {
		return
	}
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrNoOrganization)
		return
	}

	threadID := c.Query("thread_id")
	if threadID == "" {
		threadID = c.Query("id")
	}
	if threadID == "" {
		errx.Handle(c, errx.New(errx.BadRequest, "thread_id is required"))
		return
	}

	labels, xerr := h.UniboxService.ListThreadLabelsWithin(c.Request.Context(), *orgID, threadID, restrictedMailboxes(c))
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": labels})
}

// SetUniboxThreadLabels replaces the full conversation-label set on a
// thread. Idempotent (PUT semantics): the body's category_ids is the
// desired set, so retries are naturally safe. Only the workspace's own
// categories are attached.
// PUT /unibox/thread/labels
func (h *Handler) SetUniboxThreadLabels(c *gin.Context) {
	if !h.gateUnibox(c) {
		return
	}
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrNoOrganization)
		return
	}
	// Attribution only; a label an API key applies has no human behind it.
	uid, _ := middleware.GetUserUUID(c)

	var req models.UniboxThreadLabels
	if err := errx.DecodeStrictJSON(c.Request.Body, &req, "Only thread_id and category_ids are accepted. Use an empty array to clear the labels."); err != nil {
		errx.Handle(c, err)
		return
	}

	if xerr := h.uniboxMessagesAllowed(c, *orgID, nil, []string{req.ThreadID}); xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	labels, xerr := h.UniboxService.SetThreadLabels(c.Request.Context(), *orgID, uid, req.ThreadID, req.CategoryIDs)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityUnibox, nil, nil, map[string]string{
		"action":    "set_labels",
		"thread_id": req.ThreadID,
		"labels":    strconv.Itoa(len(labels)),
	})

	c.JSON(http.StatusOK, gin.H{"data": labels})
}

func (h *Handler) UniboxMarkSeen(c *gin.Context) {
	// Org-scoped: the inbox + unread count are org-wide, so marking read must be
	// too, otherwise a non-owner member can never clear the shared unread badge.
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrUser)
		return
	}

	var data models.MarkSeen
	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	if data.Folder != "" && len(restrictedMailboxes(c)) > 0 {
		errx.Handle(c, errx.New(errx.Forbidden, "a caller limited to specific mailboxes cannot mark a whole folder; name the messages or threads"))
		return
	}
	if xerr := h.uniboxMessagesAllowed(c, *orgID, data.EmailIDs, data.ThreadIDs); xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	resp, xerr := h.UniboxService.MarkSeenBulk(c.Request.Context(), *orgID, &data)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	c.JSON(http.StatusOK, resp)
}

// UniboxMoveFolder re-files messages (Archive = archive, Delete = trash,
// Move to inbox = inbox). Org-scoped like /seen: the inbox is shared, so any
// member with unibox access may file it. Naturally idempotent, so no
// Idempotency-Key: the body names the destination, not a delta.
// PATCH /unibox/folder
func (h *Handler) UniboxMoveFolder(c *gin.Context) {
	if !h.gateUnibox(c) {
		return
	}
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrUser)
		return
	}

	var data models.MoveFolder
	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	if xerr := h.uniboxMessagesAllowed(c, *orgID, data.EmailIDs, data.ThreadIDs); xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	data.AllowedMailboxes = restrictedMailboxes(c)
	resp, xerr := h.UniboxService.MoveFolderBulk(c.Request.Context(), *orgID, &data)
	if xerr == errx.ErrUniboxArchiveScope {
		xerr = middleware.ErrEmailAccountNotAllowed(c)
	}
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	// Audited so the spine broadcasts it: a teammate looking at the same list
	// has to lose the thread too, and there is no sync event behind this one.
	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityUnibox, nil, nil, map[string]string{
		"action":   "move_folder",
		"folder":   data.Folder,
		"messages": strconv.Itoa(len(data.EmailIDs)),
		"threads":  strconv.Itoa(len(data.ThreadIDs)),
	})

	c.JSON(http.StatusOK, resp)
}

// GetUnseenCount gets the count of unseen emails
// GET /unibox/count
func (h *Handler) GetUnseenCount(c *gin.Context) {
	defer boundUniboxRead(c)()

	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	// Optional email account filter
	var emailAccountID *uuid.UUID
	if emailIDStr := c.Query("email_id"); emailIDStr != "" {
		if id, err := uuid.Parse(emailIDStr); err == nil {
			if xerr := mailboxAllowed(c, id); xerr != nil {
				errx.Handle(c, xerr)
				return
			}
			emailAccountID = &id
		}
	}

	var count int64
	var xerr *errx.Error
	if allowed := restrictedMailboxes(c); emailAccountID == nil && len(allowed) > 0 {
		count, xerr = h.UniboxService.UnseenCountForMailboxes(c.Request.Context(), *orgID, allowed)
	} else {
		count, xerr = h.UniboxService.GetUnseenCount(c.Request.Context(), *orgID, emailAccountID)
	}
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	c.JSON(http.StatusOK, gin.H{"count": count})
}

type UniboxReplyRequest struct {
	EmailAccountID string     `json:"email_account_id" binding:"required"`
	To             []string   `json:"to" binding:"required,min=1"`
	CC             []string   `json:"cc"`
	BCC            []string   `json:"bcc"`
	Subject        string     `json:"subject" binding:"required"`
	BodyHTML       string     `json:"body_html"`
	BodyPlain      string     `json:"body_plain"`
	InReplyTo      []string   `json:"in_reply_to"`
	ThreadID       string     `json:"thread_id"`
	SendMode       string     `json:"send_mode"`
	ScheduledAt    *time.Time `json:"scheduled_at,omitempty"`
	// ForwardMessageID makes the send a forward of that stored message, which
	// goes out under the body and signature.
	ForwardMessageID string `json:"forward_message_id"`
	// QuoteMessageID quotes that stored message under the body and signature,
	// the way mail clients do. Ignored on a forward.
	QuoteMessageID string `json:"quote_message_id"`
	// Ordered parent IDs from the preview, excluding QuoteMessageID.
	QuoteHistoryIDs []uuid.UUID `json:"quote_history_ids"`
}

// UniboxReply schedules a reply or forward email from Unibox.
// POST /unibox/reply
func (h *Handler) UniboxReply(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	userID, err := middleware.GetUserUUID(c)
	if err != nil {
		errx.Handle(c, errx.ErrUser)
		return
	}

	var req UniboxReplyRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	accountID, err := uuid.Parse(req.EmailAccountID)
	if err != nil {
		errx.Handle(c, errx.ErrUuid)
		return
	}
	if xerr := mailboxAllowed(c, accountID); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	// A restricted member answers a conversation held in their mailboxes; a new conversation is not a reply.
	if middleware.IsScopeRestricted(c) && req.ForwardMessageID == "" {
		if xerr := h.restrictedThreadHeld(c, *orgID, req.ThreadID); xerr != nil {
			errx.Handle(c, xerr)
			return
		}
	}
	if req.ThreadID != "" {
		if xerr := h.uniboxMessagesAllowed(c, *orgID, nil, []string{req.ThreadID}); xerr != nil {
			errx.Handle(c, xerr)
			return
		}
	}

	var forward *models.ForwardedMessage
	if req.ForwardMessageID != "" {
		// Forwarding discloses the message, so it needs read access as well as write.
		if xerr := h.hasAccess(c, models.PermAccessUnibox, models.APIPermReadUnibox); xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		forwardID, err := uuid.Parse(req.ForwardMessageID)
		if err != nil {
			errx.Handle(c, errx.New(errx.BadRequest, "forward_message_id must be a message id"))
			return
		}
		src, xerr := h.UniboxService.ForwardSource(c.Request.Context(), *orgID, forwardID)
		if xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		// Its mailbox is checked like the sender's.
		if xerr := mailboxAllowed(c, src.EmailID); xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		forward = src
	}

	var quote *models.ForwardedMessage
	var history []models.ReplyHistoryMessage
	if forward == nil && len(req.QuoteHistoryIDs) > 0 && (req.QuoteMessageID == "" || len(req.QuoteHistoryIDs) > unibox.MaxReplyParents) {
		errx.Handle(c, errx.New(errx.BadRequest, "quote_history_ids requires a quoted message and up to 11 parents"))
		return
	}
	if req.QuoteMessageID != "" && forward == nil {
		// Quoting discloses the message too, so it is checked like a forward.
		if xerr := h.hasAccess(c, models.PermAccessUnibox, models.APIPermReadUnibox); xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		quoteID, err := uuid.Parse(req.QuoteMessageID)
		if err != nil {
			errx.Handle(c, errx.New(errx.BadRequest, "quote_message_id must be a message id"))
			return
		}
		src, complete, xerr := h.UniboxService.ReplyQuoteSource(c.Request.Context(), *orgID, quoteID)
		if xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		if xerr := mailboxAllowed(c, src.EmailID); xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		// Only a stored body is quoted; a preview would pose as the whole message.
		if complete {
			quote = src
		}
		if len(req.QuoteHistoryIDs) > 0 {
			if complete && src.ThreadID != "" && src.ThreadID == req.ThreadID {
				history = h.UniboxService.ReplyHistory(c.Request.Context(), *orgID, src).Messages
			}
			if !slices.EqualFunc(history, req.QuoteHistoryIDs, func(entry models.ReplyHistoryMessage, id uuid.UUID) bool {
				return entry.ID == id
			}) {
				errx.Handle(c, errx.New(errx.BadRequest, "quoted history changed, reopen the reply to review it"))
				return
			}
		}
	}

	// Only manual inbox replies recover HTML-only history. Agent approvals pin the original MIME parts.
	if quote != nil && len(history) == 0 {
		quote.BodyPlain, _ = mailquote.HistoryText(quote.BodyPlain, quote.BodyHTML)
	}

	// Clients without an explicit parent still thread on the latest message.
	inReplyTo := req.InReplyTo
	if len(inReplyTo) == 0 && req.ThreadID != "" && forward == nil {
		if parentMessageID, xerr := h.UniboxService.LatestMessageIDInThread(c.Request.Context(), *orgID, req.ThreadID); xerr == nil && mailhdr.ValidMessageID(parentMessageID) {
			inReplyTo = []string{parentMessageID}
		}
	}

	sendReq := &emailsend.SendEmailRequest{
		To:           req.To,
		CC:           req.CC,
		BCC:          req.BCC,
		Subject:      req.Subject,
		BodyHTML:     req.BodyHTML,
		BodyPlain:    req.BodyPlain,
		InReplyTo:    inReplyTo,
		ThreadID:     req.ThreadID,
		SendMode:     req.SendMode,
		ScheduledAt:  req.ScheduledAt,
		Forward:      forward,
		Quote:        quote,
		QuoteHistory: history,
	}
	if sendReq.SendMode == "" {
		sendReq.SendMode = "instant"
	}

	resp, xerr := h.EmailSendService.SendEmail(c.Request.Context(), userID, *orgID, accountID, sendReq)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	audit := map[string]string{
		"send_mode":  sendReq.SendMode,
		"recipients": strconv.Itoa(len(req.To)),
	}
	if forward != nil {
		audit["forwarded_message_id"] = req.ForwardMessageID
	}
	h.auditOrg(c, models.AuditActionSend, models.AuditEntityUnibox, &accountID, nil, audit)

	c.JSON(http.StatusOK, resp)
}

// readOnlyPosts take a POST only to carry a query body and are gated on a read permission, so they write nothing the overview counts.
var readOnlyPosts = map[string]bool{
	"/v1/campaign-template-preview":   true,
	"/v1/campaigns-estimate":          true,
	"/v1/contacts/search":             true,
	"/v1/segments/preview":            true,
	"/v1/segments/:id/members/lookup": true,
	"/v1/templates/:id/render":        true,
	"/v1/crm/deals/search":            true,
	"/v1/crm/deals/summary":           true,
	"/v1/crm/tasks/search":            true,
	"/v1/crm/tasks/summary":           true,
}

// ReadOnlyPostRoutes lists readOnlyPosts as "POST path", for the test that keeps each one registered.
func ReadOnlyPostRoutes() []string {
	out := make([]string, 0, len(readOnlyPosts))
	for path := range readOnlyPosts {
		out = append(out, http.MethodPost+" "+path)
	}
	return out
}

// ForgetUniboxOverviewOnWrite drops the organization's shared unibox overview after any successful write.
func (h *Handler) ForgetUniboxOverviewOnWrite(c *gin.Context) {
	c.Next()
	switch c.Request.Method {
	case http.MethodGet, http.MethodHead, http.MethodOptions:
		return
	}
	if readOnlyPosts[c.FullPath()] {
		return
	}
	if h.UniboxService == nil || c.Writer.Status() >= http.StatusBadRequest {
		return
	}
	if orgID := middleware.GetOrganizationID(c); orgID != nil {
		h.UniboxService.ForgetOverview(*orgID)
	}
}

// GetUniboxOverview rolls up unread/today/week/snoozed/awaiting plus
// per-mailbox and per-tag counts in one call. The dashboard's scope
// rail and metric strip share this response.
// GET /unibox/overview
func (h *Handler) GetUniboxOverview(c *gin.Context) {
	defer boundUniboxRead(c)()

	if !h.gateUnibox(c) {
		return
	}
	userID := middleware.GetUserID(c)
	uid, err := uuid.Parse(userID)
	if err != nil {
		errx.Handle(c, errx.ErrUser)
		return
	}
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	if allowed := restrictedMailboxes(c); len(allowed) > 0 {
		resp, xerr := h.UniboxService.OverviewForMailboxes(c.Request.Context(), *orgID, allowed)
		if xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		c.JSON(http.StatusOK, resp)
		return
	}

	resp, xerr := h.UniboxService.Overview(c.Request.Context(), *orgID, uid)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, h.withSocialUnread(c, *orgID, resp))
}

type UniboxSnoozeRequest struct {
	ThreadID string `json:"thread_id"`
	// ThreadIDs snoozes a whole selection in one call. Either field will do;
	// naming both snoozes the union.
	ThreadIDs    []string  `json:"thread_ids"`
	SnoozedUntil time.Time `json:"snoozed_until" binding:"required"`
}

// threads is every conversation the request names, in either field.
func (r UniboxSnoozeRequest) threads() []string {
	out := r.ThreadIDs
	if r.ThreadID != "" {
		out = append([]string{r.ThreadID}, out...)
	}
	return out
}

// CreateUniboxSnooze hides conversations until snoozed_until passes.
// Upsert semantics: a second call on the same thread updates the time.
// A request naming one thread answers with that row, as it always has; one
// naming several answers with `data`.
// POST /unibox/snooze
func (h *Handler) CreateUniboxSnooze(c *gin.Context) {
	if !h.gateUnibox(c) {
		return
	}
	userID := middleware.GetUserID(c)
	uid, err := uuid.Parse(userID)
	if err != nil {
		errx.Handle(c, errx.ErrUser)
		return
	}

	var req UniboxSnoozeRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrNoOrganization)
		return
	}
	threads := req.threads()
	if xerr := h.uniboxMessagesAllowed(c, *orgID, nil, threads); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	rows, xerr := h.UniboxService.Snooze(c.Request.Context(), *orgID, uid, threads, req.SnoozedUntil)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	h.auditOrg(c, models.AuditActionCreate, models.AuditEntityUnibox, nil, nil, map[string]string{
		"action":  "snooze",
		"threads": strconv.Itoa(len(threads)),
	})

	if len(threads) == 1 && len(rows) == 1 {
		c.JSON(http.StatusOK, rows[0])
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": rows})
}

// DeleteUniboxSnooze un-snoozes a thread immediately. Idempotent —
// deleting a snooze that doesn't exist still returns 204.
// DELETE /unibox/snooze
func (h *Handler) DeleteUniboxSnooze(c *gin.Context) {
	if !h.gateUnibox(c) {
		return
	}
	userID := middleware.GetUserID(c)
	uid, err := uuid.Parse(userID)
	if err != nil {
		errx.Handle(c, errx.ErrUser)
		return
	}

	// One id, or a comma-separated selection. Same shape as email_ids on the
	// other list endpoints.
	var threads []string
	for _, raw := range strings.Split(c.Query("thread_id"), ",") {
		if id := strings.TrimSpace(raw); id != "" {
			threads = append(threads, id)
		}
	}
	if len(threads) == 0 {
		errx.Handle(c, errx.New(errx.BadRequest, "thread_id is required"))
		return
	}

	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrNoOrganization)
		return
	}
	if xerr := h.UniboxService.Unsnooze(c.Request.Context(), *orgID, uid, threads); xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	h.auditOrg(c, models.AuditActionDelete, models.AuditEntityUnibox, nil, nil, map[string]string{
		"action":  "snooze",
		"threads": strconv.Itoa(len(threads)),
	})

	c.Status(http.StatusNoContent)
}

// ListUniboxScheduled returns every pending email task queued from the
// organization's mailboxes: what the "Scheduled" scope in the dashboard
// reads from. When `thread_id` is set we scope the response to a single
// thread, which the ThreadView uses to render queued replies inline. The
// response shape is identical either way so the same client + hook
// handle both forms.
// GET /unibox/scheduled
// GET /unibox/scheduled?thread_id=<id>
func (h *Handler) ListUniboxScheduled(c *gin.Context) {
	if !h.gateUnibox(c) {
		return
	}
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}

	if threadID := c.Query("thread_id"); threadID != "" {
		items, xerr := h.UniboxService.ListScheduledByThread(c.Request.Context(), *orgID, threadID, middleware.AllowedEmailAccounts(c))
		if xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		c.JSON(http.StatusOK, gin.H{"data": items})
		return
	}

	items, xerr := h.UniboxService.ListScheduled(c.Request.Context(), *orgID, middleware.AllowedEmailAccounts(c))
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": items})
}

// CancelUniboxScheduled cancels a pending scheduled send. DB-only:
// we mark the task cancelled and let the queued Cloud Task fire as a
// no-op (the task handler short-circuits on non-pending statuses).
// DELETE /unibox/scheduled/:task_id
func (h *Handler) CancelUniboxScheduled(c *gin.Context) {
	if !h.gateUnibox(c) {
		return
	}
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}
	taskID, err := uuid.Parse(c.Param("task_id"))
	if err != nil {
		errx.Handle(c, errx.ErrUuid)
		return
	}

	if xerr := h.UniboxService.CancelScheduled(c.Request.Context(), *orgID, taskID, middleware.AllowedEmailAccounts(c)); xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	h.auditOrg(c, models.AuditActionDelete, models.AuditEntityUnibox, &taskID, nil, map[string]string{
		"action": "cancel_scheduled",
	})

	c.Status(http.StatusNoContent)
}

// ListUniboxSnoozes returns the user's active snoozes (debug + UI).
// GET /unibox/snoozes
func (h *Handler) ListUniboxSnoozes(c *gin.Context) {
	if !h.gateUnibox(c) {
		return
	}
	userID := middleware.GetUserID(c)
	uid, err := uuid.Parse(userID)
	if err != nil {
		errx.Handle(c, errx.ErrUser)
		return
	}

	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.ErrNoOrganization)
		return
	}
	resp, xerr := h.UniboxService.ListSnoozes(c.Request.Context(), *orgID, uid)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": resp})
}
