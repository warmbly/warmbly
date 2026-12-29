package email

import (
	"context"
	"fmt"
	"github.com/warmbly/warmbly/internal/app/mailpush"
	"maps"
	"math/rand"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/app/instancesettings"
	"github.com/warmbly/warmbly/internal/app/mailcred"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
	"golang.org/x/oauth2"
)

// WireGraphDelta attaches the Graph delta-cursor repository so the reconciler can
// seed a Graph mailbox's saved per-folder cursors when (re)loading it. Optional;
// when unset, Graph mailboxes recover from empty on load.
// WirePush attaches the provider push settings each ADD_EMAIL carries. Optional;
// when unset every mailbox polls.
func (s *emailService) WirePush(settings *mailpush.Settings) {
	s.push = settings
}

func (s *emailService) WireGraphDelta(repo repository.EmailGraphDeltaRepository) {
	s.graphDelta = repo
}

// WireEmailHistoryID attaches the Gmail history-cursor repository, the Google
// counterpart of WireGraphDelta. Optional; when unset, a reloaded Gmail mailbox
// falls back to the legacy email_accounts.last_id column.
func (s *emailService) WireEmailHistoryID(repo repository.EmailHistoryIDRepository) {
	s.historyID = repo
}

// reconcileRepublishInterval is how often the safety net re-ships a mailbox
// that nothing else changed. A new placement, a move and a dead worker are
// acted on within one tick; onboarding and a worker's boot reload ship at once.
// Each mailbox's turn is spread across the interval, because re-shipping the
// whole fleet in one tick queued hundreds of commands on every worker at once.
const reconcileRepublishInterval = 30 * time.Minute

// reconcileEntry is what the reconciler remembers about one mailbox.
type reconcileEntry struct {
	worker uuid.UUID
	next   time.Time
}

// StartWorkerReconciler periodically ensures every active mailbox is assigned to
// a worker and loaded onto it. Workers hold accounts in memory only, so this is
// what makes onboarding, worker restarts, and reassignment converge.
// PublishAddEmail is idempotent worker-side, so a republish is always safe.
func (s *emailService) StartWorkerReconciler(ctx context.Context, interval time.Duration) {
	seen := map[uuid.UUID]reconcileEntry{}
	s.reconcileWorkerAccounts(ctx, seen)

	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			s.reconcileWorkerAccounts(ctx, seen)
		}
	}
}

// spreadTurn is a random point in the second half of the interval, so turns never bunch up again.
func spreadTurn(now time.Time) time.Time {
	half := int64(reconcileRepublishInterval / 2)
	return now.Add(time.Duration(half + rand.Int63n(half)))
}

func (s *emailService) reconcileWorkerAccounts(ctx context.Context, seen map[uuid.UUID]reconcileEntry) {
	rows, err := s.emailRepository.ListActiveWorkerAccounts(ctx)
	if err != nil {
		log.Warn().Err(err).Msg("worker reconciler: list active accounts failed")
		return
	}
	live := map[uuid.UUID]bool{}
	isLive := func(id uuid.UUID) bool {
		v, ok := live[id]
		if !ok {
			v = true
			if s.workerAssignment != nil {
				if ok, err := s.workerAssignment.IsWorkerLive(ctx, id); err == nil {
					v = ok
				}
			}
			live[id] = v
		}
		return v
	}
	now := time.Now()
	for _, r := range reconcileDue(rows, seen, now, isLive) {
		if err := s.LoadAccountOntoWorker(ctx, r.ID); err != nil {
			log.Warn().Err(err).Str("email_id", r.ID.String()).Msg("worker reconciler: load account failed")
			// Remembered as due, or a mailbox the failed load placed is taken for shipped and waits for its spread turn.
			entry := reconcileEntry{next: now}
			if r.WorkerID != nil {
				entry.worker = *r.WorkerID
			}
			seen[r.ID] = entry
			continue
		}
		// The load may have placed or moved it; remember where it went, or the next tick ships it again.
		var worker uuid.UUID
		if w, xerr := s.emailRepository.GetWorkerID(ctx, r.ID); xerr == nil && w != nil {
			worker = *w
		} else if r.WorkerID != nil {
			worker = *r.WorkerID
		}
		seen[r.ID] = reconcileEntry{worker: worker, next: spreadTurn(now)}
	}
}

