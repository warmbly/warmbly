package wmail

import (
	"context"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"golang.org/x/oauth2"

	"github.com/warmbly/warmbly/internal/client/smtpimap/smtp"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

// Gmail's submission server, reached with the mailbox's own OAuth token (XOAUTH2).
const (
	gmailSMTPHost = "smtp.gmail.com"
	gmailSMTPPort = 465
)

// gmailSMTPRetryAfter is how long a refused sign-in keeps warmup on the Gmail API before SMTP is tried again.
const gmailSMTPRetryAfter = 6 * time.Hour

// GmailSMTP submits a Google mailbox's warmup over smtp.gmail.com: Google
// files mail submitted that way far less often as spam than the same
// mailbox's mail sent through the Gmail API.
type GmailSMTP struct {
	client    *smtp.Client
	refusedAt atomic.Int64
}

// NewGmailSMTP signs in to smtp.gmail.com with the token source that carries full mail access.
func NewGmailSMTP(email, firstName, lastName string, tokens oauth2.TokenSource) *GmailSMTP {
	return &GmailSMTP{client: &smtp.Client{
		FirstName: firstName,
		LastName:  lastName,
		Email:     email,
		AuthType:  models.AuthOAuth2,
		Oauth2:    &models.Oauth2Service{Host: gmailSMTPHost, Port: gmailSMTPPort, Token: tokens},
	}}
}

// gmailSMTPArm holds half the Google mailboxes, chosen by id, so the two sending paths compare on the same pool.
func gmailSMTPArm(id uuid.UUID) bool {
	return id[15]%2 == 0
}

func (g *GmailSMTP) usable(now time.Time) bool {
	at := g.refusedAt.Load()
	return at == 0 || now.Sub(time.Unix(0, at)) >= gmailSMTPRetryAfter
}

// neverSubmitted reports a failure before Gmail was handed a sender, so the API can send the same message without risking a duplicate.
func neverSubmitted(err *errx.MailError) bool {
	if err == nil {
		return false
	}
	if err.Failure == nil {
		return true
	}
	switch err.Failure.Stage {
	case smtp.PaceStage, "dial", "tls", "starttls", "greeting", "ehlo", "oauth2 token", "auth":
		return true
	}
	return false
}

// sendViaGmailSMTP sends a warmup message over smtp.gmail.com. False means
// nothing reached Gmail and the caller sends it through the API instead.
func (w *WMail) sendViaGmailSMTP(ctx context.Context, req *SendRequest, bodyHTML string) (*SendResult, bool) {
	g := w.GoogleData.SMTP
	now := time.Now()
	if g == nil || !req.IsWarmup || !gmailSMTPArm(w.ID) || !g.usable(now) {
		return nil, false
	}
	// No full mail consent means no SMTP sign-in either.
	if imap := w.GoogleData.IMAP; imap != nil && imap.Refused() != "" {
		return nil, false
	}
	inReplyTo := ""
	if p := parentReference(req); p != nil {
		inReplyTo = p.MessageID
	}
	_, merr := g.client.Send(ctx, req.FromName, req.To, req.Cc, req.Bcc, req.MessageID, req.Subject,
		req.BodyPlain, bodyHTML, inReplyTo, nil, buildSendHeaders(req))
	if merr != nil {
		if !neverSubmitted(merr) {
			return &SendResult{SentAt: now, Error: merr}, true
		}
		// A refused sign-in or token stands for a while; a network blip does not.
		if merr.Failure == nil || merr.Failure.Stage == "auth" {
			g.refusedAt.Store(now.UnixNano())
		}
		log.Warn().Str("email_id", w.ID.String()).Str("task_id", req.TaskID.String()).Str("reason", merr.Message).
			Msg("gmail smtp: not submitted; sending warmup through the Gmail API")
		return nil, false
	}
	result := &SendResult{Success: true, SentAt: now, MessageID: req.MessageID}
	// Gmail keeps the Message-ID it was given; the sent copy's Gmail id is best effort, and retention finds it by Message-ID when empty.
	if id, err := w.GoogleData.Client.FindByRFCMessageID(ctx, req.MessageID); err == nil {
		result.ProviderMsgID = id
	}
	return result, true
}
