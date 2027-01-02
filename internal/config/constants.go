package config

import "time"

const (
	DefaultColor = "#c4c8cf"
	// LimitMin/LimitMax bound every per-mailbox and per-campaign daily send
	// cap the API will store. 5000 covers real provider ceilings (Google
	// Workspace 2000/day, M365 10000 recipients/day); the safe cold band
	// stays 30-50/day and is steered by defaults, warnings and the advisor.
	LimitMin = 0
	LimitMax = 5000

	// PageLimitMax is the largest page a list serves when it has no lower maximum of its own.
	PageLimitMax = 5000

	CampaignDailyLimitMin = 3

	// AppDirectoryPopularInstalls is how many workspaces must use a community
	// app before it is listed in the directory without being featured. Only
	// workspaces other than the publisher's, at least AppDirectoryInstallOrgMinAgeDays
	// old, count toward it, so fresh throwaway workspaces cannot list an app.
	AppDirectoryPopularInstalls      = 25
	AppDirectoryInstallOrgMinAgeDays = 14

	// SignatureHTMLMax/SignaturePlainMax bound a stored mailbox signature.
	// The old ceiling was 1000 characters for both, which a real signature
	// exceeds the moment it carries a logo or a table: Gmail itself allows
	// 10,000, so an imported one had nowhere to go.
	SignatureHTMLMax  = 20000
	SignaturePlainMax = 10000

	CampaignLimitDefault  = 50
	MinWaitTimeDefault    = 600
	WarmupBaseDefault     = 10
	WarmupMaxDefault      = 40
	WarmupIncreaseDefault = 1

	// A free Gmail or Outlook.com mailbox starts here instead: personal
	// accounts carry little sender trust and Outlook.com locks them quickly.
	ConsumerCampaignLimitDefault = 20
	ConsumerMinWaitTimeDefault   = 900
	ConsumerWarmupMaxDefault     = 25

	// Net-new campaign send controls. The ramp mirrors the warmup ramp shape
	// (start, +increment/day, ceiling) but is applied only via min() against
	// the per-mailbox cold cap, so it can only lower effective volume.
	CampaignSenderWeightDefault  = 1
	CampaignSenderWeightMax      = 100
	CampaignRampStartDefault     = 10
	CampaignRampIncrementDefault = 5
	CampaignRampCeilingDefault   = 50
	CampaignMaxNewLeadsMax       = 10000

	MaxContactSize = 10240
	// MaxEmailBodySize bounds a single stored message body. 200 KB cut real
	// HTML newsletters mid-document; 512 KB clears the overwhelming majority
	// of them while still bounding what one message can cost.
	MaxEmailBodySize = 512 * 1024 // 512 KB
	// MaxEmailFolders bounds how many folders one mailbox's sync follows.
	// INBOX and the special folders are always kept; past the cap the rest
	// are taken in the server's order and the overflow is relayed once as a
	// warning rather than failing the mailbox.
	MaxEmailFolders = 100

	// MaxSearchBodyText bounds the plain-text copy of a message body kept in
	// Postgres for full-text search. The body itself lives in object storage;
	// this only has to be long enough to find a message by what it says.
	MaxSearchBodyText = 16 * 1024 // 16 KB

	// ImapFetchBatchSize bounds how many messages one IMAP sync window holds in
	// memory, so a large folder is never buffered whole before any body is read.
	ImapFetchBatchSize = 200

	// ImapCommandIdleTimeout is how long an IMAP command may wait for the
	// server to say anything before the session is declared dead and
	// re-dialed on the next pass. go-imap bounds the bytes of a response but
	// not the wait for its first byte, which is where a peer that vanished
	// without a FIN parks a command forever.
	ImapCommandIdleTimeout = 2 * time.Minute

	// Servers without CONDSTORE (Outlook.com, Microsoft 365 over IMAP,
	// Yahoo, many hosted servers) cannot say which messages changed, so read
	// state and flags are mirrored by re-reading the flags of a folder's
	// newest window every ImapFlagScanInterval and diffing against the
	// previous scan. New mail still lands within one pass through UIDNEXT.
	ImapFlagScanInterval = 10 * time.Minute
	ImapFlagScanWindow   = 5_000 // newest UIDs per folder the scan covers

	// Mailbox sync fair use. Connecting a mailbox imports its recent history
	// (the backfill), then follows new mail (live). Every number below is a
	// default: the four Sync* settings are operator-editable in the admin
	// panel's instance settings, the rest are fixed pacing constants for the
	// worker-side governor (internal/app/worker/wmail/governor.go).
	//
	// The governor defers rather than drops: mail over budget waits for the
	// next window with its cursor held, and only a flood or repeated daily
	// overage deactivates the mailbox. Replies to this mailbox's own sends
	// ride a separate priority lane so an outreach reply is never starved by
	// a bulky inbox.
	SyncBackfillDaysDefault         = 90    // how far back the initial import reaches
	SyncBackfillDaysMax             = 730   // longest window an operator may set
	SyncBackfillMessagesDefault     = 5_000 // most messages the initial import stores per mailbox
	SyncBackfillMessagesMax         = 100_000
	SyncDailyMessagesMailboxDefault = 2_000 // new (live) messages stored per mailbox per UTC day
	SyncDailyMessagesMailboxMax     = 100_000
	SyncDailyMessagesOrgDefault     = 25_000 // new + backfilled messages stored per organization per UTC day
	SyncDailyMessagesOrgMax         = 2_000_000
	SyncBurstPer5Min                = 300   // live messages one mailbox may store in any 5 minute window
	SyncHourlyPerMailbox            = 1_000 // live messages one mailbox may store in any clock hour
	SyncBackfillPerMinute           = 240   // backfill pacing per mailbox
	SyncOrgLiveReservePercent       = 20    // share of the organization's daily budget imports leave for new mail
	SyncFloodPerHour                = 5_000 // new live messages observed in one hour that mark a mailbox as flooding
	SyncThrottleEscalationDays      = 3     // throttled UTC days out of the last 7 that deactivate a mailbox
	SyncFullCheckMinMinutesDefault  = 15    // full check interval for a workspace with room left under its plan
	SyncFullCheckMaxMinutesDefault  = 60    // full check interval for a workspace at its plan's mailbox allowance
	SyncFullCheckMinutesFloor       = 5     // shortest full check interval an operator may set
	SyncFullCheckMinutesCeiling     = 180   // longest full check interval an operator may set
	SyncSkipFoldersMax              = 50    // folders one mailbox may exclude from sync
	SyncSkipFolderNameMax           = 255   // characters in one excluded folder name

	// Gmail folder reconciliation: how often stored Gmail mail is checked
	// against where Gmail has it now, how many rows one pass checks, how many
	// inbox listing pages it reads, how many messages it looks up, how long a
	// message found still in the inbox is not looked up again, and how soon a
	// pass that failed is tried again.
	GmailFolderReconcileInterval = 6 * time.Hour
	GmailFolderReconcileRetry    = 15 * time.Minute
	GmailFolderReconcileMessages = 1_000
	GmailFolderReconcilePages    = 10
	GmailFolderReconcileLookups  = 100
	GmailFolderReconcileRecheck  = 24 * time.Hour

	// Forms. Funnel events feed analytics ranges up to 90 days, so the default
	// window keeps double coverage. Operator-editable under Instance settings.
	FormEventsRetentionDaysDefault = 180

	// Inbox placement tests. The monthly allowance covers tests on the
	// instance and cloud seed panels only; a workspace's own seeds cost the
	// operator nothing. Operator-editable under Instance settings.
	PlacementTestsPerMonthTrialDefault = 3
	PlacementTestsPerMonthPaidDefault  = 40
	PlacementTestsPerMonthMax          = 100_000
	PlacementSeedsPerTestDefault       = 20
	PlacementSeedsPerTestMax           = 100
	PlacementSeedsPerTestMin           = 5  // below this a test is noise, so it is refused rather than shrunk
	PlacementSpacingSecondsDefault     = 60 // gap between two probes from one sender
	PlacementSpacingSecondsMin         = 5
	PlacementSpacingSecondsMax         = 600
	PlacementQuickSpacingSeconds       = 8  // the gap in a quick test, so it sends in minutes
	PlacementCreditsPerTestDefault     = 25 // price of a test past the free allowance
	PlacementCreditsPerTestMax         = 10_000
	PlacementFamiliesMax               = 32  // provider families one test may name
	PlacementClassifyTimeoutMinutes    = 120 // after the send, a copy not seen in the seed is missing
	PlacementRunningPerOrgMax          = 3   // tests one workspace may have in flight at once
	PlacementSeedsPerWorkspaceMax      = 50  // a workspace's own seed mailboxes
	PlacementSeedDailySyncMessages     = 50_000
	PlacementMonitorIntervalDaysMin    = 1
	PlacementMonitorIntervalDaysMax    = 30
	PlacementMonitorIntervalDaysDef    = 7
	PlacementMonitorAlertBelowDefault  = 70 // inbox rate, percent

	// Placement batches run one test from many senders. Membership is bounded
	// only by an operator ceiling; execution by concurrency and a start rate.
	PlacementBatchSendersMaxDefault          = 10_000
	PlacementBatchSendersMaxCeiling          = 100_000
	PlacementBatchSenderConcurrencyDefault   = 20 // senders of one workspace sending probes at once
	PlacementBatchSenderConcurrencyMax       = 500
	PlacementBatchInstanceConcurrencyDefault = 200 // batch senders sending at once across every workspace, so no shared seed floods
	PlacementBatchInstanceConcurrencyMax     = 5_000
	PlacementBatchStartsPerMinuteDefault     = 10
	PlacementBatchStartsPerMinuteMax         = 600
	PlacementBatchRetryDays                  = 7 // a deferred sender is retried this long, then skipped
	PlacementBatchOpenPerOrgMax              = 5 // batches one workspace may have open at once
	PlacementBatchSenderErrorAttemptsMax     = 5 // unexpected errors before a sender fails
	PlacementBatchRunnerBatchesPerTick       = 20
	PlacementBatchSenderStaleMinutes         = 10 // a claimed sender with no test after this goes back to the queue

	// Sequences. Empty by default so the editor shows a smart, position-based
	// label (e.g. "Email 1") until the user names the step themselves.
	SequenceDefaultName  = ""
	SequenceSubjectLimit = 100
	SequenceBodyLimit    = 30_000
	// SequenceWaitAfterMax bounds a step's per-step delay (in days). Mirrors the
	// editor's 0–60 day cap so an API caller can't persist an absurd or negative
	// delay that the scheduler would then turn into an unreachable send time.
	SequenceWaitAfterMax = 60

	// CampaignSendMaxAttempts is how many times one (contact, step) may be
	// handed to a worker before the lead is marked failed and dropped from the
	// campaign. A worker-reported failure clears the step's sent_at so the next
	// tick retries it; this bounds that loop for a mailbox that can never send.
	CampaignSendMaxAttempts = 5

	// CampaignLeadMaxCC caps the contacts copied on one lead's emails. Every
	// copy is one more recipient who did not ask for the email.
	CampaignLeadMaxCC = 2

	// CampaignNotDueGraceSeconds is how far in the future a step's hard
	// constraints (wait_after, start date, sending window, mailbox min-gap)
	// may sit while a firing task still sends it. Beyond this the scheduler
	// reports the step deferred so the task reschedules instead of sending a
	// follow-up early; a task that fired on time always passes.
	CampaignNotDueGraceSeconds = 60

	// CampaignPlacementCandidates is how many due leads one scheduling pass
	// routes and tries to place before it gives up and defers the campaign.
	// Placement can refuse a single lead for a reason that is entirely that
	// lead's (ESP-strict has no mailbox for their provider, their own mailbox
	// is busy, their preferred hours are hours away); the leads behind them are
	// still sendable, so the pass moves on instead of parking the campaign on
	// the first refusal (issue #437). The leads at the head of the queue are
	// the same on every pass, so this reaches well past them; it is bounded
	// because a campaign whose every lead is refused must still end the pass
	// rather than walk a million-row list.
	CampaignPlacementCandidates = 200

	// CampaignPlacementRuleShare bounds how much of that batch one provider
	// rule's leads may take while they can be waiting for a mailbox: one part in this many.
	CampaignPlacementRuleShare = 8

	// CampaignRoutedCandidateChunk is how many ordered candidate leads one
	// FindRoutedPairs pass hydrates and routes at a time. The ordered candidate
	// ids are enumerated cheaply up front; the expensive per-lead history and
	// classification joins then run one chunk at a time, so a pass that fills
	// its batch early stops instead of paying for the campaign's whole audience.
	// Kept comfortably above CampaignPlacementCandidates so the common case
	// (plenty sendable) finishes in a single chunk.
	CampaignRoutedCandidateChunk = 1000

	// WarmupReputationLedgerDays is how long the standing of a removed mailbox
	// is held against its address, counted from the later of its removal and
	// the end of its block. Long enough that removing and re-adding a mailbox
	// is never a shortcut past a block, short enough that the address of a
	// mailbox nobody re-added is not kept indefinitely. Fixed, not a setting.
	WarmupReputationLedgerDays = 90

	// CampaignMaxDeferMinutes bounds how far ahead a DEFERRED campaign tick may
	// park its successor. A deferral means "nothing is sendable right now", and
	// the reasons it says that (no lead is due, the new-lead cap is spent, no
	// same-provider mailbox) all change from outside the chain: leads get
	// imported, a reply routes a contact onto a live branch, a mailbox comes
	// back under budget. A campaign is a single self-perpetuating task, so a
	// park at the literal next-due time (days out for a "wait 3 days" step) is
	// also the next time anything re-reads that state — which is how a campaign
	// with freshly imported leads sits at "Queued / Not started" for days.
	// Re-checking on this horizon costs one scheduling pass per idle campaign
	// per interval and bounds that staleness. It applies ONLY to deferrals: a
	// tick that actually sent parks its successor at the paced interval, which
	// is the send spacing and must not be shortened.
	CampaignMaxDeferMinutes = 15

	// CampaignTickRetrySeconds is how far a campaign pass that failed is moved
	// before it runs again, and how soon the next pass follows one that could
	// not hand its send to a worker. The in-process dispatcher fires a due
	// task every second, so a retry kept at its old slot would run in a loop.
	CampaignTickRetrySeconds = 60

	// CampaignSendClaimRetrySeconds is how soon a pass that lost its mailbox to
	// another campaign looks again, plus up to as much again of spread.
	CampaignSendClaimRetrySeconds = 10

	// CampaignStaleParkHours is when the reconciler starts distrusting a parked
	// wakeup. Even-distribution can only push a successor to the end of the
	// mailbox's current day, so a pending tick further out than this was parked
	// by a deferral (including ones written before deferrals were capped) and is
	// re-checked against the campaign's real next-due time.
	CampaignStaleParkHours = 24

	// CampaignReparkMarginMinutes is how much earlier the recomputed slot must
	// be before the reconciler moves a stale park. Slot selection carries
	// jitter, so without a margin a campaign whose window genuinely is days out
	// (a Monday-only schedule) would be re-parked a few minutes earlier on every
	// pass forever.
	CampaignReparkMarginMinutes = 60

	// CampaignSendReclaimAfterMinutes is how long a reserved-but-unresolved send
	// (dispatched_at set, no worker result, no sent_at) is left alone before the
	// reclaimer treats its outcome as lost and walks it back as a failed
	// attempt. A live worker answers every SEND_EMAIL within seconds, so this
	// only ever fires when the worker died mid-send or the result was lost, and
	// it must stay well clear of a slow provider handshake.
	CampaignSendReclaimAfterMinutes = 30

	// CampaignThreadParentRecheckSeconds is how soon a step replying in a thread
	// looks again while the email it answers has no confirmed outcome.
	CampaignThreadParentRecheckSeconds = 120

	// CampaignThreadParentWarnAfterMinutes is how old an earlier email's
	// unconfirmed hand-off may be (now minus its dispatch) before a step held
	// behind it is logged as a warning.
	CampaignThreadParentWarnAfterMinutes = CampaignSendReclaimAfterMinutes

	// CampaignCompletionSettleSeconds is how long after one of its sends is
	// walked back a campaign is not closed as finished, so a pass that read
	// that step as sent before the walk-back cannot close it.
	CampaignCompletionSettleSeconds = 300

	// MailboxUnreachableSwitchOffHours is how long a custom-server mailbox may go without one successful sync or send,
	// while its server keeps refusing the connection, before Warmbly switches it off instead of retrying forever.
	MailboxUnreachableSwitchOffHours = 72

	// ManualSendInterruptedAfterMinutes is how long a manual send may sit claimed
	// without a reservation before recovery treats its execution as lost. It is
	// well past the handler's two-minute deadline and the execution key's lease.
	ManualSendInterruptedAfterMinutes = 10

	// ManualSendRetryWithinMinutes bounds how old an interrupted manual send may
	// be and still go out: older ones fail and the owner is told instead.
	ManualSendRetryWithinMinutes = 60

	// UnknownSendHoldVisibleAfterMinutes keeps an unconfirmed send out of mailbox health until it outlasts automatic recovery.
	UnknownSendHoldVisibleAfterMinutes = 2 * CampaignSendReclaimAfterMinutes

	// ProviderRestoredHoldRecheckHours spaces automatic releases of a mailbox's Gmail or Outlook refusal hold, so a provider that keeps refusing costs one send per interval.
	ProviderRestoredHoldRecheckHours = 6

	// Send pauses after a provider refuses or throttles one mailbox. Each lasts
	// the provider's own Retry-After when it gives one, capped at SendPauseMax.
	// SendRateLimitPause doubles per repeated throttle up to SendRateLimitPauseMax.
	SendRateLimitPause    = 5 * time.Minute
	SendRateLimitPauseMax = 2 * time.Hour
	// SendDailyLimitPause covers a rolling 24-hour provider quota with no stated reset.
	SendDailyLimitPause = 24 * time.Hour
	// SendBlockedPause re-probes a mailbox the provider restricted, doubling up to SendBlockedPauseMax.
	SendBlockedPause    = 3 * time.Hour
	SendBlockedPauseMax = 24 * time.Hour
	// SendAccessRefusedPause rests a mailbox whose access token was refused; nothing can leave until an administrator or the owner restores access.
	SendAccessRefusedPause = time.Hour
	// SignInRecheckAfter is the wait before a refused password is tried once more; only a second refusal switches the mailbox off.
	SignInRecheckAfter = 15 * time.Minute
	// SendHoldProbe releases a permanent or domain-authentication hold for one more try, doubling up to SendHoldProbeMax.
	SendHoldProbe    = 3 * time.Hour
	SendHoldProbeMax = 24 * time.Hour
	SendPauseMax     = 48 * time.Hour
	// SendPauseStrikeResetAfter forgets earlier throttles once a mailbox has been clear this long.
	SendPauseStrikeResetAfter = 24 * time.Hour
	// SendPauseWaitThreshold is the longest pause a lead bound to the mailbox waits out instead of moving to another sender.
	SendPauseWaitThreshold = 45 * time.Minute

	// WorkerReleaseGraceMinutes keeps a mailbox in its previous worker's scope after a move, until the reclaimer has resolved any send it left unanswered.
	WorkerReleaseGraceMinutes = CampaignSendReclaimAfterMinutes

	// TrackingMachineWindowOpenSecondsDefault and
	// TrackingMachineWindowClickSecondsDefault are how soon after a step was
	// dispatched an open or a click is treated as automated rather than a
	// person. Operator-editable under Instance settings.
	//
	// The clock starts when the send is handed to the worker, NOT when the
	// recipient's server received it, so the window has to absorb the worker's
	// SMTP handshake, the sending provider's outbound queue and the transit to
	// the recipient's MX before the gateway that scans on arrival even starts.
	// That is why these are not the "no human could read this fast" numbers
	// they look like: against this anchor, ten seconds routinely expired before
	// the scan it was meant to catch.
	//
	// Opens get the longer window. The two failure modes are not symmetric: a
	// misjudged open costs a metric and an open-triggered branch, while a
	// misjudged click costs an interested lead the automation behind it, and
	// clicks have the scanner-network catalogue covering them as well.
	TrackingMachineWindowOpenSecondsDefault  = 60
	TrackingMachineWindowClickSecondsDefault = 30

	// Bounds on both windows. One second is the floor rather than zero because
	// it is effectively "off" while still keeping the rule's shape, and 15
	// minutes is past any plausible delivery lag.
	TrackingMachineWindowSecondsMin = 1
	TrackingMachineWindowSecondsMax = 900

	// TrackingMachineWindowProbableSecondsDefault is the window used instead
	// of the two above when the tracking edge recognised the source as a
	// scanner network that ALSO carries people's own requests: Proofpoint
	// Isolation and Mimecast Browser Isolation render a clicked page in the
	// vendor's own cloud, so the request may have a person behind it.
	//
	// Such a match cannot settle the verdict, but it moves the odds a long
	// way, which is what buys the wider window: inside it the event is the
	// delivery-time scan, outside it the person who got to the mail later. Ten
	// minutes covers a gateway scanning on arrival behind a slow provider
	// queue while leaving all but the fastest recipients on the human side.
	//
	// Never shorter than the per-kind window in effect: the classifier takes
	// the wider of the two, so this setting can only ever catch more.
	TrackingMachineWindowProbableSecondsDefault = 600

	// Bounds on that window. It reaches a day because how long a vendor takes
	// to detonate a link is the vendor's property, not the instance's, and an
	// operator whose recipients sit almost entirely behind one may want the
	// whole of it.
	TrackingMachineWindowProbableSecondsMin = 1
	TrackingMachineWindowProbableSecondsMax = 86400

	// TrackingClickBurstSeconds is the window inside which clicks on two
	// different links of the same email from the same source are treated as
	// a scanner walking the message. A person follows one link at a time.
	TrackingClickBurstSeconds = 5

	// EngagementEventRetentionDaysDefault is how long the per-event open and
	// click logs (client, device, location) are kept. The summary on the
	// progress row outlives them, so counts and routing never change.
	// Operator-editable under Instance settings.
	EngagementEventRetentionDaysDefault = 365

	// AuditLogRetentionDaysDefault is how long the audit trail is kept. The
	// trail carries IP addresses, user agents and change payloads, so this
	// window is also how long that PII is held; a privacy-conscious operator
	// shortens it under Instance settings.
	AuditLogRetentionDaysDefault = 90

	// The feed windows default to 0, keep everything, so an upgrade deletes no history an operator did not ask to prune.
	CampaignLogRetentionDaysDefault     = 0
	NotificationRetentionDaysDefault    = 0
	WebhookDeliveryRetentionDaysDefault = 0

	// Ten years is the ceiling every retention window shares. It is not a
	// recommendation: it is the point past which "keep it" and "keep it
	// forever" stop differing, and it bounds a typo. One day is the floor, so
	// there is always a window in which an event can be read.
	RetentionDaysMin = 1
	RetentionDaysMax = 3650

	// Warmup mail is real mail in the customer's mailbox, and nothing about
	// it is worth keeping once its engagement has been recorded. The platform
	// deletes it from the warmup folder after this many days (per mailbox
	// override in email_accounts.warmup_retention_days), so a mailbox on a
	// fixed quota never fills up with it and the deletion is the platform's
	// own. The floor leaves room for the delayed engagement legs and for a
	// reply-back in the thread to finish before its opener goes.
	WarmupMailRetentionDaysDefault = 30
	WarmupMailRetentionDaysMin     = 3

	// WarmupEventRetentionDaysDefault is how long the per-message warmup
	// records (tokens, receipts, tampering and spam reports) are kept. The
	// health bands read at most thirty days, which is the floor; the daily
	// warmup_statistics rows carry the analytics and are never pruned.
	WarmupEventRetentionDaysDefault = 365
	WarmupEventRetentionDaysMin     = 30

	// WarmupDeletionStrikeHours is how soon after arrival a deletion of a
	// warmup email still costs the pool its engagement and so counts as
	// tampering. Later on it is housekeeping: the platform was going to delete
	// it anyway, and a mailbox owner tidying a folder, a provider purging its
	// Trash or a server retention rule must not read as harm.
	WarmupDeletionStrikeHours = 24

	// WarmupReentryProbationDays is how long a mailbox warms at the throttled pace once a quarantine or block runs out.
	WarmupReentryProbationDays = 3

	// WarmupTamperingKeepDays is the least a tampering strike is kept: the
	// seven days it counts plus the thirty-day block it can impose, so the
	// strikes behind a live hold are always there to re-decide it.
	WarmupTamperingKeepDays = 37

	// A warmup email moved to spam names no actor on any provider, so the move
	// is held this long before it is attributed, to see the activity around it.
	WarmupSpamMoveSettleMinutes = 30
	// Owner activity this close to a move, either side, attributes it to the owner.
	WarmupSpamMoveActivityMinutes = 30
	// A move this soon after arrival, with nobody active, is the filter catching up.
	WarmupSpamMoveQuickMinutes = 15
	// The same sender's mail moved to spam in another workspace this close is the provider re-judging it.
	WarmupSpamMoveCorrelationHours = 24
	// Unexplained moves from this many distinct senders in seven days, in a mailbox someone uses, are its owner's.
	WarmupSpamMovePatternSenders = 3
	// A mailbox with no owner activity this long has nobody to have moved anything.
	WarmupOwnerDormantDays = 14
	// Owner activity is kept this long; it only answers the two windows above.
	WarmupOwnerActivityKeepDays = 30

	// CampaignSendStampAttempts is how many times the control plane retries the
	// sent_at stamp after a send is already on the bus. The reservation is what
	// keeps the step from being re-sent, so a lost stamp is a pacing problem,
	// not a duplicate — but it is still worth a couple of quick retries before
	// falling back to the worker result to repair it.
	CampaignSendStampAttempts = 3

	// Webhook/integration fan-out throttle. Caps how many events of a single
	// type one org can fan out to its webhooks + integration sinks
	// (Slack/Discord/CRM) per minute — the backstop against a campaign "notify"
	// action, or any per-contact event, flooding a customer's endpoints. Over
	// the cap, further events of that type in the same minute are dropped
	// (logged), not queued.
	//
	// The effective cap is PLAN-BASED: it scales with the org's resolved mailbox
	// allowance (override > plan > hard cap), so bigger plans get more webhook
	// throughput. These three knobs are "what we centrally allow":
	//
	//   - Base: a generous floor every org gets, including free/no-plan orgs, so
	//     normal usage never trips the throttle (good UX by default).
	//   - PerMailbox: how much each mailbox in the plan's allowance adds, since
	//     webhook volume tracks sending activity.
	//   - Max: a hard ceiling so even an "unlimited" plan stays bounded.
	//
	// Sized far above normally-spaced sending (per-mailbox daily caps + min-gap
	// spacing); only a runaway loop or a huge per-contact fan-out approaches it.
	WebhookDispatchBasePerMinute       = 600  // generous floor for any org (10/s)
	WebhookDispatchPerMailboxPerMinute = 30   // added per mailbox the plan allows
	WebhookDispatchMaxPerMinute        = 6000 // hard ceiling (100/s) for any plan

	// Unibox
	UniboxLimitMin     = 1
	UniboxLimitMax     = 100
	UniboxLimitDefault = 50

	// Account-status list paging (GET /analytics/accounts). The default and
	// ceiling match the 1000-row cap this endpoint used to apply silently, so a
	// caller with no more mailboxes than that sees the same page; beyond it the
	// overflow is reachable through next_cursor instead of being dropped.
	AccountStatusLimitDefault = 1000
	AccountStatusLimitMax     = 1000
	// AccountStatusMaxIDs bounds an email_ids request, so a page view asks only
	// for the mailboxes it shows.
	AccountStatusMaxIDs = 200

	// ContactMailHostBatchSize is how many contacts one provider sweep pass
	// reads; lookups are per distinct domain, so a pass costs far fewer.
	ContactMailHostBatchSize = 2000
	// ContactMailHostIntervalSeconds is how often the provider sweep passes. A
	// full batch runs again immediately, so an import drains without waiting.
	ContactMailHostIntervalSeconds = 60
	// ContactMailHostConcurrency bounds parallel domain lookups in one pass.
	ContactMailHostConcurrency = 16
	// ContactMailHostRecheckDays is how long a domain with no known host waits
	// before it is looked up again.
	ContactMailHostRecheckDays = 7
	// ContactMailHostRetryMinutes is how soon a lookup that failed transiently
	// is tried again.
	ContactMailHostRetryMinutes = 60
	// ContactMailHostCacheHours is how long a domain's host is cached across
	// sweeps and backend replicas.
	ContactMailHostCacheHours = 24

	// ContactLocationBatchSize is how many contacts one location sweep pass reads.
	ContactLocationBatchSize = 2000
	// ContactLocationIntervalSeconds is how often the location sweep passes; a
	// full batch runs again immediately, so an import drains without waiting.
	ContactLocationIntervalSeconds = 30

	// VerificationRecheckDays is how long a verification verdict is trusted
	// before the address is checked again. Mailboxes get created and closed;
	// a verdict from last quarter is a guess.
	VerificationRecheckDays = 90
	// VerificationUnknownRecheckDays is the shorter shelf life of an
	// inconclusive verdict (greylisted, timeout, undisclosing provider).
	VerificationUnknownRecheckDays = 30
	// VerificationEvidenceFreshDays is how long real mail to an address (a
	// delivery, an open, a reply) excuses it from being re-checked.
	VerificationEvidenceFreshDays = 180
	// VerificationDeliveryWindowHours is how long after a send with no
	// bounce the delivery counts as evidence the mailbox exists.
	VerificationDeliveryWindowHours = 72
	// VerificationBatchSize is how many contacts one scheduler pass checks.
	VerificationBatchSize = 200
	// VerificationIntervalSeconds is how often the scheduler passes. A pass
	// that finds a full batch runs again immediately, so a large import drains
	// at the verifier's speed rather than one batch per interval.
	VerificationIntervalSeconds = 60
	// VerificationProbeConcurrency bounds parallel in-house SMTP probes.
	VerificationProbeConcurrency = 4
	// VerificationProviderConcurrency bounds parallel paid-provider lookups.
	VerificationProviderConcurrency = 8
	// VerificationExhaustedCooldownMinutes is how long an out-of-allowance
	// account is left alone when its provider publishes no balance endpoint.
	// Nothing but a billable check can tell such an account has been topped up,
	// so retrying sooner only re-runs the batch that found it empty.
	VerificationExhaustedCooldownMinutes = 15
	// VerificationBreakerWindow and VerificationBreakerInvalidPct are the
	// in-house probe's self-check: when this share of the last window of
	// probe verdicts is "invalid", the probe itself is suspect (issue #200,
	// #264) and its invalid verdicts are filed as unknown for
	// VerificationBreakerCooldownMinutes.
	VerificationBreakerWindow          = 200
	VerificationBreakerInvalidPct      = 40.0
	VerificationBreakerCooldownMinutes = 60

	// WarmupVerifyHeader is the custom header carrying the warmup
	// verification token on outbound warmup mail. The name is intentionally
	// generic (not "X-Warmbly-*") so anti-spam vendors cannot trivially
	// cluster on the header name to fingerprint warmup traffic.
	WarmupVerifyHeader = "X-Mailtrace-Verify"

	// WarmupFolderDefault is the folder (a label on Gmail) warmup mail is
	// filed into when a mailbox has not named its own. Both directions land
	// there — the copy a mailbox received and the copy of what it sent — so
	// the folder is what identifies warmup traffic in a real mail client.
	WarmupFolderDefault = "Warmbly"
	// WarmupFolderMaxLen bounds a customer-supplied folder name. It becomes a
	// mailbox name on the provider, so it is short and single-level.
	WarmupFolderMaxLen = 64

	// Product-level hard caps. These are the backstop for plans that
	// advertise "unlimited" on campaigns, seats, contacts and daily sends.
	// Each cap is the floor that GetEffectiveLimits falls back to when both
	// the per-org override and the plan column are unset.
	//
	// Admins can grant strictly larger caps per-org through the
	// override flow when there is a legitimate business reason. Growth
	// above these defaults goes through the limit-increase request
	// workflow so the decision is audited and the org has a paper trail
	// acknowledging the new ceiling.
	//
	// These numbers are deliberately generous enough that ordinary use
	// never trips them. Mailboxes are not in this list: see
	// FairUseSendsPerMailbox below.
	HardCapCampaignsTotal     = 500       // total campaigns ever created
	HardCapCampaignsActive    = 50        // simultaneously active campaigns
	HardCapTeamMembers        = 100       // seats per org
	HardCapContacts           = 1_000_000 // contacts per org
	HardCapDailyCampaignSends = 1000      // campaign emails per org per day

	// Mailboxes have no hard cap. A paid workspace's allowance is fair use
	// derived from the daily sends its plan includes: one mailbox for every
	// FairUseSendsPerMailbox sends a day. At 1 a 15,000/day plan holds 15,000
	// mailboxes, one per daily send, which is deliberately far more than safe
	// sending ever needs: the allowance must never be the reason a customer
	// runs a mailbox hotter. A plan with no daily send cap holds unlimited
	// mailboxes, and an approved limit-increase request raises the allowance
	// for one workspace.
	FairUseSendsPerMailbox = 1

	// Bulk connect: how many SMTP/IMAP rows one request may carry, and how
	// many of them are validated against a worker at the same time. The
	// dashboard streams a CSV through batches of this size so a 3,000 row
	// file shows live progress instead of one request that times out.
	MailboxBulkBatchMax    = 50
	MailboxBulkConcurrency = 8

	// Mailbox import (background job): rows per file, upload size, how many
	// rows connect at once overall and per mail host (a burst of sign-ins to
	// one provider from one address earns an auth throttle), how long a row
	// may run before another pass takes it back, how long failed rows keep
	// their sealed credentials for a retry, and when a finished import goes.
	MailboxImportMaxRows            = 5000
	MailboxImportMaxBytes           = 10 << 20
	MailboxImportConcurrency        = 8
	MailboxImportPerHostConcurrency = 3
	MailboxImportLeaseSeconds       = 120
	MailboxImportCredentialDays     = 7
	MailboxImportRetentionDays      = 30

	// Contact import (background job): uploads still waiting on a mapping are
	// dropped after ContactImportDraftHours, finished imports and their rows
	// after ContactImportRetentionDays. A run renews its lease every chunk, and
	// a workspace may hold ContactImportMaxActive drafts and runs at once.
	ContactImportDraftHours    = 24
	ContactImportRetentionDays = 30
	ContactImportLeaseSeconds  = 120
	ContactImportMaxAttempts   = 3
	ContactImportMaxActive     = 10

	// Daily creation throttles. The total caps above stop "you have
	// 5000 campaigns on this org" — the throttles below stop "you
	// created 1000 campaigns today on a fresh unlimited account."
	// Different shape: a per-(org, resource, day) Redis counter that
	// resets at UTC midnight, decoupled from any plan tier.
	//
	// These are creation-rate ceilings, not total caps; raising them
	// per-org is intentionally not exposed in the override editor
	// because the per-day shape protects abuse posture rather than
	// product utility. The campaign ceiling is instance-wide and
	// operator-editable (instance setting campaigns.daily_new_per_org);
	// this is its default.
	DailyThrottleNewCampaigns    = 20     // new campaigns per org per day
	DailyThrottleNewCampaignsMax = 100000 // highest value the instance setting accepts

	// Pool link: mailboxes a self-hosted instance may enroll in the hosted
	// warmup pool without a paid pool plan, and the handshake lifetimes.
	PoolLinkCodeTTLMinutes       = 15
	PoolLinkPollIntervalSeconds  = 3
	PoolLinkPlanID               = "00000000-0000-0000-0000-000000000002"
	PoolLinkPlanPriceUSD         = 15
	PoolLinkRedirectLimit        = 200 // root redirects Warmbly Cloud serves for one linked instance
	WarmupPoolFallbackMinAgeDays = 3   // a free mailbox must have been a pool member this long before premium may borrow it, or write back to one
	WarmupPoolReturnVisitDays    = 14  // a proven free mailbox may write back to a paying mailbox that wrote to it this recently
	// New threads one inbox may receive from the pool in a day (replies are not counted): WarmupInboundDailyMultiple
	// times its own daily sends, never below the floor (a recipient-only mailbox
	// sends nothing) and never above the ceiling. A recipient at its cap is left
	// out of every draw for the rest of the day, so paying the pool's debt to a
	// thin tier never turns into flooding it.
	WarmupInboundDailyFloor    = 10
	WarmupInboundDailyCeiling  = 60
	WarmupInboundDailyMultiple = 2
	// A sender stops at its tier's share of an inbox's daily cap, so the rest of
	// every inbox's day is left for the tiers above it: free 75%, the Regular
	// pool 85%, the Premium pool all of it.
	WarmupFreeInboundSharePercent    = 75
	WarmupRegularInboundSharePercent = 85
	// A Premium pool sender borrows proven Regular pool mailboxes only while
	// fewer than this many Premium recipients outside its workspace can take mail today.
	WarmupTopBorrowFloor = 40
	// The Premium pool's bar: a Google or Microsoft mailbox, a pool member this
	// long, healthy, with this inbox rate at the big three over at least
	// WarmupPlacementMinSample verified deliveries in WarmupPlacementWindowDays.
	// A member keeps its slot down to the exit rate, so a mailbox near the bar is not flipped.
	WarmupTopMinMemberDays  = 30
	WarmupTopEnterInboxRate = 90.0
	WarmupTopExitInboxRate  = 85.0
	// Fixed Premium pool allocations have a share cap with a floor. Unlimited admits every qualifying mailbox.
	WarmupTopMaxSharePercent = 15
	WarmupTopShareFloor      = 250
	// A big-three spam landing holds the warmup ramp only as part of a pattern:
	// at least this many in the trailing window, making up at least the watch
	// line's share of the big-three deliveries in it. A lone landing is the
	// pool's background rate, not evidence about the mailbox.
	WarmupRampHoldMinPlacements = 2
	WarmupRampHoldRatePercent   = 10
	WarmupRampHoldWindowHours   = 72
	// A hold also needs the landings to be unlikely as chance at the pool's
	// own big-three rate in the window (one-sided binomial below this), so
	// bad luck or a provider-wide shift does not freeze an average mailbox.
	// Below the delivery floor the pool has no rate and the watch line is used.
	WarmupRampHoldSignificance      = 0.05
	WarmupRampHoldPoolMinDeliveries = 200
	// A recipient is unreachable when this many handed-off warmup sends from at
	// least this many sender workspaces over seven days never verifiably
	// arrived. Sends younger than the grace are left out, so a slow sync is
	// not read as a loss.
	WarmupRecipientArrivalGraceHours        = 6
	WarmupRecipientUnreachableMinDelivered  = 5
	WarmupRecipientUnreachableMinSenderOrgs = 2
	// An address that hard-bounced pool warmup as unknown stays out of the
	// draw this long, unless warmup mail verifiably arrives at it since.
	WarmupRecipientBounceDays = 7
	// A recipient domain at Google or Microsoft filters on its own terms
	// when, over seven days, it junks at least this share of the pool's mail and
	// this many times what the same senders see at the provider's other domains.
	// The exit lines are lower, so a domain near a line does not flip.
	WarmupStrictDomainMinDelivered  = 100
	WarmupStrictDomainMinSenderOrgs = 10
	WarmupStrictDomainEnterPercent  = 20
	WarmupStrictDomainEnterRatio    = 3
	WarmupStrictDomainExitPercent   = 12
	WarmupStrictDomainExitRatio     = 2
	DailyThrottleNewOrgs            = 3 // new workspaces per owner per day

	// CLI sign-in handshake (`warmbly auth login`). Shorter-lived than the pool
	// link handshake because a person is watching the terminal while it runs.
	CLIAuthCodeTTLMinutes      = 10
	CLIAuthPollIntervalSeconds = 3

	// DailyThrottleNewScheduledSends caps how many NEW scheduled-send
	// schedules a single user can create in a rolling 24h window. The
	// real defense against burst abuse — someone writing a loop that
	// queues thousands of scheduled sends in seconds. Set high enough
	// that no human-driven volume comes close (a power user replying
	// to 200 inbound messages a day couldn't hit it organically).
	DailyThrottleNewScheduledSends = 1000

	// MaxPendingScheduledSendsPerOrg caps how many pending scheduled
	// email sends one workspace can have queued at once, across all of
	// its mailboxes. The DAILY rate (DailyThrottleNewScheduledSends) is
	// the primary abuse defense; this is the DB-bloat defense — each
	// pending row carries a body (~5KB), so capping pending count keeps
	// total scheduled-queue storage bounded per workspace.
	//
	// 10,000 is generous: a team scheduling 100 sends/day for the next
	// 100 days hits this exactly once. The combination of "1K new/day"
	// + "10K total pending" means legitimate use cannot organically
	// hit either, while a scripted attacker is bounded on both axes.
	//
	// Cloud Tasks cost is negligible at this size — at $0.40/M
	// operations, 10K pending = 20K ops = $0.008/workspace even at the
	// hardest abuse. The cap exists for DB sanity, not cost.
	//
	// Future: per-plan ceiling lookup. Today: single backstop.
	MaxPendingScheduledSendsPerOrg = 10000

	// Undo send: instant sends are queued this many seconds in the
	// future so the sender can still cancel. Per-user setting stored in
	// users.undo_send_seconds; the migration CHECK mirrors these bounds.
	UndoSendSecondsMin     = 5
	UndoSendSecondsDefault = 30
	UndoSendSecondsMax     = 120

	// Notification email window: how long email-channel notifications hold
	// before flushing as one bundled email. Per-user setting; the 30 minute
	// floor is deliberate — there is no per-event email mode, so the channel
	// can never become a per-notification firehose. Security sign-in alerts
	// bypass the window entirely.
	NotificationEmailWindowMinMinutes     = 30
	NotificationEmailWindowDefaultMinutes = 30
	NotificationEmailWindowMaxMinutes     = 1440

	// AgencyIsolatedEgressMaxClients is how many of one agency's client
	// workspaces hold a reserved worker at once, oldest attached first.
	AgencyIsolatedEgressMaxClients = 20
)

// InboundClassificationHeaders are the internet headers the API-based inbound
// sync (Gmail, Microsoft Graph) surfaces into EmailMessageData.Flags as
// "Header:value" pseudo-flags. The sync model carries no arbitrary-header field,
// so this is how the consumer's reply/bounce classifier (replyclassify via
// buildReplyHeaders) sees the machine-reply and delivery-status-report markers.
// From/Subject already ride the envelope; these add the high-signal headers.
var InboundClassificationHeaders = []string{
	"Auto-Submitted",
	"Precedence",
	"Content-Type",
	"Return-Path",
	"X-Autoreply",
	"X-Autorespond",
	"X-Auto-Response-Suppress",
	// A failure notice with no RFC 3464 status part names its recipient here.
	"X-Failed-Recipients",
	// List mail (newsletters, notifications): never a person answering us.
	"List-Unsubscribe",
	"List-Id",
	// The thread's ancestry, so a reply further down the thread still finds our send.
	"References",
}

// ContactsWithoutEmail lets a contact be created with a social handle and no email. It stays off until every
// release on the instance drops the full (user_id, lower(email)) unique index; see the stage 2 notes.
const ContactsWithoutEmail = false
