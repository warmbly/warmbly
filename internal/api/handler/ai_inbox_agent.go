// Inbox agent draft review and manual approval through the normal reply path.
package handler

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/app/emailsend"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/pubsub"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
	"github.com/warmbly/warmbly/internal/repository"
)

// ListAgentDrafts — GET /unibox/agent-drafts
// Returns the org's pending inbox-agent drafts, newest first.
func (h *Handler) ListAgentDrafts(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}
	if !h.gateUnibox(c) {
		return
	}
	if h.AIDraftRepo == nil {
		c.JSON(http.StatusOK, gin.H{"data": []models.AIThreadDraft{}})
		return
	}
	var drafts []models.AIThreadDraft
	var err error
	if threadID := c.Query("thread_id"); threadID != "" {
		drafts, err = h.AIDraftRepo.ListPendingDraftsForThread(c.Request.Context(), *orgID, threadID)
	} else {
		drafts, err = h.AIDraftRepo.ListPendingDrafts(c.Request.Context(), *orgID, 100)
	}
	if err != nil {
		errx.Handle(c, errx.InternalError())
		return
	}
	if len(restrictedMailboxes(c)) > 0 {
		kept := drafts[:0]
		for _, d := range drafts {
			if middleware.EmailAccountAllowed(c, d.EmailAccountID) {
				kept = append(kept, d)
			}
		}
		drafts = kept
	}
	if xerr := h.describeDraftAttachments(c, *orgID, drafts); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": drafts})
}

// describeDraftAttachments fills each draft's Attachments from its AttachmentIDs,
// so a reviewer sees what an approval will send. One read covers every draft.
func (h *Handler) describeDraftAttachments(c *gin.Context, orgID uuid.UUID, drafts []models.AIThreadDraft) *errx.Error {
	var ids []uuid.UUID
	for _, d := range drafts {
		ids = append(ids, d.AttachmentIDs...)
	}
	if len(ids) == 0 || h.UniboxAttachmentRepo == nil {
		return nil
	}
	atts, err := h.UniboxAttachmentRepo.ListByIDs(c.Request.Context(), orgID, ids)
	if err != nil {
		return errx.InternalError()
	}
	byID := make(map[uuid.UUID]models.UniboxAttachment, len(atts))
	for _, a := range atts {
		byID[a.ID] = a
	}
	for i := range drafts {
		for _, id := range drafts[i].AttachmentIDs {
			if a, ok := byID[id]; ok {
				drafts[i].Attachments = append(drafts[i].Attachments, a)
			}
		}
	}
	return nil
}

