package inboxagent

import (
	"context"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/app/crm"
	"github.com/warmbly/warmbly/internal/app/emailsend"
	"github.com/warmbly/warmbly/internal/app/feature"
	"github.com/warmbly/warmbly/internal/app/inboxtag"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
	"github.com/warmbly/warmbly/internal/repository"
)

// Delivery runs in the backend, where the normal Unibox scheduler is available.
type Delivery struct {
	Queue   repository.AutomaticReplies
	Orgs    repository.OrganizationRepository
	Drafts  repository.AIDraftRepository
	Tags    repository.InboxTagRepository
	Policy  *repository.AgentAutonomyRepository
	Feature feature.FeatureGateService
	Sender  emailsend.EmailSendService
	Audit   ActionLogger
	CRM     crm.CRMService
}

func (s Delivery) Drain(ctx context.Context) error {
	pending, err := s.Queue.Due(ctx)
	if err != nil {
		return err
	}
	for _, d := range pending {
		if err := ctx.Err(); err != nil {
			return err
		}
		if err := s.deliver(ctx, d); err != nil {
			log.Warn().Str("draft_id", d.ID.String()).Msg("inbox agent: automatic delivery check failed")
		}
	}
	return nil
}

func (s Delivery) review(ctx context.Context, d models.AIThreadDraft, reason string) error {
	changed, err := s.Queue.Review(ctx, d)
	if changed {
		s.Audit.LogAction(ctx, d.OrganizationID, uuid.Nil, models.AuditActionUpdate, models.AuditEntityUnibox, &d.EmailAccountID, "", "", nil, map[string]string{
			"source": "inbox_agent", "action": "needs_review", "reason": reason, "thread_id": d.ThreadID,
		})
	}
	return err
}

func (s Delivery) deliver(ctx context.Context, d models.AIThreadDraft) error {
	id := d.OrganizationID
	if time.Since(d.CreatedAt) > 5*time.Minute || !d.CreatedAt.Equal(d.UpdatedAt) || d.ContactID == nil || d.SourceMessageID == nil || !mailhdr.ValidMessageID(d.InReplyTo) {
		return s.review(ctx, d, "expired_or_edited")
	}
	org, err := s.Orgs.GetByID(ctx, id)
	if err != nil {
		return err
	}
	if org == nil || org.IsPendingDeletion() || !org.InboxAgentEnabled || org.InboxReplyAuthorizedBy == nil || org.InboxReplyRules.Body(d.AutomaticReply) != d.Body ||
		(d.CampaignID == nil && (!org.InboxAgentAllReplies || !org.InboxReplyRules.OtherConversations)) {
		return s.review(ctx, d, "settings_changed")
	}
	actor := *org.InboxReplyAuthorizedBy
	member, err := s.Orgs.GetMember(ctx, id, actor)
	if err != nil {
		return err
	}
	if ok, xerr := s.Feature.CanUseInboxAgent(ctx, id); xerr != nil || !ok || !org.InboxReplyRules.CanAuthorize(member) {
		return s.review(ctx, d, "access_changed")
	}
	tag, err := s.Tags.GetByMessageID(ctx, id, d.InReplyTo)
	if err != nil {
		return err
	}
	if inboxtag.AutomaticReplyCategory(tag) != d.AutomaticReply {
		return s.review(ctx, d, "classification_changed")
	}
	target, err := s.Drafts.ReplyTargetForThread(ctx, id, d.ThreadID)
	if err != nil || target == nil || target.MessageID != *d.SourceMessageID || !strings.EqualFold(target.To, d.ToAddr) || target.InReplyTo != d.InReplyTo {
		return s.review(ctx, d, "conversation_changed")
	}
	policy, err := s.Policy.Policy(ctx, id)
	if err != nil {
		return err
	}
	if !policy.Allows("inbox", "replies") {
		return s.review(ctx, d, "automation_disabled")
	}
	op, claimed, err := s.Policy.Claim(ctx, repository.AgentRequest{Org: id, Actor: actor, Agent: "inbox", Tool: "send_reply",
		Key: d.ID, Fingerprint: d.ID[:], Revision: policy.Revision})
	if err != nil {
		return s.review(ctx, d, "policy_changed")
	}
	if !claimed {
		return nil
	}

	c := &repository.AutomaticReplyClaim{OrganizationID: id, DraftID: d.ID, ActorID: actor, Rules: org.InboxReplyRules, Revision: policy.Revision, Verdict: tag}
	result, xerr := s.Sender.SendEmail(ctx, actor, id, d.EmailAccountID, &emailsend.SendEmailRequest{
		AutomaticReply: c, To: []string{d.ToAddr}, Subject: d.Subject, BodyPlain: d.Body,
		ThreadID: d.ThreadID, InReplyTo: []string{d.InReplyTo}, SendMode: "instant",
	})
	state := "completed"
	if xerr != nil {
		state = "failed"
		if result != nil && result.TaskID != uuid.Nil {
			state = "unknown"
		}
	}
	finishCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if err := s.Policy.Finish(finishCtx, id, op.ID, state); err != nil {
		log.Warn().Str("operation_id", op.ID.String()).Msg("inbox agent: could not finalize delivery receipt")
	}
	if state == "failed" {
		return s.review(finishCtx, d, "queue_refused")
	}
	s.Audit.LogAction(finishCtx, id, actor, models.AuditActionSend, models.AuditEntityUnibox, &d.EmailAccountID, "", "", nil, map[string]string{
		"source": "inbox_agent", "action": d.AutomaticReply, "status": state, "thread_id": d.ThreadID, "operation_id": op.ID.String(),
	})
	if state == "completed" && c.Rules.StageID != nil && c.Rules.PipelineID != nil && policy.Allows("inbox", "records") {
		return s.advance(ctx, d, c)
	}
	return nil
}

func (s Delivery) advance(ctx context.Context, d models.AIThreadDraft, c *repository.AutomaticReplyClaim) error {
	p, xerr := s.CRM.GetPipeline(ctx, d.OrganizationID, *c.Rules.PipelineID)
	if xerr != nil {
		return xerr
	}
	if !c.Rules.HasStage(p) {
		return nil
	}
	id, err := s.Queue.AdvanceDeal(ctx, d, c)
	if id != nil {
		s.Audit.LogAction(ctx, d.OrganizationID, c.ActorID, models.AuditActionUpdate, models.AuditEntityCRMDeal, id, "", "", nil, map[string]string{
			"source": "inbox_agent", "action": "advance_stage", "stage_id": c.Rules.StageID.String(),
		})
	}
	return err
}
