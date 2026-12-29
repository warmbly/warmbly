package pubsub

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
)

// Additional Topics for realtime updates
const (
	TopicUserEvents   = "user-events"
	TopicEmailInbox   = "email-inbox"
	TopicBulkOps      = "bulk-operations"
	TopicContactsSync = "contacts-sync"
)

// Additional Event Types
const (
	// Email inbox events
	EventEmailReceived EventType = "EMAIL_RECEIVED"
	EventEmailUpdated  EventType = "EMAIL_UPDATED"
	EventEmailDeleted  EventType = "EMAIL_DELETED"

	// Contact events
	EventContactCreated EventType = "CONTACT_CREATED"
	EventContactUpdated EventType = "CONTACT_UPDATED"
	EventContactDeleted EventType = "CONTACT_DELETED"
	EventContactsReload EventType = "CONTACTS_RELOAD"

	// Campaign events
	EventCampaignCreated   EventType = "CAMPAIGN_CREATED"
	EventCampaignUpdated   EventType = "CAMPAIGN_UPDATED"
	EventCampaignDeleted   EventType = "CAMPAIGN_DELETED"
	EventCampaignStarted   EventType = "CAMPAIGN_STARTED"
	EventCampaignPaused    EventType = "CAMPAIGN_PAUSED"
	EventCampaignCompleted EventType = "CAMPAIGN_COMPLETED"
	// EventCampaignIdle: a continuous campaign ran out of leads and stays
	// active waiting for more (Status stays "active").
	EventCampaignIdle EventType = "CAMPAIGN_IDLE"

	// Email account events
	EventAccountConnected     EventType = "ACCOUNT_CONNECTED"
	EventAccountDisconnected  EventType = "ACCOUNT_DISCONNECTED"
	EventAccountError         EventType = "ACCOUNT_ERROR"
	EventAccountSynced        EventType = "ACCOUNT_SYNCED"
	EventAccountHealthChanged EventType = "ACCOUNT_HEALTH_CHANGED"
	// EventWarmupPlacement: a partner saw one of the org's warmup emails land.
	EventWarmupPlacement EventType = "WARMUP_PLACEMENT"
	// EventWarmupActivity: a mailbox sent or received warmup mail, so its counts moved.
	EventWarmupActivity EventType = "WARMUP_ACTIVITY"
	// EventAccountSyncState: a mailbox's import finished or fair use started
	// or stopped holding it. Status carries the backfill status, Reason the
	// throttle reason (empty when released).
	EventAccountSyncState EventType = "ACCOUNT_SYNC_STATE"
	// EventPlacementTest: an inbox placement test started, got a verdict for
	// a copy, or finished.
	EventPlacementTest EventType = "PLACEMENT_TEST_UPDATED"

	// Bulk operation events
	EventBulkStarted   EventType = "BULK_STARTED"
	EventBulkProgress  EventType = "BULK_PROGRESS"
	EventBulkCompleted EventType = "BULK_COMPLETED"
	EventBulkFailed    EventType = "BULK_FAILED"

	// Tracking events (from Rust tracking service)
	EventEmailOpened        EventType = "EMAIL_OPENED"
	EventEmailClicked       EventType = "EMAIL_CLICKED"
	EventDirectEmailOpened  EventType = "DIRECT_EMAIL_OPENED"
	EventDirectEmailClicked EventType = "DIRECT_EMAIL_CLICKED"

	// A human reply landed for a campaign contact (org-scoped pulse).
	EventEmailReplied EventType = "EMAIL_REPLIED"
	// A bounce or complaint was recorded against a campaign send (org-scoped pulse).
	EventEmailBounced EventType = "EMAIL_BOUNCED"

	// A website page view landed for an identified contact (org-scoped; the
	// dashboard refreshes that contact's timeline).
	EventPageHit EventType = "PAGE_HIT"

	// Task progress events
	EventTaskProgress EventType = "TASK_PROGRESS"

	// Audit trail events (org-scoped). The web client invalidates the
	// ['audit'] query on any event type containing "AUDIT".
	EventAuditCreated EventType = "AUDIT_CREATED"

	// Form events (org-scoped). Submissions arrive with no dashboard actor,
	// so they cannot ride the audit spine; the web client invalidates the
	// ['forms'] queries on any event type containing "FORM".
	EventFormSubmission EventType = "FORM_SUBMISSION_CREATED"

	// Automation events (org-scoped). The web client invalidates the
	// ['automations'] queries on any event type containing "AUTOMATION".
	EventAutomationCreated EventType = "AUTOMATION_CREATED"
	EventAutomationUpdated EventType = "AUTOMATION_UPDATED"
	EventAutomationDeleted EventType = "AUTOMATION_DELETED"
	EventAutomationRun     EventType = "AUTOMATION_RUN"

	// Developer "fire event": a custom, org-scoped event emitted from an
	// automation action or campaign step, delivered over the realtime gateway so
	// API-key subscribers receive it without hosting a public webhook URL.
	EventCustomFired EventType = "CUSTOM_EVENT"

	// AI contact research progress (org-scoped). Fires as each run completes so
	// teammates see a batch advance and the contact's research refreshes live.
	EventAIResearchProgress EventType = "AI_RESEARCH_PROGRESS"
	// EventMailboxImportProgress: a mailbox import moved (rows settled, or it finished).
	EventMailboxImportProgress EventType = "MAILBOX_IMPORT_PROGRESS"
	// EventContactImportProgress: a contact import moved (a chunk settled, or it finished).
	EventContactImportProgress EventType = "CONTACT_IMPORT_PROGRESS"
	// EventCRMSynced: mirrored CRM records changed (a connected CRM pushed or
	// pulled), so the deals, tasks and contact panels refetch.
	EventCRMSynced EventType = "CRM_SYNCED"

	// An AI-drafted unibox reply is ready for human review (org-scoped, gated on
	// access_unibox). The web client invalidates the unibox + drafts queries.
	EventAIDraftReady EventType = "AI_DRAFT_READY"

	// AI credit balance dipped below the org's alert threshold (org-scoped;
	// "BILLING" in the type gates it on manage_billing in the Elixir channel).
	// Fired at most once per day per org by the credit watch.
	EventBillingCreditsLow EventType = "BILLING_CREDITS_LOW"
	// EventBillingCreditsChanged fires after every fresh credit debit so
	// balances render live everywhere ("BILLING" prefix gates it to
	// manage_billing members in the realtime service).
	EventBillingCreditsChanged EventType = "BILLING_CREDITS_CHANGED"

	// In-app notification feed (user-scoped). The web client refreshes the bell
	// feed + may toast on any event type containing "NOTIFICATION".
	EventNotificationCreated EventType = "NOTIFICATION_CREATED"

	// Meetings. The frontend matches any event type containing "MEETING" /
	// "BOOKING" to refresh the Meetings page, contact timeline, and sidebar.
	EventMeetingBooked      EventType = "MEETING_BOOKED"
	EventMeetingRescheduled EventType = "MEETING_RESCHEDULED"
	EventMeetingCanceled    EventType = "MEETING_CANCELED"

	// Org-wide presence privacy policy changed. The realtime OrgChannel handles
	// this internally (re-track / untrack / strip activity) to apply the new
	// policy live; it is not forwarded to web clients.
	EventPresencePolicyUpdated EventType = "PRESENCE_POLICY_UPDATED"

	// A user's sessions were revoked (sign out, password change, ban). The
	// realtime service closes every socket the user holds; not forwarded.
	EventSessionsRevoked EventType = "SESSIONS_REVOKED"

	// Store purchases changed state (org-scoped; the "STORE" family is gated on
	// manage_emails in the realtime OrgChannel). They carry ids and status only.
	EventStoreOrderUpdated   EventType = "STORE_ORDER_UPDATED"
	EventStoreDomainUpdated  EventType = "STORE_DOMAIN_UPDATED"
	EventStoreMailboxUpdated EventType = "STORE_MAILBOX_UPDATED"
	// Social add-on.
	EventSocialAccountUpdated    EventType = "SOCIAL_ACCOUNT_UPDATED"
	EventSocialConnectionUpdated EventType = "SOCIAL_CONNECTION_UPDATED"
	EventSocialMessage           EventType = "SOCIAL_MESSAGE"
	EventSocialLinkUpdated       EventType = "SOCIAL_LINK_UPDATED"
	EventSocialImportUpdated     EventType = "SOCIAL_IMPORT_UPDATED"
	EventSocialActionUpdated     EventType = "SOCIAL_ACTION_UPDATED"
)

