package wmail

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
	"github.com/warmbly/warmbly/internal/pkg/nodeevidence"
	"github.com/warmbly/warmbly/internal/repository"
)

// tickStats is what one sync pass learned about live mail, folded into the
// relayed state at the end of the pass.
type tickStats struct {
	// seen counts new (unknown to the platform) live messages the server
	// reported this pass, admitted or not.
	seen int
	// deferred counts those left on the server for budget reasons.
	deferred int
	// denied remembers each lane's first denial this pass, so a thousand
	// waiting messages cost one budget check, not a thousand.
	denied map[SyncLane]Admission
	// aborted is set when the pass must end now: escalation, a control-plane
	// failure, or cancellation. Every cursor is held where it stands.
	aborted bool
	// answered is set when a full pass reached its end with every request to the server answered.
	answered bool
	// unanswered is set when a request to the server failed and the pass went on without it.
	unanswered bool
}

// paced reports a lane that reads history: running out is pacing, not fair use.
func (l SyncLane) paced() bool { return l == LaneBackfill || l == LaneImport }

func (s *tickStats) laneDenied(lane SyncLane) bool {
	_, ok := s.denied[lane]
	return ok
}

// laneFor decides which budget a new message draws from. A reply to a
// conversation this mailbox owns rides the priority lane; the lookup goes to
// the control plane and fails closed to live, so an unreachable backend only
// costs priority, never correctness.
func (w *WMail) laneFor(ctx context.Context, msg *models.EmailMessageData) SyncLane {
	if w.SyncContext == nil || msg == nil {
		return LaneLive
	}
	if len(msg.InReplyTo) == 0 && msg.ThreadID == "" {
		return LaneLive
	}
	own, err := w.SyncContext.IsOwnConversation(ctx, w.UserID, w.ID, msg.InReplyTo, msg.ThreadID)
	if err != nil {
		log.Debug().Err(err).Str("email_id", w.ID.String()).Msg("own-conversation lookup failed; treating as live")
		return LaneLive
	}
	if own {
		return LanePriority
	}
	return LaneLive
}

// admit charges the lane for one message. When the budget is exhausted it
// records the hold on the relayed state and, for chronic daily overage,
// escalates. It returns false when the caller must leave the message on the
// server for a later pass.
func (w *WMail) admit(ctx context.Context, lane SyncLane, stats *tickStats) bool {
	if stats.laneDenied(lane) {
		if !lane.paced() {
			stats.deferred++
		}
		return false
	}
	adm := w.gov.Admit(ctx, lane)
	if adm.OK {
		return true
	}
	if stats.denied == nil {
		stats.denied = map[SyncLane]Admission{}
	}
	stats.denied[lane] = adm
	if lane.paced() {
		// Pacing, not fair use: the import simply continues next tick.
		return false
	}
	stats.deferred++
	w.tracker.throttle(adm)
	if adm.Reason == models.SyncThrottleDaily && w.gov.RecordThrottledDay(ctx) {
		stats.aborted = true
		w.escalate(errx.ErrMailSyncFairUse)
	}
	return false
}

// observeLive counts new live mail for flood detection and escalates when the
// hourly volume is beyond what any real mailbox produces. A message already
// classified on an earlier pass (it is waiting on budget, so the server keeps
// re-offering it) is not counted again; otherwise a held mailbox would look
// like a flood on its own deferred backlog. Returns true when the mailbox
// was deactivated and the pass must stop.
func (w *WMail) observeLive(ctx context.Context, ids []string, stats *tickStats) bool {
	n := 0
	for _, id := range ids {
		if _, seen := w.laneCache.get(id); !seen {
			n++
		}
	}
	if n == 0 {
		return false
	}
	stats.seen += n
	if w.gov.ObserveLive(ctx, n) {
		stats.aborted = true
		w.escalate(errx.ErrMailSyncFlood)
		return true
	}
	return false
}

