package repository

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
)

// CampaignContactProgress represents the progress of a contact in a campaign
type CampaignContactProgress struct {
	CampaignID   uuid.UUID
	ContactID    uuid.UUID
	SequenceID   uuid.UUID
	SentAt       *time.Time
	OpenedAt     *time.Time
	ClickedAt    *time.Time
	RepliedAt    *time.Time
	BouncedAt    *time.Time
	ComplainedAt *time.Time
	// ReplyClass is the layered classifier verdict for the contact's reply
	// (positive | negative | neutral | auto_reply | out_of_office | unsubscribe |
	// unknown; "" when no reply was classified). Read by the reply_* branch
	// conditions. RepliedAt is set ONLY for human replies, so an automated reply
	// can carry a ReplyClass here without ever tripping "replied"/stop_on_reply.
	ReplyClass string
	// AILabel is the case a "switch" sequence step stored for the contact on this
	// step ("" when the step has no labels or the AI could not decide). Read by
	// the ai_label branch conditions.
	AILabel string
	// ReplyIntent is the inbox tagging intent of the contact's human reply on
	// this step (agreed, wants_pricing, not_now, ...; "" when tagging is off or
	// the classifier was not sure). Read by the reply_intent branch condition.
	ReplyIntent string
	// Social signals for the contact in this campaign, read by the social_* branch conditions:
	// LinkedIn connection and pending invite with the campaign's accounts, replies by channel
	// since entering, and Open Profile (nil until the background lookup answers).
	SocialConnectedAt   *time.Time
	SocialInvitePending bool
	SocialReplied       map[string]time.Time
	SocialOpenProfile   *bool
}

// CampaignProgress represents overall campaign progress
type CampaignProgress struct {
	TotalContacts    int
	TotalSequences   int
	EmailsSent       int
	EmailsPending    int
	EmailsOpened     int
	EmailsClicked    int
	EmailsReplied    int
	EmailsBounced    int
	EmailsComplained int
}

// CampaignRollingRates holds windowed send/bounce/complaint counts for a
// campaign, used by the deliverability circuit breaker so it reacts to recent
// behaviour rather than a campaign's lifetime average.
type CampaignRollingRates struct {
	Sent       int
	Bounced    int
	Complained int
}

// ContactSequencePair represents a contact and sequence combination
type ContactSequencePair struct {
	Allowance  *SenderAllowance
	ContactID  uuid.UUID
	SequenceID uuid.UUID
	// IsNewLead is true when this pair is the contact's first step (sequence
	// position 1). Drives the per-day new-lead counter and cap.
	IsNewLead bool
	// NotBefore is the earliest instant routing allows the step: the entry
	// delay for a new lead, the previous step's wait for a follow-up. Nil means
	// "due now". The placer floors its base time with it, so a wait routing
	// honours can never be dropped by the placement pass.
	NotBefore *time.Time
	// Instant is true when the branch that chose SequenceID is an instant one.
	// Its signal already happened, so the target step's own wait_after does not
	// gate it and the placer must not re-add that delay (issue #583).
	Instant bool
	// AssignedSender is the mailbox this lead's sequence is bound to, set when
	// its first email was reserved. The placer sends from it rather than
	// rotating, so every step of one conversation comes from one address.
	AssignedSender *uuid.UUID
	// ESPRule keys the campaign's provider rule for this recipient, empty when none applies.
	ESPRule string
}

type CampaignSequencePair struct {
	CampaignID uuid.UUID
	SequenceID uuid.UUID
}

// StuckDispatch is a send that was reserved and handed to a worker but whose
// outcome never came back: no EMAIL_SENT stamped it, no EMAIL_FAILED walked it
// back. The reclaimer resolves these.
type StuckDispatch struct {
	CampaignID   uuid.UUID
	ContactID    uuid.UUID
	SequenceID   uuid.UUID
	TaskID       *uuid.UUID
	DispatchedAt time.Time
}

// ThreadParent is the email a campaign step should be sent as a reply to: the
// last one this contact actually received from this campaign. MessageID
// becomes the follow-up's In-Reply-To/References, which is the only thing the
// RECIPIENT's client threads on; ThreadID is the provider-side conversation
// handle and is what makes the follow-up land in the same thread in the
// SENDER's mailbox (Gmail, empty elsewhere).
type ThreadParent struct {
	// TaskID is the parent send's task, which finds its synced Sent copy for the follow-up's quote.
	TaskID    uuid.UUID
	MessageID string
	ThreadID  string
	// SenderID is the mailbox that sent the parent. A provider thread handle
	// only means something inside the mailbox that owns it, so a follow-up
	// leaving from a different address must not carry it.
	SenderID uuid.UUID
	// Subject is the conversation's subject: the one the opening send carried
	// (its A/B arm's when one replaced the step's), not the parent's own. A
	// reply carries it, and Gmail refuses to file a message in a thread it
	// does not match.
	Subject string
	// SubjectSent marks Subject as recorded off a send, already rendered for
	// this contact; otherwise it is the opening step's template.
	SubjectSent bool
	// References is every Message-ID of the conversation the contact received,
	// oldest first and ending with MessageID, whichever mailbox sent each.
	References []string
}

// ThreadParentState is what a lead's earlier email steps say about sending a
// step that replies in their thread.
type ThreadParentState struct {
	// PendingSince is set while an earlier step is handed off with no outcome
	// and no Message-ID yet: the oldest such hand-off. The reply waits.
	PendingSince *time.Time
	// WalkedBack counts latest steps whose recorded outcome is that nothing
	// was sent, given back so routing offers them again before the reply.
	WalkedBack int
}