// BaseEvent contains common fields for all events
type BaseEvent struct {
	EventType EventType `json:"event_type"`
	UserID    string    `json:"user_id"`
	Timestamp time.Time `json:"timestamp"`
}

// EmailInboxEvent for new/updated emails
type EmailInboxEvent struct {
	BaseEvent
	OrgID          string `json:"org_id,omitempty"`
	EmailAccountID string `json:"email_account_id"`
	MessageID      string `json:"message_id"`
	ThreadID       string `json:"thread_id,omitempty"`
	Subject        string `json:"subject,omitempty"`
	From           string `json:"from,omitempty"`
	Preview        string `json:"preview,omitempty"`
	Folder         string `json:"folder,omitempty"`
}

// ContactEvent for contact changes
type ContactEvent struct {
	BaseEvent
	ContactID string `json:"contact_id"`
	Email     string `json:"email,omitempty"`
	ListID    string `json:"list_id,omitempty"`
}

// BulkOperationEvent for bulk operation signals
type BulkOperationEvent struct {
	BaseEvent
	// OrgID routes the event to every member of the organization.
	OrgID          string  `json:"org_id,omitempty"`
	OperationID    string  `json:"operation_id"`
	OperationType  string  `json:"operation_type"`
	EntityType     string  `json:"entity_type"`
	TotalItems     int     `json:"total_items,omitempty"`
	ProcessedItems int     `json:"processed_items,omitempty"`
	FailedItems    int     `json:"failed_items,omitempty"`
	Progress       float64 `json:"progress,omitempty"`
	ErrorMessage   string  `json:"error_message,omitempty"`
}

// CampaignEvent for campaign changes
type CampaignEvent struct {
	BaseEvent
	OrgID      string                `json:"org_id,omitempty"`
	CampaignID string                `json:"campaign_id"`
	Name       string                `json:"name,omitempty"`
	Status     string                `json:"status,omitempty"`
	Progress   *CampaignProgressData `json:"progress,omitempty"`
}

// CampaignProgressData for campaign progress updates
type CampaignProgressData struct {
	TotalContacts int `json:"total_contacts"`
	EmailsSent    int `json:"emails_sent"`
	EmailsOpened  int `json:"emails_opened"`
	EmailsClicked int `json:"emails_clicked"`
	EmailsReplied int `json:"emails_replied"`
	EmailsBounced int `json:"emails_bounced"`
}

// AccountEvent for email account status changes
type AccountEvent struct {
	BaseEvent
	OrgID          string `json:"org_id,omitempty"`
	EmailAccountID string `json:"email_account_id"`
	Email          string `json:"email"`
	Provider       string `json:"provider,omitempty"`
	Status         string `json:"status,omitempty"`
	ErrorCode      string `json:"error_code,omitempty"`
	ErrorMessage   string `json:"error_message,omitempty"`
	// Warmup health transition fields (EventAccountHealthChanged).
	HealthState   string `json:"health_state,omitempty"`
	PreviousState string `json:"previous_state,omitempty"`
	Reason        string `json:"reason,omitempty"`
}

// WarmupStatsEvent for warmup statistics updates
type WarmupStatsEvent struct {
	BaseEvent
	EmailAccountID string `json:"email_account_id"`
	Date           string `json:"date"`
	EmailsSent     int    `json:"emails_sent"`
	EmailsReplied  int    `json:"emails_replied"`
	TargetVolume   int    `json:"target_volume"`
}

