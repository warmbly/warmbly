// Package inboxagent prepares reviewed drafts and opt-in rule replies for new inbound messages.
package inboxagent

import (
	"context"
	"errors"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/app/credits"
	"github.com/warmbly/warmbly/internal/app/feature"
	"github.com/warmbly/warmbly/internal/app/inboxtag"
	"github.com/warmbly/warmbly/internal/app/replyclassify"
	"github.com/warmbly/warmbly/internal/app/unibox"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/pubsub"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
	"github.com/warmbly/warmbly/internal/repository"
)

// draftTimeout bounds the whole draft (thread fetch + one completion) on the
// detached background context.
const draftTimeout = 45 * time.Second

// maxThreadMessages caps how much thread history grounds the draft.
const maxThreadMessages = 20

// OrgReader reads the org for its opt-in flag + voice profile.
type OrgReader interface {
	GetByID(ctx context.Context, id uuid.UUID) (*models.Organization, error)
}

// ThreadReader loads a thread's messages for grounding (repository.UniboxRepository).
// GroundingByThread carries the message text, not the preview line: a draft
// written against the first hundred characters of each email answers the
// greeting and misses the question.
type ThreadReader interface {
	GroundingByThread(ctx context.Context, orgID uuid.UUID, threadID string, limit int, sourceID *uuid.UUID) ([]models.MessageGrounding, error)
}

// SkillsSource optionally contributes the org's enabled skills preamble.
type SkillsSource interface {
	EnabledPreamble(ctx context.Context, orgID uuid.UUID) string
}

// ContactReader optionally grounds the draft in the counterpart contact's CRM
// record (name, company, custom fields). Satisfied by repository.ContactRepository.
type ContactReader interface {
	GetByIDsAndOrganization(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) ([]models.Contact, *errx.Error)
}

// DraftPublisher emits the AI_DRAFT_READY realtime event (*pubsub.StreamingPublisher).
type DraftPublisher interface {
	PublishEmailUpdated(ctx context.Context, event *pubsub.EmailInboxEvent)
	PublishAIDraftReady(ctx context.Context, orgID, actorID uuid.UUID, threadID, draftID, emailID string)
}

// Service is the inbox agent. DraftForReply is the single entry point, called
// best-effort from the reply hook; it fans the actual work onto its own
// goroutine + context, so a slow model never stalls inbound-reply processing.
type Service interface {
	DraftForReply(ctx context.Context, r models.InboxAgentReply)
	// WireDraftGate attaches the tagging verdict gate: a reply the classifier
	// read as closed, a one-line acknowledgement or a legal threat is not
	// drafted. Local content checks also run without a stored verdict.
	WireDraftGate(g DraftGate)
	WireAutomaticReplies(tags repository.InboxTagRepository, policy *repository.AgentAutonomyRepository)
}

// DraftGate answers whether an inbound message is worth a paid draft, from
// its stored classification, and says why when it is not.
type DraftGate interface {
	ShouldDraft(ctx context.Context, orgID uuid.UUID, messageID string) (bool, string)
}

type service struct {
	provider  generation.Provider
	credits   credits.CreditService
	feature   feature.FeatureGateService
	orgs      OrgReader
	threads   ThreadReader
	skills    SkillsSource
	contacts  ContactReader
	draftRepo repository.AIDraftRepository
	publisher DraftPublisher
	gate      DraftGate
	tags      repository.InboxTagRepository
	policy    *repository.AgentAutonomyRepository
}

func (s *service) WireAutomaticReplies(tags repository.InboxTagRepository, policy *repository.AgentAutonomyRepository) {
	s.tags, s.policy = tags, policy
}

func (s *service) WireDraftGate(g DraftGate) { s.gate = g }

// NewService wires drafting. Automatic replies also need explicit policy and inbox tagging.
func NewService(
	provider generation.Provider,
	creditSvc credits.CreditService,
	featureGate feature.FeatureGateService,
	orgs OrgReader,
	threads ThreadReader,
	skills SkillsSource,
	contacts ContactReader,
	draftRepo repository.AIDraftRepository,
	publisher DraftPublisher,
) Service {
	return &service{
		provider:  provider,
		credits:   creditSvc,
		feature:   featureGate,
		orgs:      orgs,
		threads:   threads,
		skills:    skills,
		contacts:  contacts,
		draftRepo: draftRepo,
		publisher: publisher,
	}
}