// reconcileDue picks the mailboxes to ship this tick: at once when unplaced,
// on a dead worker or moved, otherwise when their spread-out turn comes. It
// also schedules first sightings and forgets mailboxes that are gone.
func reconcileDue(rows []repository.MailboxAssignment, seen map[uuid.UUID]reconcileEntry, now time.Time, isLive func(uuid.UUID) bool) []repository.MailboxAssignment {
	var due []repository.MailboxAssignment
	active := make(map[uuid.UUID]struct{}, len(rows))
	for _, r := range rows {
		active[r.ID] = struct{}{}
		entry, known := seen[r.ID]
		urgent := r.WorkerID == nil || !isLive(*r.WorkerID) || (known && entry.worker != *r.WorkerID)
		switch {
		case urgent:
		case !known:
			// First sight since boot: onboarding or the worker's boot reload
			// already shipped it, so its safety-net turn is spread out.
			seen[r.ID] = reconcileEntry{worker: *r.WorkerID, next: now.Add(time.Duration(rand.Int63n(int64(reconcileRepublishInterval))))}
			continue
		case now.Before(entry.next):
			continue
		}
		due = append(due, r)
	}
	for id := range seen {
		if _, ok := active[id]; !ok {
			delete(seen, id)
		}
	}
	return due
}

// workerReloadTimeout bounds one reload pass; a full worker is a thousand or more mailboxes loaded one by one.
const workerReloadTimeout = 10 * time.Minute

// workerReloadRetries is how many times what a pass failed to ship is retried; then the reconciler's turn is the safety net.
const workerReloadRetries = 3

// workerReloadRetryWait is the pause before the first retry, doubling for each one after it.
const workerReloadRetryWait = 15 * time.Second

// workerReload is what one worker has asked for and not yet been given: everything, or the named mailboxes.
type workerReload struct {
	running bool
	full    bool
	ids     map[uuid.UUID]struct{}
	// retryFull and retryIDs are what failed to ship and waits for the armed retry; fresh requests never wait with them.
	retryFull bool
	retryIDs  map[uuid.UUID]struct{}
	armed     bool
	// retries counts the retries armed since a pass last left nothing waiting.
	retries int
}

// RequestWorkerReload re-ships a worker's mailboxes in the background: all of them when it booted, else the named ones.
// One pass runs per worker at a time and requests arriving meanwhile join the next, so a worker that keeps asking
// cannot stack reloads of its whole inventory on top of each other.
func (s *emailService) RequestWorkerReload(workerID uuid.UUID, full bool, ids []uuid.UUID) {
	if !full && len(ids) == 0 {
		return
	}
	s.reloadMu.Lock()
	if s.reloads == nil {
		s.reloads = make(map[uuid.UUID]*workerReload)
	}
	r := s.reloads[workerID]
	if r == nil {
		r = &workerReload{ids: make(map[uuid.UUID]struct{}), retryIDs: make(map[uuid.UUID]struct{})}
		s.reloads[workerID] = r
	}
	r.full = r.full || full
	for _, id := range ids {
		r.ids[id] = struct{}{}
	}
	start := !r.running
	r.running = true
	s.reloadMu.Unlock()
	if start {
		go s.runWorkerReloads(workerID, r)
	}
}

func (s *emailService) runWorkerReloads(workerID uuid.UUID, r *workerReload) {
	for {
		s.reloadMu.Lock()
		full, ids := r.full, r.ids
		if !full && len(ids) == 0 {
			r.running = false
			if !r.armed {
				delete(s.reloads, workerID)
			}
			s.reloadMu.Unlock()
			return
		}
		r.full, r.ids = false, make(map[uuid.UUID]struct{})
		s.reloadMu.Unlock()

		ctx, cancel := context.WithTimeout(context.Background(), workerReloadTimeout)
		unreached, failed, listed := s.reloadWorkerAccounts(ctx, workerID, full, ids)
		cancel()
		s.reloadMu.Lock()
		// A pass that ran out of time leaves the rest for the next one.
		for _, id := range unreached {
			r.ids[id] = struct{}{}
		}
		r.settle(full, ids, failed, listed)
		if wait, ok := r.armRetry(); ok {
			time.AfterFunc(wait, func() { s.retryWorkerReload(workerID, r) })
		}
		s.reloadMu.Unlock()
	}
}

// retryWorkerReload puts what waited for the retry back in line, joining a pass that is already running.
func (s *emailService) retryWorkerReload(workerID uuid.UUID, r *workerReload) {
	s.reloadMu.Lock()
	r.armed = false
	r.full = r.full || r.retryFull
	maps.Copy(r.ids, r.retryIDs)
	r.retryFull = false
	clear(r.retryIDs)
	start := !r.running
	r.running = true
	s.reloadMu.Unlock()
	if start {
		s.runWorkerReloads(workerID, r)
	}
}

