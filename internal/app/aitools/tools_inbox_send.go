package aitools

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/emailsend"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
	"github.com/warmbly/warmbly/internal/pkg/mailquote"
	"github.com/warmbly/warmbly/internal/repository"
)

// Pin the send target before automatic execution or review. Both paths enforce suppression.
func (d Deps) registerInboxSendTools(r *Registry) {
	r.Register(Tool{
		Name: "send_reply",
		Description: "Send a reply into an existing inbox thread from one of your mailboxes. This actually sends email to the recipient. " +
			"The reply answers the thread's newest message: it goes to that message's sender, or to its outside recipient when one of your mailboxes sent it. " +
			"The subject is the thread's, taken from the newest message that is not an auto-reply such as an out-of-office, unless subject is given. " +
			"The message it answers is quoted under the reply, as a mail client does, when the approval card shows it. " +
			"The sending mailbox is auto-picked (the one already in the conversation) unless account_id is given.",
		InputSchema: objectSchema(map[string]any{
			"thread_id":  strProp("The thread to reply within."),
			"body":       strProp("The reply body (plain text)."),
			"subject":    strLenProp("Optional subject for the reply. Omit to reply on the thread's subject.", 0, replyDraftSubjectMax),
			"body_html":  strProp("Optional HTML body."),
			"account_id": strProp("Optional mailbox UUID to send from; omit to auto-pick the mailbox in the conversation."),
		}, "thread_id", "body"),
		Risk:            generation.RiskSend,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermWriteUnibox,
		Preview:         d.previewSendReply,
		Handler:         d.sendReply,
	})

	r.Register(Tool{
		Name:        "compose_email",
		Description: "Send a brand-new email to a recipient from one of your mailboxes. This actually sends email. The sending mailbox is auto-picked unless account_id (or from_tag_id) is given. Suppressed recipients are refused.",
		InputSchema: objectSchema(map[string]any{
			"to":          strProp("Recipient email address."),
			"subject":     strProp("Email subject."),
			"body":        strProp("Email body (plain text)."),
			"body_html":   strProp("Optional HTML body."),
			"account_id":  strProp("Optional mailbox UUID to send from."),
			"from_tag_id": strProp("Optional mailbox-tag UUID to auto-pick a sender within that tag."),
		}, "to", "subject", "body"),
		Risk:            generation.RiskSend,
		RequiredOrgPerm: models.PermAccessUnibox,
		RequiredAPIPerm: models.APIPermWriteUnibox,
		Preview:         d.previewCompose,
		Handler:         d.composeEmail,
	})
}

type sendReplyArgs struct {
	ThreadID  string `json:"thread_id"`
	Body      string `json:"body"`
	BodyHTML  string `json:"body_html"`
	AccountID string `json:"account_id"`
	Subject   string `json:"subject,omitempty"`
	// ExpectTo is pinned at approval; a reply whose recipient has changed since is refused.
	ExpectTo      string `json:"expect_to,omitempty"`
	ExpectMessage string `json:"expect_message,omitempty"`
	// QuoteMessage and QuoteDigest pin the quote the card showed; a reply quotes nothing else.
	QuoteMessage string `json:"quote_message,omitempty"`
	QuoteDigest  string `json:"quote_digest,omitempty"`
}

type composeArgs struct {
	To        string `json:"to"`
	Subject   string `json:"subject"`
	Body      string `json:"body"`
	BodyHTML  string `json:"body_html"`
	AccountID string `json:"account_id"`
	FromTagID string `json:"from_tag_id"`
}

// errReplyTargetChanged refuses a reply whose recipient is no longer the one the member approved.
var errReplyTargetChanged = errors.New("the conversation has a newer message since this reply was approved; ask again so the member can approve the new recipient")

// replyTarget resolves who a reply in threadID goes to, its subject (subject when set),
// and the Message-ID it answers: the same target draft_reply stores.
func (d Deps) replyTarget(ctx context.Context, inv Invocation, threadID, subject string) (*repository.ReplyTarget, string, error) {
	if d.ReplyDrafts == nil {
		return nil, "", errReplyNoRecipient
	}
	t, err := d.ReplyDrafts.ReplyTargetForThread(ctx, inv.OrgID, threadID)
	if errors.Is(err, repository.ErrDraftThreadNotFound) {
		return nil, "", errReplyNoRecipient
	}
	if err != nil {
		return nil, "", err
	}
	if subject == "" {
		subject = t.Subject
	}
	return t, subject, nil
}

// replyQuote is the message a reply answers, quoted under it as a mail client does; nil sends the reply alone.
func (d Deps) replyQuote(ctx context.Context, inv Invocation, messageID uuid.UUID) *models.ForwardedMessage {
	// Quoting discloses the message, so a key also needs to be able to read the unibox.
	if d.Unibox == nil || messageID == uuid.Nil || (inv.IsAPIKey && !models.HasAPIPermission(inv.APIPerms, models.APIPermReadUnibox)) {
		return nil
	}
	src, complete, xerr := d.Unibox.ReplyQuoteSource(ctx, inv.OrgID, messageID)
	if xerr != nil || !complete {
		return nil
	}
	return src
}