// DraftForReply kicks off drafting on a detached context so the caller (inbound
// reply processing) never blocks on the model. All work is best-effort.
func (s *service) DraftForReply(_ context.Context, r models.InboxAgentReply) {
	if s.orgs == nil || s.threads == nil || s.draftRepo == nil || s.feature == nil {
		return
	}
	if r.OrganizationID == uuid.Nil || r.SourceMessageID == uuid.Nil || r.ThreadID == "" || r.Counterpart == "" {
		return
	}
	go func() {
		// The draft path is best-effort and must never take down reply ingest: a
		// panic anywhere in it (provider, repo, publisher) is contained here.
		defer func() {
			if rec := recover(); rec != nil {
				log.Error().Interface("panic", rec).Str("thread_id", r.ThreadID).Msg("inbox agent: draft pipeline panicked")
			}
		}()
		ctx, cancel := context.WithTimeout(context.Background(), draftTimeout)
		defer cancel()
		if reason := s.draft(ctx, r); reason != "" {
			s.recordSkip(r, reason)
		}
	}()
}

func (s *service) recordSkip(r models.InboxAgentReply, reason string) {
	log.Info().Str("source_message_id", r.SourceMessageID.String()).Str("reason", reason).Msg("inbox agent: draft skipped")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	changed, err := s.draftRepo.RecordDraftSkip(ctx, r.OrganizationID, r.SourceMessageID, reason)
	if err != nil {
		log.Warn().Str("source_message_id", r.SourceMessageID.String()).Msg("inbox agent: could not record draft decision")
	} else if changed && s.publisher != nil {
		s.publisher.PublishEmailUpdated(ctx, &pubsub.EmailInboxEvent{
			BaseEvent: pubsub.BaseEvent{UserID: r.OwnerUserID.String()},
			OrgID:     r.OrganizationID.String(), EmailAccountID: r.SourceMailboxID.String(),
			ThreadID: r.ThreadID, MessageID: r.SourceMessageID.String(),
		})
	}
}

// An empty result means the agent delivered a draft or the workspace has not opted in.
func (s *service) draft(ctx context.Context, r models.InboxAgentReply) string {
	org, err := s.orgs.GetByID(ctx, r.OrganizationID)
	if err != nil || org == nil || !org.InboxAgentEnabled {
		return ""
	}
	state, err := s.draftRepo.DraftEligibility(ctx, r.OrganizationID, r.ThreadID, r.SourceMessageID)
	if r.CampaignID == uuid.Nil && !org.InboxAgentAllReplies {
		// Explain the opt-in on replies we could have drafted. Leave ordinary
		// inbound mail alone when the agent only handles campaign replies.
		if err == nil && state.StartedHere && state.Current && !state.AlreadyDrafted {
			return "The inbox agent is set to campaign replies only."
		}
		return ""
	}
	if err != nil {
		return "The conversation could not be checked."
	}
	switch {
	case !state.Current:
		return "This message is no longer waiting for a reply."
	case r.CampaignID == uuid.Nil && !state.StartedHere:
		return "This conversation was started outside the workspace."
	}
	replyText := r.BodyText
	if strings.TrimSpace(replyText) == "" {
		replyText = r.Snippet
	}
	if r.IntentClass == replyclassify.ClassUnsubscribe || replyclassify.IsOptOut(r.Subject, replyText) {
		return "The sender asked to stop receiving email."
	}
	if replyclassify.IsLegalThreat(r.Subject, replyText) {
		return "Possible legal threat. Review this message personally."
	}
	if s.gate != nil {
		if ok, why := s.gate.ShouldDraft(ctx, r.OrganizationID, r.InReplyTo); !ok {
			return why
		}
	}
	if r.IntentClass == replyclassify.ClassNegative {
		return "The sender declined."
	}
	if state.AlreadyDrafted {
		return "There is already a draft for this conversation."
	}
	if trivialReply(replyText) {
		return "This looks like an acknowledgement."
	}
	if allowed, ferr := s.feature.CanUseInboxAgent(ctx, r.OrganizationID); ferr != nil || !allowed {
		return "The inbox agent is unavailable for this workspace."
	}
	if category := s.automaticCategory(ctx, org, r); category != "" {
		return s.saveDraft(ctx, r, &generation.WritingResult{Text: org.InboxReplyRules.Body(category), Model: "workspace_rule"}, category)
	}
	if s.provider == nil || s.credits == nil {
		return "AI is not configured."
	}
	if !s.provider.IsLocal() {
		if err := s.credits.Reserve(ctx, r.OrganizationID, credits.EstimateInboxAgentThread); err != nil {
			return "The workspace balance or spending limit did not cover a draft."
		}
	}

	// Ground the draft in the thread history + org voice + enabled skills.
	history := s.threadHistory(ctx, r.OrganizationID, r.ThreadID, r.SourceMessageID)
	if history == "" {
		return "The conversation could not be read."
	}
	voice := generation.VoiceContext{
		ProductDescription: org.ProductDescription,
		ICPNotes:           org.ICPNotes,
		VoiceProfile:       org.VoiceProfile,
		Language:           org.AILanguage,
	}
	system := generation.BuildReplyRules(voice)
	if s.skills != nil {
		if pre := s.skills.EnabledPreamble(ctx, r.OrganizationID); pre != "" {
			system += "\n\n" + pre
		}
	}
	model := s.provider.ModelForTier(true) // inbox agent is paid-only
	res, gerr := s.provider.Complete(ctx, generation.CompletionRequest{
		System: system,
		Prompt: buildReplyPrompt(history, s.contactGrounding(ctx, r.OrganizationID, r.ContactID)),
		Model:  model,
	})
	if gerr != nil || res == nil || strings.TrimSpace(res.Text) == "" {
		return "The AI provider could not generate a reply."
	}

	// A verdict may have arrived while the model was running.
	if s.gate != nil {
		if ok, why := s.gate.ShouldDraft(ctx, r.OrganizationID, r.InReplyTo); !ok {
			return why
		}
	}

	return s.saveDraft(ctx, r, res, "")
}

