package inboxtag

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/app/replyclassify"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/dsn"
	"github.com/warmbly/warmbly/internal/pkg/typesafe"
	"github.com/warmbly/warmbly/internal/repository"
)

// PHASE 1. This service writes labels and a relevance score. It does not
// snooze, does not hold a lead, does not create a task, and does not suppress
// anything. Those are phases 2 and 3 and they are separate changes on purpose:
// a wrongly suppressed address is silent and permanent, so nothing earns that
// power until a human has watched the labels be right for a week.
//
// There is a test asserting this service reaches none of those primitives. If
// you are adding one, you are starting phase 2 and the test should be the first
// thing you change.

// Asker is the model call, narrowed to what the service uses so tests can
// supply a cached response instead of a network.
type Asker interface {
	Ask(ctx context.Context, state any, questions map[string]Question) (*Response, error)
}

// Categories maps label slugs to the workspace category rows they file under.
// set_thread_labels takes category UUIDs, not strings, so the slug -> uuid map
// is resolved once and cached rather than rebuilt per message.
type Categories interface {
	EnsureCategory(ctx context.Context, orgID uuid.UUID, slug string) (uuid.UUID, error)
	// EnsureAll creates the whole taxonomy up front, so every label is
	// filterable from the moment the feature is on rather than appearing one
	// at a time as each first fires.
	EnsureAll(ctx context.Context, orgID uuid.UUID, slugs []string) error
	// AddThreadLabels is additive on purpose. Automatic tagging must never
	// remove a label a teammate applied by hand, and a "set" would do exactly
	// that on every re-classification.
	AddThreadLabels(ctx context.Context, orgID uuid.UUID, threadID, messageID string, categoryIDs []uuid.UUID) error
	// SyncExclusiveLabels makes one label from a family the only one on a
	// thread. Follow-up states change with the calendar, so they are replaced
	// rather than accumulated; nothing outside the named family is touched.
	SyncExclusiveLabels(ctx context.Context, orgID uuid.UUID, evaluated repository.ThreadFollowUpState, family []string, want string) error
	// RemoveAutoLabels takes automatic labels off a thread that no stored
	// verdict in it still carries. A label a person applied is never touched.
	RemoveAutoLabels(ctx context.Context, orgID uuid.UUID, threadID string, slugs []string) error
}

// MailboxAddresses answers "is this one of ours", which is a fact and must
// never be a question.
type MailboxAddresses interface {
	IsOwnAddress(ctx context.Context, orgID uuid.UUID, addr string) (bool, error)
}

// SettingsSource reads a workspace's settings, for its own questions and its
// language hint. The outreach settings repository satisfies it.
type SettingsSource interface {
	GetOutreachSettings(ctx context.Context, orgID uuid.UUID) (*models.AdvancedOutreachSettings, error)
}

type Service struct {
	asker      Asker
	repo       repository.InboxTagRepository
	categories Categories
	mailboxes  MailboxAddresses
	settings   SettingsSource
	// enabled gates the whole feature. Off by default, and off whenever no API
	// key is configured, so an instance that never heard of TypeSafe behaves
	// exactly as it did before.
	enabled bool

	// seeded remembers which workspaces already have the full taxonomy, so the
	// label set is created once per process rather than per message.
	seededMu sync.Mutex
	seeded   map[uuid.UUID]bool
}

func NewService(asker Asker, repo repository.InboxTagRepository, categories Categories, mailboxes MailboxAddresses, enabled bool) *Service {
	return &Service{asker: asker, repo: repo, categories: categories, mailboxes: mailboxes, enabled: enabled}
}

// WireSettings lets the service read each workspace's questions and language
// hint. Without it every workspace gets the built-in set only.
func (s *Service) WireSettings(src SettingsSource) {
	if s != nil {
		s.settings = src
	}
}