// ApproveAgentDraft — POST /unibox/agent-drafts/:id/approve
// Sends the draft (optionally with an edited body) through the normal reply path
// and marks it approved. The claim flips pending -> approved and returns the row
// it claimed BEFORE sending, so two approvals can never double-send and what is
// sent is the draft as claimed, never a version an upsert wrote around it.
func (h *Handler) ApproveAgentDraft(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}
	userID, uerr := middleware.GetUserUUID(c)
	if uerr != nil {
		errx.Handle(c, errx.ErrUser)
		return
	}
	if !h.gateUnibox(c) {
		return
	}
	draftID, perr := uuid.Parse(c.Param("id"))
	if perr != nil {
		errx.Handle(c, errx.ErrUuid)
		return
	}
	if h.AIDraftRepo == nil {
		errx.Handle(c, errx.New(errx.ServiceUnavailable, "the inbox agent is not configured"))
		return
	}

	// Optional edited body (the Edit-then-send path). Empty keeps the draft body.
	// Optional expected_subject: claim only while the draft still carries the subject the caller reviewed.
	var req struct {
		Body            string          `json:"body"`
		ExpectedSubject json.RawMessage `json:"expected_subject"`
	}
	if err := c.ShouldBindJSON(&req); err != nil && !errors.Is(err, io.EOF) {
		errx.Handle(c, errx.New(errx.BadRequest, "invalid request body"))
		return
	}
	expectedSubject, verr := approveExpectedSubject(req.ExpectedSubject, req.Body)
	if verr != nil {
		errx.Handle(c, verr)
		return
	}

	draft, cerr := h.AIDraftRepo.ClaimDraftForApproval(c.Request.Context(), *orgID, draftID, restrictedMailboxes(c), expectedSubject)
	if cerr != nil {
		errx.Handle(c, errx.InternalError())
		return
	}
	if draft == nil {
		errx.Handle(c, h.unclaimedDraftError(c, *orgID, draftID, expectedSubject))
		return
	}

	body := strings.TrimSpace(req.Body)
	if body == "" {
		body = draft.Body
	}
	sendReq := &emailsend.SendEmailRequest{
		To:        []string{draft.ToAddr},
		Subject:   draft.Subject,
		BodyPlain: body,
		ThreadID:  draft.ThreadID,
		SendMode:  "instant",
		// The files of the draft as claimed, which is what the reviewer saw.
		AttachmentIDs: draft.AttachmentIDs,
	}
	if mailhdr.ValidMessageID(draft.InReplyTo) {
		sendReq.InReplyTo = []string{draft.InReplyTo}
	}
	// Quote the answered message only for a caller who could read it in the unibox; otherwise the reply goes alone.
	if draft.SourceMessageID != nil && h.UniboxService != nil && h.hasAccess(c, models.PermAccessUnibox, models.APIPermReadUnibox) == nil {
		if src, complete, qerr := h.UniboxService.ReplyQuoteSource(c.Request.Context(), *orgID, *draft.SourceMessageID); qerr == nil && complete && mailboxAllowed(c, src.EmailID) == nil {
			sendReq.Quote = src
		}
	}

	resp, xerr := h.EmailSendService.SendEmail(c.Request.Context(), userID, *orgID, draft.EmailAccountID, sendReq)
	if xerr != nil {
		// Finish the claim even if the request was cancelled during the send.
		ctx, cancel := context.WithTimeout(context.WithoutCancel(c.Request.Context()), 5*time.Second)
		defer cancel()
		if resp != nil && resp.TaskID != uuid.Nil {
			// A scheduler can accept the task before the caller loses its response.
			if h.UniboxService == nil || h.UniboxService.CancelScheduled(ctx, *orgID, resp.TaskID, []uuid.UUID{draft.EmailAccountID}) != nil {
				log.Warn().Str("draft_id", draftID.String()).Str("task_id", resp.TaskID.String()).Msg("inbox agent: send may have started, keeping approval claimed")
				errx.Handle(c, errx.NewWithIdentifier(errx.Conflict, "draft_send_uncertain",
					"This reply may already be sending. Check Scheduled and Sent before sending another reply."))
				return
			}
		}
		thread, rerr := h.AIDraftRepo.RecoverFailedApproval(ctx, *orgID, draftID)
		if rerr != nil || thread == nil {
			log.Error().Err(rerr).Str("draft_id", draftID.String()).Msg("inbox agent: failed to recover draft after send failure")
		} else if h.StreamingPublisher != nil {
			event := &pubsub.EmailInboxEvent{
				OrgID: orgID.String(), EmailAccountID: thread.EmailAccountID.String(), ThreadID: thread.ThreadID,
			}
			if draft.SourceMessageID != nil {
				event.MessageID = draft.SourceMessageID.String()
			}
			h.StreamingPublisher.PublishEmailUpdated(ctx, event)
		}
		errx.Handle(c, xerr)
		return
	}

	h.auditOrg(c, models.AuditActionSend, models.AuditEntityUnibox, &draft.EmailAccountID, nil, map[string]string{
		"source":      "inbox_agent",
		"thread_id":   draft.ThreadID,
		"attachments": strconv.Itoa(len(draft.AttachmentIDs)),
	})

	c.JSON(http.StatusOK, resp)
}

// maxApproveSubject bounds expected_subject to one header line.
const maxApproveSubject = 998

// approveExpectedSubject reads the optional expected_subject (nil when absent, non-strings refused); it needs the reviewed body.
func approveExpectedSubject(raw json.RawMessage, body string) (*string, *errx.Error) {
	if len(raw) == 0 {
		return nil, nil
	}
	var subject string
	if bytes.Equal(bytes.TrimSpace(raw), []byte("null")) || json.Unmarshal(raw, &subject) != nil {
		return nil, errx.NewWithIdentifier(errx.BadRequest, "invalid_draft", "expected_subject must be a string; send \"\" for a draft with no subject.")
	}
	if strings.ContainsRune(subject, 0) || utf8.RuneCountInString(subject) > maxApproveSubject {
		return nil, errx.NewWithIdentifier(errx.BadRequest, "invalid_draft", "expected_subject is at most 998 characters.")
	}
	if strings.TrimSpace(body) == "" {
		return nil, errx.NewWithIdentifier(errx.BadRequest, "invalid_draft", "expected_subject needs the reviewed body.")
	}
	return &subject, nil
}