// previewSendReply resolves the reply's recipient and sender, and pins both in the args the member approves.
func (d Deps) previewSendReply(ctx context.Context, inv Invocation, args json.RawMessage) (*models.AgentSendPreview, json.RawMessage, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return nil, nil, err
	}
	in, err := decodeArgs[sendReplyArgs](args)
	if err != nil {
		return nil, nil, err
	}
	if strings.TrimSpace(in.ThreadID) == "" {
		return nil, nil, ErrInvalidArgs
	}
	if in.Subject, err = replySubjectArg(in.Subject); err != nil {
		return nil, nil, err
	}
	target, subject, err := d.replyTarget(ctx, inv, in.ThreadID, in.Subject)
	if err != nil {
		return nil, nil, err
	}
	to, message := target.To, target.InReplyTo
	acct, err := d.resolveSenderAccount(ctx, inv, in.AccountID, "", to)
	if err != nil {
		return nil, nil, err
	}
	in.AccountID, in.ExpectTo, in.ExpectMessage, in.QuoteMessage, in.QuoteDigest = acct.ID.String(), to, message, "", ""
	var quotedHTML, quoted string
	// Only the dashboard card can show the quote, so only a reply prepared there carries one.
	if inv.ViaDashboardSession && !inv.IsAPIKey {
		if src := d.replyQuote(ctx, inv, target.MessageID); src != nil {
			quotedHTML, quoted = renderReplyQuote(src, acct)
			in.QuoteMessage, in.QuoteDigest = target.MessageID.String(), quoteDigest(quotedHTML, quoted)
		}
	}
	pinned, err := json.Marshal(in)
	if err != nil {
		return nil, nil, err
	}
	return &models.AgentSendPreview{From: acct.Email, To: []string{to}, Subject: subject, Body: in.Body, BodyHTML: in.BodyHTML, Quoted: quoted, QuotedHTML: quotedHTML}, pinned, nil
}

// previewCompose resolves the sender of a new email and pins it in the args the member approves.
func (d Deps) previewCompose(ctx context.Context, inv Invocation, args json.RawMessage) (*models.AgentSendPreview, json.RawMessage, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return nil, nil, err
	}
	in, err := decodeArgs[composeArgs](args)
	if err != nil {
		return nil, nil, err
	}
	to := strings.TrimSpace(in.To)
	if to == "" {
		return nil, nil, ErrInvalidArgs
	}
	acct, err := d.resolveSenderAccount(ctx, inv, in.AccountID, in.FromTagID, to)
	if err != nil {
		return nil, nil, err
	}
	in.AccountID, in.FromTagID = acct.ID.String(), ""
	pinned, err := json.Marshal(in)
	if err != nil {
		return nil, nil, err
	}
	return &models.AgentSendPreview{From: acct.Email, To: []string{to}, Subject: in.Subject, Body: in.Body, BodyHTML: in.BodyHTML}, pinned, nil
}

func (d Deps) sendReply(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[sendReplyArgs](args)
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(in.ThreadID) == "" || strings.TrimSpace(in.Body) == "" {
		return "", ErrInvalidArgs
	}
	if in.Subject, err = replySubjectArg(in.Subject); err != nil {
		return "", err
	}

	target, subject, err := d.replyTarget(ctx, inv, in.ThreadID, in.Subject)
	if err != nil {
		return "", err
	}
	to, inReplyTo := target.To, target.InReplyTo
	if (in.ExpectTo != "" && bareEmail(in.ExpectTo) != bareEmail(to)) || (in.ExpectMessage != "" && in.ExpectMessage != inReplyTo) {
		return "", errReplyTargetChanged
	}
	if err := d.assertNotSuppressed(ctx, inv, to); err != nil {
		return "", err
	}

	acct, err := d.resolveSenderAccount(ctx, inv, in.AccountID, "", to)
	if err != nil {
		return "", err
	}
	accountID := acct.ID

	sendReq := &emailsend.SendEmailRequest{
		To:        []string{to},
		Subject:   subject,
		BodyHTML:  in.BodyHTML,
		BodyPlain: in.Body,
		ThreadID:  in.ThreadID,
		SendMode:  "instant",
	}
	// The quote goes out only as approved: same message, rendered the same way, or not at all.
	if in.QuoteMessage != "" && in.QuoteMessage == target.MessageID.String() {
		if src := d.replyQuote(ctx, inv, target.MessageID); src != nil && quoteDigest(renderReplyQuote(src, acct)) == in.QuoteDigest {
			sendReq.Quote = src
		}
	}
	if mailhdr.ValidMessageID(inReplyTo) {
		sendReq.InReplyTo = []string{inReplyTo}
	}
	resp, xerr := d.EmailSend.SendEmail(ctx, inv.UserID, inv.OrgID, accountID, sendReq)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionSend, models.AuditEntityUnibox, &accountID, map[string]string{"thread_id": in.ThreadID})
	return jsonResult(map[string]any{"ok": true, "task_id": resp.TaskID.String(), "to": to, "account_id": accountID.String()})
}

