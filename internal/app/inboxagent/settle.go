package inboxagent

import (
	"context"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// ActionLogger writes the audit entry whose AUDIT_CREATED event refreshes teammates' drafts lists.
type ActionLogger interface {
	LogAction(ctx context.Context, orgID, actorID uuid.UUID, action models.AuditAction, entityType models.AuditEntityType, entityID *uuid.UUID, ipAddress, userAgent string, changes, metadata map[string]string)
}

// DraftSettler resolves a thread's pending agent draft once a reply on the thread is queued
// through any path: approved when the reply carries the draft's text and files, discarded when
// the text differs, and left pending when the text went without some of the draft's files or
// the draft gained files after the sender's form was opened.
type DraftSettler struct {
	Drafts repository.AIDraftRepository
	Audit  ActionLogger
}

// SettleThreadDraft implements emailsend.ThreadDraftSettler. A failure is logged, never returned:
// the reply is already queued.
func (s *DraftSettler) SettleThreadDraft(ctx context.Context, orgID, userID uuid.UUID, threadID, bodyPlain string, attachmentIDs []uuid.UUID, reviewed *uuid.UUID) {
	if s == nil || s.Drafts == nil || orgID == uuid.Nil || threadID == "" {
		return
	}
	d, err := s.Drafts.SettlePendingDraftForThread(ctx, orgID, threadID, bodyPlain, attachmentIDs, reviewed)
	if err != nil {
		log.Warn().Err(err).Str("org_id", orgID.String()).Msg("inbox agent: could not resolve the thread's pending draft after a reply")
		return
	}
	if d == nil || s.Audit == nil {
		return
	}
	s.Audit.LogAction(ctx, orgID, userID, models.AuditActionUpdate, models.AuditEntityUnibox, &d.EmailAccountID, "", "", nil, map[string]string{
		"source":    "inbox_agent",
		"action":    "resolve_draft",
		"status":    d.Status,
		"thread_id": threadID,
	})
}