// workspaceSettings is what one workspace adds to the classification: its own
// questions and its tagging languages.
type workspaceSettings struct {
	questions []models.InboxTagQuestion
	languages []string
	// actionRequired asks whether automated mail needs the recipient to act.
	actionRequired bool
	// holdsOnOOO is a workspace that holds a lead on an out-of-office reply,
	// the only reader of the return-date answer.
	holdsOnOOO bool
}

// workspace reads them. A failed read costs the workspace's additions for this
// message, never the classification, and keeps the defaults.
func (s *Service) workspace(ctx context.Context, orgID uuid.UUID) workspaceSettings {
	defaults := workspaceSettings{actionRequired: models.DefaultAdvancedOutreachSettings().InboxTagging.ActionRequiredInInbox}
	if s.settings == nil || orgID == uuid.Nil {
		return defaults
	}
	cfg, err := s.settings.GetOutreachSettings(ctx, orgID)
	if err != nil || cfg == nil {
		if err != nil {
			log.Warn().Err(err).Str("org_id", orgID.String()).Msg("inbox tagging: workspace settings not read; built-in set only")
		}
		return defaults
	}
	return workspaceSettings{
		questions:      cfg.InboxTagging.Questions,
		languages:      cfg.InboxTagging.Languages,
		actionRequired: cfg.InboxTagging.ActionRequiredInInbox,
		holdsOnOOO:     cfg.ReplyIntent.Enabled && cfg.ReplyIntent.HoldOnOutOfOffice,
	}
}

func (s *Service) Enabled() bool {
	return s != nil && s.enabled && s.asker != nil && s.repo != nil
}

// Message is the projection the service needs. Built by the caller from the
// stored message; the service never reads the database for it.
type Message struct {
	OrganizationID   uuid.UUID
	UserID           uuid.UUID
	EmailAccountID   uuid.UUID
	MessageID        string
	ThreadID         string
	Subject          string
	BodyText         string
	VerificationText string
	// Snippet stands in for an empty BodyText where the out-of-office hold
	// reads a return date, so the tagger asks about the same words.
	Snippet  string
	FromAddr string
	Headers  map[string][]string
	// InReplyTo names the message this one answers.
	InReplyTo []string
	// PreviousMessage is our last outbound in this thread, so a bare "yes" has
	// something to be an answer to.
	PreviousMessage string
	Campaign        string
	// Outbound is set by the caller from the folder, not guessed from content.
	Outbound bool
	// historical marks a backfill, which labels history and holds nobody, so
	// nothing is asked on behalf of a hold.
	historical bool
}