func (d Deps) composeEmail(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if err := d.requireUnibox(ctx, inv); err != nil {
		return "", err
	}
	in, err := decodeArgs[composeArgs](args)
	if err != nil {
		return "", err
	}
	to := strings.TrimSpace(in.To)
	if to == "" || strings.TrimSpace(in.Subject) == "" || strings.TrimSpace(in.Body) == "" {
		return "", ErrInvalidArgs
	}
	if err := d.assertNotSuppressed(ctx, inv, to); err != nil {
		return "", err
	}

	accountID, err := d.resolveSender(ctx, inv, in.AccountID, in.FromTagID, to)
	if err != nil {
		return "", err
	}

	resp, xerr := d.EmailSend.SendEmail(ctx, inv.UserID, inv.OrgID, accountID, &emailsend.SendEmailRequest{
		To:        []string{to},
		Subject:   in.Subject,
		BodyHTML:  in.BodyHTML,
		BodyPlain: in.Body,
		SendMode:  "instant",
	})
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionSend, models.AuditEntityUnibox, &accountID, map[string]string{"to": bareEmail(to)})
	return jsonResult(map[string]any{"ok": true, "task_id": resp.TaskID.String(), "account_id": accountID.String()})
}

// resolveSender picks the sending mailbox: the explicit accountID when given,
// otherwise the best compose candidate for the recipient (auto-pick within a
// tag when tagID is set). Mirrors the compose handler.
func (d Deps) resolveSender(ctx context.Context, inv Invocation, accountID, tagID, recipient string) (uuid.UUID, error) {
	acct, err := d.resolveSenderAccount(ctx, inv, accountID, tagID, recipient)
	if err != nil {
		return uuid.Nil, err
	}
	return acct.ID, nil
}

func (d Deps) resolveSenderAccount(ctx context.Context, inv Invocation, accountID, tagID, recipient string) (*models.Email, error) {
	if strings.TrimSpace(accountID) != "" && accountID != "auto" {
		id, err := parseUUIDArg(accountID)
		if err != nil {
			return nil, err
		}
		cand, _, xerr := d.Compose.Resolve(ctx, inv.UserID, inv.OrgID, &id, nil, bareEmail(recipient))
		if xerr != nil {
			return nil, fromErrx(xerr)
		}
		return &cand.Account, nil
	}
	var tag *uuid.UUID
	if strings.TrimSpace(tagID) != "" {
		id, err := parseUUIDArg(tagID)
		if err != nil {
			return nil, err
		}
		tag = &id
	}
	cand, _, xerr := d.Compose.Resolve(ctx, inv.UserID, inv.OrgID, nil, tag, bareEmail(recipient))
	if xerr != nil {
		return nil, fromErrx(xerr)
	}
	return &cand.Account, nil
}

// assertNotSuppressed refuses to send to a recipient the org suppressed
// (bounced/complained/unsubscribed), mirroring the compose handler's guard. A
// nil Advanced checker skips the gate.
func (d Deps) assertNotSuppressed(ctx context.Context, inv Invocation, recipient string) error {
	if d.Advanced == nil {
		return nil
	}
	addr := bareEmail(recipient)
	if addr == "" {
		return nil
	}
	suppressed, reason, xerr := d.Advanced.ShouldSuppressRecipient(ctx, inv.OrgID, addr)
	if xerr != nil {
		return fromErrx(xerr)
	}
	if suppressed {
		if reason != "" {
			return errRecipientSuppressed(addr + " is suppressed (" + reason + ")")
		}
		return errRecipientSuppressed(addr + " is suppressed for this workspace")
	}
	return nil
}

// bareEmail extracts the address from a "Name <addr>" form (or returns the
// trimmed input), lowercased.
func bareEmail(s string) string {
	s = strings.TrimSpace(s)
	if i := strings.LastIndex(s, "<"); i >= 0 {
		if j := strings.Index(s[i:], ">"); j >= 0 {
			s = s[i+1 : i+j]
		}
	}
	return strings.ToLower(strings.TrimSpace(s))
}

// clockOf is the sending mailbox's time zone, the one its quote attribution is written in.
func clockOf(acct *models.Email) *time.Location {
	if tz := acct.ClockTimezone(); tz != "" {
		if loc, err := time.LoadLocation(tz); err == nil {
			return loc
		}
	}
	return time.UTC
}

// renderReplyQuote is the quote EmailSend renders for a reply from acct.
func renderReplyQuote(src *models.ForwardedMessage, acct *models.Email) (htmlBody, plain string) {
	return mailquote.Reply(mailquote.Attribution(strings.Join(src.From, ", "), src.Date, clockOf(acct)), src.BodyHTML, src.BodyPlain)
}

// quoteDigest fingerprints a rendered quote, so execution can tell it is the one the card showed.
func quoteDigest(htmlBody, plain string) string {
	sum := sha256.Sum256([]byte(htmlBody + "\x00" + plain))
	return hex.EncodeToString(sum[:])
}