// settle records what a pass left to retry and forgets what it shipped. The caller holds reloadMu.
func (r *workerReload) settle(full bool, ids map[uuid.UUID]struct{}, failed []uuid.UUID, listed bool) {
	if !listed {
		r.retryFull = r.retryFull || full
		maps.Copy(r.retryIDs, ids)
		return
	}
	if full {
		r.retryFull = false
		clear(r.retryIDs)
	}
	for id := range ids {
		delete(r.retryIDs, id)
	}
	for _, id := range failed {
		r.retryIDs[id] = struct{}{}
	}
}

// armRetry returns the pause before the next retry, or false when nothing waits, one is armed or the retries ran out.
// The caller holds reloadMu.
func (r *workerReload) armRetry() (time.Duration, bool) {
	if !r.retryFull && len(r.retryIDs) == 0 {
		r.retries = 0
		return 0, false
	}
	if r.armed {
		return 0, false
	}
	if r.retries >= workerReloadRetries {
		r.retryFull, r.retries = false, 0
		clear(r.retryIDs)
		return 0, false
	}
	wait := workerReloadRetryWait << r.retries
	r.retries++
	r.armed = true
	return wait, true
}

// reloadWorkerAccounts publishes the active mailboxes assigned to workerID back onto it: all of them, or those in only.
// It returns the mailboxes it did not get to before ctx ran out, those whose load failed, and whether the list was read.
func (s *emailService) reloadWorkerAccounts(ctx context.Context, workerID uuid.UUID, full bool, only map[uuid.UUID]struct{}) (unreached, failed []uuid.UUID, listed bool) {
	assigned, err := s.emailRepository.ListActiveAccountsByWorker(ctx, workerID)
	if err != nil {
		log.Warn().Err(err).Str("worker_id", workerID.String()).Msg("worker boot reload: list accounts failed")
		return nil, nil, false
	}
	ids := assigned
	if !full {
		// A worker may name only mailboxes placed on it.
		ids = ids[:0:0]
		for _, id := range assigned {
			if _, ok := only[id]; ok {
				ids = append(ids, id)
			}
		}
	}
	loaded := 0
	for i, id := range ids {
		if ctx.Err() != nil {
			unreached = append(unreached, ids[i:]...)
			break
		}
		if err := s.LoadAccountOntoWorker(ctx, id); err != nil {
			if ctx.Err() != nil {
				unreached = append(unreached, ids[i:]...)
				break
			}
			log.Warn().Err(err).Str("email_id", id.String()).Str("worker_id", workerID.String()).Msg("worker boot reload: load account failed")
			failed = append(failed, id)
			continue
		}
		loaded++
	}
	if len(ids) > 0 {
		log.Info().Str("worker_id", workerID.String()).Bool("full", full).Int("loaded", loaded).Int("requested", len(ids)).Int("unreached", len(unreached)).Int("failed", len(failed)).Int("assigned", len(assigned)).Msg("worker boot reload: mailboxes re-shipped")
	}
	return unreached, failed, true
}

// loadAccountBestEffort loads a freshly onboarded account onto its worker without
// blocking or failing the onboarding response; the reconciler is the safety net.
func (s *emailService) loadAccountBestEffort(ctx context.Context, accountID uuid.UUID) {
	if err := s.LoadAccountOntoWorker(ctx, accountID); err != nil {
		log.Warn().Err(err).Str("email_id", accountID.String()).Msg("initial account load onto worker failed")
	}
}