// unclaimedDraftError explains a refused claim: missing, outside the caller's mailboxes, changed since review, or handled.
func (h *Handler) unclaimedDraftError(c *gin.Context, orgID, draftID uuid.UUID, expectedSubject *string) *errx.Error {
	draft, err := h.AIDraftRepo.GetDraft(c.Request.Context(), orgID, draftID)
	switch {
	case err != nil:
		return errx.InternalError()
	case draft == nil:
		return errx.New(errx.NotFound, "draft not found")
	}
	if xerr := mailboxAllowed(c, draft.EmailAccountID); xerr != nil {
		return xerr
	}
	if expectedSubject != nil && draft.Status == models.AIDraftPending && draft.Subject != *expectedSubject {
		return errx.NewWithIdentifier(errx.Conflict, "draft_changed", "This draft changed since it was reviewed, so nothing was sent. Review the current version and approve it again.")
	}
	if draft.Status == models.AIDraftPending && restrictedMailboxes(c) != nil {
		return errx.New(errx.Forbidden, "Approving a draft requires access to every mailbox in the conversation.")
	}
	return errx.New(errx.Conflict, "this draft was already handled")
}

// DiscardAgentDraft — POST /unibox/agent-drafts/:id/discard
// Dismisses a pending draft without sending.
func (h *Handler) DiscardAgentDraft(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}
	if !h.gateUnibox(c) {
		return
	}
	draftID, perr := uuid.Parse(c.Param("id"))
	if perr != nil {
		errx.Handle(c, errx.ErrUuid)
		return
	}
	if h.AIDraftRepo == nil {
		errx.Handle(c, errx.New(errx.ServiceUnavailable, "the inbox agent is not configured"))
		return
	}
	if len(restrictedMailboxes(c)) > 0 {
		draft, derr := h.AIDraftRepo.GetDraft(c.Request.Context(), *orgID, draftID)
		if derr != nil {
			errx.Handle(c, errx.InternalError())
			return
		}
		if draft != nil {
			if xerr := mailboxAllowed(c, draft.EmailAccountID); xerr != nil {
				errx.Handle(c, xerr)
				return
			}
		}
	}
	ok, err := h.AIDraftRepo.SetDraftStatus(c.Request.Context(), *orgID, draftID, models.AIDraftDiscarded)
	if err != nil {
		errx.Handle(c, errx.InternalError())
		return
	}
	if !ok {
		errx.Handle(c, errx.New(errx.NotFound, "draft not found or already handled"))
		return
	}
	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityUnibox, nil, nil, map[string]string{
		"source": "inbox_agent",
		"action": "discard_draft",
	})
	c.JSON(http.StatusOK, gin.H{"status": "discarded"})
}

const (
	maxThreadDraftBody   = 8000
	maxThreadDraftThread = 998
	maxThreadDraftField  = 40
)

// threadDraftSource is the label stored as the draft's model: a short slug naming the writer.
var threadDraftSource = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)

type upsertThreadDraftRequest struct {
	ThreadID    string   `json:"thread_id"`
	Body        string   `json:"body"`
	Source      string   `json:"source"`
	IntentClass string   `json:"intent_class"`
	Confidence  *float64 `json:"confidence"`
	// AttachmentIDs replaces the draft's files (from POST /unibox/attachments);
	// omitted keeps a pending draft's, and [] clears them.
	AttachmentIDs *[]uuid.UUID `json:"attachment_ids"`
}