// Classify runs the whole pipeline for one inbound message. Safe to call on
// anything: it decides for itself whether there is a call to make.
//
// Returns the decision for logging and tests. Errors are returned but callers
// treat them as best-effort: tagging must never block inbox ingest.
func (s *Service) Classify(ctx context.Context, m Message) (Decision, error) {
	if !s.Enabled() {
		return Decision{}, nil
	}

	// 1. Our own mail. Checked before anything else and before any call: given
	// only a body, the model calls our own outbound a human reply at 0.94
	// confidence. This is the filter that makes that impossible.
	if m.Outbound || s.isOwn(ctx, m) {
		return DecideOutbound(), nil
	}

	// 2. Claim before the network call so concurrent deliveries spend once.
	claimed, err := s.repo.Claim(ctx, m.OrganizationID, m.EmailAccountID, m.MessageID, m.ThreadID)
	if err != nil {
		return Decision{}, err
	}
	if !claimed {
		return Decision{}, nil
	}
	release := func() { _ = s.repo.ReleaseClaim(context.Background(), m.OrganizationID, m.MessageID) }

	// 3. Check deterministic subject, sender, and any supplied header signals
	// before spending a model call.
	ctx = typesafe.WithUsage(ctx, "inbox_tagging", m.OrganizationID.String())
	ws := s.workspace(ctx, m.OrganizationID)
	facts := deterministicFacts(m, ws.languages)

	back, confirm := returnDateToConfirm(m, ws, facts.DeterministicKind, time.Now())
	body, previous, campaign := m.BodyText, m.PreviousMessage, m.Campaign
	if facts.DeterministicKind == KindAutoReplyOOO {
		// Keep previous messages out of the return date and verification questions.
		body, previous, campaign = m.holdBody(), "", ""
	} else if strings.TrimSpace(m.BodyText) == "" {
		// The general tagging call cannot confirm a date found only in the snippet.
		confirm = false
	}
	state := BuildState(m.Subject, body, previous, campaign, ws.languages...)
	if facts.VerificationCandidate {
		in := replyclassify.Input{BodyText: m.holdBody(), VerificationText: m.VerificationText}
		wording := trimTo(in.VerificationWording(), BodyLimit)
		if confirm {
			state.VerificationText = wording
		} else {
			state.Body = wording
		}
	}
	var custom []models.InboxTagQuestion

	var resp *Response
	switch {
	case facts.DeterministicKind == "":
		if !HasContent(state) {
			release()
			return Decision{}, nil
		}
		custom = ws.questions
		state.Language = LanguageHint(ws.languages)
		// 4. Send every question, the workspace's own included, in one request
		// to avoid repeated state ingest.
		questions := QuestionsFor(custom, ws.actionRequired)
		if confirm {
			state.ReturnPhrase = back.Phrase
			questions[QReturnDate] = ReturnDateQuestion()
		}
		resp, err = s.asker.Ask(ctx, state, questions)
		if err != nil {
			release()
			return Decision{}, err
		}
	case facts.DeterministicKind == KindAutoReplyOOO && (confirm || (facts.VerificationCandidate && HasContent(state))):
		state.Language = LanguageHint(ws.languages)
		questions := map[string]Question{}
		if confirm {
			state.ReturnPhrase = back.Phrase
			questions[QReturnDate] = ReturnDateQuestion()
		}
		if facts.VerificationCandidate && HasContent(state) {
			questions[KindSenderVerification] = verificationQuestion()
		}
		resp, err = s.asker.Ask(ctx, state, questions)
		if err != nil {
			// The parser's date stands, as it did before the question existed.
			log.Warn().Err(err).Str("message_id", m.MessageID).Msg("inbox tagging: retaining offline auto-reply verdict")
			resp = nil
		}
	case facts.DeterministicKind == KindAutoReplyTicket && facts.VerificationCandidate && HasContent(state):
		state.Language = LanguageHint(ws.languages)
		resp, err = s.asker.Ask(ctx, state, map[string]Question{KindSenderVerification: verificationQuestion()})
		if err != nil {
			resp = nil
		}
	case facts.DeterministicKind == KindNotification && HasContent(state):
		// A notice decided offline is still asked whether it needs acting on.
		qs := NotificationQuestions(ws.questions, ws.actionRequired)
		hadBaseQuestions := len(qs) > 0
		if facts.VerificationCandidate {
			qs[KindSenderVerification] = verificationQuestion()
		}
		if len(qs) > 0 {
			custom = ws.questions
			state.Language = LanguageHint(ws.languages)
			resp, err = s.asker.Ask(ctx, state, qs)
			if err != nil && hadBaseQuestions && !ws.actionRequired {
				release()
				return Decision{}, err
			}
			if err != nil {
				// Filed as before the check existed; --recheck-notifications asks it later.
				log.Warn().Err(err).Str("message_id", m.MessageID).Msg("inbox tagging: action check failed; notification filed unasked")
				resp = nil
			}
		}
	}

	answers := map[string]Answer{}
	model := ""
	tokens := 0
	if resp != nil {
		answers = resp.Answers
		model = resp.Model
		tokens = resp.Usage.InputTokens
	}

	// 5. Code decides. Nothing above this line chose a label.
	decision := DecideWith(answers, facts, custom)
	var returnDate *time.Time
	if decision.ReturnDateAsked {
		returnDate = &back.Back
	}

	if err := s.persist(ctx, m, decision, answers, model, tokens, returnDate); err != nil {
		release()
		return decision, err
	}

	// 6. The only side effect in this phase.
	if err := s.applyLabels(ctx, m, decision); err != nil {
		// The verdict is already stored, so a label that failed to apply is
		// visible on the review page rather than lost.
		log.Warn().Err(err).Str("thread_id", m.ThreadID).Msg("inbox tagging: labels not applied")
	}

	return decision, nil
}