// LoadAccountOntoWorker assigns a worker if the account has none, rebuilds the
// account's decrypted credentials into an AddWorkerEmail payload, and publishes
// it so the worker loads the account into memory. Safe to call repeatedly, and
// a no-op for a mailbox that is not active.
func (s *emailService) LoadAccountOntoWorker(ctx context.Context, accountID uuid.UUID) error {
	acc, xerr := s.emailRepository.GetByID(ctx, accountID)
	if xerr != nil {
		return xerr
	}
	if acc == nil {
		return nil
	}
	// A mailbox that is not active must never be shipped to a worker. The
	// reconciler reads the active list a tick before it publishes, so without
	// this it can put back a mailbox that was deactivated in between and undo
	// the removal the consumer just sent.
	if acc.Status != "active" {
		return nil
	}
	// A mailbox a linked instance executes has no credential here and never goes to a worker.
	if probe, ok := s.emailRepository.(interface {
		InstanceExecuted(context.Context, uuid.UUID) (bool, error)
	}); ok {
		if executed, err := probe.InstanceExecuted(ctx, acc.ID); err != nil {
			return err
		} else if executed {
			return nil
		}
	}
	// A delegated mailbox without its grant (it arrived in an archive, or the grant
	// went) has nothing to sign in with; it waits inactive until the domain is
	// connected again, which relinks and reactivates it.
	if acc.AuthMethod == models.MailAuthDelegated && acc.DomainGrantID == nil {
		if xerr := s.emailRepository.SetStatus(ctx, acc.ID, "inactive"); xerr != nil {
			return xerr
		}
		return nil
	}

	workerID, rerr := s.releaseDeadWorker(ctx, acc.ID, acc.WorkerID)
	if rerr != nil {
		return rerr
	}

	if workerID == nil {
		// No worker yet: assign one now (OAuth onboarding never assigned).
		if acc.OrganizationID == nil || s.workerAssignment == nil {
			log.Warn().
				Str("email_id", acc.ID.String()).
				Bool("has_org", acc.OrganizationID != nil).
				Msg("cannot load mailbox onto a worker: missing organization or assignment service; account will not send or sync")
			return nil
		}
		assigned, err := s.workerAssignment.AssignWorkerToEmail(ctx, acc.ID, *acc.OrganizationID)
		if err != nil {
			return err
		}
		workerID = assigned
	}
	if workerID == nil {
		return nil
	}

	payload, err := s.buildAddWorkerEmail(ctx, acc)
	if err != nil {
		return err
	}
	if payload == nil {
		return nil
	}
	return s.publisher.PublishAddEmail(ctx, *workerID, payload)
}

// dropFromWorker tells the worker holding a mailbox to drop it from memory,
// the same removal the consumer sends when a provider error deactivates one.
// Workers hold accounts in memory and only filter on status at startup, so
// without this a disabled or disconnected mailbox syncs until that worker
// restarts. A send already dispatched is answered with EMAIL_FAILED, which
// walks its reservation back.
//
// The assignment is read on its own because the row an update returns carries
// no worker_id, which is what made the consumer's removal unreachable in #218.
func (s *emailService) dropFromWorker(ctx context.Context, userID string, accountID uuid.UUID) *errx.Error {
	if s.publisher == nil {
		return nil
	}

	workerID, xerr := s.emailRepository.GetWorkerID(ctx, accountID)
	if xerr != nil {
		return xerr
	}
	if workerID == nil {
		return nil
	}

	remove := &models.RemoveWorkerEmail{
		UserID:  userID,
		EmailID: accountID.String(),
	}
	if source, ok := s.emailRepository.(repository.WarmupDisconnectSource); ok {
		account, aerr := s.emailRepository.GetByID(ctx, accountID)
		if aerr != nil {
			log.Warn().Err(aerr).Str("email_id", accountID.String()).Msg("pre-disconnect mailbox lookup failed")
		} else if account != nil {
			remove.WarmupPlacement, remove.WarmupFolder = account.WarmupFiling()
			if remove.WarmupPlacement != models.WarmupPlacementInbox {
				ids, err := source.WarmupDisconnectMessageIDs(ctx, accountID, 200)
				if err != nil {
					log.Warn().Err(err).Str("email_id", accountID.String()).Msg("pre-disconnect warmup lookup failed")
				} else {
					remove.WarmupMessageIDs = ids
				}
			}
		}
	}
	if err := s.publisher.PublishRemoveEmail(ctx, *workerID, remove); err != nil {
		log.Warn().Err(err).
			Str("email_id", accountID.String()).
			Str("worker_id", workerID.String()).
			Msg("could not tell the worker to drop the mailbox")
		return errx.ErrEmailWorkerUnreachable
	}
	return nil
}

