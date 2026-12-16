package aitools

import (
	"context"
	"encoding/json"
	"errors"
	"net/url"
	"strings"
	"unicode/utf8"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/repository"
)

func (d Deps) registerUniboxTools(r *Registry) {
	r.Register(Tool{
		Name:        "list_threads",
		Description: "List unified-inbox conversation threads (received/synced mail), newest first, with optional filters. The inbox only contains synced mailbox mail; to find leads that never replied or went cold, use list_campaign_leads instead. If a filtered call returns 0, retry without filters before concluding the inbox is empty.",
		InputSchema: objectSchema(map[string]any{
			"subject":          strProp("Optional subject contains filter."),
			"sender":           strProp("Optional sender email filter."),
			"folder":           strProp("Optional folder: inbox, sent, drafts, archive, spam or trash. Omit for every working folder (spam, trash and archive stay out)."),
			"include_archived": boolProp("Put archived conversations back into an unscoped list, the way the All mail view does. Ignored when folder is set."),
			"unseen_only":      boolProp("Only threads with unread messages."),
			"awaiting_reply":   boolProp("Only threads whose LATEST message was sent by one of our mailboxes (we spoke last, still waiting on them)."),
			"limit":            intProp("Max threads (1-50, default 20)."),
		}),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermReadUnibox,
		Handler:         d.listThreads,
	})

	r.Register(Tool{
		Name:        "get_thread",
		Description: "Get the messages in one conversation thread (subject, participants, snippet, date per message).",
		InputSchema: objectSchema(map[string]any{
			"thread_id": strProp("The thread id."),
			"limit":     intProp("Max messages (default 20)."),
		}, "thread_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermReadUnibox,
		Handler:         d.getThread,
	})

	if d.ReplyDrafts == nil {
		return
	}
	r.Register(Tool{
		Name: "draft_reply",
		Description: "Save a reply DRAFT on a thread for a person to review, edit and send from the Unibox's agent drafts. This never sends anything. " +
			"The reply answers the thread's newest message: it goes to that message's sender, or to its outside recipient when one of your mailboxes sent it, from the mailbox in the conversation. " +
			"The subject is the thread's, taken from the newest message that is not an auto-reply such as an out-of-office; pass subject to set your own. " +
			"Drafting again on the same thread replaces its pending draft. Returns the draft id, recipient, subject and a link to the thread.",
		InputSchema: objectSchema(map[string]any{
			"thread_id": strProp("The thread id to reply within."),
			"body":      strLenProp("The reply body, plain text.", 1, replyDraftBodyMax),
			"subject":   strLenProp("Optional subject for the reply. Omit to reply on the thread's subject.", 0, replyDraftSubjectMax),
		}, "thread_id", "body"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermWriteUnibox,
		Handler:         d.draftReply,
	})
}

const (
	replyDraftBodyMax    = 8000
	replyDraftSubjectMax = 998
)

// replySubjectArg validates an optional subject override: one header line.
func replySubjectArg(s string) (string, error) {
	s = strings.TrimSpace(s)
	if !utf8.ValidString(s) || strings.ContainsAny(s, "\r\n\x00") || utf8.RuneCountInString(s) > replyDraftSubjectMax {
		return "", ErrInvalidArgs
	}
	return s, nil
}

// requireUnibox applies the same subscription entitlement gate the HTTP unibox
// handlers enforce, so a tool cannot read inbox data an org without an active
// trial/paid plan would be 403'd from.
func (d Deps) requireUnibox(ctx context.Context, inv Invocation) error {
	if d.FeatureGate == nil {
		return nil
	}
	ok, xerr := d.FeatureGate.CanUseUnibox(ctx, inv.OrgID)
	if xerr != nil {
		return fromErrx(xerr)
	}
	if !ok {
		return errUniboxNotEntitled
	}
	return nil
}

func (d Deps) listThreads(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[struct {
		Subject         string `json:"subject"`
		Sender          string `json:"sender"`
		Folder          string `json:"folder"`
		IncludeArchived bool   `json:"include_archived"`
		UnseenOnly      bool   `json:"unseen_only"`
		AwaitingReply   bool   `json:"awaiting_reply"`
		Limit           int    `json:"limit"`
	}](args)
	if err != nil {
		return "", err
	}
	if in.Folder != "" && !models.ValidFolder(in.Folder) {
		return "", ErrInvalidArgs
	}
	limit := in.Limit
	if limit <= 0 || limit > 50 {
		limit = 20
	}
	params := &models.MailSearchParams{PageSize: limit}
	if in.Subject != "" {
		params.Subject = &in.Subject
	}
	if in.Sender != "" {
		params.Sender = &in.Sender
	}
	if in.Folder != "" {
		params.Folder = &in.Folder
	}
	if in.IncludeArchived {
		t := true
		params.IncludeArchived = &t
	}
	if in.UnseenOnly {
		t := true
		params.Unseen = &t
	}
	if in.AwaitingReply {
		t := true
		params.AwaitingReply = &t
	}

	res, xerr := d.Unibox.Search(ctx, inv.OrgID, params)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	out := make([]map[string]any, 0, len(res.Data))
	for _, m := range res.Data {
		out = append(out, map[string]any{
			"thread_id":     m.ThreadID,
			"subject":       m.Subject,
			"from":          strings.Join(m.FromAddr, ", "),
			"snippet":       m.Snippet,
			"message_count": m.MessageCount,
			"has_unread":    m.HasUnread,
			"date":          m.InternalDate,
		})
	}
	return jsonResult(map[string]any{"threads": out, "count": len(out)})
}

func (d Deps) getThread(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[struct {
		ThreadID string `json:"thread_id"`
		Limit    int    `json:"limit"`
	}](args)
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(in.ThreadID) == "" {
		return "", ErrInvalidArgs
	}
	limit := in.Limit
	if limit <= 0 || limit > 100 {
		limit = 20
	}

	// Reading a thread returns what the messages say, bounded per message.
	// Handing the assistant preview lines meant it answered on the strength of
	// the first sentence of each email.
	msgs, xerr := d.Unibox.ThreadGrounding(ctx, inv.OrgID, in.ThreadID, limit)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	out := make([]map[string]any, 0, len(msgs))
	for _, m := range msgs {
		body := generation.StripQuoted(m.BodyText)
		if strings.TrimSpace(body) == "" {
			body = m.Snippet
		}
		if len([]rune(body)) > generation.GroundingPerMessageChars {
			body = string([]rune(body)[:generation.GroundingPerMessageChars]) + "…"
		}
		out = append(out, map[string]any{
			"from":    strings.Join(m.FromAddr, ", "),
			"to":      strings.Join(m.ToAddr, ", "),
			"subject": m.Subject,
			"body":    body,
			"date":    m.SentAt,
		})
	}
	return jsonResult(map[string]any{"thread_id": in.ThreadID, "messages": out})
}

func (d Deps) draftReply(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[struct {
		ThreadID string `json:"thread_id"`
		Body     string `json:"body"`
		Subject  string `json:"subject"`
	}](args)
	if err != nil {
		return "", err
	}
	thread := strings.TrimSpace(in.ThreadID)
	body := strings.TrimSpace(in.Body)
	if thread == "" || body == "" || !utf8.ValidString(body) || strings.ContainsRune(body, 0) || utf8.RuneCountInString(body) > replyDraftBodyMax {
		return "", ErrInvalidArgs
	}
	subject, err := replySubjectArg(in.Subject)
	if err != nil {
		return "", err
	}
	source := "assistant"
	if inv.IsAPIKey {
		source = "mcp"
	}

	// The draft waits in the Unibox for a person to approve; nothing here sends.
	draft, _, derr := d.ReplyDrafts.UpsertPendingDraftForThread(ctx, inv.OrgID, repository.UpsertDraftParams{
		ThreadID: thread, Body: body, Subject: subject, Model: source, AnswerNewest: true,
	})
	switch {
	case errors.Is(derr, repository.ErrDraftThreadNotFound):
		return "", errReplyNoRecipient
	case errors.Is(derr, repository.ErrDraftAlreadySent):
		return "", errReplyDraftSent
	case errors.Is(derr, repository.ErrDraftDiscarded):
		return "", errReplyDraftDiscarded
	case derr != nil:
		return "", derr
	}

	emailID := ""
	if draft.SourceMessageID != nil {
		emailID = draft.SourceMessageID.String()
	}
	if d.DraftReady != nil {
		d.DraftReady(ctx, inv.OrgID, inv.UserID, draft.ThreadID, draft.ID.String(), emailID)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityUnibox, &draft.EmailAccountID, map[string]string{
		"source": source, "action": "upsert_draft", "thread_id": draft.ThreadID,
	})
	return jsonResult(map[string]any{
		"draft": map[string]any{
			"id":         draft.ID.String(),
			"thread_id":  draft.ThreadID,
			"to":         draft.ToAddr,
			"subject":    draft.Subject,
			"account_id": draft.EmailAccountID.String(),
			"status":     draft.Status,
		},
		"open_url": d.link("/app/unibox/all/" + url.PathEscape(draft.ThreadID)),
		"note":     "Saved as a draft for review. Nothing was sent: a person approves and sends it from the Unibox.",
	})
}