func (s *Service) isOwn(ctx context.Context, m Message) bool {
	if s.mailboxes == nil || m.FromAddr == "" {
		return false
	}
	own, err := s.mailboxes.IsOwnAddress(ctx, m.OrganizationID, m.FromAddr)
	if err != nil {
		// Fail closed: an unknown answer here means we might be about to
		// classify our own send, which is the one wrong answer that looks
		// entirely plausible.
		log.Warn().Err(err).Msg("inbox tagging: could not resolve sender ownership, skipping")
		return true
	}
	return own
}

// DeterministicKind maps definite offline machine signals onto the inbox taxonomy.
func DeterministicKind(m Message, langs []string) string {
	return deterministicFacts(m, langs).DeterministicKind
}

func deterministicFacts(m Message, langs []string) Facts {
	headers := m.Headers
	if len(headers["From"]) == 0 && m.FromAddr != "" {
		headers = make(map[string][]string, len(m.Headers)+1)
		for k, v := range m.Headers {
			headers[k] = v
		}
		headers["From"] = []string{m.FromAddr}
	}
	body := m.BodyText
	if strings.TrimSpace(body) == "" {
		body = m.Snippet
	}
	in := replyclassify.Input{
		Headers:          headers,
		Subject:          m.Subject,
		BodyText:         body,
		VerificationText: m.VerificationText,
		Languages:        langs,
	}
	if replyclassify.IsSystemReport(in) {
		return Facts{DeterministicKind: KindNotification}
	}
	if replyclassify.IsDeliveryFailure(in) {
		if dsn.IsTransientNotice(m.Subject, m.BodyText) {
			return Facts{DeterministicKind: KindBounceSoft}
		}
		return Facts{DeterministicKind: KindBounceHard}
	}
	res, sv := replyclassify.MachineVerdict(in)
	facts := Facts{VerificationURL: sv.URL, VerificationProvider: sv.Provider}
	switch res.Class {
	case replyclassify.ClassSenderVerification:
		facts.DeterministicKind = KindSenderVerification
	case replyclassify.ClassOutOfOffice:
		facts.DeterministicKind = KindAutoReplyOOO
	case replyclassify.ClassAutoReply:
		facts.DeterministicKind = KindNotification
		if isAnswer(m) {
			facts.DeterministicKind = KindAutoReplyTicket
		}
	}
	facts.VerificationCandidate = sv.At && sv.Reason == ""
	return facts
}

// isAnswer reports a message that replies to an earlier one.
func isAnswer(m Message) bool {
	if len(m.InReplyTo) > 0 {
		return true
	}
	subject := strings.ToLower(strings.TrimSpace(m.Subject))
	return strings.HasPrefix(subject, "re:") || strings.HasPrefix(subject, "aw:") || strings.HasPrefix(subject, "sv:")
}

func (s *Service) persist(ctx context.Context, m Message, d Decision, answers map[string]Answer, model string, tokens int, returnDate *time.Time) error {
	raw, err := json.Marshal(answers)
	if err != nil {
		raw = json.RawMessage(`{}`)
	}
	result := &repository.InboxTagResult{
		OrganizationID:   m.OrganizationID,
		EmailAccountID:   m.EmailAccountID,
		MessageID:        m.MessageID,
		ThreadID:         m.ThreadID,
		Kind:             d.Kind,
		KindConfidence:   d.KindConfidence,
		KindSource:       d.KindSource,
		Intent:           d.Intent,
		IntentConfidence: d.IntentConfidence,
		Relevance:        d.Relevance,
		Priority:         d.Priority,
		NeedsReview:      d.NeedsReview,
		ReviewReason:     d.ReviewReason,
		Automated:        d.Automated(),
		Campaign:         m.Campaign,
		ReturnDate:       returnDate,
		Answers:          raw,
		Labels:           d.Labels,
		Model:            model,
		InputTokens:      tokens,
		Historical:       m.historical,
	}
	_, result.DraftSkipReason = DraftDecision(result)
	return s.repo.Save(ctx, result)
}