// releaseDeadWorker returns the worker a mailbox should load onto, releasing it
// first when the one it holds can no longer receive anything.
//
// A worker that has stopped heartbeating cannot be sent to, so a mailbox still
// pointing at one is stranded: every send fails with "email account not found
// in worker" and nothing re-places it, because assignment previously ran only
// when worker_id was NULL.
//
// That is routine rather than exotic. A worker started without WORKER_ID mints
// a fresh UUID on every boot, so each `docker compose up -d worker` leaves the
// previous row behind with its mailboxes still attached.
//
// Returning the current worker unchanged on a lookup failure is deliberate: a
// database blip must not churn placements, because moving a mailbox changes the
// IP it sends from.
func (s *emailService) releaseDeadWorker(ctx context.Context, accountID uuid.UUID, current *uuid.UUID) (*uuid.UUID, error) {
	if current == nil || s.workerAssignment == nil {
		return current, nil
	}

	live, err := s.workerAssignment.IsWorkerLive(ctx, *current)
	if err != nil {
		log.Warn().Err(err).Str("email_id", accountID.String()).
			Msg("could not check worker liveness; keeping the current assignment")
		return current, nil
	}
	if live {
		return current, nil
	}

	log.Info().
		Str("email_id", accountID.String()).
		Str("worker_id", current.String()).
		Msg("assigned worker is gone; releasing the mailbox so it can be placed on a live worker")
	if err := s.workerAssignment.UnassignWorkerFromEmail(ctx, accountID); err != nil {
		return nil, err
	}
	return nil, nil
}

type addWorkerEmailPreload struct {
	syncData  *models.AddWorkerEmailSyncData
	historyID uint64
	delta     map[string]string
	mailboxes []models.Mailbox
	managed   bool
	push      *models.AddWorkerEmailPushData
}

// preloadAddWorkerEmail reads everything that needs its own connection, so the transport snapshot never waits on the pool while holding one.
func (s *emailService) preloadAddWorkerEmail(ctx context.Context, snapshots repository.EmailTransportSnapshot, acc *models.Email) (*addWorkerEmailPreload, error) {
	userID, err := uuid.Parse(acc.UserID)
	if err != nil {
		return nil, err
	}
	syncData, err := s.syncDataFor(ctx, acc.ID, acc.OrganizationID, false)
	if err != nil {
		return nil, err
	}
	p := &addWorkerEmailPreload{
		syncData: syncData,
		push:     s.push.For(ctx, acc.ID, models.InboxProvider(acc.Provider), acc.AuthMethod),
	}
	switch models.InboxProvider(acc.Provider) {
	case models.InboxProviderGoogle:
		p.historyID = s.lastHistoryFor(ctx, userID, acc.ID, nil)
	case models.InboxProviderOutlook:
		p.delta, err = s.deltaLinksFor(ctx, userID, acc.ID)
		if err != nil {
			return nil, err
		}
	case models.InboxProviderSMTPIMAP:
		p.mailboxes = s.mailboxesFor(ctx, userID, acc.ID)
	}
	if acc.AuthMethod != models.MailAuthDelegated && s.cloudLink != nil {
		if link, err := s.cloudLink.GetByAccount(ctx, acc.ID); err == nil && link != nil {
			p.managed = link.Managed
		}
	}
	if acc.AuthMethod != models.MailAuthDelegated && !p.managed && acc.OrganizationID != nil {
		uses, err := snapshots.CredentialsUseOrganizationKey(ctx, acc.ID)
		if err != nil {
			return nil, fmt.Errorf("mailbox credential key lookup: %w", err)
		}
		if uses {
			// Opening the credentials inside the snapshot then finds the key in memory.
			if _, err := s.mailCreds.Cipher(ctx, *acc.OrganizationID); err != nil {
				return nil, fmt.Errorf("organization key for mailbox credentials: %w", err)
			}
		}
	}
	return p, nil
}

func (s *emailService) buildAddWorkerEmail(ctx context.Context, acc *models.Email) (*models.AddWorkerEmail, error) {
	payload, err := s.readAddWorkerEmail(ctx, acc)
	if err != nil || payload == nil || payload.Brokered {
		return payload, err
	}
	if err := s.sealForWorker(ctx, payload); err != nil {
		return nil, err
	}
	return payload, nil
}

func (s *emailService) readAddWorkerEmail(ctx context.Context, acc *models.Email) (*models.AddWorkerEmail, error) {
	if snapshots, ok := s.emailRepository.(repository.EmailTransportSnapshot); ok {
		preload, err := s.preloadAddWorkerEmail(ctx, snapshots, acc)
		if err != nil {
			return nil, err
		}
		var payload *models.AddWorkerEmail
		err = snapshots.WithTransportSnapshot(ctx, func(repo repository.EmailRepository) error {
			current, xerr := repo.GetByID(ctx, acc.ID)
			if xerr != nil {
				return xerr
			}
			if current == nil || current.Status != "active" {
				return nil
			}
			if current.TransportGeneration != acc.TransportGeneration || current.Provider != acc.Provider || current.UserID != acc.UserID || current.AuthMethod != acc.AuthMethod {
				return fmt.Errorf("mailbox changed while preparing worker load")
			}
			var err error
			payload, err = s.buildAddWorkerEmailSnapshot(ctx, current, repo, preload)
			return err
		})
		return payload, err
	}
	return s.buildAddWorkerEmailSnapshot(ctx, acc, s.emailRepository, nil)
}