// laneOf classifies a new message once and remembers the answer until it is
// stored, so a deferred message costs one lookup, not one per pass.
func (w *WMail) laneOf(ctx context.Context, key string, msg *models.EmailMessageData) SyncLane {
	if lane, ok := w.laneCache.get(key); ok {
		return lane
	}
	lane := w.laneFor(ctx, msg)
	w.laneCache.put(key, lane)
	return lane
}

// beginTick releases an expired hold so the state reports "within budget"
// before the pass looks at anything.
func (w *WMail) beginTick() {
	w.tracker.tickComplete = false
	w.tracker.release(time.Now())
	w.mapPage = mapPage{}
}

// endTick retains unmeasured backlog until a complete pass confirms catch-up.
func (w *WMail) endTick(ctx context.Context, stats *tickStats, complete bool) {
	w.mapPage = mapPage{}
	if stats.deferred > 0 {
		nodeevidence.Emit(nodeevidence.PolicyDeferred, w.ID, 0, stats.deferred)
	}
	// Rides the next report like the completed-pass clock; mail left on budget does not make the server unreachable.
	if stats.answered && ctx.Err() == nil && !stats.aborted {
		reached := time.Now()
		w.tracker.state.ReachedAt = &reached
	}
	complete = complete && ctx.Err() == nil && !stats.aborted && stats.deferred == 0 && w.tracker.state.BackfillCursor.GoogleRecovery == nil
	w.tracker.tickComplete = complete
	if complete {
		w.tracker.setDeferred(0)
		w.tracker.touch(time.Now())
		return
	}
	w.tracker.setDeferred(max(w.tracker.state.Deferred, stats.deferred))
	w.tracker.flush(time.Now())
}