// seedTaxonomy creates every label once per workspace per process, so the
// filter offers the full set rather than only what has fired so far.
func (s *Service) seedTaxonomy(ctx context.Context, orgID uuid.UUID) {
	if s.categories == nil {
		return
	}
	s.seededMu.Lock()
	seeded := s.seeded[orgID]
	s.seededMu.Unlock()
	if seeded {
		return
	}
	if err := s.categories.EnsureAll(ctx, orgID, AllLabels()); err != nil {
		// Not fatal: the per-label EnsureCategory below still creates whatever
		// this decision needs. Only the "all labels visible" guarantee is lost
		// until the next attempt.
		log.Warn().Err(err).Msg("inbox tagging: could not seed the label taxonomy")
		return
	}
	s.seededMu.Lock()
	if s.seeded == nil {
		s.seeded = map[uuid.UUID]bool{}
	}
	s.seeded[orgID] = true
	s.seededMu.Unlock()
}

func (s *Service) applyLabels(ctx context.Context, m Message, d Decision) error {
	if s.categories == nil || m.ThreadID == "" || len(d.Labels) == 0 {
		return nil
	}
	s.seedTaxonomy(ctx, m.OrganizationID)
	ids := make([]uuid.UUID, 0, len(d.Labels))
	for _, label := range d.Labels {
		id, err := s.categories.EnsureCategory(ctx, m.OrganizationID, label)
		if err != nil {
			return err
		}
		ids = append(ids, id)
	}
	return s.categories.AddThreadLabels(ctx, m.OrganizationID, m.ThreadID, m.MessageID, ids)
}

// MessageFrom projects a stored inbound message into the service's input.
// Direction comes from the folder the message is in, never from its content.
func MessageFrom(orgID, userID uuid.UUID, msg *models.EmailMessageStoreData, headers map[string][]string, previous, campaign string) Message {
	from := ""
	if len(msg.FromAddr) > 0 {
		from = strings.TrimSpace(msg.FromAddr[0])
	}
	if headers == nil {
		// The sync carries the classification headers as pseudo-flags.
		headers = replyclassify.FlagHeaders(msg.Flags)
	}
	if from != "" && len(headers["From"]) == 0 {
		headers["From"] = []string{from}
	}
	return Message{
		OrganizationID:   orgID,
		UserID:           userID,
		EmailAccountID:   msg.EmailID,
		MessageID:        msg.MessageID,
		ThreadID:         msg.ThreadID,
		Subject:          msg.Subject,
		BodyText:         msg.BodyText,
		VerificationText: msg.VerificationText,
		Snippet:          msg.Snippet,
		FromAddr:         from,
		Headers:          headers,
		InReplyTo:        msg.InReplyTo,
		PreviousMessage:  previous,
		Campaign:         campaign,
		Outbound:         !msg.MayBeInbound(),
	}
}

// ── Backfill ───────────────────────────────────────────────────────────────

// BackfillProgress is reported after each message so a long run says what it
// is doing rather than going quiet for an hour.
type BackfillProgress struct {
	Considered int
	Classified int
	Skipped    int
	Failed     int
	Tokens     int
}