func (s *emailService) buildAddWorkerEmailSnapshot(ctx context.Context, acc *models.Email, repo repository.EmailRepository, preload *addWorkerEmailPreload) (*models.AddWorkerEmail, error) {
	userID, err := uuid.Parse(acc.UserID)
	if err != nil {
		return nil, err
	}
	first, last := splitName(acc.Name)
	provider := models.InboxProvider(acc.Provider)

	saveToSent := acc.SaveToSent
	var push *models.AddWorkerEmailPushData
	var sync *models.AddWorkerEmailSyncData
	if preload != nil {
		folders, xerr := repo.GetSyncSkipFolders(ctx, acc.ID)
		if xerr != nil {
			return nil, fmt.Errorf("sync skip folders lookup: %w", xerr)
		}
		copy := *preload.syncData
		copy.Policy.SkipFolders = folders
		sync = &copy
		push = preload.push
	} else {
		var err error
		sync, err = s.syncDataFor(ctx, acc.ID, acc.OrganizationID, true)
		if err != nil {
			return nil, err
		}
		push = s.push.For(ctx, acc.ID, provider, acc.AuthMethod)
	}
	out := &models.AddWorkerEmail{
		TransportGeneration: acc.TransportGeneration,
		ID:                  acc.ID,
		UserID:              userID,
		OrganizationID:      acc.OrganizationID,
		Email:               acc.Email,
		FirstName:           first,
		LastName:            last,
		Type:                provider,
		Sync:                sync,
		// Only SMTP/IMAP acts on this; Gmail and Graph file their own copy.
		SaveToSent: &saveToSent,
		Push:       push,
	}
	if provider == models.InboxProviderOutlook {
		var links map[string]string
		if preload != nil {
			links = preload.delta
		} else {
			var err error
			links, err = s.deltaLinksFor(ctx, userID, acc.ID)
			if err != nil {
				return nil, err
			}
		}
		out.Graph = &models.AddWorkerEmailGraphData{DeltaLinks: links}
	}

	// A mailbox under an administrator's grant has no stored credential
	// either; the worker draws tokens the control plane mints per use.
	if acc.AuthMethod == models.MailAuthDelegated {
		d, xerr := repo.GetDelegation(ctx, acc.ID)
		if xerr != nil {
			return nil, xerr
		}
		if d == nil {
			return nil, nil
		}
		out.Brokered = true
		switch provider {
		case models.InboxProviderGoogle:
			out.Google = &models.AddWorkerEmailGoogleData{LastHistoryID: s.workerHistoryID(ctx, userID, acc, preload)}
		case models.InboxProviderOutlook:
			out.Graph.User = d.Subject
		default:
			return nil, nil
		}
		return out, nil
	}

	// A managed mailbox has no local credential; the worker draws brokered tokens.
	if s.cloudLink != nil {
		managed := preload != nil && preload.managed
		if preload == nil {
			m, err := s.cloudLink.GetByAccount(ctx, acc.ID)
			managed = err == nil && m != nil && m.Managed
		}
		if managed {
			out.Brokered = true
			switch provider {
			case models.InboxProviderGoogle:
				out.Google = &models.AddWorkerEmailGoogleData{LastHistoryID: s.workerHistoryID(ctx, userID, acc, preload)}
			case models.InboxProviderOutlook:
				// The checkpoint was loaded before selecting the token owner.
			default:
				return nil, nil
			}
			return out, nil
		}
	}

	switch provider {
	case models.InboxProviderGoogle:
		creds, cerr := repo.GetOAuthCredentials(ctx, acc.ID)
		if cerr != nil {
			return nil, cerr
		}
		out.Google = &models.AddWorkerEmailGoogleData{
			LastHistoryID:  s.workerHistoryID(ctx, userID, acc, preload),
			FullMailAccess: models.FullMailAccess(creds.GrantedScopes),
		}
		// Only the backend holds a workspace client's secret, so it refreshes that grant.
		if creds.OAuthAppID != nil {
			out.Brokered = true
			// Gmail watches only a topic in the client's own Google project.
			if out.Push != nil {
				out.Push.GmailTopic = ""
			}
			return out, nil
		}
		out.Google.Token = oauthToken(creds)
	case models.InboxProviderOutlook:
		creds, cerr := repo.GetOAuthCredentials(ctx, acc.ID)
		if cerr != nil {
			return nil, cerr
		}
		if creds.OAuthAppID != nil {
			out.Brokered = true
			return out, nil
		}
		out.Graph.Token = oauthToken(creds)
	case models.InboxProviderSMTPIMAP:
		creds, cerr := repo.GetSMTPCredentials(ctx, acc.ID)
		if cerr != nil {
			return nil, cerr
		}
		out.ImapSync = true
		out.SmtpImap = &models.AddWorkerEmailSmtpImapData{
			Credentials: &models.SmtpImap{
				SMTP: &models.Service{Host: creds.SMTPHost, Port: creds.SMTPPort, Username: creds.SMTPUser, Password: creds.SMTPPassword, Security: creds.SMTPSecurity, TLSUnverified: creds.SMTPTLSUnverified, TLSPin: creds.SMTPTLSPin},
				IMAP: &models.Service{Host: creds.IMAPHost, Port: creds.IMAPPort, Username: creds.IMAPUser, Password: creds.IMAPPassword, Security: creds.IMAPSecurity, TLSUnverified: creds.IMAPTLSUnverified, TLSPin: creds.IMAPTLSPin},
			},
			Mailboxes: s.workerMailboxes(ctx, userID, acc, preload),
		}
	default:
		return nil, nil
	}

	return out, nil
}