// CampaignProgressRepository defines methods for campaign progress tracking
type CampaignProgressRepository interface {
	ChangeExternalReplies(ctx context.Context, change models.ExternalReplyChange) (int, []string, error)
	// ReserveSend claims (campaign, contact, step) for one send BEFORE the
	// command goes on the bus, which is what lets a later tick tell "dispatched,
	// outcome unknown" apart from "never attempted". It also refuses a lead
	// whose flow is held, or whose campaign is no longer active, under a row lock,
	// so a pause cannot be raced by a send already on its way. It stamps dispatched_at and
	// counts the send against the day's counters in one transaction, and reports
	// false when the step is already in flight or already sent — in which case
	// the caller must NOT dispatch. Resolve every reservation exactly once:
	// RecordEmailSent on a successful hand-off, ReleaseSend when the command
	// provably never left, RecordSendFailure on a worker failure.
	//
	// senderID binds the lead to the mailbox this send goes out from, in the
	// same transaction, so the rest of its sequence follows the address the
	// contact has already seen. Pass uuid.Nil to leave the binding alone.
	//
	// arm is the step A/B arm this send carries, nil when no split ran; it is
	// rewritten on every claim so it always names the copy actually sent.
	ReserveSend(ctx context.Context, campaignID, contactID, sequenceID, taskID, senderID uuid.UUID, newLead bool, arm *models.StepABArm, tracking models.SendTracking, allowance *SenderAllowance) (bool, error)
	// ReleaseSend gives a reservation back when the send provably never reached
	// the bus (no worker assigned, worker offline), so the step is retried on the
	// next tick without spending an attempt. Only an unstamped reservation is
	// touched, so it can never undo a real send. A lead whose binding to a
	// mailbox came from this reservation alone is unbound again, so a mailbox
	// that never actually wrote to the contact cannot keep their sequence.
	ReleaseSend(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, newLead bool) error
	// Record email status
	RecordEmailSent(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error
	// StampReservedSend stamps a step sent only while taskID still holds its
	// reservation; false means the reservation was walked back first.
	StampReservedSend(ctx context.Context, campaignID, contactID, sequenceID, taskID uuid.UUID) (bool, error)
	// ResolveThreadParent reports whether the lead's earlier email steps have
	// settled, so a step replying in their thread can go out.
	ResolveThreadParent(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (*ThreadParentState, error)
	// StampDispatchedSend is the repair path for a send whose reservation was
	// written but whose sent_at stamp was lost (the control plane died, or its
	// write failed, between the dispatch and the stamp). The worker's own
	// EMAIL_SENT calls it, so a delivered email always ends up with the timing
	// stamp follow-up pacing reads. Returns true when it actually repaired one.
	StampDispatchedSend(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (bool, error)
	// ListStuckDispatches returns reservations older than olderThan that no
	// worker result ever resolved.
	ListStuckDispatches(ctx context.Context, olderThan time.Duration, limit int) ([]StuckDispatch, error)
	// RecordSendFailure walks back a step the worker could not send: the
	// reservation and sent_at are cleared so routing offers the step again, and
	// the attempt is counted. It returns the attempts so far and whether the
	// lead has now exhausted
	// config.CampaignSendMaxAttempts. rolledBack is false when there was
	// nothing to walk back (a duplicate result, or the send was already retried).
	// A lead with nothing else delivered is unbound from the mailbox that
	// failed, so rotation can offer it a working one.
	RecordSendFailure(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, reason string) (attempts int, exhausted bool, rolledBack bool, err error)
	// WalkBackSend is RecordSendFailure with the attempt optionally left
	// uncounted, for a failure the retry is known not to repeat.
	WalkBackSend(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, reason string, countAttempt bool) (attempts int, exhausted bool, rolledBack bool, err error)
	// BouncedCopyAddresses reports which of the campaign's own CC/BCC
	// addresses have bounced on a send of this campaign.
	BouncedCopyAddresses(ctx context.Context, campaignID uuid.UUID, addresses []string) (map[string]bool, error)
	// LastSenderForLead is the mailbox a lead was LAST actually sent from,
	// read from the campaign tasks that dispatched its steps. It answers the
	// case campaign_leads.email_account_id cannot: a lead removed from the
	// campaign and added back keeps every step it was sent but starts a new
	// row, and the address it last heard from is still the one to keep. Nil
	// when nothing was ever sent to it in this campaign.
	LastSenderForLead(ctx context.Context, campaignID, contactID uuid.UUID) (*uuid.UUID, error)
	// ThreadParentForLead is the last email this contact actually received
	// from this campaign, for threading the next step onto it. Nil when the
	// contact has had nothing from this campaign yet (their first email opens
	// the conversation) or when the worker never reported a Message-ID for it.
	ThreadParentForLead(ctx context.Context, campaignID, contactID uuid.UUID) (*ThreadParent, error)
	// HasSentSteps reports whether the contact has any other step of the
	// campaign stamped sent, which is what decides if a failed send was the
	// lead's first step (a "new lead" for the daily new-lead counter).
	HasSentSteps(ctx context.Context, campaignID, contactID uuid.UUID) (bool, error)
	RecordEmailOpened(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, machine bool) error
	RecordEmailClicked(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error
	// UnrecordEmailClicked clears clicked_at when every logged click on the
	// step turned out to be automated (a burst recognised after the first
	// click already stamped it). clicked_at keeps meaning "a person clicked".
	UnrecordEmailClicked(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error
	// GetStepSentAt returns when the step was dispatched (nil when it was not),
	// the reference point for telling an instant machine open or click from a
	// person's.
	GetStepSentAt(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (*time.Time, error)
	// IsInboundReplySource confirms the stored unibox row is not outbound.
	IsInboundReplySource(ctx context.Context, emailAccountID, messageID uuid.UUID) (bool, error)
	// CampaignContactSentFromAccount confirms the mailbox sent this contact a campaign step.
	CampaignContactSentFromAccount(ctx context.Context, campaignID, contactID, emailAccountID uuid.UUID) (bool, error)
	// ClaimIncomingReply leases one stored inbound message for reply processing.
	ClaimIncomingReply(ctx context.Context, emailAccountID, messageID uuid.UUID) (uuid.UUID, error)
	// CompleteIncomingReply prevents a successfully processed message from being retried.
	CompleteIncomingReply(ctx context.Context, emailAccountID, messageID, claimToken uuid.UUID) error
	// RecordEmailReplied stamps a human reply while its source is still inbound.
	RecordEmailReplied(ctx context.Context, campaignID, contactID, sequenceID, emailAccountID, messageID uuid.UUID) (bool, error)
	// RecordSocialReplied stamps a human social reply on the step it answers; false when the step was never reached.
	RecordSocialReplied(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (bool, error)
	// RecordStepSkipped marks a step passed without sending, so routing moves on; reason names why.
	RecordStepSkipped(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, reason string) error
	// RecordStepStopped takes the contact out of the campaign at this step, dropped as a step out of attempts is.
	RecordStepStopped(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, reason string) error
	// DeferStep holds one step back for one contact until at; routing passes the contact over meanwhile.
	DeferStep(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, at time.Time) error
	RecordEmailBounced(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error
	RecordEmailComplained(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error

	// RecordReplyClassification stores the layered classifier verdict
	// (class/confidence/source) for the contact's reply on the given step. This
	// is the data the reply_* branch conditions read. It does NOT stamp
	// replied_at — only a HUMAN reply should set replied_at (so automated replies
	// never trip stop_on_reply / the "replied" condition). Callers stamp
	// replied_at separately via RecordEmailReplied for human replies only.
	RecordReplyClassification(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, class, source string, confidence float64) error
	// RecordAILabel stores the case a "switch" sequence step chose for the contact
	// on that step. Upserts (the AI step runs before its progress row is stamped
	// sent). Read by the ai_label branch conditions when routing out of the step.
	RecordAILabel(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, label string) error
	// RecordReplyIntent stores the inbox tagging intent of the contact's reply on
	// the given step. Upserts on the same key as RecordReplyClassification and
	// touches only reply_intent. Read by the reply_intent branch condition.
	RecordReplyIntent(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, intent string) error
	// GetLatestReplyClass returns the most-recent classified reply class for a
	// contact in a campaign ("" when none). Convenience getter for the branch
	// evaluator / callers that need only the class.
	GetLatestReplyClass(ctx context.Context, contactID, campaignID uuid.UUID) (string, error)

	// GetResolvedAIVariables returns the per-recipient AI variable text already
	// generated for this (campaign, contact, step), keyed by variable id (empty
	// map when the row or column is empty). The send path reads this first so a
	// task redelivery reuses cached copy instead of re-generating and re-charging.
	GetResolvedAIVariables(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (map[string]string, error)
	// SaveResolvedAIVariable upserts one resolved AI variable (varID -> text) into
	// the ai_variables_resolved jsonb, creating the progress row if it is missing
	// (the AI resolve runs before the row is stamped sent), mirroring RecordAILabel.
	SaveResolvedAIVariable(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, varID, text string) error

	// ClaimInstantFire atomically claims the one-time right to run the instant
	// action chain for the contact's current step FOR A SINGLE EVENT KIND
	// ("reply" / "open" / "click"). It appends eventKind to the instant_fired
	// array only when that kind is not already present and reports whether THIS
	// call won the claim (true) or that kind had already fired (false). This is
	// the per-(step, event) exactly-once gate behind instant automations: a
	// redelivered event of the same kind (or an auto-reply followed by a human
	// reply on the same step) sees the kind in the array and is a no-op, while a
	// DIFFERENT kind on the same step (a contact who opens AND clicks AND replies)
	// is still free to fire its own chain exactly once. The progress row already
	// exists at call time (RecordReplyClassification / RecordEmailOpened /
	// RecordEmailClicked upsert/update it just before), so a missing row
	// (claimed == false) safely means "nothing to fire".
	ClaimInstantFire(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, eventKind string) (bool, error)

	// Query methods
	GetCampaignProgress(ctx context.Context, campaignID uuid.UUID) (*CampaignProgress, error)
	GetCampaignRollingRates(ctx context.Context, campaignID uuid.UUID, since time.Time) (*CampaignRollingRates, error)
	GetContactProgress(ctx context.Context, campaignID, contactID uuid.UUID) ([]CampaignContactProgress, error)
	GetContactLastSequenceTime(ctx context.Context, contactID, campaignID uuid.UUID) (*time.Time, error)
	CheckContactHasReplied(ctx context.Context, contactID, campaignID uuid.UUID) (bool, error)
	CountEmailsSentTodayByOrganization(ctx context.Context, organizationID uuid.UUID) (int, error)
	// GetLatestCampaignSequenceForContact returns the contact's latest sent
	// email step sent at or before receivedAt; a zero receivedAt is unknown and
	// bounds nothing.
	GetLatestCampaignSequenceForContact(ctx context.Context, contactID uuid.UUID, receivedAt time.Time) (*CampaignSequencePair, error)

	// FindRoutedPairs selects the (contact, step) pairs that are due now by
	// following each contact's step rules (the branching tree) rather than a
	// flat position order, in routing order, up to limit of them.
	// Follow-ups come first. The legacy priority flag is ignored. excludeNewLeads drops
	// first-step pairs entirely so the new-lead/day cap can be enforced while
	// follow-ups keep flowing. The second return value, when NO pair is due, is
	// the soonest time a waiting contact's condition window elapses — the
	// scheduler should defer and re-check then rather than completing.
	// paced names the pool mailboxes that cannot take a send right now but will
	// be able to on their own, mapped to when; a lead already bound to one is
	// skipped for this pass and reported through the next-due time instead of
	// parking every lead behind it. Nil applies no sender gate.
	//
	// More than one pair is returned because placement can refuse a SINGLE
	// lead (ESP-strict finds no same-provider mailbox, the lead's own mailbox
	// is busy, the recipient's preferred hours are hours away) and the leads
	// behind them are still sendable. One pair and one refusal used to park the
	// whole campaign.
	//
	// waitingOnSender reports that the returned next-due moment is a lead
	// waiting for its own mailbox rather than for a step's wait or a condition
	// window, so the caller can say which.
	FindRoutedPairs(ctx context.Context, campaignID uuid.UUID, orderBy, orderDir, orderField string, prioritizeNewLeads, excludeNewLeads bool, paced PacedSenders, open *OpenClocks, limit int) (pairs []ContactSequencePair, nextDue *time.Time, waitingOnSender bool, err error)
	// RouteContact runs the same routing for ONE contact and reports where
	// their flow goes next, plus the pre-send gate that excludes them, so a
	// per-contact preview reads the facts the send path reads.
	RouteContact(ctx context.Context, campaignID, contactID uuid.UUID) (*ContactRoute, error)
	// LeadSupply runs the same routing over every lead and counts where
	// each one stands, so a day's plan knows how many sends the leads can
	// take rather than only how many the mailboxes can give. until is the
	// end of the day being planned.
	// unavailable is the pool mailboxes that cannot send for the rest of the
	// day: a lead bound to one waits for it, as FindRoutedPairs makes it,
	// rather than counting as a send another mailbox could make.
	LeadSupply(ctx context.Context, campaignID uuid.UUID, until time.Time, unavailable map[uuid.UUID]bool) (*LeadSupply, error)

	// CountUndeliverableLeads counts the leads FindRoutedPairs excludes
	// because address verification refused them. Reported when a campaign
	// finishes, so "completed" never silently means "skipped everybody".
	CountUndeliverableLeads(ctx context.Context, campaignID uuid.UUID) (int, error)

	// HoldLead parks ONE contact's flow inside ONE campaign until `until` (nil
	// for a hold only a person lifts), without unsubscribing them and without
	// removing them from the campaign. source is "manual" or "out_of_office".
	//
	// An automatic hold never overrules a person: a live manual hold is left
	// alone, and a live automatic one is only ever extended, never cut short.
	// A manual hold always wins. Reports whether it wrote one.
	// Returns the hold it wrote, or nil when it wrote none.
	HoldLead(ctx context.Context, campaignID, contactID uuid.UUID, until *time.Time, reason, source string) (*models.LeadHold, error)
	// HoldLeadIfUnheld writes a manual hold only while none is live on the row it updates (ErrLeadAlreadyHeld otherwise).
	HoldLeadIfUnheld(ctx context.Context, campaignID, contactID uuid.UUID, until *time.Time, reason string) (*models.LeadHold, error)
	// HoldLeadEverywhere parks ONE contact's flow in EVERY campaign they are
	// still a lead of, under the same guard as HoldLead. Returns the campaigns
	// it actually held, so a caller can tell a refusal from a hold.
	//
	// Being away is a property of the person, not of one sequence: a contact
	// in two live campaigns used to have one of them held while the other kept
	// writing to the empty desk (issue #518).
	HoldLeadEverywhere(ctx context.Context, contactID uuid.UUID, until *time.Time, reason, source string) ([]uuid.UUID, error)
	// HoldLeadElsewhere is HoldLeadEverywhere except in exceptCampaignID.
	HoldLeadElsewhere(ctx context.Context, contactID, exceptCampaignID uuid.UUID, until *time.Time, reason, source string) ([]uuid.UUID, error)
	// ResumeLead lifts the hold now and reports whether there was one to lift.
	// The held time is dropped rather than carried, because "resume now" means
	// now: the step's remaining wait is only preserved when a hold ends on its
	// own. Returns ErrLeadNotInCampaign when the contact is not a lead.
	ResumeLead(ctx context.Context, campaignID, contactID uuid.UUID) (bool, error)
	// ResumeLeadIfHeld lifts the ordinary hold only while it is exactly expected; false when no live hold is left.
	ResumeLeadIfHeld(ctx context.Context, campaignID, contactID uuid.UUID, expected models.LeadHold) (bool, error)
	// ReplaceLeadHoldIfHeld writes a manual hold over exactly the expected ordinary hold, keeping its start.
	ReplaceLeadHoldIfHeld(ctx context.Context, campaignID, contactID uuid.UUID, expected models.LeadHold, until *time.Time, reason string) (*models.LeadHold, error)
	// CountHeldLeads counts the leads whose flow is parked right now, so a
	// campaign whose remaining leads are all held is not closed as finished.
	CountHeldLeads(ctx context.Context, campaignID uuid.UUID) (int, error)
	// GetLeadHold reads the live hold on one lead (nil when it is not held,
	// including a dated hold that has since expired). Returns
	// ErrLeadNotInCampaign when the contact is not a lead of the campaign.
	GetLeadHold(ctx context.Context, campaignID, contactID uuid.UUID) (*models.LeadHold, error)
	// ProviderSkipped reports whether the campaign's provider rules skip this contact right now.
	ProviderSkipped(ctx context.Context, campaignID, contactID uuid.UUID) (bool, error)
	// GetEffectiveLeadHold reads the hold routing enforces: pending send outcome, then review, then the live hold slot.
	GetEffectiveLeadHold(ctx context.Context, campaignID, contactID uuid.UUID) (*models.LeadHold, error)
	// GetEffectiveLeadHolds is the batch GetEffectiveLeadHold: leads map to a hold or nil, non-leads have no key.
	GetEffectiveLeadHolds(ctx context.Context, campaignID uuid.UUID, contactIDs []uuid.UUID) (map[uuid.UUID]*models.LeadHold, error)

	// ListLeadCC reads the contacts copied on one lead, each with whether the
	// next email carries them.
	ListLeadCC(ctx context.Context, campaignID, contactID uuid.UUID) ([]models.CampaignLeadCC, error)
	// SetLeadCC replaces the contacts copied on one lead. See the ErrLeadCC
	// errors for what it refuses.
	SetLeadCC(ctx context.Context, orgID, campaignID, contactID uuid.UUID, ccIDs []uuid.UUID) error
	// MarkLeadCCBounced records a bounce on the copy of one lead's thread sent
	// to address, and returns that copy's contact, or nil when address is not
	// one of the lead's copies.
	MarkLeadCCBounced(ctx context.Context, campaignID, contactID uuid.UUID, address string) (*uuid.UUID, error)
	// LeadForCopiedReply finds the lead whose thread a copied contact is
	// answering in: the latest email step sent to a lead that copies them
	// from emailAccountID, or with its Reply-To naming it. Nil when there is none.
	LeadForCopiedReply(ctx context.Context, ccContactID, emailAccountID uuid.UUID) (*CopiedLeadRef, error)
	// CompanyReplyLeads pages, after the given lead, through the leads a reply
	// from someone on domain stops: in organizationID's campaigns with
	// stop_on_company_reply, not yet replied, with a completed send at or before
	// receivedAt from emailAccountID or whose Reply-To named it.
	CompanyReplyLeads(ctx context.Context, organizationID uuid.UUID, domain string, emailAccountID uuid.UUID, receivedAt time.Time, after CopiedLeadRef) ([]CopiedLeadRef, error)
	// SuggestLeadCC offers the lead's likely colleagues: same company name, or
	// the same email domain when that domain is not a personal mail service.
	SuggestLeadCC(ctx context.Context, orgID, campaignID, contactID uuid.UUID, limit int) ([]models.CampaignLeadCCSuggestion, error)
}

// ErrLeadNotInCampaign is returned when a hold is asked for on a contact that
// is not a lead of the campaign. Callers turn it into a 404.
var ErrLeadNotInCampaign = errors.New("contact is not a lead of this campaign")

// ErrLeadAlreadyHeld is returned by HoldLeadIfUnheld when a live hold is in place.
var ErrLeadAlreadyHeld = errors.New("lead is already held in this campaign")

// ErrLeadHoldChanged is returned by ResumeLeadIfHeld when a different hold is live.
var ErrLeadHoldChanged = errors.New("lead hold changed")

// ErrLeadHoldNotResumable is returned by ResumeLeadIfHeld while review or a send outcome is pending.
var ErrLeadHoldNotResumable = errors.New("lead is waiting for review or a send outcome")

type campaignProgressRepository struct {
	db *pgxpool.Pool
}

// NewCampaignProgressRepository creates a new campaign progress repository
func NewCampaignProgressRepository(db *pgxpool.Pool) CampaignProgressRepository {
	return &campaignProgressRepository{db: db}
}

// ReserveSend claims the step for one send before the command is published.
// The claim and the day's counters move together because both must survive a
// crash in the dispatch window: a reservation without its count would let the
// daily cap over-send, and a count without its reservation would charge for a
// send nobody ever made.
//
// The ON CONFLICT ... WHERE is the whole exactly-once gate: a row already in
// flight (dispatched_at set) or already sent updates nothing and returns no
// row, so two ticks that picked the same pair cannot both dispatch. A step
// walked back after a worker failure has both cleared and is claimable again.
func (r *campaignProgressRepository) ReserveSend(ctx context.Context, campaignID, contactID, sequenceID, taskID, senderID uuid.UUID, newLead bool, arm *models.StepABArm, tracking models.SendTracking, allowance *SenderAllowance) (bool, error) {
	tx, err := beginResultTx(ctx, r.db)
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if allowance != nil {
		if err := allowance.claim(ctx, tx, campaignID, senderID); err != nil {
			return false, err
		}
	}

	var armKind *string
	var armVariant *uuid.UUID
	if arm != nil {
		kind := string(arm.Kind())
		armKind, armVariant = &kind, arm.VariantID
	}

	var claimed bool
	err = tx.QueryRow(ctx, `
		INSERT INTO campaign_contact_progress (campaign_id, contact_id, sequence_id, dispatched_at, dispatch_task_id, ab_arm, ab_variant_id, open_tracked, click_tracked)
		VALUES ($1, $2, $3, NOW(), $4, $5, $6, $7, $8)
		ON CONFLICT (campaign_id, contact_id, sequence_id)
		DO UPDATE SET dispatched_at = NOW(), dispatch_task_id = $4, failed_at = NULL, failure_reason = '',
		              ab_arm = $5, ab_variant_id = $6, open_tracked = $7, click_tracked = $8
		WHERE campaign_contact_progress.sent_at IS NULL
		  AND campaign_contact_progress.dispatched_at IS NULL
		RETURNING true
	`, campaignID, contactID, sequenceID, taskID, armKind, armVariant, tracking.Opens, tracking.Clicks).Scan(&claimed)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}

	// Refuse a lead somebody has parked. Routing already excludes held leads and
	// the send path re-reads the hold, but both are reads taken before this
	// transaction; only a check inside it can rule out a pause that lands in
	// between. The row is locked, so a concurrent HoldLead either commits first
	// (and is seen here) or waits until this send is committed, and the claim
	// above is undone by the rollback when the answer is "held".
	//
	// It sits AFTER the claim on purpose. ReleaseSend and RecordSendFailure both
	// touch campaign_contact_progress before campaign_leads, and two ticks can
	// hold the same pair, so taking campaign_leads first here would invert the
	// lock order between them and deadlock.
	var held bool
	err = tx.QueryRow(ctx, `
		SELECT `+effectiveLeadHold("campaign_leads")+`
		FROM campaign_leads WHERE campaign_id = $1 AND contact_id = $2
		FOR UPDATE
	`, campaignID, contactID).Scan(&held)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		// Not a lead of this campaign any more; there is nothing to send.
		return false, nil
	case err != nil:
		return false, err
	case held:
		return false, nil
	}

	// Refuse a campaign that stopped running, or whose provider rules now skip this lead, after the task read it;
	// Reorder locks this row and needs it stopped.
	var active, limited bool
	err = tx.QueryRow(ctx, `
		SELECT outreach.status = 'active' AND NOT `+recipientSkipped("outreach")+`,
			jsonb_path_exists(outreach.esp_rules, '$.*.daily_limit ? (@ > 0)')
		FROM campaigns outreach JOIN contacts c ON c.id = $2
		WHERE outreach.id = $1 FOR KEY SHARE OF outreach`, campaignID, contactID).Scan(&active, &limited)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return false, nil
	case err != nil:
		return false, err
	case !active:
		return false, nil
	}
	if limited {
		// One reservation at a time, so two passes cannot both take the day's last place.
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('provider-limit:' || $1::text, 0))`, campaignID.String()); err != nil {
			return false, err
		}
		// Rule, limit and count come from one snapshot, so a rule edit cannot land between them. The count includes this claim.
		var over bool
		if err := tx.QueryRow(ctx, `
			SELECT lead.daily_limit > 0 AND COALESCE(day.sends, 0) > lead.daily_limit
			FROM (
				SELECT `+recipientRuleKey("outreach")+` AS rule_key,
					COALESCE((outreach.esp_rules -> (`+recipientRuleKey("outreach")+`) ->> 'daily_limit')::int, 0) AS daily_limit
				FROM campaigns outreach JOIN contacts c ON c.id = $3
				WHERE outreach.id = $1
			) lead
			LEFT JOIN (`+providerSendsSQL+`) day ON day.rule_key = lead.rule_key`,
			campaignID, time.Now().UTC().Truncate(24*time.Hour), contactID).Scan(&over); err != nil {
			return false, err
		}
		if over {
			return false, nil
		}
	}

	// Bind the lead to the mailbox this send leaves from. Written with the
	// claim, so the binding exists for every send that was ever dispatched and
	// for none that was not. Re-stated on every step, so it always names the
	// latest sender: the placer hands a different mailbox when the bound one
	// is gone or the campaign rotates follow-ups.
	if senderID != uuid.Nil {
		if _, err := tx.Exec(ctx, `
			UPDATE campaign_leads
			SET email_account_id = $3, sender_assigned_at = NOW()
			WHERE campaign_id = $1 AND contact_id = $2
			  AND email_account_id IS DISTINCT FROM $3
		`, campaignID, contactID, senderID); err != nil {
			return false, err
		}
	}

	newLeadInc := 0
	if newLead {
		newLeadInc = 1
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO campaign_daily_sends (campaign_id, send_date, emails_sent, new_leads_started)
		VALUES ($1, CURRENT_DATE, 1, $2)
		ON CONFLICT (campaign_id, send_date)
		DO UPDATE SET emails_sent = campaign_daily_sends.emails_sent + 1,
		              new_leads_started = campaign_daily_sends.new_leads_started + $2
	`, campaignID, newLeadInc); err != nil {
		return false, err
	}
	return true, tx.Commit(ctx)
}

// ReleaseSend undoes a reservation whose command never left, counters included.
// Guarded on sent_at IS NULL so a reservation that was stamped in the meantime
// (the worker answered first) is never released.
func (r *campaignProgressRepository) ReleaseSend(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, newLead bool) error {
	_, err := r.releaseSend(ctx, campaignID, contactID, sequenceID, newLead, false)
	return err
}

// releaseUnstartedSend is ReleaseSend for a send whose executor provably never
// started: the control plane's own sent stamp is cleared with the reservation.
// It needs the send's task in ctx, and only touches the step that task reserved.
func (r *campaignProgressRepository) releaseUnstartedSend(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, newLead bool) (bool, error) {
	if resultTaskID(ctx) == nil {
		return false, errors.New("releasing an unstarted send needs its task")
	}
	return r.releaseSend(ctx, campaignID, contactID, sequenceID, newLead, true)
}

func (r *campaignProgressRepository) releaseSend(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, newLead, unstarted bool) (bool, error) {
	tx, err := beginResultTx(ctx, r.db)
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var released bool
	err = tx.QueryRow(ctx, `
		UPDATE campaign_contact_progress
		SET sent_at = NULL, dispatched_at = NULL, dispatch_task_id = NULL
		WHERE campaign_id = $1 AND contact_id = $2 AND sequence_id = $3
		  AND ((NOT $5 AND sent_at IS NULL AND dispatched_at IS NOT NULL
		        AND ($4::uuid IS NULL OR dispatch_task_id = $4 OR dispatch_task_id IS NULL))
		    OR ($5 AND dispatch_task_id = $4 AND (sent_at IS NOT NULL OR dispatched_at IS NOT NULL)))
		RETURNING true
	`, campaignID, contactID, sequenceID, resultTaskID(ctx), unstarted).Scan(&released)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}

	// The mailbox never wrote to this contact, so it must not keep their
	// sequence: a lead bound by this reservation alone is unbound again, and
	// the next tick picks by rotation as it would for any new lead. A lead with
	// an earlier delivered step keeps its binding.
	if _, err := tx.Exec(ctx, `
		UPDATE campaign_leads cl
		SET email_account_id = NULL, sender_assigned_at = NULL
		WHERE cl.campaign_id = $1 AND cl.contact_id = $2
		  AND cl.email_account_id IS NOT NULL
		  AND NOT EXISTS (
		    SELECT 1 FROM campaign_contact_progress p
		    WHERE p.campaign_id = $1 AND p.contact_id = $2 AND p.sent_at IS NOT NULL
		  )
	`, campaignID, contactID); err != nil {
		return false, err
	}

	newLeadDec := 0
	if newLead {
		newLeadDec = 1
	}
	if _, err := tx.Exec(ctx, `
		UPDATE campaign_daily_sends
		SET emails_sent = GREATEST(emails_sent - 1, 0),
		    new_leads_started = GREATEST(new_leads_started - $2, 0)
		WHERE campaign_id = $1 AND send_date = CURRENT_DATE
	`, campaignID, newLeadDec); err != nil {
		return false, err
	}
	return true, tx.Commit(ctx)
}

// RecordEmailSent stamps a step as handed to the worker. A retry after a
// worker-reported failure clears the failure marker again; send_attempts is
// kept as history so the retry cap still holds. dispatched_at is backfilled for
// callers that stamp without reserving first (action nodes, instant chains),
// so "attempted" is never narrower than "sent".
func (r *campaignProgressRepository) RecordEmailSent(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error {
	query := `
		INSERT INTO campaign_contact_progress (campaign_id, contact_id, sequence_id, sent_at, dispatched_at)
		VALUES ($1, $2, $3, NOW(), NOW())
		ON CONFLICT (campaign_id, contact_id, sequence_id)
		DO UPDATE SET sent_at = NOW(),
		              dispatched_at = COALESCE(campaign_contact_progress.dispatched_at, NOW()),
		              failed_at = NULL, failure_reason = ''
	`

	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID)
	return err
}

// StampDispatchedSend stamps a reservation the control plane never got to
// stamp itself. Guarded on dispatched_at so it can only ever complete a send
// somebody really reserved, and on sent_at so it never moves a stamp that is
// already there.
func (r *campaignProgressRepository) StampDispatchedSend(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (bool, error) {
	tag, err := resultDB(ctx, r.db).Exec(ctx, `
		UPDATE campaign_contact_progress
		SET sent_at = NOW(), failed_at = NULL, failure_reason = ''
		WHERE campaign_id = $1 AND contact_id = $2 AND sequence_id = $3
		  AND sent_at IS NULL AND dispatched_at IS NOT NULL
		  AND ($4::uuid IS NULL OR dispatch_task_id = $4 OR dispatch_task_id IS NULL)
	`, campaignID, contactID, sequenceID, resultTaskID(ctx))
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// StampReservedSend stamps the step the task reserved. A stamp the worker's
// result already wrote is kept; a reservation walked back stays walked back.
func (r *campaignProgressRepository) StampReservedSend(ctx context.Context, campaignID, contactID, sequenceID, taskID uuid.UUID) (bool, error) {
	tag, err := resultDB(ctx, r.db).Exec(ctx, `
		UPDATE campaign_contact_progress
		SET sent_at = COALESCE(sent_at, NOW()), failed_at = NULL, failure_reason = ''
		WHERE campaign_id = $1 AND contact_id = $2 AND sequence_id = $3
		  AND dispatch_task_id = $4 AND dispatched_at IS NOT NULL
	`, campaignID, contactID, sequenceID, taskID)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// ResolveThreadParent settles the lead's earlier email steps before one is
// replied to. The latest step, if its send has a recorded outcome of failed
// with no Message-ID, was never delivered and is given back, so routing offers
// it again before the reply. An older undelivered step stays as it is: the
// reply threads onto the latest delivered email. A step handed off and still
// unanswered leaves the reply waiting. Sends from before outcomes were
// recorded (no executor nonce) never block.
func (r *campaignProgressRepository) ResolveThreadParent(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (*ThreadParentState, error) {
	tx, err := beginResultTx(ctx, r.db)
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	state := &ThreadParentState{}
	err = tx.QueryRow(ctx, `
		WITH walked AS (
			UPDATE campaign_contact_progress p
			SET sent_at = NULL, dispatched_at = NULL, dispatch_task_id = NULL
			FROM tasks t, sequences s
			WHERE p.campaign_id = $1 AND p.contact_id = $2 AND p.sequence_id <> $3
			  AND s.id = p.sequence_id AND s.kind = 'email'
			  AND t.id = p.dispatch_task_id
			  AND (p.sent_at IS NOT NULL OR p.dispatched_at IS NOT NULL)
			  AND t.message_id = '' AND t.send_result_state = 'failed' AND t.send_result_applied_at IS NOT NULL
			  -- Routing continues from the latest sent step only, so an older one given back would never be offered again.
			  AND COALESCE(p.sent_at, p.dispatched_at) >= COALESCE((
			    SELECT MAX(l.sent_at) FROM campaign_contact_progress l
			    WHERE l.campaign_id = $1 AND l.contact_id = $2 AND l.sequence_id <> $3 AND l.sent_at IS NOT NULL
			  ), '-infinity'::timestamptz)
			RETURNING p.sequence_id
		)
		SELECT COUNT(*) FROM walked
	`, campaignID, contactID, sequenceID).Scan(&state.WalkedBack)
	if err != nil {
		return nil, err
	}
	if state.WalkedBack > 0 {
		// As ReleaseSend: a mailbox that delivered the lead nothing does not keep it.
		if _, err = tx.Exec(ctx, `
			UPDATE campaign_leads cl
			SET email_account_id = NULL, sender_assigned_at = NULL
			WHERE cl.campaign_id = $1 AND cl.contact_id = $2
			  AND cl.email_account_id IS NOT NULL
			  AND NOT EXISTS (
			    SELECT 1 FROM campaign_contact_progress p
			    WHERE p.campaign_id = $1 AND p.contact_id = $2 AND p.sent_at IS NOT NULL
			  )
		`, campaignID, contactID); err != nil {
			return nil, err
		}
	}
	err = tx.QueryRow(ctx, `
		SELECT MIN(COALESCE(p.dispatched_at, p.sent_at))
		FROM campaign_contact_progress p
		JOIN sequences s ON s.id = p.sequence_id AND s.kind = 'email'
		JOIN tasks t ON t.id = p.dispatch_task_id
		WHERE p.campaign_id = $1 AND p.contact_id = $2 AND p.sequence_id <> $3
		  AND (p.sent_at IS NOT NULL OR p.dispatched_at IS NOT NULL)
		  AND t.message_id = '' AND t.send_result_applied_at IS NULL
		  AND t.send_executor_nonce IS NOT NULL
	`, campaignID, contactID, sequenceID).Scan(&state.PendingSince)
	if err != nil {
		return nil, err
	}
	return state, tx.Commit(ctx)
}

// ListStuckDispatches returns reservations no worker result ever resolved,
// oldest first.
func (r *campaignProgressRepository) ListStuckDispatches(ctx context.Context, olderThan time.Duration, limit int) ([]StuckDispatch, error) {
	if limit <= 0 {
		limit = 100
	}
	rows, err := resultDB(ctx, r.db).Query(ctx, `
		SELECT campaign_id, contact_id, sequence_id, dispatch_task_id, dispatched_at
		FROM campaign_contact_progress
		WHERE sent_at IS NULL
		  AND dispatched_at IS NOT NULL
		  AND dispatched_at < NOW() - make_interval(secs => $1)
		ORDER BY dispatched_at ASC
		LIMIT $2
	`, olderThan.Seconds(), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []StuckDispatch
	for rows.Next() {
		var s StuckDispatch
		if err := rows.Scan(&s.CampaignID, &s.ContactID, &s.SequenceID, &s.TaskID, &s.DispatchedAt); err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, rows.Err()
}

// RecordSendFailure clears the reservation and sent_at on a step and counts the
// attempt. Only a row that is currently in flight or stamped sent is touched,
// so a duplicate worker result after the step was already walked back (or
// re-sent) is a no-op.
func (r *campaignProgressRepository) RecordSendFailure(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, reason string) (int, bool, bool, error) {
	return r.WalkBackSend(ctx, campaignID, contactID, sequenceID, reason, true)
}

func (r *campaignProgressRepository) WalkBackSend(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, reason string, countAttempt bool) (int, bool, bool, error) {
	inc := 0
	if countAttempt {
		inc = 1
	}
	if len(reason) > 500 {
		reason = reason[:500]
	}
	// The unbind rides along in the same statement so a failure can never leave
	// a lead pinned to a mailbox that delivered it nothing. Its NOT EXISTS reads
	// the pre-statement snapshot, so the step being walked back is excluded by
	// hand — otherwise a step this call is clearing would still count as
	// delivered and hold the binding.
	query := `
		WITH walked AS (
			UPDATE campaign_contact_progress
			SET sent_at = NULL,
			    dispatched_at = NULL,
			    dispatch_task_id = NULL,
			    send_attempts = send_attempts + $5,
			    failed_at = NOW(),
			    failure_reason = $4
			WHERE campaign_id = $1 AND contact_id = $2 AND sequence_id = $3
			  AND (sent_at IS NOT NULL OR dispatched_at IS NOT NULL)
			  AND ($6::uuid IS NULL OR dispatch_task_id = $6 OR dispatch_task_id IS NULL)
			RETURNING send_attempts
		), unbound AS (
			UPDATE campaign_leads cl
			SET email_account_id = NULL, sender_assigned_at = NULL
			WHERE EXISTS (SELECT 1 FROM walked)
			  AND cl.campaign_id = $1 AND cl.contact_id = $2
			  AND cl.email_account_id IS NOT NULL
			  AND NOT EXISTS (
			    SELECT 1 FROM campaign_contact_progress p
			    WHERE p.campaign_id = $1 AND p.contact_id = $2
			      AND p.sequence_id <> $3 AND p.sent_at IS NOT NULL
			  )
		)
		SELECT send_attempts FROM walked
	`
	var attempts int
	err := resultDB(ctx, r.db).QueryRow(ctx, query, campaignID, contactID, sequenceID, reason, inc, resultTaskID(ctx)).Scan(&attempts)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return 0, false, false, nil
		}
		return 0, false, false, err
	}
	return attempts, attempts >= config.CampaignSendMaxAttempts, true, nil
}

// LastSenderForLead reads the mailbox of the most recent campaign task that
// dispatched a step to this lead. Only completed email tasks carry a contact
// id (action nodes return before the tracking stamp), so this is exactly the
// set of sends the contact actually received.
func (r *campaignProgressRepository) LastSenderForLead(ctx context.Context, campaignID, contactID uuid.UUID) (*uuid.UUID, error) {
	var id uuid.UUID
	err := resultDB(ctx, r.db).QueryRow(ctx, `
		SELECT t.email_account_id
		FROM campaign_tasks ct
		JOIN tasks t ON t.id = ct.task_id
		WHERE ct.campaign_id = $1 AND ct.contact_id = $2
		  AND t.task_type = 'campaign' AND `+completedSendTaskSQL("t")+`
		ORDER BY t.created_at DESC
		LIMIT 1
	`, campaignID, contactID).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) || errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &id, nil
}

// threadParentScan bounds the walk back through a contact's sends. It only has
// to reach the step that opened their current conversation, and a sequence
// that long has bigger problems than a missing header.
const threadParentScan = 50

// ThreadParentForLead reads the email to thread the contact's next step onto:
// the most recent completed campaign task for the pair that a Message-ID was
// ever recorded for. The Message-ID is written by the worker's own EMAIL_SENT
// result, so a step whose result never came back simply has no parent and its
// follow-up opens a new conversation rather than referencing an id the
// recipient never saw.
//
// Action and wait nodes never reach the tracking stamp that writes a
// campaign_tasks row, and never carry a Message-ID, so they cannot be picked
// as a parent.
//
// The conversation's subject is read off the sends themselves where they
// recorded it, and walked from the steps only for sends from before they did.
func (r *campaignProgressRepository) ThreadParentForLead(ctx context.Context, campaignID, contactID uuid.UUID) (*ThreadParent, error) {
	rows, err := resultDB(ctx, r.db).Query(ctx, `
		SELECT t.id, t.message_id, t.thread_id, t.email_account_id, ct.subject,
		       s.id IS NOT NULL, COALESCE(s.subject, ''), COALESCE(s.thread_reply, true)
		FROM campaign_tasks ct
		JOIN tasks t ON t.id = ct.task_id
		LEFT JOIN sequences s ON s.id = ct.sequence_id
		WHERE ct.campaign_id = $1 AND ct.contact_id = $2
		  AND t.task_type = 'campaign' AND `+completedSendTaskSQL("t")+`
		  AND t.message_id <> ''
		ORDER BY t.created_at DESC
		LIMIT $3
	`, campaignID, contactID, threadParentScan)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var parent *ThreadParent
	var subject string
	var recorded, subjectDone, chainDone bool
	var chain []string
	for rows.Next() && !(subjectDone && chainDone) {
		var (
			messageID, threadID, stepSubject string
			sentSubject                      *string
			taskID, senderID                 uuid.UUID
			stepKnown, threadReply           bool
		)
		if err := rows.Scan(&taskID, &messageID, &threadID, &senderID, &sentSubject, &stepKnown, &stepSubject, &threadReply); err != nil {
			return nil, err
		}
		if parent == nil {
			parent = &ThreadParent{TaskID: taskID, MessageID: messageID, ThreadID: threadID, SenderID: senderID}
		}
		// The conversation is every send back to the step that opened it.
		if !chainDone {
			chain = append(chain, messageID)
			chainDone = !stepKnown || !threadReply
		}
		if subjectDone {
			continue
		}
		// A recorded subject is the conversation's as sent, whichever A/B arm it came from.
		if sentSubject != nil && *sentSubject != "" {
			subject, recorded, subjectDone = *sentSubject, true, true
			continue
		}
		// A step that has since been deleted (campaign_tasks.sequence_id is
		// ON DELETE SET NULL) says nothing about whether it opened a thread or
		// joined one, so the walk cannot pass it. Stopping with no subject is
		// what makes the caller fall back and drop the provider handle, rather
		// than filing this send in a conversation under a subject that may
		// belong to a different one.
		if !stepKnown {
			subjectDone = true
			continue
		}
		// Walking back from the parent, the first step that did NOT reply in a
		// thread is the one that opened this conversation, and its subject is
		// the conversation's. Without the walk, a third step would inherit the
		// blank subject of the second (which inherited it in turn) instead of
		// the subject the recipient is actually looking at.
		subject = stepSubject
		subjectDone = !threadReply
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if parent == nil {
		return nil, nil
	}
	parent.Subject, parent.SubjectSent = subject, recorded
	slices.Reverse(chain)
	parent.References = chain
	return parent, nil
}

// HasSentSteps reports whether any step of the campaign is stamped sent for
// the contact.
func (r *campaignProgressRepository) HasSentSteps(ctx context.Context, campaignID, contactID uuid.UUID) (bool, error) {
	var has bool
	err := resultDB(ctx, r.db).QueryRow(ctx, `
		SELECT EXISTS (
			SELECT 1 FROM campaign_contact_progress
			WHERE campaign_id = $1 AND contact_id = $2 AND sent_at IS NOT NULL
		)
	`, campaignID, contactID).Scan(&has)
	return has, err
}

// RecordEmailOpened records that an email was opened. machine marks automated
// fetches (Apple MPP prefetch, UA-less clients): the first open stamps
// opened_at with the flag, and a later HUMAN open upgrades a machine open to
// human (keeping the original timestamp). Human opens are never downgraded.
func (r *campaignProgressRepository) RecordEmailOpened(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, machine bool) error {
	query := `
		UPDATE campaign_contact_progress
		SET opened_at = COALESCE(opened_at, NOW()),
		    opened_machine = $4
		WHERE campaign_id = $1
		  AND contact_id = $2
		  AND sequence_id = $3
		  AND (opened_at IS NULL OR (opened_machine = true AND $4 = false))
	`

	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID, machine)
	return err
}

// RecordEmailClicked records that an email link was clicked
// RecordEmailClicked stamps a person's click. It also counts as an open:
// the person had the email in front of them whatever the pixel saw, so a
// client that blocks images no longer reads "clicked, not opened". The
// implied open shares the click's timestamp, which is how UnrecordEmailClicked
// tells it from a pixel open.
func (r *campaignProgressRepository) RecordEmailClicked(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error {
	query := `
		UPDATE campaign_contact_progress
		SET clicked_at = NOW(),
		    opened_at = COALESCE(opened_at, NOW()),
		    opened_machine = false
		WHERE campaign_id = $1
		  AND contact_id = $2
		  AND sequence_id = $3
		  AND clicked_at IS NULL
	`

	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID)
	return err
}

// UnrecordEmailClicked walks a click stamp back once no human click remains
// on the step. Guarded by the click log so a concurrent human click is never
// erased, and only a stamp written alongside a logged click is touched: a
// stamp older than the step's earliest logged click predates per-link
// logging, so it came from a person the log never saw.
func (r *campaignProgressRepository) UnrecordEmailClicked(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error {
	query := `
		UPDATE campaign_contact_progress ccp
		SET clicked_at = NULL,
		    opened_at = CASE
		        WHEN ccp.opened_at = ccp.clicked_at AND NOT EXISTS (
		            SELECT 1 FROM email_opens o
		            WHERE o.campaign_id = $1 AND o.contact_id = $2 AND o.sequence_id = $3 AND o.machine = false
		        ) THEN NULL
		        ELSE ccp.opened_at
		    END
		WHERE ccp.campaign_id = $1
		  AND ccp.contact_id = $2
		  AND ccp.sequence_id = $3
		  AND ccp.clicked_at IS NOT NULL
		  AND ccp.clicked_at >= (
			SELECT MIN(lc.clicked_at) - INTERVAL '1 minute' FROM email_link_clicks lc
			WHERE lc.campaign_id = $1 AND lc.contact_id = $2 AND lc.sequence_id = $3
		  )
		  AND NOT EXISTS (
			SELECT 1 FROM email_link_clicks lc
			WHERE lc.campaign_id = $1 AND lc.contact_id = $2 AND lc.sequence_id = $3 AND lc.machine = false
		  )
	`

	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID)
	return err
}

// GetStepSentAt returns the step's dispatch time, or nil when unsent/unknown.
func (r *campaignProgressRepository) GetStepSentAt(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (*time.Time, error) {
	query := `
		SELECT LEAST(dispatched_at, sent_at)
		FROM campaign_contact_progress
		WHERE campaign_id = $1 AND contact_id = $2 AND sequence_id = $3
	`

	var sentAt *time.Time
	err := resultDB(ctx, r.db).QueryRow(ctx, query, campaignID, contactID, sequenceID).Scan(&sentAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return sentAt, nil
}

// IsInboundReplySource verifies direction from the row stored by the consumer.
func (r *campaignProgressRepository) IsInboundReplySource(ctx context.Context, emailAccountID, messageID uuid.UUID) (bool, error) {
	var inbound bool
	err := resultDB(ctx, r.db).QueryRow(ctx, `
		SELECT EXISTS (
			SELECT 1
			FROM unibox_emails
			WHERE id = $1
			  AND email_id = $2
			  AND folder NOT IN ('sent', 'drafts')
			  AND provider_folder NOT IN ('sent', 'drafts')
		)
	`, messageID, emailAccountID).Scan(&inbound)
	return inbound, err
}

// CampaignContactSentFromAccount proves a cross-mailbox reply arrived at a sender used for this lead.
func (r *campaignProgressRepository) CampaignContactSentFromAccount(ctx context.Context, campaignID, contactID, emailAccountID uuid.UUID) (bool, error) {
	var sent bool
	err := resultDB(ctx, r.db).QueryRow(ctx, `
		SELECT EXISTS (
			SELECT 1
			FROM campaign_tasks campaign_task
			JOIN tasks task ON task.id = campaign_task.task_id
			WHERE campaign_task.campaign_id = $1
			  AND campaign_task.contact_id = $2
			  AND task.task_type = 'campaign'
			  AND `+completedSendTaskSQL("task")+`
			  AND task.email_account_id = $3
		)
	`, campaignID, contactID, emailAccountID).Scan(&sent)
	return sent, err
}

const incomingReplyClaimLease = "10 minutes"

// ClaimIncomingReply leases one inbound message so duplicate events cannot repeat its effects.
func (r *campaignProgressRepository) ClaimIncomingReply(ctx context.Context, emailAccountID, messageID uuid.UUID) (uuid.UUID, error) {
	claimToken := uuid.New()
	result, err := resultDB(ctx, r.db).Exec(ctx, `
		UPDATE unibox_emails
		SET campaign_reply_claimed_at = NOW(),
		    campaign_reply_claim_token = $3
		WHERE id = $1
		  AND email_id = $2
		  AND folder NOT IN ('sent', 'drafts')
		  AND provider_folder NOT IN ('sent', 'drafts')
		  AND campaign_reply_processed_at IS NULL
		  AND (
			campaign_reply_claimed_at IS NULL
			OR campaign_reply_claimed_at < NOW() - INTERVAL '`+incomingReplyClaimLease+`'
		  )
	`, messageID, emailAccountID, claimToken)
	if err != nil {
		return uuid.Nil, err
	}
	if result.RowsAffected() == 0 {
		return uuid.Nil, nil
	}
	return claimToken, nil
}

// CompleteIncomingReply marks a claimed message as processed.
func (r *campaignProgressRepository) CompleteIncomingReply(ctx context.Context, emailAccountID, messageID, claimToken uuid.UUID) error {
	result, err := resultDB(ctx, r.db).Exec(ctx, `
		UPDATE unibox_emails
		SET campaign_reply_processed_at = NOW()
		WHERE id = $1
		  AND email_id = $2
		  AND campaign_reply_claim_token = $3
		  AND campaign_reply_processed_at IS NULL
	`, messageID, emailAccountID, claimToken)
	if err != nil {
		return err
	}
	if result.RowsAffected() == 0 {
		return fmt.Errorf("incoming reply claim is no longer owned")
	}
	return nil
}

// RecordEmailReplied records that a contact replied when its source is still inbound.
func (r *campaignProgressRepository) RecordEmailReplied(ctx context.Context, campaignID, contactID, sequenceID, emailAccountID, messageID uuid.UUID) (bool, error) {
	query := `
		UPDATE campaign_contact_progress
		SET replied_at = COALESCE(replied_at, NOW())
		WHERE campaign_id = $1
		  AND contact_id = $2
		  AND sequence_id = $3
		  AND EXISTS (
			SELECT 1
			FROM unibox_emails
			WHERE id = $4
			  AND email_id = $5
			  AND folder NOT IN ('sent', 'drafts')
			  AND provider_folder NOT IN ('sent', 'drafts')
		  )
	`

	result, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID, messageID, emailAccountID)
	if err != nil {
		return false, err
	}
	return result.RowsAffected() == 1, nil
}

// RecordSocialReplied implements the interface comment on CampaignProgressRepository.
func (r *campaignProgressRepository) RecordSocialReplied(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (bool, error) {
	tag, err := resultDB(ctx, r.db).Exec(ctx, `
		UPDATE campaign_contact_progress SET replied_at = COALESCE(replied_at, NOW())
		WHERE campaign_id = $1 AND contact_id = $2 AND sequence_id = $3 AND sent_at IS NOT NULL
	`, campaignID, contactID, sequenceID)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() == 1, nil
}

// RecordStepSkipped implements the interface comment on CampaignProgressRepository.
func (r *campaignProgressRepository) RecordStepSkipped(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, reason string) error {
	_, err := resultDB(ctx, r.db).Exec(ctx, `
		INSERT INTO campaign_contact_progress (campaign_id, contact_id, sequence_id, sent_at, dispatched_at, failure_reason)
		VALUES ($1, $2, $3, NOW(), NOW(), $4)
		ON CONFLICT (campaign_id, contact_id, sequence_id)
		DO UPDATE SET sent_at = COALESCE(campaign_contact_progress.sent_at, NOW()),
		              dispatched_at = COALESCE(campaign_contact_progress.dispatched_at, NOW()),
		              failure_reason = EXCLUDED.failure_reason
	`, campaignID, contactID, sequenceID, reason)
	return err
}

// RecordStepStopped implements the interface comment on CampaignProgressRepository.
func (r *campaignProgressRepository) RecordStepStopped(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, reason string) error {
	_, err := resultDB(ctx, r.db).Exec(ctx, `
		INSERT INTO campaign_contact_progress (campaign_id, contact_id, sequence_id, failed_at, send_attempts, failure_reason)
		VALUES ($1, $2, $3, NOW(), $4, $5)
		ON CONFLICT (campaign_id, contact_id, sequence_id)
		DO UPDATE SET failed_at = NOW(),
		              send_attempts = GREATEST(campaign_contact_progress.send_attempts, EXCLUDED.send_attempts),
		              failure_reason = EXCLUDED.failure_reason, retry_at = NULL
		WHERE campaign_contact_progress.sent_at IS NULL AND campaign_contact_progress.dispatched_at IS NULL
	`, campaignID, contactID, sequenceID, config.CampaignSendMaxAttempts, reason)
	return err
}

func (r *campaignProgressRepository) DeferStep(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, at time.Time) error {
	_, err := resultDB(ctx, r.db).Exec(ctx, `
		INSERT INTO campaign_contact_progress (campaign_id, contact_id, sequence_id, retry_at)
		VALUES ($1, $2, $3, $4)
		ON CONFLICT (campaign_id, contact_id, sequence_id)
		DO UPDATE SET retry_at = EXCLUDED.retry_at
		WHERE campaign_contact_progress.sent_at IS NULL AND campaign_contact_progress.dispatched_at IS NULL
	`, campaignID, contactID, sequenceID, at)
	return err
}

// RecordEmailBounced records that an email bounced
func (r *campaignProgressRepository) RecordEmailBounced(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error {
	query := `
		UPDATE campaign_contact_progress
		SET bounced_at = NOW()
		WHERE campaign_id = $1
		  AND contact_id = $2
		  AND sequence_id = $3
		  AND bounced_at IS NULL
	`

	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID)
	return err
}

// RecordEmailComplained records that a contact filed a spam complaint
func (r *campaignProgressRepository) RecordEmailComplained(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) error {
	query := `
		UPDATE campaign_contact_progress
		SET complained_at = NOW()
		WHERE campaign_id = $1
		  AND contact_id = $2
		  AND sequence_id = $3
		  AND complained_at IS NULL
	`

	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID)
	return err
}

// RecordReplyClassification persists the classifier verdict on the progress row.
// It upserts so the classification lands even if the reply arrives before the
// step's progress row is materialized (rare, but threading can race). It never
// touches replied_at — human-vs-automated gating lives in the caller, which
// stamps replied_at via RecordEmailReplied only for human replies.
func (r *campaignProgressRepository) RecordReplyClassification(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, class, source string, confidence float64) error {
	query := `
		INSERT INTO campaign_contact_progress (campaign_id, contact_id, sequence_id, reply_class, reply_confidence, reply_source)
		VALUES ($1, $2, $3, $4, $5, $6)
		ON CONFLICT (campaign_id, contact_id, sequence_id)
		DO UPDATE SET reply_class = EXCLUDED.reply_class,
		              reply_confidence = EXCLUDED.reply_confidence,
		              reply_source = EXCLUDED.reply_source
	`
	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID, class, confidence, source)
	return err
}

// RecordAILabel persists an AI step's chosen label on the progress row.
func (r *campaignProgressRepository) RecordAILabel(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, label string) error {
	query := `
		INSERT INTO campaign_contact_progress (campaign_id, contact_id, sequence_id, ai_label)
		VALUES ($1, $2, $3, $4)
		ON CONFLICT (campaign_id, contact_id, sequence_id)
		DO UPDATE SET ai_label = EXCLUDED.ai_label
	`
	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID, label)
	return err
}

// RecordReplyIntent persists the inbox tagging intent on the progress row.
func (r *campaignProgressRepository) RecordReplyIntent(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, intent string) error {
	query := `
		INSERT INTO campaign_contact_progress (campaign_id, contact_id, sequence_id, reply_intent)
		VALUES ($1, $2, $3, $4)
		ON CONFLICT (campaign_id, contact_id, sequence_id)
		DO UPDATE SET reply_intent = EXCLUDED.reply_intent
	`
	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID, intent)
	return err
}

// GetResolvedAIVariables reads the ai_variables_resolved jsonb for the row and
// decodes it into a var-id -> text map. A missing row or empty column yields an
// empty (non-nil) map, never an error.
func (r *campaignProgressRepository) GetResolvedAIVariables(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID) (map[string]string, error) {
	query := `
		SELECT COALESCE(ai_variables_resolved, '{}'::jsonb)
		FROM campaign_contact_progress
		WHERE campaign_id = $1 AND contact_id = $2 AND sequence_id = $3
	`
	var raw []byte
	err := resultDB(ctx, r.db).QueryRow(ctx, query, campaignID, contactID, sequenceID).Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return map[string]string{}, nil
	}
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	if len(raw) > 0 {
		if uerr := json.Unmarshal(raw, &out); uerr != nil {
			return map[string]string{}, nil
		}
	}
	return out, nil
}

// SaveResolvedAIVariable upserts one key into ai_variables_resolved. It inserts
// the progress row (jsonb built from the single key) when absent — the AI
// resolve runs before the row is stamped sent — and otherwise merges the key in
// with jsonb_set, mirroring RecordAILabel's missing-row handling.
func (r *campaignProgressRepository) SaveResolvedAIVariable(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, varID, text string) error {
	query := `
		INSERT INTO campaign_contact_progress (campaign_id, contact_id, sequence_id, ai_variables_resolved)
		VALUES ($1, $2, $3, jsonb_build_object($4::text, $5::text))
		ON CONFLICT (campaign_id, contact_id, sequence_id)
		DO UPDATE SET ai_variables_resolved =
			COALESCE(campaign_contact_progress.ai_variables_resolved, '{}'::jsonb)
			|| jsonb_build_object($4::text, $5::text)
	`
	_, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID, varID, text)
	return err
}

// GetLatestReplyClass returns the most-recent non-empty reply_class for a
// contact in a campaign, or "" when none has been classified.
func (r *campaignProgressRepository) GetLatestReplyClass(ctx context.Context, contactID, campaignID uuid.UUID) (string, error) {
	query := `
		SELECT reply_class
		FROM campaign_contact_progress
		WHERE contact_id = $1 AND campaign_id = $2 AND reply_class <> ''
		ORDER BY COALESCE(sent_at, '-infinity'::timestamptz) DESC
		LIMIT 1
	`
	var class string
	err := resultDB(ctx, r.db).QueryRow(ctx, query, contactID, campaignID).Scan(&class)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	return class, err
}

// ClaimInstantFire appends eventKind to instant_fired exactly once per (campaign,
// contact, step, eventKind). The conditional NOT ($4 = ANY(instant_fired)) makes
// the claim atomic under concurrent events of the same kind: at most one UPDATE
// affects a row for a given kind, so RowsAffected() == 1 identifies the single
// caller that may run that kind's chain. Different kinds on the same step append
// independently, so an open, a click, and a reply on one step each fire once.
func (r *campaignProgressRepository) ClaimInstantFire(ctx context.Context, campaignID, contactID, sequenceID uuid.UUID, eventKind string) (bool, error) {
	query := `
		UPDATE campaign_contact_progress
		SET instant_fired = array_append(instant_fired, $4)
		WHERE campaign_id = $1
		  AND contact_id = $2
		  AND sequence_id = $3
		  AND NOT ($4 = ANY(instant_fired))
	`
	tag, err := resultDB(ctx, r.db).Exec(ctx, query, campaignID, contactID, sequenceID, eventKind)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() == 1, nil
}

// progressIsEmailStep holds for a campaign_contact_progress row (alias) whose
// step is an email: action, wait and end steps stamp sent_at for routing but
// send nothing, so every count of sent mail or replies needs it.
func progressIsEmailStep(alias string) string {
	return "EXISTS (SELECT 1 FROM sequences es WHERE es.id = " + alias + ".sequence_id AND es.kind = 'email')"
}

// GetCampaignProgress retrieves overall campaign progress statistics.
//
// Each count comes from its own table. The earlier version joined leads,
// steps and progress rows side by side on campaign_id, which multiplied every
// progress count by leads x steps: one sent email on a 63-lead, 6-step
// campaign read as 378 sent, and the dashboard showed "378 of 63 contacts" at
// 100%.
func (r *campaignProgressRepository) GetCampaignProgress(ctx context.Context, campaignID uuid.UUID) (*CampaignProgress, error) {
	query := `
		SELECT
			(SELECT COUNT(DISTINCT contact_id) FROM campaign_leads WHERE campaign_id = $1) AS total_contacts,
			(SELECT COUNT(*) FROM sequences WHERE campaign_id = $1 AND kind = 'email') AS total_sequences,
			COUNT(*) FILTER (WHERE ccp.sent_at IS NOT NULL AND es.id IS NOT NULL) AS emails_sent,
			COUNT(*) FILTER (WHERE ccp.opened_at IS NOT NULL AND NOT ccp.opened_machine) AS emails_opened,
			COUNT(*) FILTER (WHERE ccp.clicked_at IS NOT NULL) AS emails_clicked,
			COUNT(*) FILTER (WHERE ccp.replied_at IS NOT NULL) AS emails_replied,
			COUNT(*) FILTER (WHERE ` + progressBounced + `) AS emails_bounced,
			COUNT(*) FILTER (WHERE ccp.complained_at IS NOT NULL) AS emails_complained
		FROM campaign_contact_progress ccp
		-- At most one match per row (sequences.id is the key), so no row is duplicated or dropped.
		LEFT JOIN sequences es ON es.id = ccp.sequence_id AND es.kind = 'email'
		WHERE ccp.campaign_id = $1
	`

	progress := &CampaignProgress{}
	err := resultDB(ctx, r.db).QueryRow(ctx, query, campaignID).Scan(
		&progress.TotalContacts,
		&progress.TotalSequences,
		&progress.EmailsSent,
		&progress.EmailsOpened,
		&progress.EmailsClicked,
		&progress.EmailsReplied,
		&progress.EmailsBounced,
		&progress.EmailsComplained,
	)
	progress.EmailsPending = max(progress.TotalContacts*progress.TotalSequences-progress.EmailsSent, 0)

	if errors.Is(err, sql.ErrNoRows) {
		return &CampaignProgress{}, nil
	}

	return progress, err
}

// GetCampaignRollingRates returns send/bounce/complaint counts for a campaign
// within the window [since, now], computed from the per-contact progress
// timestamps so the breaker can react to recent behaviour. A bounce is one an
// auto-pause counts; a zero since covers the campaign's whole history.
func (r *campaignProgressRepository) GetCampaignRollingRates(ctx context.Context, campaignID uuid.UUID, since time.Time) (*CampaignRollingRates, error) {
	query := `
		SELECT
			COUNT(*) FILTER (WHERE ccp.sent_at >= $2)       AS sent,
			COUNT(*) FILTER (WHERE ccp.bounced_at >= $2 OR ` + progressBounceEvent(providerBlocked+` AND de.created_at >= $2`) + `) AS bounced,
			COUNT(*) FILTER (WHERE ccp.complained_at >= $2) AS complained
		FROM campaign_contact_progress ccp
		WHERE ccp.campaign_id = $1 AND ` + progressIsEmailStep("ccp") + `
	`
	out := &CampaignRollingRates{}
	err := resultDB(ctx, r.db).QueryRow(ctx, query, campaignID, since).Scan(&out.Sent, &out.Bounced, &out.Complained)
	if errors.Is(err, sql.ErrNoRows) {
		return &CampaignRollingRates{}, nil
	}
	return out, err
}

// GetContactProgress retrieves progress for a specific contact in a campaign.
// A machine open comes back as NULL: this feeds routing and instant actions,
// and an automated fetch is not intent (machine clicks never stamp at all).
func (r *campaignProgressRepository) GetContactProgress(ctx context.Context, campaignID, contactID uuid.UUID) ([]CampaignContactProgress, error) {
	query := `
		SELECT campaign_id, contact_id, sequence_id, sent_at,
		       CASE WHEN opened_machine THEN NULL ELSE opened_at END,
		       clicked_at, replied_at, bounced_at, complained_at, COALESCE(reply_class, ''), COALESCE(ai_label, ''),
		       COALESCE(reply_intent, '')
		FROM campaign_contact_progress
		WHERE campaign_id = $1 AND contact_id = $2
		ORDER BY sent_at ASC
	`

	rows, err := resultDB(ctx, r.db).Query(ctx, query, campaignID, contactID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var progressList []CampaignContactProgress
	for rows.Next() {
		progress := CampaignContactProgress{}
		err := rows.Scan(
			&progress.CampaignID,
			&progress.ContactID,
			&progress.SequenceID,
			&progress.SentAt,
			&progress.OpenedAt,
			&progress.ClickedAt,
			&progress.RepliedAt,
			&progress.BouncedAt,
			&progress.ComplainedAt,
			&progress.ReplyClass,
			&progress.AILabel,
			&progress.ReplyIntent,
		)
		if err != nil {
			return nil, err
		}
		progressList = append(progressList, progress)
	}

	return progressList, rows.Err()
}

// GetContactLastSequenceTime retrieves the last email sent time for a contact
func (r *campaignProgressRepository) GetContactLastSequenceTime(ctx context.Context, contactID, campaignID uuid.UUID) (*time.Time, error) {
	query := `
		SELECT MAX(sent_at)
		FROM campaign_contact_progress
		WHERE contact_id = $1 AND campaign_id = $2
	`

	var lastTime *time.Time
	err := resultDB(ctx, r.db).QueryRow(ctx, query, contactID, campaignID).Scan(&lastTime)

	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}

	return lastTime, err
}

// CheckContactHasReplied checks if a contact has replied to any email in the campaign
func (r *campaignProgressRepository) CheckContactHasReplied(ctx context.Context, contactID, campaignID uuid.UUID) (bool, error) {
	query := `
		SELECT EXISTS(
			SELECT 1
			FROM campaign_contact_progress
			WHERE contact_id = $1
			  AND campaign_id = $2
			  AND replied_at IS NOT NULL
		)
	`

	var hasReplied bool
	err := resultDB(ctx, r.db).QueryRow(ctx, query, contactID, campaignID).Scan(&hasReplied)
	return hasReplied, err
}

// CountEmailsSentTodayByOrganization returns how many campaign emails were sent
// today by an organization. Action and wait steps stamp sent_at too, for
// routing, but send nothing, so only email steps count.
func (r *campaignProgressRepository) CountEmailsSentTodayByOrganization(ctx context.Context, organizationID uuid.UUID) (int, error) {
	query := `
		SELECT COUNT(*)
		FROM campaign_contact_progress ccp
		JOIN campaigns c ON c.id = ccp.campaign_id
		JOIN sequences s ON s.id = ccp.sequence_id AND s.kind = 'email'
		WHERE c.organization_id = $1
		  AND ccp.sent_at IS NOT NULL
		  AND DATE(ccp.sent_at) = CURRENT_DATE
	`

	var count int
	err := resultDB(ctx, r.db).QueryRow(ctx, query, organizationID).Scan(&count)
	return count, err
}

func (r *campaignProgressRepository) GetLatestCampaignSequenceForContact(ctx context.Context, contactID uuid.UUID, receivedAt time.Time) (*CampaignSequencePair, error) {
	var before *time.Time
	if !receivedAt.IsZero() {
		before = &receivedAt
	}
	query := `
		SELECT campaign_id, sequence_id
		FROM campaign_contact_progress p
		WHERE contact_id = $1
		  AND sent_at IS NOT NULL
		  AND ($2::timestamptz IS NULL OR sent_at <= $2)
		  AND ` + progressIsEmailStep("p") + `
		ORDER BY sent_at DESC
		LIMIT 1
	`
	out := &CampaignSequencePair{}
	if err := resultDB(ctx, r.db).QueryRow(ctx, query, contactID, before).Scan(&out.CampaignID, &out.SequenceID); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return out, nil
}

// undeliverableClause is the ONE definition of "the campaign will never send to
// this lead": address verification marked it invalid, or marked it risky while
// the campaign's "send to risky emails" toggle is off. Routing excludes these
// (see FindRoutedPairs), the campaign task's pre-send gates refuse them, and
// the Leads view reports them as undeliverable, so all three read the same rule
// rather than three copies that can drift apart.
//
// cp is the SQL placeholder holding the campaign id. The caller must alias
// contacts as `c`.
func undeliverableClause(cp string) string {
	return fmt.Sprintf(
		"(c.verification_status = 'invalid' OR (c.verification_status = 'risky' "+
			"AND NOT COALESCE((SELECT rc.risky_emails FROM campaigns rc WHERE rc.id = %[1]s), true)))",
		cp,
	)
}

// recipientRuleKey is the esp_rules key governing contact c in campaign cp, "" when no rule does.
// It mirrors models.ESPRules.ForHost: a host's own rule, then its family's. A checked domain with
// no known provider is "other"; one the provider sweep has not read has no key yet.
func recipientRuleKey(cp string) string {
	return `CASE WHEN c.email = '' OR ` + cp + `.esp_rules = '{}'::jsonb THEN ''
		WHEN c.mail_host <> '' AND ` + cp + `.esp_rules ? c.mail_host THEN c.mail_host
		WHEN ` + cp + `.esp_rules ? (` + recipientFamily + `) THEN ` + recipientFamily + `
		ELSE '' END`
}

const recipientFamily = `CASE c.esp_provider WHEN 'gmail' THEN 'google' WHEN 'outlook' THEN 'microsoft' WHEN 'other' THEN 'other'
		ELSE CASE WHEN c.esp_resolved_at IS NOT NULL OR c.mail_host <> '' THEN 'other' ELSE '' END END`

// recipientSkipped matches a contact c whose provider campaign cp skips.
func recipientSkipped(cp string) string {
	return `COALESCE(` + cp + `.esp_rules -> (` + recipientRuleKey(cp) + `) ->> 'action' = 'skip', false)`
}

func providerSkippedClause(campaignID string) string {
	return `EXISTS (SELECT 1 FROM campaigns sk WHERE sk.id = ` + campaignID + ` AND ` + recipientSkipped("sk") + `)`
}

// FindRoutedPairs selects the (contact, step) pairs to send by FOLLOWING THE
// FLOW graph. For each contact, the next step is the route out of their
// last-sent step:
//  1. conditional branches (first match wins, evaluated against engagement),
//  2. then the explicit "else" catch-all branch (empty conditions; target nil = STOP).
//
// There is no implicit advance by position: a step with no outgoing connection
// ends the contact's flow. The campaign wizard connects the steps it creates
// in order, and the canvas connects steps as they are dragged.
//
// A contact who has never been sent starts at the entry step (position 1). A
// step is sent only if the route reaches it, so branch-only steps are never sent
// linearly, and a routed step that was already ATTEMPTED (a loop) stops the
// contact. Attempted means sent_at OR dispatched_at: a step reserved before its
// command went on the bus counts, even if the sent_at stamp was lost, which is
// what stops a crash or a failed progress write in that window from handing the
// same email to a worker twice.
// A contact whose step failed in the worker more than CampaignSendMaxAttempts
// times is dropped, the same way a bounced or suppressed contact is. So is a
// contact the pre-send gates would refuse: an address verification marked
// invalid, or marked risky while the campaign's "send to risky" toggle is off.
// Those gates skip WITHOUT recording progress, so leaving such a contact in the
// candidate set wedges the whole campaign on it forever (issue #200).
//
// Conditions are evaluated SEND-RELATIVE with a three-valued result: a contact
// whose next step isn't decidable yet (an engagement window still open) is not
// returned.
//
// Only pairs that are DUE are returned: a new lead is due once the campaign's
// entry delay has elapsed since they entered it (immediately when there is
// none); a routed step is due wait_after days after the contact's last step
// (plus a wait node's minutes). The first `limit` due contacts in list order
// win, in order, so the caller can move on to the next one when placement
// refuses the one in front.
// Contacts whose next step is due later never block the ones behind them: without this, the one lead
// routed to a "wait 3 days" follow-up parks the whole campaign for 3 days while
// every other lead's first email sits queued. When nothing is due, the second
// value is the soonest moment something will be (a step becoming due or a
// condition window closing) so the scheduler defers exactly until then.
// A lead already bound to a mailbox (its first email went out from it) is only
// offered while that mailbox can take a send: one that is merely out of budget
// for today or outside its hours is listed in `paced`, and the lead waits for
// it rather than switching addresses mid-conversation. Its reopening is
// reported as a next-due time, so the leads behind it keep sending and the
// campaign defers instead of completing when they are all waiting. A mailbox
// that is NOT coming back on its own is deliberately absent from `paced`: the
// lead is offered, and the placer moves it to another mailbox.
//
// Returns no pairs and a nil next-due when the campaign is genuinely complete.
func (r *campaignProgressRepository) FindRoutedPairs(ctx context.Context, campaignID uuid.UUID, orderBy, orderDir, orderField string, _, excludeNewLeads bool, paced PacedSenders, open *OpenClocks, limit int) ([]ContactSequencePair, *time.Time, bool, error) {
	if limit < 1 {
		limit = 1
	}
	router, err := r.loadRouter(ctx, campaignID)
	if err != nil {
		return nil, nil, false, err
	}
	if router == nil {
		return nil, nil, false, nil
	}

	// Candidate selection runs in two phases so a pass never pays for the
	// campaign's whole audience to find a small batch. Phase one enumerates the
	// ordered candidate ids cheaply, without the history, classification,
	// suppression or sent-set work. Phase two hydrates and routes those ids one
	// bounded chunk at a time through the shared routedLeadsQuery, stopping as
	// soon as the batch is full. The ordering, holds, due/not-due and
	// sender-pacing decisions below are exactly the ones the single-query scan
	// made; only the shape of the SQL work changed.
	// Each chunk first reads only its leads' latest sent step, so a lead whose
	// flow has ended or whose next step cannot be due yet is never hydrated;
	// a pass that finds nothing due walks again unpruned for the next-due time.

	// p1args carries phase one's bound parameters. The custom-field key is the
	// only part of this ORDER BY that comes from a customer, so it is bound
	// rather than written into the SQL text. This query runs on the scheduler
	// rather than in a request, which is the worst place to learn that an
	// identifier was not what it claimed.
	p1args := []any{campaignID}

	var contactOrder string
	switch orderBy {
	case "email":
		contactOrder = "c.email"
	case "name":
		contactOrder = "c.first_name, c.last_name"
	case "custom_field":
		if orderField != "" {
			p1args = append(p1args, orderField)
			contactOrder = fmt.Sprintf("c.custom_fields->>$%d", len(p1args))
		} else {
			contactOrder = "c.created_at"
		}
	case "manual":
		contactOrder = "cl.position NULLS LAST, c.created_at"
	default:
		contactOrder = "c.created_at"
	}
	dir := "ASC"
	if orderDir == "desc" {
		dir = "DESC"
	}
	orderPrefix := ""
	if open != nil {
		// A recipient-local campaign tries first the leads whose own day is open,
		// ahead of new-lead priority: a lead at night cannot be sent either way.
		p1args = append(p1args, open.Zones, open.Unknown)
		orderPrefix = fmt.Sprintf("COALESCE(c.location_timezone = ANY($%d::text[]) OR (c.location_timezone = '' AND $%d::bool), false) DESC, ", len(p1args)-1, len(p1args))
	}
	// A due follow-up goes first, including across sender pools. Keep the legacy flag for mixed versions.
	orderPrefix += `EXISTS (
		SELECT 1 FROM campaign_contact_progress p
		WHERE p.campaign_id = $1 AND p.contact_id = cl.contact_id AND p.sent_at IS NOT NULL
	) DESC, `

	// A unique, NOT NULL tiebreaker makes the order total and deterministic, so
	// chunk boundaries land in the same place every pass and a tie (same
	// created_at, say) resolves the same way rather than arbitrarily.
	orderExpr := orderPrefix + contactOrder + ` ` + dir + `, cl.contact_id`
	ordered, err := r.orderedCandidateIDs(ctx, orderExpr, p1args)
	if err != nil {
		return nil, nil, false, err
	}

	// nextDue is the soonest moment anything becomes sendable: a step whose
	// wait elapses or a condition window that closes. Only reported when no
	// contact is due right now.
	var nextDue *time.Time
	pairs := make([]ContactSequencePair, 0, limit)
	// waitingOnSender is true while the soonest moment belongs to a lead
	// waiting for its own mailbox, so the caller can say "waiting for its
	// mailbox" rather than "waiting for a step's delay".
	waitingOnSender := false
	noteDue := func(at time.Time, onSender bool) {
		if nextDue == nil || at.Before(*nextDue) {
			nextDue = &at
			waitingOnSender = onSender
		}
	}

	hydrateQuery := routedLeadsQuery("", " AND cl.contact_id = ANY($3)")
	chunkSize := config.CampaignRoutedCandidateChunk
	share := &ruleShare{limit: limit, taken: make(map[string]int)}
	floors := router.dueFloors()
	// inputs keeps every hydrated lead, so the next-due walk below reuses them.
	inputs := make(map[uuid.UUID]routeInput)
	hydrate := func(ids []uuid.UUID) error {
		hydrated, herr := r.hydrateRoutedLeads(ctx, hydrateQuery, campaignID, ids)
		for id, in := range hydrated {
			inputs[id] = in
		}
		return herr
	}
	// notYetDue are the leads skipped because no route out of their step can be
	// due yet; they matter only to next-due, so only a pass with no pair reads them.
	var notYetDue []uuid.UUID
	for start := 0; start < len(ordered); start += chunkSize {
		end := start + chunkSize
		if end > len(ordered) {
			end = len(ordered)
		}
		window := ordered[start:end]
		facts, ferr := r.leadRouteFacts(ctx, campaignID, window, router.hasWaitingRules())
		if ferr != nil {
			return nil, nil, false, ferr
		}
		// An inert lead adds neither a pair nor a next-due time, so it is never hydrated.
		want := make([]uuid.UUID, 0, len(window))
		for _, contactID := range window {
			f, ok := facts[contactID]
			switch {
			case !ok || router.inert(f, excludeNewLeads):
			case !router.mayBeDue(f, floors):
				notYetDue = append(notYetDue, contactID)
			case f.lastAt == nil && router.isEmailStep(router.entry) && router.ruleHolds(f.rule, f.sender) && share.full(f.rule):
				// Its next step is an email, and neither the batch nor its overflow has a place for one.
			default:
				want = append(want, contactID)
			}
		}
		if len(want) == 0 {
			continue
		}
		if herr := hydrate(want); herr != nil {
			return nil, nil, false, herr
		}
		if routeWindow(campaignID, router, want, inputs, excludeNewLeads, paced, share, &pairs, noteDue) {
			return pairs, nil, false, nil
		}
	}
	pairs = share.refill(pairs)
	// A due pair makes the deferral times irrelevant: the caller is sending.
	if len(pairs) > 0 {
		return pairs, nil, false, nil
	}
	if len(notYetDue) > 0 {
		// Nothing is due: hydrate the skipped leads and walk everyone in order for next-due.
		nextDue, waitingOnSender = nil, false
		for start := 0; start < len(notYetDue); start += chunkSize {
			end := start + chunkSize
			if end > len(notYetDue) {
				end = len(notYetDue)
			}
			if herr := hydrate(notYetDue[start:end]); herr != nil {
				return nil, nil, false, herr
			}
		}
		if routeWindow(campaignID, router, ordered, inputs, excludeNewLeads, paced, share, &pairs, noteDue) || len(pairs) > 0 {
			return share.refill(pairs), nil, false, nil
		}
	}
	// Nobody sendable now. Hand back the soonest moment somebody will be so the
	// scheduler defers until then rather than completing.
	return nil, nextDue, waitingOnSender, nil
}

// ruleShare keeps the leads one provider rule may hold from filling a batch and
// hiding the sendable leads behind them. Those past the share wait in overflow
// for the places nobody else took.
type ruleShare struct {
	limit    int
	taken    map[string]int
	overflow []ContactSequencePair
}

func (s *ruleShare) spent(rule string) bool {
	return s.taken[rule] >= max(1, s.limit/config.CampaignPlacementRuleShare)
}

func (s *ruleShare) full(rule string) bool { return s.spent(rule) && len(s.overflow) >= s.limit }

func (s *ruleShare) refill(pairs []ContactSequencePair) []ContactSequencePair {
	return append(pairs, s.overflow[:max(0, min(len(s.overflow), s.limit-len(pairs)))]...)
}

// routeWindow routes one hydrated window in order, appending due pairs and
// noting next-due times. It reports true once the batch holds share.limit pairs.
func routeWindow(campaignID uuid.UUID, router *campaignRouter, window []uuid.UUID, hydrated map[uuid.UUID]routeInput, excludeNewLeads bool, paced PacedSenders, share *ruleShare, pairs *[]ContactSequencePair, noteDue func(time.Time, bool)) bool {
	// Route the window in its phase-one order so the batch keeps routing
	// order across chunk boundaries.
	for _, contactID := range window {
		in, ok := hydrated[contactID]
		if !ok {
			// A pre-send gate (bounced, failed past the ceiling, suppressed,
			// unsubscribed, undeliverable) dropped the lead in hydration,
			// exactly as the single-query WHERE would have. It is not a
			// candidate, so it contributes no next-due time either.
			continue
		}
		if in.lastSeq == nil && excludeNewLeads {
			continue
		}
		res := router.route(campaignID, contactID, in)
		// Held with no end: there is nothing to wake up for, so it must not
		// be reported as a next-due time either — that would park the
		// campaign's chain on a moment that never arrives. Checked before the
		// condition window, which a held lead can also be sitting in.
		if res.Hold != nil && res.Hold.Until == nil {
			continue
		}
		if res.WaitUntil != nil {
			// Not decidable yet — remember the soonest window so the scheduler
			// can re-check exactly then instead of guessing or completing.
			noteDue(*res.WaitUntil, false)
			continue
		}
		if res.Target == nil {
			continue // reached the end / a STOP / a step already received
		}
		// When is this step due? Skip it (but remember when) if not yet: the
		// contacts behind this one may be sendable right now.
		if res.DueAt != nil && res.DueAt.After(router.dueBy) {
			noteDue(*res.DueAt, false)
			continue
		}
		// Due, but the mailbox this lead's conversation belongs to has
		// nothing left today. Wait for it — the address a contact has already
		// heard from is worth more than sending the follow-up a few hours
		// earlier from a stranger. Only an email step waits: an action or
		// wait node sends nothing, so no mailbox has to be free for it.
		if back, ok := paced.reopening(in.sender); ok && router.isEmailStep(*res.Target) {
			noteDue(back, true)
			continue
		}
		pair := ContactSequencePair{ContactID: contactID, SequenceID: *res.Target, IsNewLead: res.IsNewLead, Instant: res.Instant, NotBefore: res.DueAt, AssignedSender: in.sender, ESPRule: res.ESPRule}
		if router.ruleHolds(res.ESPRule, in.sender) && router.isEmailStep(*res.Target) {
			if share.spent(res.ESPRule) {
				if len(share.overflow) < share.limit {
					share.overflow = append(share.overflow, pair)
				}
				continue
			}
			share.taken[res.ESPRule]++
		}
		*pairs = append(*pairs, pair)
		if len(*pairs) >= share.limit {
			// A full batch makes the deferral times collected so far
			// irrelevant: the caller is sending, not waiting. Stop before
			// hydrating any further chunk.
			return true
		}
	}
	return false
}

// orderedCandidateIDs enumerates a campaign's leads in routing order without
// the history, classification, suppression or sent-set work the full scan
// does, so the ordered candidate window is cheap to produce. The pre-send
// exclusion gates are applied when each lead is hydrated, so an excluded lead
// never comes back from hydration and the surviving candidates keep the same
// relative order the single-query scan gave them.
func (r *campaignProgressRepository) orderedCandidateIDs(ctx context.Context, orderExpr string, args []any) ([]uuid.UUID, error) {
	query := `
		SELECT cl.contact_id
		FROM campaign_leads cl
		JOIN contacts c ON c.id = cl.contact_id
		WHERE cl.campaign_id = $1
		ORDER BY ` + orderExpr
	rows, err := resultDB(ctx, r.db).Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if serr := rows.Scan(&id); serr != nil {
			return nil, serr
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

// leadFacts is what routing needs to tell whether a lead can act at all: when
// it entered, and the step(s) holding its latest sent_at.
type leadFacts struct {
	addedAt *time.Time
	// lastAt is the latest sent_at, nil for a lead with nothing sent.
	lastAt *time.Time
	// lastSeqs are every step sent at lastAt, since routing may read any of them.
	lastSeqs []uuid.UUID
	// sender is the mailbox the lead is bound to, and rule its provider rule when asked for.
	sender *uuid.UUID
	rule   string
}

// leadRouteFacts reads leadFacts for a chunk of leads; one absent from the
// result is no longer a lead of the campaign.
func (r *campaignProgressRepository) leadRouteFacts(ctx context.Context, campaignID uuid.UUID, ids []uuid.UUID, withRule bool) (map[uuid.UUID]leadFacts, error) {
	rule, ruleJoin := `''`, ``
	if withRule {
		rule, ruleJoin = recipientRuleKey("outreach"), `JOIN contacts c ON c.id = cl.contact_id JOIN campaigns outreach ON outreach.id = cl.campaign_id`
	}
	rows, err := resultDB(ctx, r.db).Query(ctx, `
		SELECT cl.contact_id, cl.added_at, cl.email_account_id, `+rule+`, p.sequence_id, p.sent_at
		FROM campaign_leads cl
		`+ruleJoin+`
		LEFT JOIN campaign_contact_progress p
		  ON p.campaign_id = cl.campaign_id AND p.contact_id = cl.contact_id AND p.sent_at IS NOT NULL
		WHERE cl.campaign_id = $1 AND cl.contact_id = ANY($2)`, campaignID, ids)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[uuid.UUID]leadFacts, len(ids))
	for rows.Next() {
		var contactID uuid.UUID
		var addedAt, sentAt *time.Time
		var seq, sender *uuid.UUID
		var ruleKey string
		if serr := rows.Scan(&contactID, &addedAt, &sender, &ruleKey, &seq, &sentAt); serr != nil {
			return nil, serr
		}
		f := out[contactID]
		f.addedAt, f.sender, f.rule = addedAt, sender, ruleKey
		if seq != nil && sentAt != nil {
			switch {
			case f.lastAt == nil || sentAt.After(*f.lastAt):
				f.lastAt, f.lastSeqs = sentAt, []uuid.UUID{*seq}
			case sentAt.Equal(*f.lastAt):
				f.lastSeqs = append(f.lastSeqs, *seq)
			}
		}
		out[contactID] = f
	}
	return out, rows.Err()
}

// hydrateRoutedLeads runs the shared routedLeadsQuery for one bounded chunk of
// already ordered candidate ids, returning the routing input keyed by contact.
// A candidate a pre-send gate excludes is simply absent from the result.
func (r *campaignProgressRepository) hydrateRoutedLeads(ctx context.Context, query string, campaignID uuid.UUID, ids []uuid.UUID) (map[uuid.UUID]routeInput, error) {
	rows, err := resultDB(ctx, r.db).Query(ctx, query, campaignID, config.CampaignSendMaxAttempts, ids)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[uuid.UUID]routeInput, len(ids))
	for rows.Next() {
		var in routeInput
		var contactID uuid.UUID
		if serr := rows.Scan(&contactID, &in.addedAt, &in.sender, &in.lastSeq, &in.sentAt, &in.openedAt, &in.clickedAt, &in.repliedAt, &in.replyClass, &in.aiLabel, &in.replyIntent, &in.sentIDs, &in.hasReplied, &in.hasBooked,
			&in.pausedAt, &in.pausedUntil, &in.pauseReason, &in.pauseSource, &in.socialConnectedAt, &in.socialInvitePending, &in.socialReplyChannels, &in.socialReplyAts, &in.socialOpenProfile, &in.deferredSteps, &in.deferredUntil, &in.espRule, &in.providerPending); serr != nil {
			return nil, serr
		}
		out[contactID] = in
	}
	return out, rows.Err()
}

// ContactRoute is where a contact's flow goes next inside one campaign.
type ContactRoute struct {
	// Target is the next step to send. Nil when the flow has ended for the
	// contact, a step they already received is next (loop guard), or a
	// condition window is still open (WaitUntil set).
	Target    *uuid.UUID
	IsNewLead bool
	// Instant is true when the branch that chose Target is an instant one, so
	// Target is due without applying its own wait_after.
	Instant bool
	// DueAt is when the target's wait elapses: the campaign's entry delay after
	// the contact entered for a first step, otherwise the step's wait_after plus
	// a preceding wait node. Nil means due now.
	DueAt *time.Time
	// WaitUntil is when an undecided condition window closes.
	WaitUntil *time.Time
	// Excluded names the pre-send gate that keeps routing from ever offering
	// the contact: "bounced", "failed", "suppressed", "undeliverable",
	// "provider_skipped", "already_contacted", "company_limit" or "not_a_lead". Empty when routing considers them.
	Excluded string
	// LastSentStep is the step the contact is on now (nil before any send).
	LastSentStep *uuid.UUID
	// AssignedSender is the mailbox this lead's sequence is bound to, nil
	// until its first email was reserved.
	AssignedSender *uuid.UUID
	// Hold is the per-lead pause, set only while it is live. While it is, the
	// step is not offered: a dated hold reports DueAt no earlier than its end,
	// and one with no end reports no DueAt at all, because nothing but a
	// person lifts it.
	Hold *models.LeadHold
	// StoppedBy names the campaign stop rule that ended the flow, empty when none did.
	StoppedBy string
	// ESPRule keys the provider rule governing the contact, empty when none does.
	ESPRule string
	// ProviderWait is set when DueAt is the provider rules' doing.
	ProviderWait ProviderWait
}

// ProviderWait is what a lead waits for because of the campaign's provider rules.
type ProviderWait string

const (
	// ProviderWaitDetect: the lead's provider is not read yet, so no rule can be applied.
	ProviderWaitDetect ProviderWait = "detect"
	// ProviderWaitLimit: today's limit for the lead's provider is spent.
	ProviderWaitLimit ProviderWait = "limit"
)

// The campaign stop rules a ContactRoute.StoppedBy can name.
const (
	StoppedByReply   = "replied"
	StoppedByMeeting = "meeting_booked"
)

// Keep lead previews, today's supply and routing on the same exclusion rule as both reservation triggers.
var outreachExclusion = `CASE WHEN ` + recipientSkipped("outreach") + ` THEN 'provider_skipped'
	WHEN outreach.max_per_company > 0 OR outreach.exclude_contacted
	THEN outreach_exclusion(outreach.organization_id, outreach.id, c.id, outreach_company_key(c.email, c.company, c.custom_fields),
		outreach.max_per_company, outreach.exclude_contacted)
	ELSE '' END`

// RouteContact runs the campaign's routing for ONE contact and reports where
// their flow goes next, including the gate that would exclude them. It reads
// exactly what FindRoutedPairs reads, so a preview never disagrees with
// the send path.
func (r *campaignProgressRepository) RouteContact(ctx context.Context, campaignID, contactID uuid.UUID) (*ContactRoute, error) {
	router, err := r.loadRouter(ctx, campaignID)
	if err != nil {
		return nil, err
	}
	query := `
		SELECT cl.added_at, cl.email_account_id,
		       lp.sequence_id, lp.sent_at, lp.opened_at, lp.clicked_at, lp.replied_at, COALESCE(lp.reply_class, ''), COALESCE(lp.ai_label, ''), COALESCE(lp.reply_intent, ''),
		       COALESCE(ss.ids, '{}') AS sent_ids,
		       ` + leadHoldColumns + `,
		       EXISTS (
		         SELECT 1 FROM campaign_contact_progress rp
		         WHERE rp.campaign_id = $1 AND rp.contact_id = cl.contact_id AND rp.replied_at IS NOT NULL
		       ) AS has_replied,
		       ` + hasBookedColumn + `,
		       EXISTS (
		         SELECT 1 FROM campaign_contact_progress b
		         WHERE b.contact_id = cl.contact_id AND b.bounced_at IS NOT NULL
		       ) AS bounced,
		       EXISTS (
		         SELECT 1 FROM campaign_contact_progress f
		         WHERE f.campaign_id = $1 AND f.contact_id = cl.contact_id
		           AND f.sent_at IS NULL AND f.failed_at IS NOT NULL
		           AND f.send_attempts >= $2
		       ) AS failed,
		       (recipient_suppressed((SELECT organization_id FROM campaigns WHERE id = $1), c.email)
		        OR c.subscribed IS FALSE) AS suppressed,
		       ` + undeliverableClause("$1") + ` AS undeliverable,
		       ` + outreachExclusion + `,
		       ` + routeSignalColumns + `
		FROM campaign_leads cl
		JOIN campaigns outreach ON outreach.id = cl.campaign_id
		JOIN contacts c ON c.id = cl.contact_id` + routeSignalJoin + `
		LEFT JOIN LATERAL (
			SELECT sequence_id, sent_at,
			       CASE WHEN p.opened_machine THEN NULL ELSE p.opened_at END AS opened_at,
			       clicked_at, replied_at, reply_class, ai_label, reply_intent
			FROM campaign_contact_progress p
			WHERE p.campaign_id = $1 AND p.contact_id = cl.contact_id AND p.sent_at IS NOT NULL
			ORDER BY p.sent_at DESC LIMIT 1
		) lp ON true
		LEFT JOIN LATERAL (
			SELECT array_agg(sequence_id) AS ids
			FROM campaign_contact_progress p2
			WHERE p2.campaign_id = $1 AND p2.contact_id = cl.contact_id
			  AND (p2.sent_at IS NOT NULL OR p2.dispatched_at IS NOT NULL)
		) ss ON true
		WHERE cl.campaign_id = $1 AND cl.contact_id = $3
	`
	var in routeInput
	var bounced, failed, suppressed, undeliverable bool
	var outreachReason string
	err = resultDB(ctx, r.db).QueryRow(ctx, query, campaignID, config.CampaignSendMaxAttempts, contactID).Scan(
		&in.addedAt, &in.sender, &in.lastSeq, &in.sentAt, &in.openedAt, &in.clickedAt, &in.repliedAt, &in.replyClass, &in.aiLabel, &in.replyIntent, &in.sentIDs,
		&in.pausedAt, &in.pausedUntil, &in.pauseReason, &in.pauseSource,
		&in.hasReplied, &in.hasBooked, &bounced, &failed, &suppressed, &undeliverable, &outreachReason,
		&in.socialConnectedAt, &in.socialInvitePending, &in.socialReplyChannels, &in.socialReplyAts, &in.socialOpenProfile, &in.deferredSteps, &in.deferredUntil, &in.espRule, &in.providerPending,
	)
	if errors.Is(err, pgx.ErrNoRows) {
		return &ContactRoute{Excluded: "not_a_lead"}, nil
	}
	if err != nil {
		return nil, err
	}
	out := &ContactRoute{LastSentStep: in.lastSeq, AssignedSender: in.sender}
	switch {
	case bounced:
		out.Excluded = "bounced"
	case failed:
		out.Excluded = "failed"
	case suppressed:
		out.Excluded = "suppressed"
	case undeliverable:
		out.Excluded = "undeliverable"
	default:
		out.Excluded = outreachReason
	}
	if router == nil {
		return out, nil
	}
	res := router.route(campaignID, contactID, in)
	out.Target, out.IsNewLead, out.Instant, out.DueAt, out.WaitUntil = res.Target, res.IsNewLead, res.Instant, res.DueAt, res.WaitUntil
	out.Hold, out.StoppedBy = res.Hold, res.StoppedBy
	out.ESPRule, out.ProviderWait = res.ESPRule, res.ProviderWait
	return out, nil
}

// routeInput is a lead's routing facts as the finder query returns them.
type routeInput struct {
	lastSeq                                *uuid.UUID
	sentAt, openedAt, clickedAt, repliedAt *time.Time
	// addedAt is when the contact entered the campaign; the anchor the entry
	// delay counts from. Nil for a lead added before the column existed.
	addedAt *time.Time
	// sender is the mailbox this lead's sequence is bound to, nil until its
	// first email was reserved.
	sender                           *uuid.UUID
	replyClass, aiLabel, replyIntent string
	sentIDs                          []uuid.UUID
	hasReplied                       bool
	// hasBooked is a meeting booked since the lead entered; stop_on_meeting reads it.
	hasBooked bool
	// The per-lead hold. pausedAt non-nil is the hold itself; pausedUntil nil
	// means it has no end and only a person lifts it.
	pausedAt, pausedUntil    *time.Time
	pauseReason, pauseSource string
	// Social signals (routeSignalColumns): LinkedIn connected and invite pending, replies by channel since entering, Open Profile.
	socialConnectedAt   *time.Time
	socialInvitePending bool
	socialReplyChannels []string
	socialReplyAts      []time.Time
	socialOpenProfile   *bool
	// deferredSteps[i] is not offered to this contact before deferredUntil[i] (DeferStep).
	deferredSteps []uuid.UUID
	deferredUntil []time.Time
	// espRule keys the provider rule governing this lead, "" when none does.
	espRule string
	// providerPending: the campaign has provider rules and this lead's provider is not read yet, so it waits for the sweep.
	providerPending bool
}

// stepDeferredUntil is when a step deferred for this contact is offered again, nil when it is not deferred.
func (in routeInput) stepDeferredUntil(step uuid.UUID) *time.Time {
	for i, id := range in.deferredSteps {
		if id == step && i < len(in.deferredUntil) {
			at := in.deferredUntil[i]
			return &at
		}
	}
	return nil
}

// socialReplied is the contact's reply time by channel.
func (in routeInput) socialReplied() map[string]time.Time {
	out := make(map[string]time.Time, len(in.socialReplyChannels))
	for i, ch := range in.socialReplyChannels {
		if i < len(in.socialReplyAts) {
			out[ch] = in.socialReplyAts[i]
		}
	}
	return out
}

// routeSignalColumns and routeSignalJoin are the social facts, step deferrals and provider rule every routing query selects, last, in this order.
// Connection and pending invites count the campaign's rows and any row with one of its accounts; replies and Open Profile only its own.
var routeSignalColumns = `so.connected_at, COALESCE(so.invite_pending, false), COALESCE(so.reply_channels, '{}'), COALESCE(so.reply_ats, '{}'), so.open_profile,
		COALESCE(dr.steps, '{}'), COALESCE(dr.retry_until, '{}'),
		(` + recipientRuleKey("outreach") + `), (outreach.esp_rules <> '{}'::jsonb AND c.email <> '' AND ` + recipientFamily + ` = '')`

const routeSignalJoin = `
		LEFT JOIN LATERAL (
			SELECT min(s.connected_at) AS connected_at,
			       bool_or(s.invite_pending AND s.connected_at IS NULL) AS invite_pending,
			       array_agg(s.channel) FILTER (WHERE s.campaign_id = $1 AND s.replied_at >= COALESCE(cl.added_at, '-infinity'::timestamptz)) AS reply_channels,
			       array_agg(s.replied_at) FILTER (WHERE s.campaign_id = $1 AND s.replied_at >= COALESCE(cl.added_at, '-infinity'::timestamptz)) AS reply_ats,
			       bool_or(s.open_profile) FILTER (WHERE s.campaign_id = $1 AND s.channel = 'linkedin' AND s.open_profile_checked_at IS NOT NULL) AS open_profile
			FROM social_contact_state s
			WHERE s.contact_id = cl.contact_id
			  AND s.organization_id = (SELECT organization_id FROM campaigns WHERE id = $1)
			  AND (s.campaign_id = $1 OR s.social_account_id IN (SELECT csa.social_account_id FROM campaign_social_accounts csa WHERE csa.campaign_id = $1))
		) so ON true
		LEFT JOIN LATERAL (
			SELECT array_agg(d.sequence_id) AS steps, array_agg(d.retry_at) AS retry_until
			FROM campaign_contact_progress d
			WHERE d.campaign_id = $1 AND d.contact_id = cl.contact_id
			  AND d.retry_at > NOW() AND d.sent_at IS NULL AND d.dispatched_at IS NULL
		) dr ON true`

// leadHoldColumns is the hold projection the routing queries select, in the
// order their scans read it. One list, so the batch finder and the
// single-contact route cannot drift apart on what a held lead looks like.
// CountUndeliverableLeads deliberately does not select it: a lead verification
// refuses is refused whether or not somebody also parked it.
var leadHoldColumns = effectiveLeadHoldColumns("cl")

// hasBookedColumn is the routing queries' has_booked: any meeting the contact booked, whatever became of it, since entering the campaign.
const hasBookedColumn = `EXISTS (
		         SELECT 1 FROM meeting_bookings mb
		         WHERE mb.contact_id = cl.contact_id
		           AND mb.organization_id = (SELECT organization_id FROM campaigns WHERE id = $1)
		           AND mb.created_at >= COALESCE(cl.added_at, (SELECT created_at FROM campaigns WHERE id = $1))
		       ) AS has_booked`

// heldShift is how much of the hold fell inside the wait the next step is
// serving: from the later of the hold's start and the last step's send, to the
// earlier of the hold's end and now. Routing adds it to the step's due time, so
// the wait resumes on the far side of the hold rather than having elapsed while
// the contact was away.
//
// It is DERIVED from the two timestamps, never stored, which is what makes it
// self-correcting: once a step has gone out after the hold ended, the two
// intervals stop overlapping and the spent hold contributes nothing. An
// accumulator would instead have to be cleared by every path that advances a
// lead, and the action and wait nodes advance one without ever reserving a send.
//
// A lead with nothing sent yet has no wait in progress and so takes no shift:
// its first email simply goes out when the hold lifts.
func (in routeInput) heldShift(now time.Time) time.Duration {
	if in.pausedAt == nil || in.sentAt == nil {
		return 0
	}
	start := *in.pausedAt
	if in.sentAt.After(start) {
		start = *in.sentAt
	}
	end := now
	if in.pausedUntil != nil && in.pausedUntil.Before(end) {
		end = *in.pausedUntil
	}
	if !end.After(start) {
		return 0
	}
	return end.Sub(start)
}

// PacedSenders maps a mailbox that cannot take a send right now, but will be
// able to on its own (its daily budget resets, its sending hours reopen), to
// when it is expected back. It is deliberately NOT the set of every unusable
// mailbox: one that is disconnected, failing authentication, resting or held
// by warmup health is absent, so the leads bound to it are routed and moved
// off it rather than left waiting for a return that is not coming.
type PacedSenders map[uuid.UUID]time.Time

// OpenClocks names the lead clocks a recipient-local campaign can send on now:
// the zones whose window is open, and whether the campaign's own is (the clock
// of a lead with no known zone). Routing tries those leads first.
type OpenClocks struct {
	Zones   []string
	Unknown bool
}

// reopening reports when a lead's bound mailbox is expected back, and whether
// it is paced at all. An unassigned lead is never paced: rotation is still
// free to pick for it.
func (p PacedSenders) reopening(sender *uuid.UUID) (time.Time, bool) {
	if p == nil || sender == nil {
		return time.Time{}, false
	}
	at, ok := p[*sender]
	return at, ok
}

// campaignRouter is a campaign's flow graph loaded once per pass, with the
// routing rules that decide where a contact goes out of their current step.
type campaignRouter struct {
	steps   []routeStep
	idxByID map[uuid.UUID]int
	entry   uuid.UUID
	now     time.Time
	// dueBy tolerates the same grace the scheduler's hard-floor check does: a
	// task fires at (or a breath before) the slot it was scheduled for.
	dueBy          time.Time
	stopOnReply    bool
	stopOnMeeting  bool
	replyFlowSteps map[uuid.UUID]bool
	// entryDelay holds a new lead's first email back for this long after they
	// entered the campaign; zero means the first step is due immediately.
	entryDelay time.Duration
	// campaignCreatedAt stands in as the entry time for a lead added before
	// campaign_leads.added_at existed (the column is nullable and unbackfilled).
	campaignCreatedAt time.Time
	// providerRoom is what each capped provider rule has left today, by rule key.
	providerRoom map[string]int
	// waitingRules are the rules that hold their leads until an allowed mailbox is free.
	waitingRules map[string]bool
	// rotates: follow-ups are placed like first emails, so a rule can hold them too.
	rotates bool
}

// ruleHolds reports whether a rule can keep a lead bound to sender (nil for none) waiting for an allowed mailbox.
func (cr *campaignRouter) ruleHolds(rule string, sender *uuid.UUID) bool {
	return cr.waitingRules[rule] && (sender == nil || cr.rotates)
}

func (cr *campaignRouter) hasWaitingRules() bool { return len(cr.waitingRules) > 0 }

// nextBudgetDay is when every daily counter resets: midnight UTC.
func (cr *campaignRouter) nextBudgetDay() time.Time {
	return cr.now.UTC().Truncate(24 * time.Hour).Add(24 * time.Hour)
}

type routeStep struct {
	id          uuid.UUID
	kind        string
	bc          models.BranchConditions
	waitAfter   int
	waitMinutes int // a "wait" node's own delay, gating the step after it
}

// routeResult is the outcome of routing a contact out of their current step:
// send `target`, fully `stop`, or `wait` until a condition window elapses.
type routeResult struct {
	target *uuid.UUID
	stop   bool
	wait   *time.Time
	// instant is true when the branch that produced `target` is an instant
	// one, so the target's own wait_after does not gate it.
	instant bool
}

// loadRouter reads the steps (position + branch tree + wait) once, ordered by
// position, and precomputes the reply-flow step set for route-aware
// stop_on_reply. Returns nil when the campaign has no steps.
func (r *campaignProgressRepository) loadRouter(ctx context.Context, campaignID uuid.UUID) (*campaignRouter, error) {
	return loadCampaignRouter(ctx, resultDB(ctx, r.db), campaignID)
}

// loadProviderRoom is each capped rule's limit less the emails reserved or sent to its provider since dayStart.
func loadProviderRoom(ctx context.Context, q sendResultDB, campaignID uuid.UUID, rules models.ESPRules, dayStart time.Time) (map[string]int, error) {
	room := make(map[string]int, len(rules))
	for key, rule := range rules {
		if rule.DailyLimit > 0 {
			room[key] = rule.DailyLimit
		}
	}
	sent, err := providerSendsSince(ctx, q, campaignID, dayStart)
	if err != nil {
		return nil, err
	}
	for key := range room {
		room[key] = max(0, room[key]-sent[key])
	}
	return room, nil
}

// providerSendsSQL counts campaign $1's emails for the day starting at $2, by the provider rule governing their recipient.
// One dispatched just before the day counts too while it is unresolved, or when its worker had not started it by then.
var providerSendsSQL = `
	SELECT ` + recipientRuleKey("outreach") + ` AS rule_key, COUNT(*) AS sends
	FROM campaign_contact_progress p
	JOIN campaigns outreach ON outreach.id = p.campaign_id
	JOIN contacts c ON c.id = p.contact_id
	JOIN sequences s ON s.id = p.sequence_id AND s.kind = 'email'
	WHERE p.campaign_id = $1 AND (p.sent_at >= $2::timestamptz
	  OR (p.dispatched_at >= $2::timestamptz - make_interval(mins => ` + strconv.Itoa(config.CampaignSendReclaimAfterMinutes) + `)
	    AND (p.sent_at IS NULL OR EXISTS (SELECT 1 FROM tasks t WHERE t.id = p.dispatch_task_id
	      AND (t.send_executor_started_at IS NULL OR t.send_executor_started_at >= $2::timestamptz)))))
	GROUP BY 1`

func providerSendsSince(ctx context.Context, q sendResultDB, campaignID uuid.UUID, dayStart time.Time) (map[string]int, error) {
	rows, err := q.Query(ctx, providerSendsSQL, campaignID, dayStart)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	sent := make(map[string]int)
	for rows.Next() {
		var key string
		var n int
		if err := rows.Scan(&key, &n); err != nil {
			return nil, err
		}
		sent[key] = n
	}
	return sent, rows.Err()
}

func loadCampaignRouter(ctx context.Context, q sendResultDB, campaignID uuid.UUID) (*campaignRouter, error) {
	srows, err := q.Query(ctx, `SELECT id, conditions, wait_after, kind, action FROM sequences WHERE campaign_id = $1 ORDER BY position ASC, created_at ASC`, campaignID)
	if err != nil {
		return nil, err
	}
	cr := &campaignRouter{idxByID: map[uuid.UUID]int{}, replyFlowSteps: map[uuid.UUID]bool{}}
	for srows.Next() {
		var si routeStep
		var raw, action []byte
		if serr := srows.Scan(&si.id, &raw, &si.waitAfter, &si.kind, &action); serr != nil {
			srows.Close()
			return nil, serr
		}
		if len(raw) > 0 {
			_ = json.Unmarshal(raw, &si.bc)
		}
		if si.kind != "email" && len(action) > 0 {
			var cfg models.ActionConfig
			if json.Unmarshal(action, &cfg) == nil && cfg.Type == "wait" && cfg.WaitMinutes != nil && *cfg.WaitMinutes > 0 {
				si.waitMinutes = *cfg.WaitMinutes
			}
		}
		cr.idxByID[si.id] = len(cr.steps)
		cr.steps = append(cr.steps, si)
	}
	srows.Close()
	if serr := srows.Err(); serr != nil {
		return nil, serr
	}
	if len(cr.steps) == 0 {
		return nil, nil
	}
	cr.entry = cr.steps[0].id
	cr.now = time.Now()
	cr.dueBy = cr.now.Add(config.CampaignNotDueGraceSeconds * time.Second)

	// Route-aware stop_on_reply. Rather than blanket-excluding every contact who
	// has replied (which also kills the reply branch's OWN follow-up steps), a
	// replied contact keeps moving ONLY while their next routed step is part of the
	// REPLY FLOW: the subgraph downstream of a reply branch that is NOT also part
	// of the cold sequence. The normal / fall-through cold sequence stops; the
	// reply branch's path (its actions AND any follow-up emails) runs to
	// completion. Compute the reply-flow step set once and load the flag.
	var entryDelayMinutes int
	var espRules models.ESPRules
	var followUpSender models.FollowUpSender
	if serr := q.QueryRow(ctx,
		`SELECT stop_on_reply, stop_on_meeting, entry_delay_minutes, created_at, esp_rules, follow_up_sender FROM campaigns WHERE id = $1`,
		campaignID).Scan(&cr.stopOnReply, &cr.stopOnMeeting, &entryDelayMinutes, &cr.campaignCreatedAt, &espRules, &followUpSender); serr != nil {
		return nil, serr
	}
	cr.rotates = followUpSender.Rotates()
	cr.waitingRules = make(map[string]bool)
	for key, rule := range espRules {
		if rule.Action == models.ESPRuleOnly || rule.Action == models.ESPRuleNever {
			cr.waitingRules[key] = true
		}
	}
	if espRules.HasDailyLimit() {
		if cr.providerRoom, err = loadProviderRoom(ctx, q, campaignID, espRules, cr.nextBudgetDay().Add(-24*time.Hour)); err != nil {
			return nil, err
		}
	}
	cr.entryDelay = time.Duration(entryDelayMinutes) * time.Minute
	if cr.stopOnReply || cr.stopOnMeeting {
		steps := cr.steps
		idxByID := cr.idxByID
		// bfs walks a directed reachability closure from `seeds`, following the
		// targets selected by `follow`, and records every visited step into `into`.
		bfs := func(seeds []uuid.UUID, into map[uuid.UUID]bool, follow func(b *models.Branch) bool) {
			queue := append([]uuid.UUID(nil), seeds...)
			for _, s := range seeds {
				into[s] = true
			}
			for len(queue) > 0 {
				cur := queue[0]
				queue = queue[1:]
				idx, ok := idxByID[cur]
				if !ok {
					continue
				}
				for j := range steps[idx].bc.Branches {
					b := &steps[idx].bc.Branches[j]
					if b.TargetSequenceID == nil || into[*b.TargetSequenceID] || !follow(b) {
						continue
					}
					into[*b.TargetSequenceID] = true
					queue = append(queue, *b.TargetSequenceID)
				}
			}
		}

		// 1. Cold trunk: every step a NON-replier reaches from the entry, i.e.
		//    following every branch EXCEPT the ones that route on a positive reply.
		//    A step that also sits here (a reply branch merged back into the cold
		//    sequence) is NOT reply flow — a replier must stop when they reach it.
		coldReachable := map[uuid.UUID]bool{}
		bfs([]uuid.UUID{cr.entry}, coldReachable, func(b *models.Branch) bool {
			return !branchHasPositiveReplyCondition(b)
		})

		// 2. Reply flow: everything reachable from a positive-reply branch target
		//    (following ALL onward branches, so internal reply-flow branching is
		//    kept), MINUS the cold trunk.
		var seeds []uuid.UUID
		for i := range steps {
			for j := range steps[i].bc.Branches {
				b := &steps[i].bc.Branches[j]
				if b.TargetSequenceID != nil && branchHasPositiveReplyCondition(b) && !coldReachable[*b.TargetSequenceID] {
					seeds = append(seeds, *b.TargetSequenceID)
				}
			}
		}
		bfs(seeds, cr.replyFlowSteps, func(b *models.Branch) bool {
			return b.TargetSequenceID != nil && !coldReachable[*b.TargetSequenceID]
		})
	}
	return cr, nil
}

// routeNext follows the first DECIDABLE branch out of fromID. A branch whose
// window is still open leaves the contact waiting (so "if opened within 3d"
// gets its 3 days instead of being judged the instant the step is sent).
func (cr *campaignRouter) routeNext(fromID uuid.UUID, prog *CampaignContactProgress, sentAt time.Time) routeResult {
	idx, ok := cr.idxByID[fromID]
	if !ok {
		return routeResult{stop: true}
	}
	bc := cr.steps[idx].bc
	// Routing is purely the connections the user drew. A step with no
	// outgoing connection, or whose connections don't match, ends the
	// contact (STOP). There is NO implicit "advance to the next step by
	// position" — steps are only linked when explicitly connected, and an
	// unconditional connection (a branch with no conditions) is the "just go
	// there after the wait" default.
	if len(bc.Branches) == 0 {
		return routeResult{stop: true}
	}
	for i := range bc.Branches {
		b := &bc.Branches[i]
		st, recheck := evaluateBranchState(b, prog, sentAt, cr.now)
		if st == BranchNoMatch {
			continue
		}
		if st == BranchUndecided {
			rc := recheck
			return routeResult{wait: &rc}
		}
		// Matched: a nil / deleted target ends the contact (STOP).
		if b.TargetSequenceID == nil {
			return routeResult{stop: true}
		}
		if _, live := cr.idxByID[*b.TargetSequenceID]; !live {
			return routeResult{stop: true}
		}
		t := *b.TargetSequenceID
		return routeResult{target: &t, instant: branchIsInstant(b)}
	}
	// Nothing matched -> the flow ends with STOP.
	return routeResult{stop: true}
}

// routeReplyOnly is the routing used for a contact who HAS REPLIED but is still
// on the cold trunk (stop_on_reply on). It considers ONLY positive-reply
// branches that lead into the reply flow, giving them priority regardless of
// declared order, and never waits on a cold window. The first such branch that
// matches right now routes the contact into the reply flow; anything else means
// "no reply handling here for this reply" -> STOP the cold sequence. This is
// what lets a non-instant reply branch fire even when an engagement branch is
// declared ahead of it, and stops a replier instead of deferring on a cold
// "did not open within N days" window forever.
func (cr *campaignRouter) routeReplyOnly(fromID uuid.UUID, prog *CampaignContactProgress, sentAt time.Time) routeResult {
	idx, ok := cr.idxByID[fromID]
	if !ok {
		return routeResult{stop: true}
	}
	for i := range cr.steps[idx].bc.Branches {
		b := &cr.steps[idx].bc.Branches[i]
		if b.TargetSequenceID == nil || !branchHasPositiveReplyCondition(b) || !cr.replyFlowSteps[*b.TargetSequenceID] {
			continue
		}
		if st, _ := evaluateBranchState(b, prog, sentAt, cr.now); st != BranchMatch {
			continue
		}
		if _, live := cr.idxByID[*b.TargetSequenceID]; !live {
			continue
		}
		t := *b.TargetSequenceID
		return routeResult{target: &t, instant: branchIsInstant(b)}
	}
	return routeResult{stop: true}
}

// route decides one contact's next step from their routing facts: the entry
// step for a new lead, otherwise the route out of their last-sent step, with
// the loop guard and the step's wait applied.
func (cr *campaignRouter) route(campaignID, contactID uuid.UUID, in routeInput) ContactRoute {
	out := ContactRoute{LastSentStep: in.lastSeq, IsNewLead: in.lastSeq == nil, ESPRule: in.espRule}
	if in.pauseSource == "send_recovery" {
		out.Hold = in.liveHold(cr.now)
		return out
	}
	var res routeResult
	if out.IsNewLead {
		if cr.stopOnMeeting && in.hasBooked {
			out.StoppedBy = StoppedByMeeting
			return out
		}
		e := cr.entry
		res = routeResult{target: &e}
	} else {
		prog := &CampaignContactProgress{
			CampaignID: campaignID, ContactID: contactID, SequenceID: *in.lastSeq,
			SentAt: in.sentAt, OpenedAt: in.openedAt, ClickedAt: in.clickedAt, RepliedAt: in.repliedAt,
			ReplyClass: in.replyClass, AILabel: in.aiLabel, ReplyIntent: in.replyIntent,
			SocialConnectedAt: in.socialConnectedAt, SocialInvitePending: in.socialInvitePending, SocialOpenProfile: in.socialOpenProfile,
			SocialReplied: in.socialReplied(),
		}
		sa := time.Time{}
		if in.sentAt != nil {
			sa = *in.sentAt
		}
		res = cr.routeNext(*in.lastSeq, prog, sa)

		// Route-aware stop for a contact who has replied (stop_on_reply) or
		// booked a meeting (stop_on_meeting):
		//   - still on the cold trunk (lastSeq not in the reply flow): they may
		//     only ENTER the reply flow via a positive-reply branch. Any cold
		//     route, an undecided cold window, or a stop ends them here — no cold
		//     sends and no deferring on a cold window.
		//   - already inside the reply flow: keep the reply flow's own routing
		//     (its waits are legitimate), but if it would route back out into the
		//     cold sequence, stop instead.
		if stop := cr.stopReason(in); stop != "" {
			before := res
			if !cr.replyFlowSteps[*in.lastSeq] {
				res = cr.routeReplyOnly(*in.lastSeq, prog, sa)
			} else if res.target != nil && !cr.replyFlowSteps[*res.target] {
				res = routeResult{stop: true}
			}
			if res.target == nil && res.wait == nil && (before.target != nil || before.wait != nil) {
				out.StoppedBy = stop
			}
		}
	}

	if res.wait != nil {
		// A condition window is still open. The hold still applies: the window
		// must not keep elapsing while the contact is away, and the drawer has
		// to name the hold rather than the window.
		out.Hold = in.liveHold(cr.now)
		wait := res.wait.Add(in.heldShift(cr.now))
		if out.Hold != nil && out.Hold.Until != nil && wait.Before(*out.Hold.Until) {
			wait = *out.Hold.Until
		}
		out.WaitUntil = &wait
		return out
	}
	if res.stop || res.target == nil {
		return out // reached the end / a STOP (incl. a replied contact stopped above)
	}
	// Loop guard: never re-send a step the contact already received.
	for _, sid := range in.sentIDs {
		if sid == *res.target {
			return out
		}
	}
	out.Target = res.target
	out.Instant = res.instant
	switch {
	case out.IsNewLead:
		// The entry delay: a contact's first email waits this long after they
		// entered the campaign. Anchored on when they entered, not on when the
		// campaign started, so a contact who joins a linked segment weeks later
		// gets the same delay.
		if cr.entryDelay > 0 {
			due := cr.enteredAt(in.addedAt).Add(cr.entryDelay)
			out.DueAt = &due
		}
	case in.sentAt != nil:
		wait := BranchWaitAfter(cr.steps[cr.idxByID[*res.target]].waitAfter, res.instant)
		due := in.sentAt.Add(24 * time.Hour * time.Duration(wait))
		if last, ok := cr.idxByID[*in.lastSeq]; ok && cr.steps[last].waitMinutes > 0 {
			due = due.Add(time.Duration(cr.steps[last].waitMinutes) * time.Minute)
		}
		out.DueAt = &due
	}
	cr.applyHold(&out, in)
	// A step deferred for this contact is not due before its retry; the contacts behind it still route.
	if at := in.stepDeferredUntil(*out.Target); at != nil && (out.Hold == nil || out.Hold.Until != nil) &&
		(out.DueAt == nil || out.DueAt.Before(*at)) {
		out.DueAt = at
	}
	if out.Hold != nil && out.Hold.Until == nil {
		return out
	}
	floor := func(at time.Time, why ProviderWait) {
		if out.DueAt == nil || out.DueAt.Before(at) {
			out.DueAt, out.ProviderWait = &at, why
		}
	}
	if in.providerPending {
		floor(cr.now.Add(2*config.ContactMailHostIntervalSeconds*time.Second), ProviderWaitDetect)
	}
	if room, capped := cr.providerRoom[in.espRule]; capped && room <= 0 && cr.isEmailStep(*out.Target) {
		floor(cr.nextBudgetDay(), ProviderWaitLimit)
	}
	return out
}

// stopReason names the stop rule that ends this contact's cold sequence, or "" when none applies.
func (cr *campaignRouter) stopReason(in routeInput) string {
	switch {
	case cr.stopOnMeeting && in.hasBooked:
		return StoppedByMeeting
	case cr.stopOnReply && in.hasReplied:
		return StoppedByReply
	}
	return ""
}

// applyHold folds a per-lead hold into the route. Two things happen, and they
// are separate: the held time is added to the step's due moment, so the wait
// the step was in the middle of resumes rather than having elapsed while the
// contact was away; and while the hold is live nothing is due before it ends.
//
// The shift is added to a FIXED anchor (the step's own wait), never to "now",
// or a live hold would push the step away from itself as fast as it approached.
// A new lead has no wait in progress, so it has no anchor and takes no shift —
// its first email simply goes out when the hold lifts.
func (cr *campaignRouter) applyHold(out *ContactRoute, in routeInput) {
	if in.pausedAt == nil {
		return
	}
	if shift := in.heldShift(cr.now); shift > 0 && out.DueAt != nil {
		due := out.DueAt.Add(shift)
		out.DueAt = &due
	}
	out.Hold = in.liveHold(cr.now)
	if out.Hold == nil {
		return
	}
	if out.Hold.Until == nil {
		// No end: there is no moment to wake up for, so report no due time at
		// all rather than a guess the scheduler would park a wakeup on.
		out.DueAt = nil
		return
	}
	if out.DueAt == nil || out.DueAt.Before(*out.Hold.Until) {
		until := *out.Hold.Until
		out.DueAt = &until
	}
}

// liveHold is the lead's hold if it is in force at now, else nil.
func (in routeInput) liveHold(now time.Time) *models.LeadHold {
	if in.pausedAt == nil {
		return nil
	}
	h := &models.LeadHold{
		Since: *in.pausedAt, Until: in.pausedUntil,
		Reason: in.pauseReason, Source: in.pauseSource,
	}
	if !h.Live(now) {
		return nil
	}
	return h
}

// isEmailStep reports whether a step sends mail. Only those need a mailbox, so
// only those wait for one.
func (cr *campaignRouter) isEmailStep(id uuid.UUID) bool {
	idx, ok := cr.idxByID[id]
	return ok && cr.steps[idx].kind == "email"
}

// dueFloors maps each step to the shortest delay route() can put on any step
// after it; a step with no live target out of it is absent.
func (cr *campaignRouter) dueFloors() map[uuid.UUID]time.Duration {
	out := make(map[uuid.UUID]time.Duration, len(cr.steps))
	for _, s := range cr.steps {
		for i := range s.bc.Branches {
			b := &s.bc.Branches[i]
			if b.TargetSequenceID == nil {
				continue
			}
			ti, live := cr.idxByID[*b.TargetSequenceID]
			if !live {
				continue
			}
			d := 24 * time.Hour * time.Duration(BranchWaitAfter(cr.steps[ti].waitAfter, branchIsInstant(b)))
			if s.waitMinutes > 0 {
				d += time.Duration(s.waitMinutes) * time.Minute
			}
			if cur, ok := out[s.id]; !ok || d < cur {
				out[s.id] = d
			}
		}
	}
	return out
}

// mayBeDue is false only when route() cannot return a step due by dueBy for
// any lead with these facts: holds and history only ever push DueAt later.
func (cr *campaignRouter) mayBeDue(f leadFacts, floors map[uuid.UUID]time.Duration) bool {
	if f.lastAt == nil {
		return cr.entryDelay <= 0 || !cr.enteredAt(f.addedAt).Add(cr.entryDelay).After(cr.dueBy)
	}
	for _, seq := range f.lastSeqs {
		if d, ok := floors[seq]; ok && !f.lastAt.Add(d).After(cr.dueBy) {
			return true
		}
	}
	return false
}

// inert is true for a lead FindRoutedPairs neither sends nor waits for: a new
// lead while new leads are excluded, or one whose current step has no branches.
func (cr *campaignRouter) inert(f leadFacts, excludeNewLeads bool) bool {
	if f.lastAt == nil {
		return excludeNewLeads
	}
	for _, seq := range f.lastSeqs {
		if idx, ok := cr.idxByID[seq]; ok && len(cr.steps[idx].bc.Branches) > 0 {
			return false
		}
	}
	return true
}

// endSteps are the steps with no outgoing branch, where every lead stops.
func (cr *campaignRouter) endSteps() []uuid.UUID {
	// Never nil: pgx sends a nil slice as NULL, and <> ALL(NULL) drops every row.
	out := []uuid.UUID{}
	for _, s := range cr.steps {
		if len(s.bc.Branches) == 0 {
			out = append(out, s.id)
		}
	}
	return out
}

// enteredAt is when a lead entered the campaign. campaign_leads.added_at is
// nullable and deliberately not backfilled, so a lead that predates the column
// falls back to the campaign's own creation time — which keeps turning an entry
// delay on from re-delaying leads that have been in the campaign for weeks.
func (cr *campaignRouter) enteredAt(addedAt *time.Time) time.Time {
	if addedAt != nil {
		return *addedAt
	}
	return cr.campaignCreatedAt
}

// branchHasPositiveReplyCondition reports whether a branch is a "reply branch":
// one that routes on a POSITIVE reply signal (a human reply, or a classified
// reply intent). Its target seeds the reply flow used by route-aware
// stop_on_reply. not_replied is deliberately excluded — it is the "did NOT
// reply" continuation of the normal cold sequence, not the reply flow.
func branchHasPositiveReplyCondition(b *models.Branch) bool {
	for i := range b.Conditions {
		switch b.Conditions[i].Field {
		case "replied", "reply_positive", "reply_negative", "reply_neutral", "reply_automated", "social_replied":
			return true
		}
	}
	return false
}

// CountUndeliverableLeads counts the leads that verification alone keeps out
// of routing: the campaign's flow would still send them a step if their
// verdict were ignored. It runs the same router the send path runs, so a lead
// whose flow has ended (a STOP branch, no outgoing connection, every step
// attempted, replied) is not counted, and neither is one another gate
// excludes (bounced, failed, suppressed).
func (r *campaignProgressRepository) CountUndeliverableLeads(ctx context.Context, campaignID uuid.UUID) (int, error) {
	router, err := r.loadRouter(ctx, campaignID)
	if err != nil {
		return 0, err
	}
	if router == nil {
		return 0, nil
	}
	query := `
		SELECT cl.contact_id, cl.added_at,
		       lp.sequence_id, lp.sent_at, lp.opened_at, lp.clicked_at, lp.replied_at, COALESCE(lp.reply_class, ''), COALESCE(lp.ai_label, ''), COALESCE(lp.reply_intent, ''),
		       COALESCE(ss.ids, '{}') AS sent_ids,
		       EXISTS (
		         SELECT 1 FROM campaign_contact_progress rp
		         WHERE rp.campaign_id = $1 AND rp.contact_id = cl.contact_id AND rp.replied_at IS NOT NULL
		       ) AS has_replied,
		       ` + hasBookedColumn + `,
		       ` + routeSignalColumns + `
		FROM campaign_leads cl
		JOIN campaigns outreach ON outreach.id = cl.campaign_id
		JOIN contacts c ON c.id = cl.contact_id` + routeSignalJoin + `
		LEFT JOIN LATERAL (
			SELECT sequence_id, sent_at,
			       CASE WHEN p.opened_machine THEN NULL ELSE p.opened_at END AS opened_at,
			       clicked_at, replied_at, reply_class, ai_label, reply_intent
			FROM campaign_contact_progress p
			WHERE p.campaign_id = $1 AND p.contact_id = cl.contact_id AND p.sent_at IS NOT NULL
			ORDER BY p.sent_at DESC LIMIT 1
		) lp ON true
		LEFT JOIN LATERAL (
			SELECT array_agg(sequence_id) AS ids
			FROM campaign_contact_progress p2
			WHERE p2.campaign_id = $1 AND p2.contact_id = cl.contact_id
			  AND (p2.sent_at IS NOT NULL OR p2.dispatched_at IS NOT NULL)
		) ss ON true
		WHERE cl.campaign_id = $1
		  AND NOT EXISTS (
		    SELECT 1 FROM campaign_contact_progress b
		    WHERE b.contact_id = cl.contact_id AND b.bounced_at IS NOT NULL
		  )
		  AND NOT EXISTS (
		    SELECT 1 FROM campaign_contact_progress f
		    WHERE f.campaign_id = $1 AND f.contact_id = cl.contact_id
		      AND f.sent_at IS NULL AND f.failed_at IS NOT NULL
		      AND f.send_attempts >= $2
		  )
		  -- The workspace suppression list (addresses and domains) and the
		  -- contact's own subscription flag are both send gates; the audience
		  -- count applies the same two, so the number shown is the number sent.
		  AND NOT recipient_suppressed((SELECT organization_id FROM campaigns WHERE id = $1), c.email)
		  AND c.subscribed IS NOT FALSE
		  AND ` + outreachExclusion + ` = ''
		  AND ` + undeliverableClause("$1") + `
	`
	rows, err := resultDB(ctx, r.db).Query(ctx, query, campaignID, config.CampaignSendMaxAttempts)
	if err != nil {
		return 0, err
	}
	defer rows.Close()
	n := 0
	for rows.Next() {
		var in routeInput
		var contactID uuid.UUID
		if serr := rows.Scan(&contactID, &in.addedAt, &in.lastSeq, &in.sentAt, &in.openedAt, &in.clickedAt, &in.repliedAt, &in.replyClass, &in.aiLabel, &in.replyIntent, &in.sentIDs, &in.hasReplied, &in.hasBooked,
			&in.socialConnectedAt, &in.socialInvitePending, &in.socialReplyChannels, &in.socialReplyAts, &in.socialOpenProfile, &in.deferredSteps, &in.deferredUntil, &in.espRule, &in.providerPending); serr != nil {
			return 0, serr
		}
		res := router.route(campaignID, contactID, in)
		// A step to send (now or later) or a condition still deciding: the
		// flow is not over for this lead.
		if res.Target != nil || res.WaitUntil != nil {
			n++
		}
	}
	return n, rows.Err()
}

// liveHold is the "this lead's flow is parked right now" predicate, on a given
// table alias. One definition, because the router, the Leads list, the
// scope-chip counts and the send gate all have to agree on it to the second.
func liveHold(alias string) string {
	return alias + ".paused_at IS NOT NULL AND (" + alias + ".paused_until IS NULL OR " + alias + ".paused_until > NOW())"
}

// holdColumns is what HoldLead and GetLeadHold return, in scanHold's order.
const holdColumns = `paused_at, paused_until, COALESCE(pause_reason, ''), COALESCE(pause_source, '')`

// scanHold reads holdColumns into a LeadHold, or nil when the row carries no
// hold. now decides liveness so a caller reports the state it just wrote
// rather than re-deriving it against a second clock.
func scanHold(row pgx.Row, now time.Time) (*models.LeadHold, error) {
	var pausedAt, until *time.Time
	var reason, source string
	if err := row.Scan(&pausedAt, &until, &reason, &source); err != nil {
		return nil, err
	}
	if pausedAt == nil || (until != nil && !until.After(now)) {
		return nil, nil
	}
	return &models.LeadHold{Since: *pausedAt, Until: until, Reason: reason, Source: source}, nil
}

// automaticHoldGuard is what keeps an out-of-office auto-reply from ever
// shortening or overruling a person's decision: the write is refused unless
// the lead is unheld, or held by an earlier automatic hold this one extends.
// alias names the campaign_leads row; untilParam is cast explicitly because
// inside the guard it is only ever compared, so Postgres has nothing to infer
// its type from and refuses the statement.
func automaticHoldGuard(alias, untilParam string) string {
	return `
		  AND (
		    NOT (` + liveHold(alias) + `)
		    OR (` + alias + `.pause_source IN ('out_of_office', 'inbox_tagging') AND ` + alias + `.paused_until IS NOT NULL
		        AND (` + untilParam + `::timestamptz IS NULL
		             OR ` + alias + `.paused_until < ` + untilParam + `::timestamptz))
		  )`
}

// crmHoldGuard lets a CRM rule hold a lead that is not held, or replace an
// automatic hold; it never replaces a member's own pause or a CC hold.
func crmHoldGuard(alias string) string {
	return `
		  AND (NOT (` + liveHold(alias) + `) OR ` + alias + `.pause_source IN ('out_of_office', 'inbox_tagging'))`
}

// automaticHoldSource reports a hold the system wrote, which a member's own
// pause always outranks and a longer automatic hold is never cut short by.
func automaticHoldSource(source string) bool {
	return source == models.LeadHoldSourceOutOfOffice || source == models.LeadHoldSourceInboxTagging
}

// HoldLead parks one lead's flow and returns the hold it wrote.
//
// Replacing a hold that is still LIVE keeps the original paused_at, because the
// lead has been held continuously since then and that instant is what the
// step's remaining wait is measured against. It is also what makes the write
// idempotent: replaying the same pause lands on exactly the same row.
//
// The guard is what keeps an out-of-office auto-reply from ever shortening or
// overruling a person's decision.
func (r *campaignProgressRepository) HoldLead(ctx context.Context, campaignID, contactID uuid.UUID, until *time.Time, reason, source string) (*models.LeadHold, error) {
	guard := ""
	if automaticHoldSource(source) {
		guard = automaticHoldGuard("campaign_leads", "$3")
	} else if source == models.LeadHoldSourceCRM {
		guard = crmHoldGuard("campaign_leads")
	}
	now := time.Now()
	hold, err := scanHold(resultDB(ctx, r.db).QueryRow(ctx, `
		UPDATE campaign_leads
		SET paused_at = CASE WHEN `+liveHold("campaign_leads")+` THEN paused_at ELSE NOW() END,
		    paused_until = $3,
		    pause_reason = NULLIF($4, ''),
		    pause_source = $5
		WHERE campaign_id = $1 AND contact_id = $2`+guard+`
		RETURNING `+holdColumns,
		campaignID, contactID, until, reason, source), now)
	if errors.Is(err, pgx.ErrNoRows) {
		// Either the contact is not a lead, or the guard refused. The caller
		// tells them apart with GetLeadHold when it needs to.
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return hold, nil
}

// HoldLeadIfUnheld is a manual HoldLead that never replaces a live hold.
func (r *campaignProgressRepository) HoldLeadIfUnheld(ctx context.Context, campaignID, contactID uuid.UUID, until *time.Time, reason string) (*models.LeadHold, error) {
	now := time.Now()
	// Decided on the locked row so the first committed hold wins; pending review or send outcome counts as held.
	hold, err := scanHold(resultDB(ctx, r.db).QueryRow(ctx, `
		UPDATE campaign_leads
		SET paused_at = NOW(),
		    paused_until = $3,
		    pause_reason = NULLIF($4, ''),
		    pause_source = $5
		WHERE campaign_id = $1 AND contact_id = $2
		  AND NOT (`+effectiveLeadHold("campaign_leads")+`)
		RETURNING `+holdColumns,
		campaignID, contactID, until, reason, models.LeadHoldSourceManual), now)
	if errors.Is(err, pgx.ErrNoRows) {
		// No write: tell "not a lead" apart from "held", without writing.
		var exists bool
		if err := resultDB(ctx, r.db).QueryRow(ctx,
			`SELECT EXISTS (SELECT 1 FROM campaign_leads WHERE campaign_id = $1 AND contact_id = $2)`,
			campaignID, contactID).Scan(&exists); err != nil {
			return nil, err
		}
		if !exists {
			return nil, ErrLeadNotInCampaign
		}
		return nil, ErrLeadAlreadyHeld
	}
	if err != nil {
		return nil, err
	}
	return hold, nil
}

// HoldLeadEverywhere parks one contact's flow in every campaign they are still
// a lead of, and returns the campaigns it held.
//
// One statement rather than a read-then-write loop, so two away messages
// arriving at once cannot each decide against a snapshot the other has already
// moved: the guard is evaluated against the row it updates, exactly as in
// HoldLead.
//
// Completed campaigns are left out because nothing in them will send again;
// draft and paused ones are held, since the contact is still their lead and an
// away message that lands the day before a campaign starts is about the same
// desk. Every automatic hold carries an end, so one written into a campaign
// that never launches expires on its own.
func (r *campaignProgressRepository) HoldLeadEverywhere(ctx context.Context, contactID uuid.UUID, until *time.Time, reason, source string) ([]uuid.UUID, error) {
	return r.HoldLeadElsewhere(ctx, contactID, uuid.Nil, until, reason, source)
}

// HoldLeadElsewhere is HoldLeadEverywhere leaving out one campaign, the one a
// reply answered, whose own flow decides what that reply does.
func (r *campaignProgressRepository) HoldLeadElsewhere(ctx context.Context, contactID, exceptCampaignID uuid.UUID, until *time.Time, reason, source string) ([]uuid.UUID, error) {
	guard := ""
	if automaticHoldSource(source) {
		guard = automaticHoldGuard("cl", "$2")
	} else if source == models.LeadHoldSourceCRM {
		guard = crmHoldGuard("cl")
	}
	rows, err := resultDB(ctx, r.db).Query(ctx, `
		UPDATE campaign_leads cl
		SET paused_at = CASE WHEN `+liveHold("cl")+` THEN cl.paused_at ELSE NOW() END,
		    paused_until = $2,
		    pause_reason = NULLIF($3, ''),
		    pause_source = $4
		FROM campaigns c
		WHERE cl.contact_id = $1
		  AND c.id = cl.campaign_id
		  AND cl.campaign_id <> $5
		  AND c.status <> 'completed'`+guard+`
		RETURNING cl.campaign_id`,
		contactID, until, reason, source, exceptCampaignID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var held []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		held = append(held, id)
	}
	return held, rows.Err()
}

// ResumeLead lifts the hold now. The held time goes with it: "resume now"
// means now, and the step's remaining wait is only preserved when a hold ends
// on its own. Reports whether a hold was actually lifted, and
// ErrLeadNotInCampaign when the contact is not a lead of the campaign, so a
// resume that changed nothing is not mistaken for one that did.
//
// It never approves a lead waiting for review: that is its own column, and the
// slot goes back to the 'review' hold older releases read.
func (r *campaignProgressRepository) ResumeLead(ctx context.Context, campaignID, contactID uuid.UUID) (bool, error) {
	// RETURNING sees the row AFTER the update, so whether there was a hold to
	// lift is read from the pre-update snapshot the CTE holds.
	var held bool
	err := resultDB(ctx, r.db).QueryRow(ctx, `
		WITH prev AS (
			SELECT paused_at, pause_source FROM campaign_leads WHERE campaign_id = $1 AND contact_id = $2
		), lifted AS (
			UPDATE campaign_leads
			SET paused_at = CASE WHEN pause_source = 'review' THEN paused_at WHEN review_pending_at IS NOT NULL THEN NOW() END,
			    paused_until = CASE WHEN pause_source = 'review' THEN paused_until END,
			    pause_reason = CASE WHEN pause_source = 'review' THEN pause_reason END,
			    pause_source = CASE WHEN pause_source = 'review' OR review_pending_at IS NOT NULL THEN 'review' END,
			    external_reply_stops = NULL, prior_reply_hold = NULL
			WHERE campaign_id = $1 AND contact_id = $2
			RETURNING 1
		)
		SELECT (SELECT paused_at IS NOT NULL AND pause_source IS DISTINCT FROM 'review' FROM prev) FROM lifted
	`, campaignID, contactID).Scan(&held)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, ErrLeadNotInCampaign
	}
	if err != nil {
		return false, err
	}
	return held, nil
}

// GetLeadHold reads the live hold, telling "not held" apart from "not a lead"
// so the caller can answer 404 rather than 200 for a contact that was never in
// the campaign.
func (r *campaignProgressRepository) GetLeadHold(ctx context.Context, campaignID, contactID uuid.UUID) (*models.LeadHold, error) {
	// Waiting for review reads as the lead's hold, ahead of whatever is in the slot.
	hold, err := scanHold(resultDB(ctx, r.db).QueryRow(ctx, `
		SELECT CASE WHEN `+reviewPendingSQL("cl")+` THEN cl.review_pending_at ELSE cl.paused_at END,
		       CASE WHEN `+reviewPendingSQL("cl")+` THEN NULL::timestamptz ELSE cl.paused_until END,
		       CASE WHEN `+reviewPendingSQL("cl")+` THEN '' ELSE COALESCE(cl.pause_reason, '') END,
		       CASE WHEN `+reviewPendingSQL("cl")+` THEN 'review' ELSE COALESCE(cl.pause_source, '') END
		FROM campaign_leads cl WHERE cl.campaign_id = $1 AND cl.contact_id = $2`,
		campaignID, contactID), time.Now())
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrLeadNotInCampaign
	}
	return hold, err
}

func (r *campaignProgressRepository) ProviderSkipped(ctx context.Context, campaignID, contactID uuid.UUID) (bool, error) {
	var skipped bool
	err := resultDB(ctx, r.db).QueryRow(ctx, `SELECT `+recipientSkipped("cp")+` FROM campaigns cp JOIN contacts c ON c.id = $2 WHERE cp.id = $1`,
		campaignID, contactID).Scan(&skipped)
	return skipped, err
}

// GetEffectiveLeadHold reads the hold in the same precedence as the contact and lead lookups.
func (r *campaignProgressRepository) GetEffectiveLeadHold(ctx context.Context, campaignID, contactID uuid.UUID) (*models.LeadHold, error) {
	hold, err := scanHold(resultDB(ctx, r.db).QueryRow(ctx, `
		SELECT `+effectiveLeadHoldColumns("cl")+`
		FROM campaign_leads cl WHERE cl.campaign_id = $1 AND cl.contact_id = $2`,
		campaignID, contactID), time.Now())
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrLeadNotInCampaign
	}
	return hold, err
}

// GetEffectiveLeadHolds reads the effective hold of every requested lead of one campaign in one statement.
func (r *campaignProgressRepository) GetEffectiveLeadHolds(ctx context.Context, campaignID uuid.UUID, contactIDs []uuid.UUID) (map[uuid.UUID]*models.LeadHold, error) {
	out := make(map[uuid.UUID]*models.LeadHold, len(contactIDs))
	if len(contactIDs) == 0 {
		return out, nil
	}
	now := time.Now()
	rows, err := resultDB(ctx, r.db).Query(ctx, `
		SELECT cl.contact_id, `+effectiveLeadHoldColumns("cl")+`
		FROM campaign_leads cl WHERE cl.campaign_id = $1 AND cl.contact_id = ANY($2::uuid[])`,
		campaignID, contactIDs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		hold, err := scanHold(leadIDRow{rows: rows, id: &id}, now)
		if err != nil {
			return nil, err
		}
		out[id] = hold
	}
	return out, rows.Err()
}

// leadIDRow scans a leading contact id, then hands the rest to scanHold.
type leadIDRow struct {
	rows pgx.Rows
	id   *uuid.UUID
}

func (r leadIDRow) Scan(dest ...any) error {
	return r.rows.Scan(append([]any{r.id}, dest...)...)
}

// ResumeLeadIfHeld clears the hold slot only when every reviewed value still matches the locked row.
func (r *campaignProgressRepository) ResumeLeadIfHeld(ctx context.Context, campaignID, contactID uuid.UUID, expected models.LeadHold) (bool, error) {
	tag, err := resultDB(ctx, r.db).Exec(ctx, `
		UPDATE campaign_leads
		SET paused_at = NULL, paused_until = NULL, pause_reason = NULL, pause_source = NULL,
		    external_reply_stops = NULL, prior_reply_hold = NULL
		WHERE campaign_id = $1 AND contact_id = $2`+expectedOrdinaryHold(),
		campaignID, contactID, expected.Since, expected.Until, expected.Reason, expected.Source)
	if err != nil {
		return false, err
	}
	if tag.RowsAffected() > 0 {
		return true, nil
	}
	return false, r.leadHoldRefusal(ctx, campaignID, contactID)
}

// ReplaceLeadHoldIfHeld writes a manual hold over exactly the expected ordinary hold, decided on the locked row.
func (r *campaignProgressRepository) ReplaceLeadHoldIfHeld(ctx context.Context, campaignID, contactID uuid.UUID, expected models.LeadHold, until *time.Time, reason string) (*models.LeadHold, error) {
	now := time.Now()
	// The replaced hold was live, so the lead has been held since its start and keeps it.
	hold, err := scanHold(resultDB(ctx, r.db).QueryRow(ctx, `
		UPDATE campaign_leads
		SET paused_until = $7,
		    pause_reason = NULLIF($8, ''),
		    pause_source = $9
		WHERE campaign_id = $1 AND contact_id = $2`+expectedOrdinaryHold()+`
		RETURNING `+holdColumns,
		campaignID, contactID, expected.Since, expected.Until, expected.Reason, expected.Source,
		until, reason, models.LeadHoldSourceManual), now)
	if errors.Is(err, pgx.ErrNoRows) {
		if err := r.leadHoldRefusal(ctx, campaignID, contactID); err != nil {
			return nil, err
		}
		// The reviewed hold lapsed or was lifted, which is a change too.
		return nil, ErrLeadHoldChanged
	}
	if err != nil {
		return nil, err
	}
	return hold, nil
}

// expectedOrdinaryHold matches only the exact live ordinary hold $3..$6; a 'review' slot (older releases) never matches.
func expectedOrdinaryHold() string {
	return `
		  AND NOT (` + recoveryPausedLeadSQL("campaign_leads") + `)
		  AND NOT (` + reviewPendingSQL("campaign_leads") + `)
		  AND pause_source IS DISTINCT FROM 'review'
		  AND ` + liveHold("campaign_leads") + `
		  AND paused_at = $3::timestamptz
		  AND paused_until IS NOT DISTINCT FROM $4::timestamptz
		  AND COALESCE(pause_reason, '') = $5
		  AND COALESCE(pause_source, '') = $6`
}

// leadHoldRefusal reports, without writing, why a guarded write matched no row; nil when no live hold is left.
func (r *campaignProgressRepository) leadHoldRefusal(ctx context.Context, campaignID, contactID uuid.UUID) error {
	var pending, live bool
	err := resultDB(ctx, r.db).QueryRow(ctx, `
		SELECT `+recoveryPausedLeadSQL("cl")+` OR `+reviewPendingSQL("cl")+`
		         OR (`+liveHold("cl")+` AND cl.pause_source IS NOT DISTINCT FROM 'review'),
		       `+liveHold("cl")+`
		FROM campaign_leads cl WHERE cl.campaign_id = $1 AND cl.contact_id = $2`,
		campaignID, contactID).Scan(&pending, &live)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return ErrLeadNotInCampaign
	case err != nil:
		return err
	case pending:
		return ErrLeadHoldNotResumable
	case live:
		return ErrLeadHoldChanged
	}
	return nil
}

// CountHeldLeads counts the leads whose flow is parked right now. A campaign
// whose remaining leads are ALL held has not finished: routing reports no next
// due time for a hold with no end, and without this the scheduler would read
// that as "everything sent" and close the campaign (issue #470).
func (r *campaignProgressRepository) CountHeldLeads(ctx context.Context, campaignID uuid.UUID) (int, error) {
	var n int
	err := resultDB(ctx, r.db).QueryRow(ctx, `
		SELECT COUNT(*) FROM campaign_leads cl
		WHERE cl.campaign_id = $1 AND (`+recoveryPausedLeadSQL("cl")+` OR ((`+reviewPendingSQL("cl")+` OR `+liveHold("cl")+`)
		  -- Reached in another lead's thread: nothing is left to wait for.
		  AND cl.pause_source IS DISTINCT FROM 'cc'))`,
		campaignID).Scan(&n)
	return n, err
}

// routedLeadsQuery is the lead scan FindRoutedPairs and LeadSupply share: the
// campaign's leads with their last-sent step and engagement, minus every lead
// a pre-send gate would refuse. Both walk it through the same router, so a
// count can never include a lead the send path would not offer. extraColumns adds read-only
// facts for the planner; extraWhere is appended inside the
// WHERE so FindRoutedPairs can restrict the scan to a bounded chunk of already
// ordered candidate ids. $1 is the campaign and $2 the send-attempt ceiling.
func routedLeadsQuery(extraColumns, extraWhere string) string {
	q := `
		SELECT cl.contact_id, cl.added_at, cl.email_account_id,
		       lp.sequence_id, lp.sent_at, lp.opened_at, lp.clicked_at, lp.replied_at, COALESCE(lp.reply_class, ''), COALESCE(lp.ai_label, ''), COALESCE(lp.reply_intent, ''),
		       COALESCE(ss.ids, '{}') AS sent_ids,
		       EXISTS (
		         SELECT 1 FROM campaign_contact_progress rp
		         WHERE rp.campaign_id = $1 AND rp.contact_id = cl.contact_id AND rp.replied_at IS NOT NULL
		       ) AS has_replied,
		       ` + hasBookedColumn + `,
		       ` + leadHoldColumns + `,
		       ` + routeSignalColumns + extraColumns + `
		FROM campaign_leads cl
		JOIN campaigns outreach ON outreach.id = cl.campaign_id
		JOIN contacts c ON c.id = cl.contact_id` + routeSignalJoin + `
		LEFT JOIN LATERAL (
			SELECT sequence_id, sent_at,
			       CASE WHEN p.opened_machine THEN NULL ELSE p.opened_at END AS opened_at,
			       clicked_at, replied_at, reply_class, ai_label, reply_intent
			FROM campaign_contact_progress p
			WHERE p.campaign_id = $1 AND p.contact_id = cl.contact_id AND p.sent_at IS NOT NULL
			ORDER BY p.sent_at DESC LIMIT 1
		) lp ON true
		LEFT JOIN LATERAL (
			SELECT array_agg(sequence_id) AS ids
			FROM campaign_contact_progress p2
			WHERE p2.campaign_id = $1 AND p2.contact_id = cl.contact_id
			  AND (p2.sent_at IS NOT NULL OR p2.dispatched_at IS NOT NULL)
		) ss ON true
		WHERE cl.campaign_id = $1
		  AND NOT EXISTS (
		    SELECT 1 FROM campaign_contact_progress b
		    WHERE b.contact_id = cl.contact_id AND b.bounced_at IS NOT NULL
		  )
		  AND NOT EXISTS (
		    SELECT 1 FROM campaign_contact_progress f
		    WHERE f.campaign_id = $1 AND f.contact_id = cl.contact_id
		      AND f.sent_at IS NULL AND f.failed_at IS NOT NULL
		      AND f.send_attempts >= $2
		  )
		  -- The workspace suppression list (addresses and domains) and the
		  -- contact's own subscription flag are both send gates; the audience
		  -- count applies the same two, so the number shown is the number sent.
		  AND NOT recipient_suppressed((SELECT organization_id FROM campaigns WHERE id = $1), c.email)
		  AND c.subscribed IS NOT FALSE
		  -- Addresses the pre-send gates in the campaign task would refuse.
		  -- Without this the finder keeps handing back the same undeliverable
		  -- contact, the task skips it, and the campaign never reaches the
		  -- healthy leads behind it (issue #200). Read from the contact's
		  -- CURRENT verification state, so re-verifying an address puts it
		  -- straight back into routing.
		  AND ` + outreachExclusion + ` = ''
		  AND NOT ` + undeliverableClause("$1") + extraWhere
	return q + "\n\t"
}

// LeadSupply is where a campaign's routable leads stand, counted for a day's
// plan. Only email steps count as sends; an action or wait node due now is
// executed without a mailbox and is not counted anywhere here.
type LeadSupply struct {
	Demand map[DemandGroup]int
	// DueNow is the email steps that could go this minute, and
	// DueNowNewLeads how many of them are first emails.
	DueNow         int
	DueNowNewLeads int
	// DueLaterToday is the email steps whose wait elapses before `until`,
	// and DueLaterTodayNewLeads how many of those are first emails.
	DueLaterTodayNewLeads int
	DueLaterToday         int
	// WaitingOnStep is the leads whose next step is due after `until`.
	WaitingOnStep int
	// WaitingOnCondition is the leads inside an undecided branch window.
	WaitingOnCondition int
	// Held is the leads under a live hold with no end.
	Held int
	// WaitingOnSender is the due email steps whose own mailbox has nothing
	// left today; each contact keeps the address they first heard from.
	WaitingOnSender int
	// WaitingOnProviderLimit is the leads past today's limit for their provider.
	WaitingOnProviderLimit int
	// ProviderRoom is what each capped provider rule has left today, by rule key. Demand is not cut to it.
	ProviderRoom map[string]int
	// NextDueAt is the soonest moment a waiting lead becomes due.
	NextDueAt *time.Time
}

// Only aggregate counts go into the shared mailbox plan.
type DemandGroup struct {
	Sender   uuid.UUID
	Zone     string
	Provider string
	// ESPRule keys the provider rule governing the lead, "" when none does.
	ESPRule  string
	FollowUp bool
	DueAt    time.Time
}

// LeadSupply walks every routable lead through the campaign's routing and
// tallies where each one stands relative to now and `until`.
func (r *campaignProgressRepository) LeadSupply(ctx context.Context, campaignID uuid.UUID, until time.Time, unavailable map[uuid.UUID]bool) (*LeadSupply, error) {
	out := &LeadSupply{Demand: make(map[DemandGroup]int)}
	router, err := r.loadRouter(ctx, campaignID)
	if err != nil {
		return nil, err
	}
	if router == nil {
		return out, nil
	}
	out.ProviderRoom = router.providerRoom
	// Order-free (only counts and a minimum), and a lead whose last step ends the
	// flow routes to nothing, so neither is paid for.
	const plannerColumns = `, COALESCE(c.location_timezone, ''),
		CASE WHEN outreach.esp_match_mode = 'strict' AND c.mail_host = '' AND c.esp_provider = '' THEN c.email ELSE '' END,
		CASE WHEN outreach.esp_match_mode = 'strict' THEN c.esp_provider ELSE '' END`
	rows, err := resultDB(ctx, r.db).Query(ctx, routedLeadsQuery(plannerColumns, " AND (lp.sequence_id IS NULL OR lp.sequence_id <> ALL($3) OR "+recoveryPausedLeadSQL("cl")+")"), campaignID, config.CampaignSendMaxAttempts, router.endSteps())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	noteDue := func(at time.Time) {
		if out.NextDueAt == nil || at.Before(*out.NextDueAt) {
			t := at
			out.NextDueAt = &t
		}
	}
	tally := func(key DemandGroup, later bool) {
		due, newLeads := &out.DueNow, &out.DueNowNewLeads
		if later {
			due, newLeads = &out.DueLaterToday, &out.DueLaterTodayNewLeads
		}
		*due++
		if !key.FollowUp {
			*newLeads++
		}
	}
	// A capped provider's leads are held back until all are known, then the
	// follow-ups and the earliest due take what the limit has left.
	type cappedLead struct {
		key   DemandGroup
		later bool
	}
	capped := make(map[string][]cappedLead)
	var recipient models.Contact
	for rows.Next() {
		var in routeInput
		var zone string
		var contactID uuid.UUID
		if serr := rows.Scan(&contactID, &in.addedAt, &in.sender, &in.lastSeq, &in.sentAt, &in.openedAt, &in.clickedAt, &in.repliedAt, &in.replyClass, &in.aiLabel, &in.replyIntent, &in.sentIDs, &in.hasReplied, &in.hasBooked,
			&in.pausedAt, &in.pausedUntil, &in.pauseReason, &in.pauseSource, &in.socialConnectedAt, &in.socialInvitePending, &in.socialReplyChannels, &in.socialReplyAts, &in.socialOpenProfile, &in.deferredSteps, &in.deferredUntil, &in.espRule, &in.providerPending, &zone, &recipient.Email, &recipient.ESPProvider); serr != nil {
			return nil, serr
		}
		res := router.route(campaignID, contactID, in)
		switch {
		case res.Hold != nil && res.Hold.Until == nil:
			out.Held++
			continue
		case res.WaitUntil != nil:
			out.WaitingOnCondition++
			noteDue(*res.WaitUntil)
			continue
		case res.Target == nil || !router.isEmailStep(*res.Target):
			continue // Finished, or a node that sends nothing.
		}
		later := res.DueAt != nil && res.DueAt.After(router.dueBy)
		if later {
			noteDue(*res.DueAt)
			if res.ProviderWait == ProviderWaitLimit {
				out.WaitingOnProviderLimit++
				continue
			}
			if !res.DueAt.Before(until) {
				out.WaitingOnStep++
				continue
			}
		}
		if in.sender != nil && unavailable[*in.sender] {
			out.WaitingOnSender++
			continue
		}
		key := DemandGroup{Zone: zone, ESPRule: res.ESPRule, FollowUp: !res.IsNewLead, DueAt: router.now}
		if recipient.Email != "" || recipient.ESPProvider != "" {
			key.Provider = recipient.RecipientESP()
		}
		if in.sender != nil {
			key.Sender = *in.sender
		}
		if res.DueAt != nil && res.DueAt.After(router.now) {
			key.DueAt = *res.DueAt
		}
		out.Demand[key]++
		if _, ok := router.providerRoom[res.ESPRule]; ok {
			capped[res.ESPRule] = append(capped[res.ESPRule], cappedLead{key, later})
			continue
		}
		tally(key, later)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for rule, leads := range capped {
		slices.SortStableFunc(leads, func(a, b cappedLead) int {
			if a.key.FollowUp != b.key.FollowUp {
				if a.key.FollowUp {
					return -1
				}
				return 1
			}
			return a.key.DueAt.Compare(b.key.DueAt)
		})
		room := min(router.providerRoom[rule], len(leads))
		for _, l := range leads[:room] {
			tally(l.key, l.later)
		}
		if rest := len(leads) - room; rest > 0 {
			out.WaitingOnProviderLimit += rest
			noteDue(router.nextBudgetDay())
		}
	}
	return out, nil
}