// BackfillOptions bound one run.
type BackfillOptions struct {
	// Since is the oldest message to consider.
	Since time.Time
	// Limit caps how many messages this run classifies. A backfill over a
	// large mailbox is real money and real time, so it is always bounded and
	// always resumable rather than being one unbounded job.
	Limit int
	// DryRun lists what would be classified and calls nothing. This is how you
	// find out the size and cost of a run before paying for it.
	DryRun bool
	// OnProgress is called after each message. Optional.
	OnProgress func(BackfillProgress, string)
	// RecheckColdInbound re-classifies stored cold_inbound verdicts in threads
	// that belong to a campaign, instead of untagged mail. Those verdicts were
	// made without the campaign in the state.
	RecheckColdInbound bool
	// RecheckNotifications asks stored notifications whether they need acting
	// on, instead of untagged mail. Those verdicts were made before the
	// question existed, so a failed payment among them sits in Automated.
	RecheckNotifications bool
}

// ErrNothingToAsk refuses a notification re-check for a workspace that asks
// automated mail nothing.
var ErrNothingToAsk = errors.New("this workspace does not ask notifications whether they need action: turn on \"Keep mail that needs action in the inbox\" under Settings > Sending first")

// Backfill classifies historical inbound mail that has never been tagged.
//
// It exists because a classifier that only sees new arrivals is useless on the
// day you turn it on: the inbox you want sorted is the one already sitting
// there. Phase 1 of the plan says to run it over the existing inbox for exactly
// that reason, and then watch it for a week.
//
// Safe to re-run. Every message is idempotent on its Message-ID, so an
// interrupted run resumes where it stopped and a repeated run costs nothing.
// Cancelling the context stops it cleanly: each message is saved as it goes, so
// the work already done is kept.
func (s *Service) Backfill(ctx context.Context, orgID uuid.UUID, opts BackfillOptions) (BackfillProgress, error) {
	var p BackfillProgress
	if !s.Enabled() {
		return p, errors.New("inbox tagging is not enabled on this instance")
	}
	if opts.Limit <= 0 {
		opts.Limit = 200
	}

	if opts.RecheckColdInbound && opts.RecheckNotifications {
		return p, errors.New("re-check cold inbound mail and notifications in separate runs")
	}

	var candidates []repository.BackfillCandidate
	var langs []string
	var err error
	switch {
	case opts.RecheckColdInbound:
		candidates, err = s.repo.ListColdInboundInCampaignThreads(ctx, orgID, opts.Since, opts.Limit)
	case opts.RecheckNotifications:
		ws := s.workspace(ctx, orgID)
		if !ws.actionRequired {
			return p, ErrNothingToAsk
		}
		langs = ws.languages
		candidates, err = s.repo.ListUncheckedNotifications(ctx, orgID, opts.Since, opts.Limit)
	default:
		candidates, err = s.repo.ListUntagged(ctx, orgID, opts.Since, opts.Limit)
	}
	if err != nil {
		return p, err
	}

	// The taxonomy is created up front even on a dry run, so the labels are
	// filterable in the inbox before the first message is classified.
	if !opts.DryRun {
		s.seedTaxonomy(ctx, orgID)
	}

	for _, c := range candidates {
		if err := ctx.Err(); err != nil {
			return p, err
		}
		p.Considered++

		if opts.DryRun {
			p.Classified++
			if opts.OnProgress != nil {
				opts.OnProgress(p, c.Subject)
			}
			continue
		}

		// Our previous message in the thread, looked up rather than asked:
		// a reply cannot be read without the thing it replies to.
		previous, campaign, err := s.repo.PreviousOutbound(ctx, c.EmailAccountID, c.ThreadID, c.InReplyTo, c.InternalDate)
		if err != nil {
			log.Warn().Err(err).Str("message_id", c.MessageID).Msg("inbox tagging backfill: thread context not read")
		}

		var stale []string
		if opts.RecheckColdInbound {
			if campaign == "" {
				p.Skipped++
				if opts.OnProgress != nil {
					opts.OnProgress(p, c.Subject)
				}
				continue
			}
			// The stored verdict is dropped so the claim below takes the
			// message again. A failed call leaves it untagged, which the next
			// plain backfill picks up.
			stale, err = s.repo.Reopen(ctx, orgID, c.MessageID, KindColdInbound)
			if err != nil {
				p.Failed++
				log.Warn().Err(err).Str("message_id", c.MessageID).Msg("inbox tagging recheck: verdict not reopened")
				continue
			}
		}
		if opts.RecheckNotifications {
			// Nothing to read is never asked, so reopening it would loop forever.
			if !HasContent(BuildState(c.Subject, c.BodyText, "", "", langs...)) {
				p.Skipped++
				if opts.OnProgress != nil {
					opts.OnProgress(p, c.Subject)
				}
				continue
			}
			stale, err = s.repo.Reopen(ctx, orgID, c.MessageID, KindNotification)
			if err != nil {
				p.Failed++
				log.Warn().Err(err).Str("message_id", c.MessageID).Msg("inbox tagging recheck: verdict not reopened")
				continue
			}
		}

		d, err := s.Classify(ctx, Message{
			OrganizationID:  orgID,
			UserID:          c.UserID,
			EmailAccountID:  c.EmailAccountID,
			MessageID:       c.MessageID,
			ThreadID:        c.ThreadID,
			Subject:         c.Subject,
			BodyText:        c.BodyText,
			FromAddr:        c.FromAddr,
			Headers:         replyclassify.FlagHeaders(c.Flags),
			InReplyTo:       c.InReplyTo,
			PreviousMessage: previous,
			Campaign:        campaign,
			historical:      true,
		})
		// Whatever the old verdict wrote and the new one does not comes off,
		// unless another verdict in the thread still carries it.
		// Only a verdict that was actually stored may take labels away: a lost
		// claim or an empty body returns no error and no verdict.
		stored := err == nil && d.KindSource != "" && !d.Skipped()
		if drop := labelsNotIn(stale, d.Labels); stored && len(drop) > 0 && s.categories != nil {
			if rerr := s.categories.RemoveAutoLabels(ctx, orgID, c.ThreadID, drop); rerr != nil {
				log.Warn().Err(rerr).Str("thread_id", c.ThreadID).Msg("inbox tagging recheck: stale labels kept")
			}
		}
		_, asked := d.SignalStrength[SigActionRequired]
		switch {
		case err != nil:
			p.Failed++
			log.Warn().Err(err).Str("message_id", c.MessageID).Msg("inbox tagging backfill: message failed")
		case opts.RecheckNotifications && stored && d.Kind == KindNotification && !asked:
			p.Failed++
		case d.Skipped() || d.KindSource == "":
			p.Skipped++
		default:
			p.Classified++
		}

		if opts.OnProgress != nil {
			opts.OnProgress(p, c.Subject)
		}
	}

	return p, nil
}