// TrackingEventPayload for email open/click tracking events
type TrackingEventPayload struct {
	BaseEvent
	OrgID          string `json:"org_id,omitempty"`
	CampaignID     string `json:"campaign_id,omitempty"`
	EmailAccountID string `json:"email_account_id,omitempty"`
	ContactID      string `json:"contact_id,omitempty"`
	ContactEmail   string `json:"contact_email,omitempty"`
	SequenceID     string `json:"step_id,omitempty"`
	OriginalURL    string `json:"original_url,omitempty"` // For click events
	LinkLabel      string `json:"link_label,omitempty"`   // Anchor text of the clicked link
	// Machine marks an automated open or click (Apple MPP prefetch, UA-less
	// fetcher, a security gateway walking the links) so live views can badge
	// it instead of presenting it as a person's.
	Machine bool `json:"machine,omitempty"`
	// OccurredAt is when the tracking service saw the open or click; the
	// base timestamp is when this event was published.
	OccurredAt time.Time `json:"occurred_at,omitempty"`
	// Where and on what, from the engagement logs, for live feeds.
	Client       string `json:"client,omitempty"`
	ClientType   string `json:"client_type,omitempty"`
	DeviceHidden bool   `json:"device_hidden,omitempty"`
	DeviceType   string `json:"device_type,omitempty"`
	OS           string `json:"os,omitempty"`
	Browser      string `json:"browser,omitempty"`
	CountryCode  string `json:"country_code,omitempty"`
	City         string `json:"city,omitempty"`
}

// PageHitEvent is a website page view tied to a contact.
type PageHitEvent struct {
	BaseEvent
	OrgID     string `json:"org_id"`
	ContactID string `json:"contact_id"`
	URL       string `json:"url"`
	Title     string `json:"title,omitempty"`
}

// PublishPageHit tells the org that a contact viewed a page. No user id: the
// event belongs to the workspace, not to any member.
func (p *StreamingPublisher) PublishPageHit(ctx context.Context, event *PageHitEvent) {
	if p.client == nil {
		return
	}
	event.EventType = EventPageHit
	event.Timestamp = time.Now()
	attrs := map[string]string{
		"org_id":     event.OrgID,
		"contact_id": event.ContactID,
		"event_type": string(event.EventType),
	}
	_ = p.publish(ctx, TopicCampaignUpdate, event, attrs)
}

// TaskProgressEvent for detailed campaign task progress
type TaskProgressEvent struct {
	BaseEvent
	OrgID         string `json:"org_id,omitempty"`
	CampaignID    string `json:"campaign_id"`
	TaskID        string `json:"task_id"`
	Status        string `json:"status"` // scheduled, active, completed, failed, deferred (held back before it left; nothing sent)
	ContactID     string `json:"contact_id"`
	ContactEmail  string `json:"contact_email"`
	ContactName   string `json:"contact_name"`
	SequenceID    string `json:"step_id"`
	SequenceName  string `json:"step_name"`
	SequenceIndex int    `json:"step_index"`
	Progress      int    `json:"progress"` // Percentage 0-100
	TotalContacts int    `json:"total_contacts"`
	// TotalEmails is contacts x steps, the unit ProcessedCount and Progress
	// are in: one sent step, not one finished contact.
	TotalEmails    int `json:"total_emails"`
	ProcessedCount int `json:"processed_count"`
}

// MeetingEvent for booked / rescheduled / canceled meetings from Calendly /
// Cal.com. Carries just enough for the dashboard to refresh the right surfaces.
type MeetingEvent struct {
	BaseEvent
	BookingID    string `json:"booking_id"`
	ContactID    string `json:"contact_id,omitempty"`
	InviteeEmail string `json:"invitee_email,omitempty"`
	EventName    string `json:"event_name,omitempty"`
	ScheduledFor string `json:"scheduled_for,omitempty"`
	Source       string `json:"source,omitempty"` // calendly / cal_com
	State        string `json:"state,omitempty"`  // booked / rescheduled / canceled
}