// sealForWorker seals the payload's credentials once every worker can open them. A key it cannot reach fails the publish; the reconciler retries.
func (s *emailService) sealForWorker(ctx context.Context, out *models.AddWorkerEmail) error {
	hasOrg := out.OrganizationID != nil && *out.OrganizationID != uuid.Nil
	if s.mailDelivery != mailcred.DeliverySealed && (!hasOrg || !s.mailCreds.SealsForOrganizations()) {
		return nil
	}
	if s.mailCreds == nil {
		return mailcred.ErrNoKey
	}
	key, err := mailcred.NewDeliveryKey(ctx, s.mailCreds.Orgs, out.OrganizationID, out.ID)
	if err != nil {
		return fmt.Errorf("delivery key for worker payload: %w", err)
	}
	return key.SealAddEmail(ctx, out)
}

func (s *emailService) workerHistoryID(ctx context.Context, userID uuid.UUID, acc *models.Email, preload *addWorkerEmailPreload) uint64 {
	if preload == nil {
		return s.lastHistoryFor(ctx, userID, acc.ID, acc.LastID)
	}
	if preload.historyID > 0 {
		return preload.historyID
	}
	if acc.LastID != nil && *acc.LastID > 0 {
		return uint64(*acc.LastID)
	}
	return 0
}

func (s *emailService) workerMailboxes(ctx context.Context, userID uuid.UUID, acc *models.Email, preload *addWorkerEmailPreload) []models.Mailbox {
	if preload != nil {
		return preload.mailboxes
	}
	return s.mailboxesFor(ctx, userID, acc.ID)
}

// lastHistoryFor is the Gmail checkpoint a (re)loaded mailbox resumes from.
//
// The consumer writes every checkpoint to email_history_ids. This used to read
// email_accounts.last_id instead, which nothing writes, so the column is always
// NULL and every worker restart handed the mailbox a zero cursor. That silently
// re-bootstraps to Gmail's current historyId and skips everything that arrived
// since the last sync, unrecoverably: the history API only walks forward from
// the id it is given.
//
// legacyLastID stays as a fallback for rows carrying a value from before the
// checkpoint table existed.
func (s *emailService) lastHistoryFor(ctx context.Context, userID, emailID uuid.UUID, legacyLastID *int64) uint64 {
	if s.historyID != nil {
		if saved, err := s.historyID.Get(ctx, userID, emailID); err == nil && saved != nil && saved.HistoryID > 0 {
			return saved.HistoryID
		}
	}
	if legacyLastID != nil && *legacyLastID > 0 {
		return uint64(*legacyLastID)
	}
	return 0
}