// storeNew is the shared tail of every provider's new-message path: record
// the provider-id map entry, store the body, emit the bounce and NEW_EMAIL
// events. mapKey is the id the provider reports on later remove/flag events
// (RFC Message-ID for IMAP, provider message id for Gmail and Graph).
func (w *WMail) storeNew(ctx context.Context, msg *models.EmailMessageData, data *models.EmailMessageStoreData, mapKey string) error {
	w.forgetMap(mapKey)
	w.verifyDiagnostic(ctx, msg, data)
	evidence := models.EvidenceFromFlags(data.Flags)
	if evidence.Source != "unavailable" {
		evidence.ObservedAt = time.Now().UTC()
		data.Flags = models.WithReceivedEvidence(data.Flags, evidence)
	}
	complaint, err := w.complaintReport(ctx, msg)
	if err != nil {
		return err
	}
	bounce, err := w.bounceReport(ctx, msg)
	if err != nil {
		return err
	}
	mapping := repository.EmailMessageData{
		UserID:    w.UserID.String(),
		EmailID:   w.ID.String(),
		MessageID: mapKey,
		ID:        data.ID.String(),
		ThreadID:  data.ThreadID,
	}

	// Both report the send they are about, if any. The id goes on the arrival
	// event so the consumer can tell a report about a campaign send from one
	// about a warmup send without reading the body it is buried in.
	// Both still run on every message: a report is one or the other in
	// practice, and deciding that here by skipping the second would be this
	// function guessing at a MIME question the parsers already answer.
	var reportAbout string
	switch {
	case bounce != nil:
		reportAbout = bounce.OriginalMessageID
	case complaint != nil:
		reportAbout = complaint.OriginalMessageID
	}

	// The consumer decodes NEW_EMAIL as JobEventNewEmail{user_id, message}.
	arrival := &models.JobEventNewEmail{
		UserID:                  w.UserID,
		Message:                 data,
		ReportOriginalMessageID: reportAbout,
	}
	durable, ok := w.EmailMessageMapRepository.(repository.ArrivalAdmission)
	pending := &repository.PendingArrival{Arrival: arrival, Bounce: bounce, Complaint: complaint}
	body := &repository.ArrivalBody{Plain: []byte(capBody(msg.BodyPlain)), HTML: []byte(capBody(msg.BodyHTML))}
	// A heartbeat can change the store between arrivals, never halfway through one.
	postgresBodies := w.usePostgresBodies != nil && w.usePostgresBodies()
	if postgresBodies {
		if !ok {
			return repository.ErrArrivalOutboxUnsupported
		}
		pending.Body = body
		err = durable.AdmitArrival(ctx, mapping, pending)
	}
	// A pre-switch backend can still confirm a blob-backed arrival through v1.
	if !postgresBodies || errors.Is(err, repository.ErrArrivalOutboxUnsupported) {
		pending.Body = nil
		if err := w.StoreBody(ctx, data.ID, &emsg.EmailBlob{PlainText: body.Plain, HTMLBody: body.HTML}); err != nil {
			return err
		}
		if ok {
			err = durable.AdmitArrival(ctx, mapping, pending)
		}
	}
	if ok {
		if errors.Is(err, repository.ErrArrivalMailboxOwnershipLost) {
			log.Warn().Str("email_id", w.ID.String()).Msg("sync: mailbox ownership revoked; worker generation retired, arrival unacknowledged")
			w.Terminate()
			return err
		}
		if postgresBodies || !errors.Is(err, repository.ErrArrivalOutboxUnsupported) {
			if err == nil && complaint != nil && w.OnComplaint != nil {
				w.OnComplaint()
			}
			return err
		}
		log.Warn().Str("email_id", w.ID.String()).Msg("sync: legacy arrival publication; upgrade backend and consumer before workers for crash durability")
		nodeevidence.Emit(nodeevidence.LegacyArrival, w.ID, 0, 1)
	}
	if err := w.EmailMessageMapRepository.Add(ctx, mapping); err != nil {
		return err
	}
	err = w.onEvent(models.JobEventTypeNewEmail, arrival)
	if err != nil {
		// The entry would mark a message that never reached the unibox as
		// known, and every later pass would skip it; drop it so it is re-offered.
		if derr := w.EmailMessageMapRepository.Del(ctx, w.UserID, w.ID, mapKey, data.ID); derr != nil {
			log.Warn().Err(derr).Str("email_id", w.ID.String()).Msg("sync: map entry for an unpublished message not removed; retried next pass")
			if w.unmapPending == nil {
				w.unmapPending = map[string]uuid.UUID{}
			}
			w.unmapPending[mapKey] = data.ID
		}
		return err
	}

	// Reports go out only once the arrival is published, so a message
	// re-offered after a failed publish does not apply its report twice.
	if bounce != nil {
		_ = w.onEvent(models.JobEventTypeInboundBounce, bounce)
	}
	if complaint != nil && w.onEvent(models.JobEventTypeInboundComplaint, complaint) == nil && w.OnComplaint != nil {
		w.OnComplaint()
	}
	return nil
}

// retryUnmap removes the map entries a failed publish could not, and reports
// whether none is left. A pass must not run while one is: it would read that
// message as known and move its cursor past it.
func (w *WMail) retryUnmap(ctx context.Context) bool {
	for key, id := range w.unmapPending {
		if err := w.EmailMessageMapRepository.Del(ctx, w.UserID, w.ID, key, id); err != nil {
			nodeevidence.Emit(nodeevidence.MessageDeferred, w.ID, evidenceHTTPStatus(err), 1)
			log.Warn().Err(err).Str("email_id", w.ID.String()).Msg("sync: map entry for an unpublished message still not removed; pass skipped")
			return false
		}
		delete(w.unmapPending, key)
	}
	return true
}

// capBody bounds a stored body part at MaxEmailBodySize. IMAP already reads
// at most that much off the wire; Gmail and Graph hand over whole bodies, so
// without this an oversized message stored unbounded on those providers.
func capBody(s string) string {
	if len(s) <= config.MaxEmailBodySize {
		return s
	}
	return s[:config.MaxEmailBodySize]
}