// PublishMeeting notifies the lead owner that a meeting was booked, rescheduled,
// or canceled so the Meetings page, contact timeline, and sidebar update live.
func (p *StreamingPublisher) PublishMeeting(ctx context.Context, userID string, eventType EventType, event *MeetingEvent) {
	if p == nil || p.client == nil || userID == "" {
		return
	}
	event.BaseEvent = BaseEvent{
		EventType: eventType,
		UserID:    userID,
		Timestamp: time.Now(),
	}
	attrs := map[string]string{
		"user_id":    userID,
		"event_type": string(eventType),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// New publish methods

// PublishEmailReceived notifies user of new email
func (p *StreamingPublisher) PublishEmailReceived(ctx context.Context, event *EmailInboxEvent) {
	if p.client == nil {
		return
	}

	event.EventType = EventEmailReceived
	event.Timestamp = time.Now()

	attrs := map[string]string{
		"user_id":    event.UserID,
		"email_id":   event.EmailAccountID,
		"event_type": string(EventEmailReceived),
	}

	if err := p.publish(ctx, TopicEmailInbox, event, attrs); err != nil {
		// Log error but don't fail
	}
}

// PublishEmailUpdated notifies user that an inbox row changed.
func (p *StreamingPublisher) PublishEmailUpdated(ctx context.Context, event *EmailInboxEvent) {
	_ = p.publishEmailUpdated(ctx, event)
}

// Queued updates stay pending until the event bus accepts the refresh.
func (p *StreamingPublisher) PublishThreadUpdate(ctx context.Context, thread models.UniboxThreadRef) error {
	return p.publishEmailUpdated(ctx, &EmailInboxEvent{
		OrgID: thread.OrganizationID.String(), EmailAccountID: thread.EmailAccountID.String(), ThreadID: thread.ThreadID,
	})
}

func (p *StreamingPublisher) publishEmailUpdated(ctx context.Context, event *EmailInboxEvent) error {
	if p == nil || p.client == nil {
		return errors.New("email update publisher is unavailable")
	}

	event.EventType = EventEmailUpdated
	event.Timestamp = time.Now()

	attrs := map[string]string{
		"user_id":    event.UserID,
		"email_id":   event.EmailAccountID,
		"event_type": string(EventEmailUpdated),
	}

	return p.publish(ctx, TopicEmailInbox, event, attrs)
}

// PublishEmailDeleted notifies user that an inbox row was removed.
func (p *StreamingPublisher) PublishEmailDeleted(ctx context.Context, event *EmailInboxEvent) {
	if p.client == nil {
		return
	}

	event.EventType = EventEmailDeleted
	event.Timestamp = time.Now()

	attrs := map[string]string{
		"user_id":    event.UserID,
		"email_id":   event.EmailAccountID,
		"event_type": string(EventEmailDeleted),
	}

	if err := p.publish(ctx, TopicEmailInbox, event, attrs); err != nil {
		// Log error but don't fail
	}
}

// PublishContactsReload signals frontend to reload contacts
func (p *StreamingPublisher) PublishContactsReload(ctx context.Context, userID, operationID string, orgID uuid.UUID) {
	if p.client == nil {
		return
	}

	event := &BulkOperationEvent{
		BaseEvent: BaseEvent{
			EventType: EventContactsReload,
			UserID:    userID,
			Timestamp: time.Now(),
		},
		OperationID: operationID,
		EntityType:  "contacts",
		OrgID:       orgID.String(),
	}

	attrs := map[string]string{
		"user_id":    userID,
		"event_type": string(EventContactsReload),
	}

	if err := p.publish(ctx, TopicBulkOps, event, attrs); err != nil {
		// Log error but don't fail
	}
}

// PublishOrgContactsReload tells every member of an organization to reload
// its contact lists, for a change no single member made.
func (p *StreamingPublisher) PublishOrgContactsReload(ctx context.Context, orgID, operationID string) {
	if p.client == nil {
		return
	}
	event := &BulkOperationEvent{
		BaseEvent: BaseEvent{
			EventType: EventContactsReload,
			Timestamp: time.Now(),
		},
		OrgID:       orgID,
		OperationID: operationID,
		EntityType:  "contacts",
	}
	attrs := map[string]string{
		"org_id":     orgID,
		"event_type": string(EventContactsReload),
	}
	_ = p.publish(ctx, TopicBulkOps, event, attrs)
}

// PublishBulkProgress sends bulk operation progress update
func (p *StreamingPublisher) PublishBulkProgress(ctx context.Context, event *BulkOperationEvent) error {
	if p.client == nil {
		return nil
	}

	event.Timestamp = time.Now()

	attrs := map[string]string{
		"user_id":      event.UserID,
		"operation_id": event.OperationID,
		"event_type":   string(event.EventType),
	}

	return p.publish(ctx, TopicBulkOps, event, attrs)
}

// PublishCampaignEvent sends campaign event
func (p *StreamingPublisher) PublishCampaignEvent(ctx context.Context, event *CampaignEvent) {
	if p.client == nil {
		return
	}

	event.Timestamp = time.Now()

	attrs := map[string]string{
		"user_id":     event.UserID,
		"campaign_id": event.CampaignID,
		"event_type":  string(event.EventType),
	}
	if err := p.publish(ctx, TopicCampaignUpdate, event, attrs); err != nil {
		// Log error but don't fail
	}
}

// PublishAccountEvent sends email account event
func (p *StreamingPublisher) PublishAccountEvent(ctx context.Context, event *AccountEvent) {
	if p.client == nil {
		return
	}

	event.Timestamp = time.Now()

	attrs := map[string]string{
		"user_id":    event.UserID,
		"account_id": event.EmailAccountID,
		"event_type": string(event.EventType),
	}

	topicID := TopicUserEvents
	if event.EventType == EventAccountError {
		topicID = TopicEmailError
	}

	if err := p.publish(ctx, topicID, event, attrs); err != nil {
		// Log error but don't fail
	}
}

// PublishAccountHealth pushes a mailbox warmup-health transition to the
// owning user's realtime stream. The dashboard treats it as an ACCOUNT event
// and refreshes account status live; the explicit state fields let consumers
// react without a refetch.
func (p *StreamingPublisher) PublishAccountHealth(ctx context.Context, orgID, userID, accountID, email, prevState, newState, reason string) {
	if p == nil || p.client == nil {
		return
	}
	p.PublishAccountEvent(ctx, &AccountEvent{
		BaseEvent: BaseEvent{
			EventType: EventAccountHealthChanged,
			UserID:    userID,
		},
		OrgID:          orgID,
		EmailAccountID: accountID,
		Email:          email,
		Status:         newState,
		HealthState:    newState,
		PreviousState:  prevState,
		Reason:         reason,
	})
}

// PublishAccountSynced tells the mailbox's organization its settings changed outside a request, so open views refetch.
func (p *StreamingPublisher) PublishAccountSynced(ctx context.Context, orgID, userID, accountID, email, provider, status string) {
	if p == nil || p.client == nil {
		return
	}
	p.PublishAccountEvent(ctx, &AccountEvent{
		BaseEvent:      BaseEvent{EventType: EventAccountSynced, UserID: userID},
		OrgID:          orgID,
		EmailAccountID: accountID,
		Email:          email,
		Provider:       provider,
		Status:         status,
	})
}

// PublishWarmupPlacement tells the sending mailbox's organization that one of
// its warmup emails was seen landing, so placement views refresh live.
func (p *StreamingPublisher) PublishWarmupPlacement(ctx context.Context, orgID, userID, accountID, email, landed string) {
	if p == nil || p.client == nil || orgID == "" {
		return
	}
	p.publishWarmupEvent(ctx, &AccountEvent{
		BaseEvent:      BaseEvent{EventType: EventWarmupPlacement, UserID: userID},
		OrgID:          orgID,
		EmailAccountID: accountID,
		Email:          email,
		Status:         landed,
	})
}

// PublishWarmupActivity tells a mailbox's organization its warmup counts moved, so its open views refresh live.
func (p *StreamingPublisher) PublishWarmupActivity(ctx context.Context, orgID, userID, accountID, email string) {
	if p == nil || p.client == nil || orgID == "" {
		return
	}
	p.publishWarmupEvent(ctx, &AccountEvent{
		BaseEvent:      BaseEvent{EventType: EventWarmupActivity, UserID: userID},
		OrgID:          orgID,
		EmailAccountID: accountID,
		Email:          email,
	})
}

// publishWarmupEvent sends a mailbox's warmup event to its whole organization;
// the user-events topic would narrow it to the mailbox's owner.
func (p *StreamingPublisher) publishWarmupEvent(ctx context.Context, event *AccountEvent) {
	event.Timestamp = time.Now()
	attrs := map[string]string{
		"user_id":    event.UserID,
		"org_id":     event.OrgID,
		"account_id": event.EmailAccountID,
		"event_type": string(event.EventType),
	}
	_ = p.publish(ctx, TopicWarmupUpdate, event, attrs)
}

// AuditEvent signals that a new audit-trail entry was recorded. It is
// org-scoped: org_id is set in both the body and the Pub/Sub attributes so the
// realtime fanout delivers it to the org channel (owners/admins watching the
// activity log), not just the acting user.
type AuditEvent struct {
	BaseEvent
	OrgID      string `json:"org_id"`
	Action     string `json:"action"`
	EntityType string `json:"entity_type"`
	EntityID   string `json:"entity_id,omitempty"`
}

// PublishAuditCreated emits an org-scoped audit.created signal. It carries no
// sensitive detail (no IP, user-agent, changes or metadata) — only enough for
// the dashboard to know it should refetch the audit list.
func (p *StreamingPublisher) PublishAuditCreated(ctx context.Context, orgID, actorID uuid.UUID, action, entityType string, entityID *uuid.UUID) {
	if p == nil || p.client == nil {
		return
	}

	event := &AuditEvent{
		BaseEvent: BaseEvent{
			EventType: EventAuditCreated,
			UserID:    actorID.String(),
			Timestamp: time.Now(),
		},
		OrgID:      orgID.String(),
		Action:     action,
		EntityType: entityType,
	}
	if entityID != nil {
		event.EntityID = entityID.String()
	}

	attrs := map[string]string{
		"user_id":    actorID.String(),
		"org_id":     orgID.String(),
		"event_type": string(EventAuditCreated),
	}

	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// FormSubmissionEvent is the org-scoped payload for FORM_SUBMISSION_CREATED.
// Ids only: the submission body stays behind the list endpoint's permission.
type FormSubmissionEvent struct {
	BaseEvent
	OrgID        string `json:"org_id"`
	FormID       string `json:"form_id"`
	SubmissionID string `json:"submission_id,omitempty"`
	ContactID    string `json:"contact_id,omitempty"`
}

// PublishFormSubmission emits an org-scoped form submission signal. There is
// no actor: public visitors submit, so UserID stays empty.
func (p *StreamingPublisher) PublishFormSubmission(ctx context.Context, orgID, formID uuid.UUID, submissionID, contactID string) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &FormSubmissionEvent{
		BaseEvent: BaseEvent{
			EventType: EventFormSubmission,
			Timestamp: time.Now(),
		},
		OrgID:        orgID.String(),
		FormID:       formID.String(),
		SubmissionID: submissionID,
		ContactID:    contactID,
	}
	attrs := map[string]string{
		"org_id":     orgID.String(),
		"event_type": string(EventFormSubmission),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// PlacementTestEvent is the org-scoped placement test signal. Ids and status
// only: where the copies landed stays behind the read endpoint's permission.
type PlacementTestEvent struct {
	BaseEvent
	OrgID      string `json:"org_id"`
	TestID     string `json:"test_id,omitempty"`
	BatchID    string `json:"batch_id,omitempty"`
	CampaignID string `json:"campaign_id,omitempty"`
	Status     string `json:"status"`
}

// PublishPlacementTest emits an org-scoped placement test signal.
func (p *StreamingPublisher) PublishPlacementTest(ctx context.Context, orgID, testID uuid.UUID, campaignID *uuid.UUID, status string) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &PlacementTestEvent{
		BaseEvent: BaseEvent{EventType: EventPlacementTest, Timestamp: time.Now()},
		OrgID:     orgID.String(),
		TestID:    testID.String(),
		Status:    status,
	}
	if campaignID != nil {
		event.CampaignID = campaignID.String()
	}
	attrs := map[string]string{
		"org_id":     orgID.String(),
		"event_type": string(EventPlacementTest),
	}
	_ = p.publish(ctx, TopicUserEvents, event, attrs)
}

// PublishPlacementBatch emits the placement signal for a batch that moved
// without one of its tests moving (a sender skipped, the batch finished).
func (p *StreamingPublisher) PublishPlacementBatch(ctx context.Context, orgID, batchID uuid.UUID, status string) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &PlacementTestEvent{
		BaseEvent: BaseEvent{EventType: EventPlacementTest, Timestamp: time.Now()},
		OrgID:     orgID.String(),
		BatchID:   batchID.String(),
		Status:    status,
	}
	attrs := map[string]string{
		"org_id":     orgID.String(),
		"event_type": string(EventPlacementTest),
	}
	_ = p.publish(ctx, TopicUserEvents, event, attrs)
}

// AutomationEvent is an org-scoped automation lifecycle/run signal. The web
// client invalidates the ['automations'] queries on any "AUTOMATION" event.
type AutomationEvent struct {
	BaseEvent
	OrgID          string `json:"org_id"`
	AutomationID   string `json:"automation_id,omitempty"`
	AutomationName string `json:"automation_name,omitempty"`
	Status         string `json:"status,omitempty"`
}

// PublishAutomationEvent emits an org-scoped automation event. actorID may be
// uuid.Nil for system-triggered runs (the event reaches org:<id> subscribers).
// AIResearchEvent is the org-scoped payload for AI_RESEARCH_PROGRESS. OrgID is
// set on the struct (not BaseEvent) so the Elixir subscriber routes it to the
// org channel.
type AIResearchEvent struct {
	BaseEvent
	OrgID     string `json:"org_id"`
	ContactID string `json:"contact_id,omitempty"`
	RunID     string `json:"run_id,omitempty"`
	Status    string `json:"status,omitempty"`
}

// MailboxImportEvent is the org-scoped payload for MAILBOX_IMPORT_PROGRESS.
type MailboxImportEvent struct {
	BaseEvent
	OrgID    string `json:"org_id"`
	ImportID string `json:"import_id"`
	Status   string `json:"status"`
}

// PublishMailboxImportProgress tells the workspace an import moved, so every
// teammate watching it refetches.
func (p *StreamingPublisher) PublishMailboxImportProgress(ctx context.Context, orgID, importID uuid.UUID, status string) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &MailboxImportEvent{
		BaseEvent: BaseEvent{EventType: EventMailboxImportProgress, Timestamp: time.Now()},
		OrgID:     orgID.String(),
		ImportID:  importID.String(),
		Status:    status,
	}
	attrs := map[string]string{"org_id": orgID.String(), "event_type": string(EventMailboxImportProgress)}
	_ = p.publish(ctx, TopicUserEvents, event, attrs)
}

// ContactImportEvent is the org-scoped payload for CONTACT_IMPORT_PROGRESS.
type ContactImportEvent struct {
	BaseEvent
	OrgID    string `json:"org_id"`
	ImportID string `json:"import_id"`
	Status   string `json:"status"`
}

// PublishContactImportProgress tells the workspace a contact import moved, so
// every teammate watching it refetches.
func (p *StreamingPublisher) PublishContactImportProgress(ctx context.Context, orgID, importID uuid.UUID, status string) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &ContactImportEvent{
		BaseEvent: BaseEvent{EventType: EventContactImportProgress, Timestamp: time.Now()},
		OrgID:     orgID.String(),
		ImportID:  importID.String(),
		Status:    status,
	}
	attrs := map[string]string{"org_id": orgID.String(), "event_type": string(EventContactImportProgress)}
	_ = p.publish(ctx, TopicUserEvents, event, attrs)
}