func (s *service) automaticCategory(ctx context.Context, org *models.Organization, r models.InboxAgentReply) string {
	if !org.InboxReplyRules.Active() || org.InboxReplyAuthorizedBy == nil || s.tags == nil || s.policy == nil ||
		r.IntentClass != replyclassify.ClassPositive || r.ContactID == uuid.Nil || !mailhdr.ValidMessageID(r.InReplyTo) ||
		(r.CampaignID == uuid.Nil && !org.InboxReplyRules.OtherConversations) {
		return ""
	}
	verdict, err := s.tags.GetByMessageID(ctx, r.OrganizationID, r.InReplyTo)
	if err != nil || verdict == nil || verdict.ThreadID != r.ThreadID || verdict.EmailAccountID != r.SourceMailboxID {
		return ""
	}
	category := inboxtag.AutomaticReplyCategory(verdict)
	if org.InboxReplyRules.Body(category) == "" || !s.policy.Allowed(ctx, r.OrganizationID, "inbox", "replies") {
		return ""
	}
	return category
}

func (s *service) saveDraft(ctx context.Context, r models.InboxAgentReply, res *generation.WritingResult, category string) string {
	draft := &models.AIThreadDraft{
		OrganizationID:  r.OrganizationID,
		EmailAccountID:  r.EmailAccountID,
		OwnerUserID:     r.OwnerUserID,
		ThreadID:        r.ThreadID,
		SourceMessageID: &r.SourceMessageID,
		ToAddr:          r.Counterpart,
		Subject:         mailhdr.ReplySubject(r.Subject),
		InReplyTo:       r.InReplyTo,
		Body:            strings.TrimSpace(res.Text),
		IntentClass:     r.IntentClass,
		AutomaticReply:  category,
		Confidence:      r.Confidence,
		Model:           res.Model,
		Status:          models.AIDraftPending,
	}
	if r.ContactID != uuid.Nil {
		draft.ContactID = &r.ContactID
	}
	if r.CampaignID != uuid.Nil {
		draft.CampaignID = &r.CampaignID
	}
	if cerr := s.draftRepo.CreateDraft(ctx, draft); cerr != nil {
		switch {
		case errors.Is(cerr, repository.ErrDraftOutdated):
			if s.gate != nil {
				if ok, why := s.gate.ShouldDraft(ctx, r.OrganizationID, r.InReplyTo); !ok {
					return why
				}
			}
			return "This message is no longer waiting for a reply."
		case errors.Is(cerr, repository.ErrDraftExists):
			return "There is already a draft for this conversation."
		default:
			return "The draft could not be saved."
		}
	}

	// Charge exactly once (idempotency key = the draft id, unique per reserve).
	// A short balance is clamped, never refused; if the charge still fails (a
	// ledger error), unwind the reserved row so no free draft lingers. Delete on a FRESH context: the
	// draft ctx may be near its deadline after a slow completion, and a failed
	// delete would orphan an unpaid pending draft that could later be
	// approved-and-sent for free. A free/local model (AI_FREE) runs
	// un-metered, so skip the charge (and the unwind).
	if category == "" && !s.provider.IsLocal() {
		ctx = models.WithCreditMeta(ctx, models.CreditMeta{Context: models.CreditContext{ThreadID: r.ThreadID, Detail: "inbound from " + r.Counterpart}})
		if _, chErr := s.credits.Charge(ctx, r.OrganizationID, credits.AIUsage(res.Model, res.InputTokens, res.OutputTokens), "inbox_agent_draft", "inbox_agent:"+draft.ID.String()); chErr != nil {
			delCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if derr := s.draftRepo.DeleteDraft(delCtx, draft.ID); derr != nil {
				log.Error().Err(derr).Str("draft_id", draft.ID.String()).Msg("inbox agent: failed to unwind unpaid draft after a charge failure")
			}
			return "The workspace could not be charged for this draft."
		}
	}
	if s.publisher != nil {
		s.publisher.PublishAIDraftReady(ctx, r.OrganizationID, uuid.Nil, r.ThreadID, draft.ID.String(), r.SourceMessageID.String())
	}
	return ""
}