// syncDataFor resolves the fair-use policy the mailbox syncs under and the
// state a previous worker left behind. Policy comes from instance settings
// (compiled defaults when none are wired), so an operator's change applies at
// the next load: onboarding, reassignment, or the reconciler's republish.
func (s *emailService) syncDataFor(ctx context.Context, emailID uuid.UUID, orgID *uuid.UUID, readFolders bool) (*models.AddWorkerEmailSyncData, error) {
	budget := instancesettings.DefaultSync()
	if s.syncBudget != nil {
		budget = s.syncBudget.SyncBudget(ctx)
	}
	data := &models.AddWorkerEmailSyncData{
		Policy: models.SyncPolicy{
			BackfillDays:     budget.BackfillDays,
			BackfillMessages: budget.BackfillMessages,
			DailyMessages:    budget.DailyMessagesPerMailbox,
			OrgDailyMessages: budget.DailyMessagesPerOrg,
			FullCheckSeconds: int(s.fullCheckInterval(ctx, budget, orgID) / time.Second),
		},
	}
	// The skip list is part of the policy a republish replaces on the loaded
	// mailbox, so a failed read cannot fall back to "skip nothing": that
	// would have the worker baseline and import the excluded folders until
	// the next republish. The load fails instead and the reconciler retries.
	if readFolders {
		skip, xerr := s.emailRepository.GetSyncSkipFolders(ctx, emailID)
		if xerr != nil {
			return nil, fmt.Errorf("sync skip folders lookup: %w", xerr)
		}
		data.Policy.SkipFolders = skip
	}
	// A pool-linked mailbox is a warmup-only mirror: no history import.
	if s.poolLink != nil {
		if linked, err := s.poolLink.GetMailboxByAccount(ctx, emailID); err == nil && linked != nil {
			data.Policy.BackfillDays = 1
			data.Policy.BackfillMessages = 25
			data.Policy.FullCheckSeconds = config.SyncFullCheckFastSeconds
		}
	}
	// A seed receives every workspace's test copies, so the per-mailbox budget
	// that fits one person's mail would defer them past the classify window.
	// It never needs its history.
	if s.seedScope != nil {
		if scope, err := s.seedScope.SeedScope(ctx, emailID); err == nil && scope != "" {
			data.Policy.DailyMessages = max(data.Policy.DailyMessages, config.PlacementSeedDailySyncMessages)
			data.Policy.OrgDailyMessages = max(data.Policy.OrgDailyMessages, config.PlacementSeedDailySyncMessages)
			data.Policy.BackfillDays = 1
			data.Policy.BackfillMessages = 25
			data.Policy.FullCheckSeconds = config.SyncFullCheckFastSeconds
		}
	}
	if s.syncState != nil {
		saved, err := s.syncState.Get(ctx, emailID)
		if err != nil {
			return nil, fmt.Errorf("sync state lookup: %w", err)
		}
		data.State = saved
	}
	return data, nil
}

// mailboxesFor is the IMAP folder state (name, UIDVALIDITY, HIGHESTMODSEQ)
// the consumer saved from UPDATE_MAILBOX events. Nil when nothing is saved
// or the repository is not wired, which the worker treats as a first sight.
func (s *emailService) mailboxesFor(ctx context.Context, userID, emailID uuid.UUID) []models.Mailbox {
	if s.mailboxes == nil {
		return nil
	}
	saved, err := s.mailboxes.ListMailboxes(ctx, userID, emailID)
	if err != nil {
		log.Warn().Err(err).Str("email_id", emailID.String()).Msg("mailbox folder state lookup failed; worker re-baselines")
		return nil
	}
	return saved
}

func (s *emailService) deltaLinksFor(ctx context.Context, userID, emailID uuid.UUID) (map[string]string, error) {
	if s.graphDelta == nil {
		return nil, nil
	}
	links, err := s.graphDelta.Get(ctx, userID, emailID)
	if err != nil {
		return nil, fmt.Errorf("graph checkpoint lookup: %w", err)
	}
	return links, nil
}

func oauthToken(c *repository.OAuthCredentials) *oauth2.Token {
	return &oauth2.Token{
		AccessToken:  c.AccessToken,
		RefreshToken: c.RefreshToken,
		Expiry:       c.ExpiresAt,
		TokenType:    "Bearer",
	}
}

func splitName(name string) (firstName, lastName string) {
	name = strings.TrimSpace(name)
	if name == "" {
		return "", ""
	}
	parts := strings.SplitN(name, " ", 2)
	if len(parts) == 1 {
		return parts[0], ""
	}
	return parts[0], strings.TrimSpace(parts[1])
}