func labelsNotIn(old, kept []string) []string {
	var out []string
	for _, l := range old {
		if !slices.Contains(kept, l) {
			out = append(out, l)
		}
	}
	return out
}

// RecordActions stores what a verdict was allowed to do, for the review page.
func (s *Service) RecordActions(ctx context.Context, orgID uuid.UUID, messageID string, actions []string) error {
	if s == nil || s.repo == nil {
		return nil
	}
	return s.repo.RecordActions(ctx, orgID, messageID, actions)
}

// PreviousContext exposes the thread lookup to callers that build a Message
// themselves, so the live ingest path and the backfill give the model the same
// context rather than one of them sending a reply with nothing to answer.
// Nil-safe and never fatal: no previous message is the normal case for the
// first inbound of a thread.
func (s *Service) PreviousContext(ctx context.Context, accountID uuid.UUID, threadID string, inReplyTo []string, before time.Time) (string, string) {
	if !s.Enabled() || (threadID == "" && len(inReplyTo) == 0) {
		return "", ""
	}
	body, campaign, err := s.repo.PreviousOutbound(ctx, accountID, threadID, inReplyTo, before)
	if err != nil {
		log.Warn().Err(err).Str("thread_id", threadID).Msg("inbox tagging: thread context not read")
		return "", ""
	}
	return body, campaign
}