var signedName = regexp.MustCompile(`^\p{Lu}[\p{L}\p{M}'’.-]{0,39}(?:[ \t]+\p{Lu}[\p{L}\p{M}'’.-]{0,39}){0,2}$`)

func looksLikeSignature(line string) bool {
	if !signedName.MatchString(line) {
		return false
	}
	words := strings.Fields(line)
	switch strings.TrimRight(strings.ToLower(words[0]), ".") {
	case "please", "kindly", "send", "confirm", "call", "reply", "forward", "share", "review", "schedule", "rsvp":
		return false
	}
	for _, word := range words {
		initials := strings.ReplaceAll(word, ".", "")
		if len([]rune(initials)) > 2 && word == strings.ToUpper(word) {
			return false
		}
	}
	return true
}

// Short questions and requests can be worth answering even without a classifier.
func trivialReply(text string) bool {
	first, rest, _ := strings.Cut(replyclassify.StripQuoted(text), "\n")
	if rest = strings.TrimSpace(rest); rest != "" && !looksLikeSignature(rest) {
		return false
	}
	switch strings.Trim(strings.ToLower(first), " \t\r.,!…") {
	case "", "ok", "okay", "thanks", "thank you", "got it", "received", "thanks, received", "thanks, got it", "noted", "merci", "bien reçu", "merci, bien reçu":
		return true
	}
	return false
}

// threadHistory renders the thread's messages oldest-first for grounding.
func (s *service) threadHistory(ctx context.Context, orgID uuid.UUID, threadID string, sourceID uuid.UUID) string {
	msgs, err := s.threads.GroundingByThread(ctx, orgID, threadID, maxThreadMessages, &sourceID)
	if err != nil || len(msgs) == 0 {
		return ""
	}
	return unibox.RenderGrounding(msgs)
}

func buildReplyPrompt(history, contactCtx string) string {
	var b strings.Builder
	b.WriteString("Thread so far (oldest first):\n\n")
	b.WriteString(history)
	if contactCtx != "" {
		b.WriteString("\n\n")
		b.WriteString(contactCtx)
	}
	b.WriteString("\n\nWrite a reply to the most recent message in this thread. Keep it natural and specific to what they said.")
	return b.String()
}

// contactGrounding renders a compact CRM block for the counterpart contact
// (name, company, known custom fields), or "" when there is no contact or no
// reader wired. Best-effort: a lookup failure just drops the grounding.
func (s *service) contactGrounding(ctx context.Context, orgID, contactID uuid.UUID) string {
	if s.contacts == nil || contactID == uuid.Nil {
		return ""
	}
	contacts, err := s.contacts.GetByIDsAndOrganization(ctx, orgID, []uuid.UUID{contactID})
	if err != nil || len(contacts) != 1 {
		return ""
	}
	c := contacts[0]
	var b strings.Builder
	if name := strings.TrimSpace(c.FirstName + " " + c.LastName); name != "" {
		b.WriteString("Contact: " + name)
		if c.Company != "" {
			b.WriteString(" at " + c.Company)
		}
		b.WriteString("\n")
	}
	if len(c.CustomFields) > 0 {
		parts := make([]string, 0, len(c.CustomFields))
		for k, v := range c.CustomFields {
			if k = strings.TrimSpace(k); k != "" && strings.TrimSpace(v) != "" {
				parts = append(parts, k+": "+v)
			}
		}
		if len(parts) > 0 {
			b.WriteString("Known details: " + strings.Join(parts, ", ") + "\n")
		}
	}
	return strings.TrimSpace(b.String())
}