// CRMSyncedEvent names what changed; ids only, the records stay behind their
// list endpoints.
type CRMSyncedEvent struct {
	BaseEvent
	OrgID     string   `json:"org_id"`
	Objects   []string `json:"objects"`
	ContactID string   `json:"contact_id,omitempty"`
}

// PublishCRMSynced tells the workspace its mirrored CRM data moved.
func (p *StreamingPublisher) PublishCRMSynced(ctx context.Context, orgID uuid.UUID, objects []string, contactID string) {
	if p == nil || p.client == nil || orgID == uuid.Nil || len(objects) == 0 {
		return
	}
	event := &CRMSyncedEvent{
		BaseEvent: BaseEvent{EventType: EventCRMSynced, Timestamp: time.Now()},
		OrgID:     orgID.String(),
		Objects:   objects,
		ContactID: contactID,
	}
	attrs := map[string]string{"org_id": orgID.String(), "event_type": string(EventCRMSynced)}
	_ = p.publish(ctx, TopicUserEvents, event, attrs)
}

// PublishAIResearchProgress emits AI_RESEARCH_PROGRESS for one completed run.
func (p *StreamingPublisher) PublishAIResearchProgress(ctx context.Context, orgID, actorID uuid.UUID, contactID, runID, status string) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &AIResearchEvent{
		BaseEvent: BaseEvent{
			EventType: EventAIResearchProgress,
			UserID:    actorID.String(),
			Timestamp: time.Now(),
		},
		OrgID:     orgID.String(),
		ContactID: contactID,
		RunID:     runID,
		Status:    status,
	}
	attrs := map[string]string{
		"user_id":    actorID.String(),
		"org_id":     orgID.String(),
		"event_type": string(EventAIResearchProgress),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// AIDraftReadyEvent is the org-scoped payload for AI_DRAFT_READY. OrgID is set on
// the struct (not BaseEvent) so the Elixir subscriber routes it to the org
// channel, where OrgChannel.can_see_event? gates it on access_unibox.
type AIDraftReadyEvent struct {
	BaseEvent
	OrgID    string `json:"org_id"`
	ThreadID string `json:"thread_id,omitempty"`
	DraftID  string `json:"draft_id,omitempty"`
	EmailID  string `json:"email_id,omitempty"`
}

// PublishAIDraftReady emits AI_DRAFT_READY when the inbox agent persists a reply
// draft awaiting human review. actorID is uuid.Nil (system-drafted).
func (p *StreamingPublisher) PublishAIDraftReady(ctx context.Context, orgID, actorID uuid.UUID, threadID, draftID, emailID string) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &AIDraftReadyEvent{
		BaseEvent: BaseEvent{
			EventType: EventAIDraftReady,
			UserID:    actorID.String(),
			Timestamp: time.Now(),
		},
		OrgID:    orgID.String(),
		ThreadID: threadID,
		DraftID:  draftID,
		EmailID:  emailID,
	}
	attrs := map[string]string{
		"user_id":    actorID.String(),
		"org_id":     orgID.String(),
		"event_type": string(EventAIDraftReady),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// CreditsLowEvent is the org-scoped payload for BILLING_CREDITS_LOW: the
// balance that tripped the alert and the org's configured threshold.
type CreditsLowEvent struct {
	BaseEvent
	OrgID        string  `json:"org_id"`
	Balance      int     `json:"balance"`
	Threshold    int     `json:"threshold"`
	BalanceUSD   float64 `json:"balance_usd"`
	ThresholdUSD float64 `json:"threshold_usd"`
	// Out is true when the balance ran out rather than ran low.
	Out bool `json:"out"`
}

// PublishCreditsLow emits BILLING_CREDITS_LOW when an org's spendable balance
// crosses under its alert threshold. Best-effort, system-fired (no actor).
func (p *StreamingPublisher) PublishCreditsLow(ctx context.Context, orgID uuid.UUID, balance, threshold models.Micro, out bool) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &CreditsLowEvent{
		BaseEvent: BaseEvent{
			EventType: EventBillingCreditsLow,
			UserID:    uuid.Nil.String(),
			Timestamp: time.Now(),
		},
		OrgID:        orgID.String(),
		Balance:      models.CreditsFromMicro(balance),
		Threshold:    models.CreditsFromMicro(threshold),
		BalanceUSD:   balance.USD(),
		ThresholdUSD: threshold.USD(),
		Out:          out,
	}
	attrs := map[string]string{
		"user_id":    uuid.Nil.String(),
		"org_id":     orgID.String(),
		"event_type": string(EventBillingCreditsLow),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// CreditsChangedEvent is the org-scoped payload for BILLING_CREDITS_CHANGED:
// the spendable balance after a debit, so credit meters update live.
type CreditsChangedEvent struct {
	BaseEvent
	OrgID      string  `json:"org_id"`
	Balance    int     `json:"balance"`
	BalanceUSD float64 `json:"balance_usd"`
}

// PublishCreditsChanged emits BILLING_CREDITS_CHANGED after a fresh credit
// debit. Best-effort, system-fired (no actor).
func (p *StreamingPublisher) PublishCreditsChanged(ctx context.Context, orgID uuid.UUID, balance models.Micro) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &CreditsChangedEvent{
		BaseEvent: BaseEvent{
			EventType: EventBillingCreditsChanged,
			UserID:    uuid.Nil.String(),
			Timestamp: time.Now(),
		},
		OrgID:      orgID.String(),
		Balance:    models.CreditsFromMicro(balance),
		BalanceUSD: balance.USD(),
	}
	attrs := map[string]string{
		"user_id":    uuid.Nil.String(),
		"org_id":     orgID.String(),
		"event_type": string(EventBillingCreditsChanged),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

func (p *StreamingPublisher) PublishAutomationEvent(ctx context.Context, orgID, actorID uuid.UUID, eventType EventType, automationID, name string) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &AutomationEvent{
		BaseEvent: BaseEvent{
			EventType: eventType,
			UserID:    actorID.String(),
			Timestamp: time.Now(),
		},
		OrgID:          orgID.String(),
		AutomationID:   automationID,
		AutomationName: name,
	}
	attrs := map[string]string{
		"user_id":    actorID.String(),
		"org_id":     orgID.String(),
		"event_type": string(eventType),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// CustomEvent is a developer-defined "fire event" signal. Name is the
// caller-chosen event name (what subscribers match on) and Payload is the
// fully-customizable key/value data. Source/SourceID record where it was fired
// from (an automation or a campaign step). Routed to org:<id> like any
// org-scoped event; the gateway delivers it to API-key websocket subscribers.
type CustomEvent struct {
	BaseEvent
	OrgID    string            `json:"org_id"`
	Name     string            `json:"name"`
	Payload  map[string]string `json:"payload,omitempty"`
	Source   string            `json:"source,omitempty"`
	SourceID string            `json:"source_id,omitempty"`
}

// PublishCustomEvent emits an org-scoped developer "fire event". actorID may be
// uuid.Nil for system-fired events. Best-effort: a publish hiccup never blocks
// the automation/campaign that fired it.
func (p *StreamingPublisher) PublishCustomEvent(ctx context.Context, orgID, actorID uuid.UUID, name string, payload map[string]string, source, sourceID string) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &CustomEvent{
		BaseEvent: BaseEvent{
			EventType: EventCustomFired,
			UserID:    actorID.String(),
			Timestamp: time.Now(),
		},
		OrgID:    orgID.String(),
		Name:     name,
		Payload:  payload,
		Source:   source,
		SourceID: sourceID,
	}
	attrs := map[string]string{
		"user_id":    actorID.String(),
		"org_id":     orgID.String(),
		"event_type": string(EventCustomFired),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// PresencePolicyEvent tells the realtime service to re-gate team presence for an
// org live, so a privacy toggle applies without waiting for members to reconnect.
// Handled inside the OrgChannel (not pushed to web clients).
type PresencePolicyEvent struct {
	BaseEvent
	OrgID                string `json:"org_id"`
	PresenceShowOnline   bool   `json:"presence_show_online"`
	PresenceShowActivity bool   `json:"presence_show_activity"`
}

// PublishPresencePolicy emits an org-scoped presence policy change so connected
// OrgChannels re-evaluate tracking immediately.
func (p *StreamingPublisher) PublishPresencePolicy(ctx context.Context, orgID uuid.UUID, showOnline, showActivity bool) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	event := &PresencePolicyEvent{
		BaseEvent: BaseEvent{
			EventType: EventPresencePolicyUpdated,
			Timestamp: time.Now(),
		},
		OrgID:                orgID.String(),
		PresenceShowOnline:   showOnline,
		PresenceShowActivity: showActivity,
	}
	attrs := map[string]string{
		"org_id":     orgID.String(),
		"event_type": string(EventPresencePolicyUpdated),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// PublishSessionsRevoked tells the realtime service to drop the user's sockets.
func (p *StreamingPublisher) PublishSessionsRevoked(ctx context.Context, userID uuid.UUID) {
	if p == nil || p.client == nil {
		return
	}
	event := &BaseEvent{
		EventType: EventSessionsRevoked,
		UserID:    userID.String(),
		Timestamp: time.Now(),
	}
	attrs := map[string]string{
		"user_id":    userID.String(),
		"event_type": string(EventSessionsRevoked),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: the sessions are already revoked, and every reconnect needs a live one.
	}
}

// PublishToUser publishes a generic event to a user
func (p *StreamingPublisher) PublishToUser(ctx context.Context, userID string, event interface{}, orgIDs ...uuid.UUID) error {
	if p.client == nil {
		return nil
	}

	attrs := map[string]string{
		"user_id": userID,
	}
	if len(orgIDs) > 0 {
		attrs["organization_id"] = orgIDs[0].String()
	}

	return p.publish(ctx, TopicUserEvents, event, attrs)
}

// NotificationEvent is the user-scoped realtime signal for a new in-app
// notification (the bell). Best-effort; the feed table is the source of truth.
type NotificationEvent struct {
	BaseEvent
	OrgID          string `json:"org_id,omitempty"`
	NotificationID string `json:"notification_id"`
	Category       string `json:"category"`
	Title          string `json:"title"`
	Link           string `json:"link,omitempty"`
}

// PublishNotificationCreated pushes a new-notification event to a single user.
func (p *StreamingPublisher) PublishNotificationCreated(ctx context.Context, userID, notifID, category, title, link string, orgID ...*uuid.UUID) {
	if p == nil || p.client == nil || userID == "" {
		return
	}
	event := &NotificationEvent{
		BaseEvent: BaseEvent{
			EventType: EventNotificationCreated,
			UserID:    userID,
			Timestamp: time.Now(),
		},
		NotificationID: notifID,
		Category:       category,
		Title:          title,
		Link:           link,
	}
	if len(orgID) > 0 && orgID[0] != nil {
		event.OrgID = orgID[0].String()
	}
	attrs := map[string]string{
		"user_id":    userID,
		"event_type": string(EventNotificationCreated),
	}
	if err := p.publish(ctx, TopicUserEvents, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// PublishTrackingEvent publishes an email open/click tracking event
func (p *StreamingPublisher) PublishTrackingEvent(ctx context.Context, event *TrackingEventPayload) {
	if p.client == nil {
		return
	}

	event.Timestamp = time.Now()

	attrs := map[string]string{
		"user_id":     event.UserID,
		"campaign_id": event.CampaignID,
		"event_type":  string(event.EventType),
	}
	if event.OrgID != "" {
		attrs["org_id"] = event.OrgID
	}

	if err := p.publish(ctx, TopicCampaignUpdate, event, attrs); err != nil {
		// Log error but don't fail
	}
}

// PublishTaskProgress publishes a detailed task progress event
func (p *StreamingPublisher) PublishTaskProgress(ctx context.Context, event *TaskProgressEvent) {
	if p.client == nil {
		return
	}

	event.EventType = EventTaskProgress
	event.Timestamp = time.Now()

	attrs := map[string]string{
		"user_id":     event.UserID,
		"campaign_id": event.CampaignID,
		"task_id":     event.TaskID,
		"event_type":  string(EventTaskProgress),
	}

	if err := p.publish(ctx, TopicCampaignUpdate, event, attrs); err != nil {
		// Log error but don't fail
	}
}

// PublishEmailReplied emits an org-scoped EMAIL_REPLIED pulse when a human
// reply lands for a campaign contact. Primitive-typed so app packages can wire
// it through a narrow local interface.
func (p *StreamingPublisher) PublishEmailReplied(ctx context.Context, orgID, userID, campaignID, contactID, contactEmail, sequenceID string) {
	if p == nil || p.client == nil {
		return
	}
	p.PublishTrackingEvent(ctx, &TrackingEventPayload{
		BaseEvent: BaseEvent{
			EventType: EventEmailReplied,
			UserID:    userID,
		},
		OrgID:        orgID,
		CampaignID:   campaignID,
		ContactID:    contactID,
		ContactEmail: contactEmail,
		SequenceID:   sequenceID,
	})
}

// PublishEmailBounced emits an org-scoped EMAIL_BOUNCED pulse when a bounce or
// complaint is recorded against a campaign send after it went out.
func (p *StreamingPublisher) PublishEmailBounced(ctx context.Context, orgID, userID, campaignID, contactID, contactEmail, sequenceID string) {
	if p == nil || p.client == nil {
		return
	}
	p.PublishTrackingEvent(ctx, &TrackingEventPayload{
		BaseEvent:    BaseEvent{EventType: EventEmailBounced, UserID: userID},
		OrgID:        orgID,
		CampaignID:   campaignID,
		ContactID:    contactID,
		ContactEmail: contactEmail,
		SequenceID:   sequenceID,
	})
}

// PublishCampaignPaused emits an org-scoped CAMPAIGN_PAUSED pulse for a pause
// nobody clicked, such as the deliverability breaker.
func (p *StreamingPublisher) PublishCampaignPaused(ctx context.Context, orgID, userID, campaignID, name string) {
	if p == nil || p.client == nil {
		return
	}
	p.PublishCampaignEvent(ctx, &CampaignEvent{
		BaseEvent:  BaseEvent{EventType: EventCampaignPaused, UserID: userID},
		OrgID:      orgID,
		CampaignID: campaignID,
		Name:       name,
		Status:     "paused",
	})
}

// PublishEmailSent emits an org-scoped EMAIL_SENT pulse when a campaign email
// goes out, carrying the same rich payload as task progress so the dashboard
// can show which contact/step just fired without a refetch.
func (p *StreamingPublisher) PublishEmailSent(ctx context.Context, event *TaskProgressEvent) {
	if p == nil || p.client == nil {
		return
	}

	event.EventType = EventEmailSent
	event.Timestamp = time.Now()

	attrs := map[string]string{
		"user_id":     event.UserID,
		"campaign_id": event.CampaignID,
		"event_type":  string(EventEmailSent),
	}

	if err := p.publish(ctx, TopicCampaignUpdate, event, attrs); err != nil {
		// Best-effort: realtime is a nicety, not a requirement.
	}
}

// Subscription info for clients
type RealtimeSubscriptionInfo struct {
	WebsocketURL string   `json:"websocket_url"`
	Topics       []string `json:"topics"`
}

// GetSubscriptionInfo returns the subscription info for a user
func GetSubscriptionInfo(userID uuid.UUID, wsHost string) *RealtimeSubscriptionInfo {
	return &RealtimeSubscriptionInfo{
		WebsocketURL: wsHost + "/socket",
		Topics: []string{
			"user:" + userID.String(),
			"campaign:*",
			"account:*",
		},
	}
}

// StoreEvent says a purchased order, domain or mailbox changed. It carries ids
// and status only; the dashboard refetches what it shows.
type StoreEvent struct {
	BaseEvent
	OrgID          string `json:"org_id"`
	ID             string `json:"id"`
	Status         string `json:"status"`
	OrderID        string `json:"order_id,omitempty"`
	DomainID       string `json:"domain_id,omitempty"`
	EmailAccountID string `json:"email_account_id,omitempty"`
	ConnectState   string `json:"connect_state,omitempty"`
}

// PublishStoreEvent emits one STORE_* event to the workspace. Best-effort.
func (p *StreamingPublisher) PublishStoreEvent(ctx context.Context, orgID uuid.UUID, ev StoreEvent) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	ev.BaseEvent.UserID = uuid.Nil.String()
	ev.BaseEvent.Timestamp = time.Now()
	ev.OrgID = orgID.String()
	attrs := map[string]string{
		"user_id":    uuid.Nil.String(),
		"org_id":     orgID.String(),
		"event_type": string(ev.EventType),
	}
	_ = p.publish(ctx, TopicUserEvents, &ev, attrs)
}

// SocialEvent says a social account, connect session, link, conversation or
// step changed. Ids and status only; the dashboard refetches what it shows.
type SocialEvent struct {
	BaseEvent
	OrgID          string `json:"org_id"`
	Channel        string `json:"channel,omitempty"`
	AccountID      string `json:"account_id,omitempty"`
	SessionID      string `json:"session_id,omitempty"`
	ConversationID string `json:"conversation_id,omitempty"`
	Status         string `json:"status,omitempty"`
	Direction      string `json:"direction,omitempty"`
	ImportID       string `json:"import_id,omitempty"`
	CampaignID     string `json:"campaign_id,omitempty"`
	ContactID      string `json:"contact_id,omitempty"`
	ActionType     string `json:"action_type,omitempty"`
}

// PublishSocialEvent emits one SOCIAL_* event to the workspace. Best-effort.
func (p *StreamingPublisher) PublishSocialEvent(ctx context.Context, orgID uuid.UUID, ev SocialEvent) {
	if p == nil || p.client == nil || orgID == uuid.Nil {
		return
	}
	ev.BaseEvent.UserID = uuid.Nil.String()
	ev.BaseEvent.Timestamp = time.Now()
	ev.OrgID = orgID.String()
	attrs := map[string]string{
		"user_id":    uuid.Nil.String(),
		"org_id":     orgID.String(),
		"event_type": string(ev.EventType),
	}
	_ = p.publish(ctx, TopicUserEvents, &ev, attrs)
}