// UpsertThreadDraft — PUT /unibox/ai-drafts/by-thread
// Writes a reply draft for the newest inbound message on a thread: replaces the
// thread's pending draft or creates one, for review in the Drafts view. It never sends.
func (h *Handler) UpsertThreadDraft(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.Handle(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}
	if !h.gateUnibox(c) {
		return
	}
	if h.AIDraftRepo == nil {
		errx.Handle(c, errx.New(errx.ServiceUnavailable, "the inbox agent is not configured"))
		return
	}
	var req upsertThreadDraftRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.Handle(c, errx.New(errx.BadRequest, "invalid request body"))
		return
	}
	params, xerr := req.params()
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	// A mailbox-limited caller reaches only drafts in its own mailboxes.
	params.AllowedMailboxes = restrictedMailboxes(c)
	if req.AttachmentIDs != nil {
		// With UNIBOX_ATTACHMENTS off any list, [] included, answers 503 and
		// nothing is written; leaving the field out keeps working.
		if h.uniboxAttachmentLookup() == nil {
			errx.Handle(c, emailsend.ErrAttachmentsUnavailable())
			return
		}
		atts, xerr := emailsend.ResolveAttachments(c.Request.Context(), h.uniboxAttachmentLookup(), *orgID, *req.AttachmentIDs)
		if xerr != nil {
			errx.Handle(c, xerr)
			return
		}
		ids := make([]uuid.UUID, 0, len(atts))
		for _, a := range atts {
			ids = append(ids, a.ID)
		}
		params.AttachmentIDs = &ids
	}

	draft, created, err := h.AIDraftRepo.UpsertPendingDraftForThread(c.Request.Context(), *orgID, params)
	switch {
	case errors.Is(err, repository.ErrDraftThreadNotFound):
		errx.Handle(c, errx.NewWithIdentifier(errx.NotFound, "thread_not_found", "No inbound message on this thread."))
		return
	case errors.Is(err, repository.ErrDraftMailboxNotAllowed):
		errx.Handle(c, middleware.ErrEmailAccountNotAllowed(c))
		return
	case errors.Is(err, repository.ErrDraftAlreadySent):
		errx.Handle(c, errx.NewWithIdentifier(errx.Conflict, "already_sent", "The newest inbound message on this thread already has an approved reply."))
		return
	case errors.Is(err, repository.ErrDraftDiscarded):
		errx.Handle(c, errx.NewWithIdentifier(errx.Conflict, "draft_discarded", "The newest inbound message on this thread already has a discarded draft."))
		return
	case err != nil:
		log.Error().Err(err).Str("thread_id", params.ThreadID).Msg("inbox agent: thread draft upsert failed")
		errx.Handle(c, errx.InternalError())
		return
	}

	emailID := ""
	if draft.SourceMessageID != nil {
		emailID = draft.SourceMessageID.String()
	}
	h.StreamingPublisher.PublishAIDraftReady(c.Request.Context(), *orgID, uuid.Nil, draft.ThreadID, draft.ID.String(), emailID)
	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityUnibox, &draft.EmailAccountID, nil, map[string]string{
		"source":      params.Model,
		"action":      "upsert_draft",
		"thread_id":   draft.ThreadID,
		"attachments": strconv.Itoa(len(draft.AttachmentIDs)),
	})
	c.JSON(http.StatusOK, gin.H{"id": draft.ID, "status": models.AIDraftPending, "created": created, "attachment_ids": draft.AttachmentIDs})
}

// params validates the body and trims it into repository params.
func (r upsertThreadDraftRequest) params() (repository.UpsertDraftParams, *errx.Error) {
	bad := func(msg string) (repository.UpsertDraftParams, *errx.Error) {
		return repository.UpsertDraftParams{}, errx.NewWithIdentifier(errx.BadRequest, "invalid_draft", msg)
	}
	thread := strings.TrimSpace(r.ThreadID)
	body := strings.TrimSpace(r.Body)
	source := strings.TrimSpace(r.Source)
	intent := strings.TrimSpace(r.IntentClass)
	switch {
	case thread == "" || utf8.RuneCountInString(thread) > maxThreadDraftThread || strings.ContainsRune(thread, 0):
		return bad("thread_id is required and at most 998 characters.")
	case body == "" || !utf8.ValidString(body) || strings.ContainsRune(body, 0) || utf8.RuneCountInString(body) > maxThreadDraftBody:
		return bad("body is required, valid text, and at most 8000 characters.")
	case source == "" || len(source) > maxThreadDraftField || !threadDraftSource.MatchString(source):
		return bad("source is required: letters, digits, dot, dash or underscore, at most 40 characters.")
	case utf8.RuneCountInString(intent) > maxThreadDraftField || !utf8.ValidString(intent) || strings.ContainsRune(intent, 0):
		return bad("intent_class is at most 40 characters.")
	}
	conf := 0.0
	if r.Confidence != nil {
		conf = *r.Confidence
		if math.IsNaN(conf) || conf < 0 || conf > 1 {
			return bad("confidence is a number from 0 to 1.")
		}
	}
	return repository.UpsertDraftParams{ThreadID: thread, Body: body, Model: source, IntentClass: intent, Confidence: conf}, nil
}
