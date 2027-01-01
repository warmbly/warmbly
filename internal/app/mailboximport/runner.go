package mailboximport

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/mailcause"
	"github.com/warmbly/warmbly/internal/pkg/mailhost"
	"github.com/warmbly/warmbly/internal/pkg/mailvendor"
	"github.com/warmbly/warmbly/internal/pkg/typesafe"
	"github.com/warmbly/warmbly/internal/repository"
)

// A committed mailbox gets another retry budget for finishing its settings.
const maxAttempts = 3

// Kick wakes the runner now instead of at its next tick.
func (s *Service) Kick() {
	select {
	case s.kick <- struct{}{}:
	default:
	}
}

// Start runs the import loop until ctx ends, plus the slower upkeep loops. It
// returns only once the pass in progress has finished or handed back its rows.
func (s *Service) Start(ctx context.Context) {
	defer close(s.stopped)
	go jobrun.Loop(ctx, "mailbox_import_upkeep", time.Minute, true, func(ctx context.Context) error {
		s.reconcileSignins(ctx)
		s.resumeVendorAuthorizations(ctx)
		s.resumeGrantedSignins(ctx)
		s.classifyHosts(ctx)
		if err := s.repo.SettleOrphans(ctx); err != nil {
			return err
		}
		return s.repo.PurgeExpired(ctx, config.MailboxImportRetentionDays)
	})

	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		s.pass(ctx)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		case <-s.kick:
		}
	}
}

// pass works claimed rows until none are left, then closes finished imports.
// Once ctx ends (a deploy or restart) nothing new is claimed, a row still
// waiting for a slot is handed back at once, and rows already connecting finish
// on a context the shutdown does not cancel, so a deploy loses no work.
func (s *Service) pass(ctx context.Context) {
	work := context.WithoutCancel(ctx)
	lease := time.Duration(config.MailboxImportLeaseSeconds) * time.Second
	hostSlots := map[string]chan struct{}{}
	var hostMu sync.Mutex
	slot := func(host string) chan struct{} {
		hostMu.Lock()
		defer hostMu.Unlock()
		ch, ok := hostSlots[host]
		if !ok {
			ch = make(chan struct{}, config.MailboxImportPerHostConcurrency)
			hostSlots[host] = ch
		}
		return ch
	}

	for ctx.Err() == nil {
		// Claim only what can start now, so no lease runs out while a row waits for a slot.
		rows, err := s.repo.Claim(ctx, config.MailboxImportConcurrency, lease)
		if err != nil || len(rows) == 0 {
			break
		}
		var wg sync.WaitGroup
		sem := make(chan struct{}, config.MailboxImportConcurrency)
		for _, w := range rows {
			wg.Add(1)
			go func(w repository.ImportWorkRow) {
				defer wg.Done()
				defer func() {
					if rec := recover(); rec != nil {
						errs.CaptureException(fmt.Errorf("mailbox import row panic: %v", rec))
						s.finish(work, w, models.ImportRowFailed, causeInternal, causeInternal, causeInfo(causeInternal).Title, nil, true)
					}
				}()
				sem <- struct{}{}
				defer func() { <-sem }()
				hs := slot(w.MailHost)
				hs <- struct{}{}
				defer func() { <-hs }()
				if ctx.Err() != nil {
					_ = s.repo.Release(work, w.ImportID, w.Line, w.Attempts)
					return
				}
				// The lease starts now that the row has a slot; another replica may have taken it meanwhile.
				if ok, err := s.repo.Touch(work, w.ImportID, w.Line, w.Attempts, lease); err != nil || !ok {
					return
				}
				s.process(work, w)
			}(w)
		}
		wg.Wait()
		s.completeFinished(work)
	}
	s.completeFinished(work)
}

// Drain waits until the runner has stopped (ctx for Start ended and the pass in
// progress finished its rows, or handed back the ones it never started), or
// until ctx ends; false when ctx ended first.
func (s *Service) Drain(ctx context.Context) bool {
	select {
	case <-s.stopped:
		return true
	case <-ctx.Done():
		return false
	}
}

func (s *Service) completeFinished(ctx context.Context) {
	done, err := s.repo.CompleteFinished(ctx, config.MailboxImportCredentialDays)
	if err != nil {
		return
	}
	for _, f := range done {
		s.forgetDomainSetup(f.ID)
		s.publish(ctx, f.OrgID, f.ID, models.ImportCompleted, true)
		if f.CreatedBy != nil {
			s.audit(ctx, f.OrgID, *f.CreatedBy, models.AuditActionUpdate, f.ID, map[string]string{"status": models.ImportCompleted})
		}
	}
}

// process connects, updates or parks one row, and records the outcome.
func (s *Service) process(ctx context.Context, w repository.ImportWorkRow) {
	ctx = typesafe.WithUsage(ctx, "mailbox_import_errors", w.OrgID.String())
	rowCtx, cancel := context.WithTimeout(ctx, time.Duration(config.MailboxImportLeaseSeconds-10)*time.Second)
	defer cancel()

	if w.CreatedBy == nil {
		s.finish(ctx, w, models.ImportRowFailed, causeCreatorRemoved, causeCreatorRemoved, causeInfo(causeCreatorRemoved).Title, nil, true)
		return
	}
	ciph, err := s.cipher.Cipher(rowCtx, w.OrgID)
	if err != nil {
		errs.CaptureException(err)
		s.finish(ctx, w, models.ImportRowFailed, causeInternal, causeInternal, causeInfo(causeInternal).Title, nil, true)
		return
	}
	p, xerr := unseal(rowCtx, ciph, w.Payload)
	if xerr != nil {
		s.finish(ctx, w, models.ImportRowFailed, causeInternal, causeInternal, causeInfo(causeInternal).Title, nil, true)
		return
	}
	p.email, p.importID = w.Email, w.ImportID
	userID := w.CreatedBy.String()
	orgID := w.OrgID
	claim := &models.MailboxImportClaim{ImportID: w.ImportID, Line: w.Line, Attempt: w.Attempts}

	// A grant can resolve an alias to a different address. Resume the exact mailbox we saved.
	if w.AccountID == nil && w.AccountUpdated != nil {
		s.finish(ctx, w, models.ImportRowSkipped, "mailbox_removed", "", "The imported mailbox was removed.", nil, false)
		return
	}
	if w.AccountID != nil && (w.Attempts > 1 || w.AccountUpdated != nil) && w.Attempts <= 2*maxAttempts {
		acc, xerr := s.mailboxes.Get(rowCtx, orgID.String(), w.AccountID.String())
		if xerr != nil && !errors.Is(xerr, errx.ErrNotFound) {
			// Leave the checkpoint intact for the next claim.
			return
		}
		if xerr == nil && acc != nil {
			var updated bool
			if w.AccountUpdated != nil {
				updated = *w.AccountUpdated
			} else {
				// A worker from the previous release saved only the account ID.
				updated = workSettings(w, p).WarmupDays != nil || acc.CreatedAt.Before(w.ImportCreatedAt)
			}
			s.recordConnection(ctx, w, p, acc, updated)
			return
		}
		s.finish(ctx, w, models.ImportRowSkipped, "mailbox_removed", "", "The imported mailbox was removed.", nil, false)
		return
	}
	if w.Attempts > maxAttempts {
		s.finish(ctx, w, models.ImportRowFailed, causeInternal, causeInternal, "This row stopped the import worker more than once.", nil, true)
		return
	}

	existing, xerr := s.mailboxes.FindInOrganization(rowCtx, orgID, w.Email)
	if xerr != nil {
		s.finish(ctx, w, models.ImportRowFailed, causeInternal, causeInternal, causeInfo(causeInternal).Title, nil, true)
		return
	}

	// Creation time alone cannot authorize a new schedule on a retry.
	if !p.VendorBrokered && existing != nil && w.Attempts > 1 && w.AccountID == nil && w.AccountUpdated == nil && workSettings(w, p).WarmupDays == nil {
		acc, xerr := s.mailboxes.Get(rowCtx, orgID.String(), existing.ID.String())
		if xerr == nil && acc != nil && acc.CreatedAt.After(w.ImportCreatedAt) {
			s.recordConnection(ctx, w, p, acc, false)
			return
		}
	}

	if existing != nil && w.OnExisting == "skip" {
		s.finish(ctx, w, models.ImportRowSkipped, "already_connected", "", "Already in this workspace.", &existing.ID, false)
		return
	}
	if allowed, err := s.autoAddAllowed(rowCtx, w, p); err != nil {
		s.finish(ctx, w, models.ImportRowFailed, causeInternal, causeInternal, causeInfo(causeInternal).Title, nil, true)
		return
	} else if !allowed {
		s.finish(ctx, w, models.ImportRowSkipped, "", "", repository.ErrGraphKitImportChanged.Message, nil, false)
		return
	}

	// A vendor row fixed with server settings alone still takes its password from the vendor.
	if p.VendorConnectionID != nil && p.SMTP != nil && p.IMAP != nil && (p.SMTP.Password == "" || p.IMAP.Password == "") {
		if cause, problem := s.fillVendorPasswords(rowCtx, w, &p); cause != "" {
			s.finish(ctx, w, models.ImportRowFailed, cause, cause, problem, nil, true)
			return
		}
	}

	// A brokered vendor row has no credentials at all: its vendor gets the domain onto a grant, or it waits.
	if p.VendorConnectionID != nil && p.VendorBrokered && p.GrantID == nil {
		cause := causeMicrosoftSignin
		if p.VendorProvider == models.GrantProviderGoogle {
			cause = causeGoogleSignin
		}
		auth := s.authorizeVendorRow(rowCtx, w, p, cause, existing == nil)
		switch {
		case auth.GrantID != nil:
			p.GrantID, p.AuthMethod, p.Signin = auth.GrantID, models.MailAuthDelegated, false
		case auth.Pending:
			s.finish(ctx, w, models.ImportRowNeedsSignin, cause, causeVendorAuthorizing, authorizingMessage(auth, cause, domainOf(w.Email)), nil, true)
			return
		default:
			msg := auth.Message
			if msg == "" {
				msg = "Waiting for someone to sign in as this mailbox."
			}
			s.finish(ctx, w, models.ImportRowNeedsSignin, cause, cause, msg, nil, true)
			return
		}
	}

	// A vendor row learns its credentials only now, and is judged like a file row.
	if p.VendorConnectionID != nil && p.SMTP == nil && !p.Signin && p.GrantID == nil {
		resolved, cause, problem := s.resolveVendorRow(rowCtx, w, p)
		// The row learns its host only now; recorded so it shows the provider and offers Sign in.
		if resolved.MailHost != "" && resolved.MailHost != w.MailHost {
			_ = s.repo.SetRowMailHost(ctx, w.ImportID, w.Line, resolved.MailHost)
		}
		if cause == causeMicrosoftSignin || cause == causeGoogleSignin {
			auth := s.authorizeVendorRow(rowCtx, w, p, cause, existing == nil)
			switch {
			case auth.GrantID != nil:
				resolved.GrantID, resolved.AuthMethod, resolved.Signin = auth.GrantID, models.MailAuthDelegated, false
				resolved.SMTP, resolved.IMAP = nil, nil
				cause = ""
			case auth.Pending:
				s.finish(ctx, w, models.ImportRowNeedsSignin, cause, causeVendorAuthorizing, authorizingMessage(auth, cause, domainOf(w.Email)), nil, true)
				return
			case auth.Message != "":
				problem = auth.Message
			}
		}
		if cause != "" {
			status := models.ImportRowFailed
			if cause == causeMicrosoftSignin || cause == causeGoogleSignin {
				status = models.ImportRowNeedsSignin
			}
			s.finish(ctx, w, status, cause, cause, problem, nil, true)
			return
		}
		p = resolved
	}

	// A row waiting on sign-in connects through a grant that now covers its domain.
	if p.Signin && existing == nil && p.GrantID == nil {
		if id := s.grantForHost(rowCtx, orgID, p.MailHost, w.Email); id != nil {
			p.GrantID, p.Signin, p.AuthMethod = id, false, models.MailAuthDelegated
		}
	}

	if p.GrantID != nil {
		// Connect relinks an existing grant mailbox and moves a per-mailbox
		// sign-in onto the grant; anything else keeps its credentials.
		if existing != nil && existing.AuthMethod != models.MailAuthDelegated && existing.AuthMethod != models.MailAuthOAuth {
			note := s.applySettings(rowCtx, orgID, userID, existing.ID, p, mailboxSettings(w, p, true), true)
			s.finish(ctx, w, models.ImportRowUpdated, "", "", joinNote("Already connected; its settings were updated.", note), &existing.ID, false)
			return
		}
		if s.delegator == nil {
			s.finish(ctx, w, models.ImportRowFailed, causeInternal, causeInternal, causeInfo(causeInternal).Title, nil, true)
			return
		}
		data := models.NewDelegatedAccount{GrantID: *p.GrantID, Email: w.Email, Name: p.Name, SkipExisting: w.OnExisting == "skip", ImportClaim: claim}
		if p.VendorBrokered && p.VendorConnectionID != nil {
			data.GraphKit = &models.GraphKitImportRow{
				GraphKitImportSource: models.GraphKitImportSource{ConnectionID: *p.VendorConnectionID, AutoAddRevision: p.AutoAddRevision},
				MailboxID:            p.VendorMailboxID,
			}
		}
		acc, updated, xerr := s.delegator.Connect(rowCtx, orgID, userID, data)
		if xerr != nil {
			if xerr.Code == errx.Internal && s.mayHaveCommitted(ctx, w) {
				return
			}
			if p.AutoAddRevision != nil && errors.Is(xerr, repository.ErrGraphKitImportChanged) {
				s.finish(ctx, w, models.ImportRowSkipped, "", "", xerr.Message, nil, false)
				return
			}
			if errors.Is(xerr, errx.ErrEmailOnboardAlreadyExists) {
				s.finish(ctx, w, models.ImportRowSkipped, "already_connected", "", "Already in this workspace.", nil, false)
				return
			}
			s.fail(ctx, w, xerr)
			return
		}
		s.recordConnection(ctx, w, p, acc, updated)
		return
	}

	if p.Signin {
		if existing == nil {
			cause := causeMicrosoftSignin
			if mailhost.Host(p.MailHost).Google() {
				cause = causeGoogleSignin
			}
			s.finish(ctx, w, models.ImportRowNeedsSignin, cause, cause, "Waiting for someone to sign in as this mailbox.", nil, true)
			return
		}
		note := s.applySettings(rowCtx, orgID, userID, existing.ID, p, mailboxSettings(w, p, true), false)
		s.finish(ctx, w, models.ImportRowUpdated, "", "", joinNote("Already connected; its settings were updated.", note), &existing.ID, false)
		return
	}

	if existing != nil {
		if models.InboxProvider(existing.Provider) != models.InboxProviderSMTPIMAP {
			note := s.applySettings(rowCtx, orgID, userID, existing.ID, p, mailboxSettings(w, p, true), true)
			s.finish(ctx, w, models.ImportRowUpdated, "", "",
				joinNote("Signs in with Google or Microsoft, so only its settings were updated.", note), &existing.ID, false)
			return
		}
		creds := &models.SmtpImap{SMTP: p.SMTP, IMAP: p.IMAP}
		if xerr := retryUnanswered(rowCtx, func() *errx.Error {
			_, xerr := s.emails.UpdateSMTPIMAPCredentials(rowCtx, &orgID, existing.ID, creds)
			return xerr
		}); xerr != nil {
			s.fail(ctx, w, xerr)
			return
		}
		s.link(ctx, p, existing.ID)
		note := s.applySettings(rowCtx, orgID, userID, existing.ID, p, mailboxSettings(w, p, true), true)
		s.finish(ctx, w, models.ImportRowUpdated, "", "", joinNote("Password and settings updated.", note), &existing.ID, false)
		return
	}

	var acc *models.Email
	xerr = retryUnanswered(rowCtx, func() *errx.Error {
		var xerr *errx.Error
		acc, xerr = s.emails.OnboardSMTPIMAP(rowCtx, userID, &orgID, &models.NewSMTPIMAPAccount{
			ImportClaim: claim,
			Email:       w.Email, Name: p.Name, SMTP: p.SMTP, IMAP: p.IMAP, MailHost: p.MailHost, AuthMethod: p.AuthMethod,
		})
		return xerr
	})
	if xerr != nil {
		if xerr.Code == errx.Internal && s.mayHaveCommitted(ctx, w) {
			return
		}
		if errors.Is(xerr, errx.ErrEmailOnboardAlreadyExists) {
			// A teammate connected it between the check and the insert.
			s.finish(ctx, w, models.ImportRowSkipped, "already_connected", "", "Already in this workspace.", nil, false)
			return
		}
		s.fail(ctx, w, xerr)
		return
	}
	s.recordConnection(ctx, w, p, acc, false)
}

// A lost commit response or follow-up read can leave a complete checkpoint.
func (s *Service) mayHaveCommitted(ctx context.Context, w repository.ImportWorkRow) bool {
	row, _, err := s.repo.GetRow(ctx, w.OrgID, w.ImportID, w.Line)
	return err != nil || row != nil && row.EmailAccountID != nil
}

// unansweredBackoff is the first wait before a connect no worker answered is tried again; it triples.
var unansweredBackoff = 5 * time.Second

// unansweredReserve is what one more connect needs of the row's lease: two silent workers, then saving the mailbox.
var unansweredReserve = 48 * time.Second

// retryUnanswered repeats a connect whose check no worker answered, while the row's lease leaves room.
func retryUnanswered(ctx context.Context, connect func() *errx.Error) *errx.Error {
	for wait := unansweredBackoff; ; wait *= 3 {
		xerr := connect()
		if xerr == nil || !unanswered(xerr) {
			return xerr
		}
		if d, ok := ctx.Deadline(); ok && time.Until(d) < wait+unansweredReserve {
			return xerr
		}
		t := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			t.Stop()
			return xerr
		case <-t.C:
		}
	}
}

// unanswered is a connect that never reached the mail server because no worker took or answered the check.
func unanswered(xerr *errx.Error) bool {
	return errors.Is(xerr, errx.ErrEmailOnboardNoWorker) || (xerr.Cause == "" && xerr.Identifier == errx.ErrEmailValidation.Identifier)
}

func (s *Service) recordConnection(ctx context.Context, w repository.ImportWorkRow, p payload, acc *models.Email, updated bool) {
	// Recorded first, so a restart before the row is finished resumes here instead of skipping the mailbox.
	if w.AccountID == nil || *w.AccountID != acc.ID || w.AccountUpdated == nil {
		saved, err := s.repo.SetRowAccount(ctx, w.ImportID, w.Line, w.Attempts, acc.ID, updated)
		if err != nil {
			log.Error().Err(err).Str("import_id", w.ImportID.String()).Int("line", w.Line).Msg("mailbox import: saving the row's mailbox failed")
			return
		}
		if !saved {
			return
		}
	}
	status, action := models.ImportRowConnected, models.AuditActionConnect
	if updated {
		status, action = models.ImportRowUpdated, models.AuditActionUpdate
	}
	if s.auditor != nil {
		s.auditor.LogAction(ctx, w.OrgID, *w.CreatedBy, action, models.AuditEntityEmailAccount, &acc.ID, "", "", nil,
			map[string]string{"provider": acc.Provider, "email": acc.Email, "import_id": w.ImportID.String()})
	}
	// A new GraphKit mailbox already carries its source from the insert transaction.
	if !p.VendorBrokered || updated || (p.AutoAddRevision == nil && acc.VendorConnectionID == nil) {
		s.link(ctx, p, acc.ID)
	}
	settings := mailboxSettings(w, p, updated)
	note := s.applySettings(ctx, w.OrgID, w.CreatedBy.String(), acc.ID, p, settings, false)
	s.finish(ctx, w, status, "", "", note, &acc.ID, false)
}

// domainExtras applies the review step's tracking host and root redirect for the row's domain.
func (s *Service) domainExtras(ctx context.Context, w repository.ImportWorkRow, p payload, accountID uuid.UUID) string {
	var notes []string
	domain := domainOf(w.Email)
	if p.TrackingDomain != "" {
		// Once per import and domain, the vendor holding the domain writes the CNAME itself.
		if s.domains != nil {
			if _, done := s.redirected.LoadOrStore(w.ImportID.String()+"\x00tracking\x00"+domain, true); !done {
				s.domains.AutoTracking(ctx, w.OrgID, domain, p.TrackingDomain)
			}
		}
		if st, xerr := s.emails.UpdateTrackingDomain(ctx, w.OrgID.String(), accountID.String(), p.TrackingDomain); xerr != nil {
			notes = append(notes, "Tracking domain not set: "+xerr.Message)
		} else if !st.TrackingDomainVerified {
			notes = append(notes, "Tracking domain "+p.TrackingDomain+" is waiting for its DNS record.")
		}
	}
	if p.RedirectURL != "" && s.domains != nil && w.CreatedBy != nil {
		if _, done := s.redirected.LoadOrStore(w.ImportID.String()+"\x00"+domain, true); !done {
			if xerr := s.domains.AutoRedirect(ctx, w.OrgID, *w.CreatedBy, domain, p.RedirectURL); xerr != nil {
				// A later row or a retry tries again.
				s.redirected.Delete(w.ImportID.String() + "\x00" + domain)
				notes = append(notes, "Redirect not set up: "+xerr.Message)
			}
		}
	}
	return strings.Join(notes, " ")
}

// link remembers which vendor mailbox a mailbox came from.
func (s *Service) link(ctx context.Context, p payload, accountID uuid.UUID) {
	if s.vendors != nil && p.VendorConnectionID != nil {
		s.vendors.Link(ctx, accountID, *p.VendorConnectionID, p.VendorMailboxID)
	}
}

// authorizeVendorRow asks the row's vendor to get its mailbox connected with no
// sign-in here; signinCause names the provider, and consent allows the vendor to sign in as the mailbox.
func (s *Service) authorizeVendorRow(ctx context.Context, w repository.ImportWorkRow, p payload, signinCause string, consent bool) VendorAuthorization {
	az, ok := s.vendors.(VendorAuthorizer)
	if !ok || w.CreatedBy == nil || p.VendorConnectionID == nil {
		return VendorAuthorization{}
	}
	provider := models.GrantProviderMicrosoft
	if signinCause == causeGoogleSignin {
		provider = models.GrantProviderGoogle
	}
	return az.AuthorizeMailbox(ctx, VendorAuthorizeRequest{
		OrgID: w.OrgID, UserID: *w.CreatedBy, ConnectionID: *p.VendorConnectionID, ImportID: w.ImportID, Line: w.Line,
		Email: w.Email, Provider: provider, VendorMailboxID: p.VendorMailboxID, Consent: consent,
	})
}

// VendorConsentWanted reports whether an import row of the organization still waits on a sign-in as email.
func (s *Service) VendorConsentWanted(ctx context.Context, orgID, importID uuid.UUID, line int, email string) bool {
	imp, err := s.repo.Get(ctx, orgID, importID)
	if err != nil || imp == nil || imp.Status == models.ImportCancelled {
		return false
	}
	row, _, err := s.repo.GetRow(ctx, orgID, importID, line)
	return err == nil && row != nil && row.Status == models.ImportRowNeedsSignin && strings.EqualFold(strings.TrimSpace(row.Email), strings.TrimSpace(email))
}

// VendorConsentSettled hands how a vendor's sign-in ended to the vendor side; the next upkeep pass moves the row on.
func (s *Service) VendorConsentSettled(ctx context.Context, orgID, connectionID uuid.UUID, email, reason string) {
	if az, ok := s.vendors.(VendorAuthorizer); ok {
		az.ConsentSettled(ctx, orgID, connectionID, email, reason)
	}
}

// grantForHost is the workspace's grant covering an address on a Google or Microsoft host, nil when none.
func (s *Service) grantForHost(ctx context.Context, orgID uuid.UUID, mailHost, email string) *uuid.UUID {
	if s.delegator == nil {
		return nil
	}
	provider := ""
	switch h := mailhost.Host(mailHost); {
	case h.Google():
		provider = models.GrantProviderGoogle
	case h.Microsoft():
		provider = models.GrantProviderMicrosoft
	default:
		return nil
	}
	g, err := s.delegator.GrantFor(ctx, orgID, provider, domainOf(email))
	if err != nil || g == nil {
		return nil
	}
	return &g.ID
}

// resumeGrantedSignins queues again the rows waiting on sign-in whose domain an
// administrator's grant now covers, so one admin approval finishes all of them.
func (s *Service) resumeGrantedSignins(ctx context.Context) {
	if s.delegator == nil {
		return
	}
	rows, err := s.repo.CoveredSigninRows(ctx, 1000)
	if err != nil || len(rows) == 0 {
		return
	}
	type key struct {
		org              uuid.UUID
		provider, domain string
	}
	usable := map[key]bool{}
	resumed := false
	for _, w := range rows {
		provider := models.GrantProviderGoogle
		if w.Code == causeMicrosoftSignin {
			provider = models.GrantProviderMicrosoft
		}
		k := key{w.OrgID, provider, domainOf(w.Email)}
		ok, seen := usable[k]
		if !seen {
			// GrantFor also answers nil when this instance no longer has the provider configured,
			// which a stored grant alone cannot tell; resuming then would only park the row again.
			g, err := s.delegator.GrantFor(ctx, w.OrgID, provider, k.domain)
			ok = err == nil && g != nil
			usable[k] = ok
		}
		if !ok {
			continue
		}
		if err := s.repo.ResumeParked(ctx, w.ImportID, w.Line, w.Code); err == nil {
			resumed = true
		}
	}
	if resumed {
		s.Kick()
	}
}

// authorizingMessage tells the person watching a parked row who is doing what, and how long it can take.
func authorizingMessage(auth VendorAuthorization, signinCause, domain string) string {
	vendor := auth.Vendor
	if vendor == "" {
		vendor = "Your inbox vendor"
	}
	switch {
	case auth.SigningIn:
		msg := "Signing in: " + vendor + " is signing in to this mailbox to approve Warmbly"
		if auth.Stage != "" {
			msg += " (" + vendor + " status: " + auth.Stage + ")"
		}
		msg += "."
		if auth.Note != "" {
			msg += " " + auth.Note
		}
		return msg + " The mailbox connects on its own when it is done. To connect it sooner, use Sign in on this row. If it is not done within 6 hours, the row switches to Sign in."
	case auth.Trusting:
		msg := "Authorizing: " + vendor + " is adding Warmbly as a trusted app on " + domain
		if auth.Stage != "" {
			msg += " (" + vendor + " status: " + auth.Stage + ")"
		}
		msg += ". Then it signs in to each mailbox to approve Warmbly."
		if auth.Note != "" {
			msg += " " + auth.Note
		}
		return msg + " The mailbox connects on its own. To connect it sooner, use Sign in on this row. If the domain is not done within 2 hours, the row switches to Sign in."
	}
	msg := vendor + " is authorizing Warmbly on " + domain
	if auth.Stage != "" {
		msg += " (" + vendor + " status: " + auth.Stage + ")"
	}
	msg += ". It can take up to an hour."
	if auth.Note != "" {
		msg += " " + auth.Note
	}
	msg += " The mailbox connects on its own. To connect it sooner, use Sign in on this row"
	if signinCause != causeGoogleSignin {
		msg += ", or connect every mailbox on the domain at once with an admin sign-in"
	}
	return msg + ". If it is not done within 2 hours, the row switches to Sign in."
}

func (s *Service) autoAddAllowed(ctx context.Context, w repository.ImportWorkRow, p payload) (bool, error) {
	if p.AutoAddRevision == nil {
		return true, nil
	}
	if !p.VendorBrokered || p.VendorConnectionID == nil || p.VendorMailboxID == "" || w.OnExisting != "skip" {
		return false, nil
	}
	return s.repo.GraphKitAutoAddAllowed(ctx, w.OrgID, *p.VendorConnectionID, *p.AutoAddRevision, p.VendorMailboxID)
}

// resumeVendorAuthorizations requeues rows parked on a vendor authorization once
// it has an answer, asking the vendor once per domain.
func (s *Service) resumeVendorAuthorizations(ctx context.Context) {
	if s.vendors == nil {
		return
	}
	rows, err := s.repo.ParkedRows(ctx, causeVendorAuthorizing, 500)
	if err != nil || len(rows) == 0 {
		return
	}
	type domainKey struct {
		org, conn      uuid.UUID
		signin, domain string
	}
	settled := map[domainKey]VendorAuthorization{}
	resumed := false
	var waiting []repository.ImportWorkRow
	for _, w := range rows {
		ciph, err := s.cipher.Cipher(ctx, w.OrgID)
		if err != nil {
			continue
		}
		p, xerr := unseal(ctx, ciph, w.Payload)
		if xerr != nil || p.VendorConnectionID == nil {
			continue
		}
		allowed, err := s.autoAddAllowed(ctx, w, p)
		if err != nil {
			waiting = append(waiting, w)
			continue
		}
		k := domainKey{w.OrgID, *p.VendorConnectionID, w.Code, domainOf(w.Email)}
		auth, seen := settled[k]
		if allowed && !seen {
			auth = s.authorizeVendorRow(ctx, w, p, w.Code, true)
			// A per-mailbox answer says nothing about the domain's other rows.
			if auth.Domain {
				settled[k] = auth
			}
		}
		if allowed && auth.Pending {
			waiting = append(waiting, w)
			if changed, err := s.repo.SetParkedMessage(ctx, w.ImportID, w.Line, causeVendorAuthorizing, authorizingMessage(auth, w.Code, domainOf(w.Email))); err == nil && changed {
				s.publish(ctx, w.OrgID, w.ImportID, models.ImportRunning, false)
			}
			continue
		}
		if err := s.repo.ResumeParked(ctx, w.ImportID, w.Line, causeVendorAuthorizing); err == nil {
			resumed = true
		}
	}
	_ = s.repo.TouchParked(ctx, causeVendorAuthorizing, waiting)
	if resumed {
		s.Kick()
	}
}

// resolveVendorRow fetches a vendor row's credentials and builds it the way a
// file row is built, so detection, grants and validation all apply.
func (s *Service) resolveVendorRow(ctx context.Context, w repository.ImportWorkRow, p payload) (payload, string, string) {
	if s.vendors == nil {
		return p, causeInternal, causeInfo(causeInternal).Title
	}
	fields, xerr := s.vendors.Fields(ctx, w.OrgID, *p.VendorConnectionID, p.VendorMailboxID, w.Email, p.VendorProvider)
	if xerr != nil {
		cause := causeVendorUnreachable
		if xerr.Identifier == ErrIDVendorUnauthorized {
			cause = causeVendorUnauthorized
		}
		return p, cause, xerr.Message
	}
	fields[models.ImportFieldEmail] = w.Email
	if p.NameGiven {
		fields[models.ImportFieldName] = p.Name
	}
	domain := domainOf(w.Email)
	detections := s.vendorDetections(ctx, domain, p.VendorProvider)
	bc := buildContext{detections: detections, googleSignin: s.google(), grants: s.grantsFor(ctx, w.OrgID, detections)}
	r := buildRow(bc, func(f models.MailboxImportField) string { return strings.TrimSpace(fields[f]) }, w.Line)
	out := r.payload
	out.Settings, out.TagNames, out.NameGiven = p.Settings, p.TagNames, p.NameGiven
	if !p.NameGiven && p.Name != "" {
		out.Name = p.Name
	}
	out.VendorConnectionID, out.VendorMailboxID, out.VendorProvider = p.VendorConnectionID, p.VendorMailboxID, p.VendorProvider
	out.TrackingDomain, out.RedirectURL, out.email, out.importID = p.TrackingDomain, p.RedirectURL, p.email, p.importID
	switch r.status {
	case models.ImportPreviewReady:
		return out, "", ""
	case models.ImportPreviewNeedsSignin:
		return out, r.cause, "Waiting for someone to sign in as this mailbox."
	}
	return out, r.cause, r.problem
}

// vendorDetections is where a vendor row's mail lives. A vendor that names Google or
// Microsoft set the mailbox up there, so only a row it does not name asks DNS.
func (s *Service) vendorDetections(ctx context.Context, domain, provider string) map[string]mailhost.Detection {
	switch provider {
	case mailvendor.ProviderGoogle:
		return map[string]mailhost.Detection{domain: mailhost.ForHost(domain, mailhost.GoogleWorkspace)}
	case mailvendor.ProviderMicrosoft:
		return map[string]mailhost.Detection{domain: mailhost.ForHost(domain, mailhost.Microsoft365)}
	}
	return s.detector.DetectMany(ctx, []string{domain})
}

// fail records a connect that did not go through, under the most specific cause known.
func (s *Service) fail(ctx context.Context, w repository.ImportWorkRow, xerr *errx.Error) {
	code := xerr.ResponseCode()
	cause := xerr.Cause
	switch {
	case code == "mailbox_allowance_reached":
		cause = causeAllowanceReached
	case errors.Is(xerr, errx.ErrEmailOnboardNoWorker):
		cause = causeNoWorker
	case cause == "" && importCauses[code].Key != "":
		cause = code
	case cause == "" && xerr.Code == errx.Internal:
		cause = causeInternal
	case cause == "" && code == errx.ErrEmailValidation.Identifier:
		// No verdict at all: the worker never answered, which says nothing about the mail server.
		cause = causeNoWorker
	case cause == "" && xerr.Code == errx.BadRequest:
		cause = causeInvalidValue
	case cause == "":
		cause = mailcause.ServerDeclined
	}
	if mailcause.Generic(cause) && xerr.Detail != "" {
		cause = s.refineCause(ctx, cause, w.MailHost, xerr.Detail)
	}
	msg := xerr.Message
	if xerr.Code == errx.Internal {
		msg = causeInfo(causeInternal).Title
	}
	s.finish(ctx, w, models.ImportRowFailed, code, cause, msg, nil, true)
}

// refineCause asks Jev which known cause an unrecognized server reply means.
// It sees the scrubbed reply and the host family only.
func (s *Service) refineCause(ctx context.Context, fallback, host, detail string) string {
	if s.asker == nil {
		return fallback
	}
	key := host + "\x00" + detail
	if v, ok := s.causes.Load(key); ok {
		return v.(string)
	}
	criteria := map[string]string{}
	for _, k := range mailcause.Keys() {
		c, _ := mailcause.Lookup(k)
		criteria[k] = c.Title
	}
	askCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	resp, err := s.asker.Ask(typesafe.WithUsage(askCtx, "mailbox_import_errors", ""), map[string]string{"server_reply": detail, "mail_host": host}, map[string]typesafe.Question{
		"cause": typesafe.Choice("A mail server refused an app's sign-in with state.server_reply. Which of these is the reason?", criteria),
	})
	out := fallback
	if err == nil && resp != nil {
		if ans, ok := resp.Answers["cause"]; ok && ans.Confidence >= jevMinConfidence {
			if _, known := mailcause.Lookup(ans.Choice); known {
				out = ans.Choice
			}
		}
	}
	s.causes.Store(key, out)
	return out
}

// workSettings is what a claimed row applies: its import's batch settings with the row's own laid over them.
func workSettings(w repository.ImportWorkRow, p payload) models.MailboxImportSettings {
	var batch models.MailboxImportSettings
	_ = json.Unmarshal(w.Settings, &batch)
	return mergeSettings(batch, p.Settings)
}

func mailboxSettings(w repository.ImportWorkRow, p payload, existing bool) models.MailboxImportSettings {
	st := workSettings(w, p)
	// Only a mapped row or an explicit batch override can replace an existing schedule.
	if existing && (w.OnExisting == "skip" || (!st.UpdateExistingWarmupDays && p.Settings.WarmupDays == nil)) {
		st.WarmupDays = nil
	}
	return st
}

func (s *Service) finish(ctx context.Context, w repository.ImportWorkRow, status, code, cause, message string, accountID *uuid.UUID, keepPayload bool) {
	if err := s.repo.FinishRow(ctx, w.ImportID, w.Line, w.Attempts, status, code, cause, message, accountID, keepPayload); err != nil {
		log.Error().Err(err).Str("import_id", w.ImportID.String()).Int("line", w.Line).Msg("mailbox import: recording a row failed")
		return
	}
	s.publish(ctx, w.OrgID, w.ImportID, models.ImportRunning, false)
}

// applySettings writes the import's settings onto a mailbox. It never fails
// the row: the mailbox is connected either way, and what did not apply is
// said in the row's message.
func (s *Service) applySettings(ctx context.Context, orgID uuid.UUID, userID string, accountID uuid.UUID, p payload, st models.MailboxImportSettings, rename bool) string {
	note := s.settingsOnly(ctx, orgID, userID, accountID, p, st, rename)
	if p.TrackingDomain == "" && p.RedirectURL == "" {
		return note
	}
	return joinNote(note, s.domainExtras(ctx, repository.ImportWorkRow{OrgID: orgID, Email: p.email, CreatedBy: parseUUIDOrNil(userID), ImportID: p.importID}, p, accountID))
}

func (s *Service) settingsOnly(ctx context.Context, orgID uuid.UUID, userID string, accountID uuid.UUID, p payload, st models.MailboxImportSettings, rename bool) string {
	upd := models.UpdateEmail{
		CampaignLimit: st.DailyLimit, MinWaitTime: st.MinWait, ReplyTo: st.ReplyTo, Timezone: st.Timezone,
	}
	if rename && p.NameGiven && p.Name != "" {
		upd.Name = &p.Name
	}
	if st.Signature != nil {
		plain := *st.Signature
		htmlSig := strings.ReplaceAll(html.EscapeString(plain), "\n", "<br>")
		upd.SignaturePlain, upd.SignatureHTML = &plain, &htmlSig
	}
	var notes []string
	tagIDs, tagNote := s.resolveTags(ctx, orgID, *parseUUIDOrNil(userID), st.TagIDs, p.TagNames)
	if tagNote != "" {
		notes = append(notes, tagNote)
	}
	if len(tagIDs) > 0 {
		current, xerr := s.mailboxes.Get(ctx, orgID.String(), accountID.String())
		if xerr == nil && current != nil {
			upd.Tags = union(current.Tags, tagIDs)
		}
	}
	if upd.Name != nil || upd.SignaturePlain != nil || upd.CampaignLimit != nil || upd.MinWaitTime != nil ||
		upd.ReplyTo != nil || upd.Timezone != nil || upd.Tags != nil {
		if _, xerr := s.emails.Update(ctx, orgID.String(), userID, accountID.String(), &upd); xerr != nil {
			notes = append(notes, settingsFailure("Mailbox settings could not be saved.", xerr))
		}
	}
	// Save warmup independently so an unrelated field cannot discard it.
	if st.WarmupDays != nil || st.WarmupStart != nil || st.WarmupMax != nil || st.WarmupIncrease != nil || st.WarmupReplyRate != nil {
		warmup := models.UpdateEmail{
			WarmupBase: st.WarmupStart, WarmupMax: st.WarmupMax,
			WarmupIncrease: st.WarmupIncrease, WarmupReplyRate: st.WarmupReplyRate, WarmupDays: st.WarmupDays,
			RequireLocalSendingPlan: true,
		}
		if _, xerr := s.emails.Update(ctx, orgID.String(), userID, accountID.String(), &warmup); xerr != nil {
			notes = append(notes, settingsFailure("Warmup settings could not be saved.", xerr))
			if st.Warmup != nil && *st.Warmup {
				return strings.Join(append(notes, "The import did not start warmup."), " ")
			}
		} else if warmup.WarmupDays != nil && s.warmup != nil {
			if err := s.warmup.ReplaceWarmupSchedule(ctx, accountID); err != nil {
				log.Warn().Err(err).Str("account_id", accountID.String()).Msg("mailbox import: replacing the warmup schedule failed")
				notes = append(notes, "Warmup days were saved, but the next warmup time could not be updated.")
			}
		}
	}
	if st.Warmup != nil {
		action := "disable"
		if *st.Warmup {
			action = "start"
		}
		if _, xerr := s.emails.SetWarmupLifecycle(ctx, orgID.String(), accountID.String(), action); xerr != nil {
			if *st.Warmup {
				notes = append(notes, settingsFailure("Warmup could not start.", xerr))
			} else {
				notes = append(notes, settingsFailure("Warmup could not be turned off.", xerr))
			}
		} else if *st.Warmup && s.warmup != nil {
			if err := s.warmup.EnsureWarmupScheduled(ctx, accountID); err != nil {
				log.Warn().Err(err).Str("account_id", accountID.String()).Msg("mailbox import: scheduling warmup failed")
			}
		}
	}
	return strings.Join(notes, " ")
}

func settingsFailure(message string, xerr *errx.Error) string {
	if xerr.Code == errx.Internal && !xerr.Public {
		return message
	}
	return joinNote(message, xerr.Message)
}

// resolveTags turns tag names from the file into the workspace's tag ids,
// creating the ones that do not exist yet.
func (s *Service) resolveTags(ctx context.Context, orgID, userID uuid.UUID, ids []string, names []string) ([]string, string) {
	out := append([]string(nil), ids...)
	if len(names) == 0 || s.tags == nil {
		return out, ""
	}
	existing, xerr := s.tags.List(ctx, orgID)
	if xerr != nil {
		return out, "Tags not applied."
	}
	byTitle := map[string]string{}
	for _, t := range existing {
		byTitle[strings.ToLower(strings.TrimSpace(t.Title))] = t.ID.String()
	}
	for _, n := range names {
		key := strings.ToLower(n)
		if id, ok := byTitle[key]; ok {
			out = append(out, id)
			continue
		}
		g, xerr := s.tags.Create(ctx, orgID, userID, &models.GroupCreate{Title: n})
		if xerr != nil {
			return out, "Some tags could not be created."
		}
		byTitle[key] = g.ID.String()
		out = append(out, g.ID.String())
	}
	return out, ""
}

func union(a, b []string) []string {
	seen := map[string]bool{}
	out := make([]string, 0, len(a)+len(b))
	for _, v := range append(append([]string(nil), a...), b...) {
		if v != "" && !seen[v] {
			seen[v] = true
			out = append(out, v)
		}
	}
	return out
}

func parseUUIDOrNil(s string) *uuid.UUID {
	id, err := uuid.Parse(s)
	if err != nil {
		return &uuid.Nil
	}
	return &id
}

func joinNote(a, b string) string {
	if b == "" {
		return a
	}
	return a + " " + b
}

// ResolveSignin reports whether the caller should reload the mailbox.
func (s *Service) ResolveSignin(ctx context.Context, orgID uuid.UUID, email string, accountID uuid.UUID) (bool, error) {
	rows, err := s.repo.ResolveSignin(ctx, orgID, email, accountID)
	if err != nil {
		return false, err
	}
	var changed bool
	var pending error
	for _, w := range rows {
		if w.Code != "already_connected" {
			note := "Mailbox connected. The import settings are no longer available."
			if w.Payload != "" && w.CreatedBy != nil {
				ciph, err := s.cipher.Cipher(ctx, orgID)
				if err != nil {
					pending = err
					continue
				}
				p, xerr := unseal(ctx, ciph, w.Payload)
				if xerr != nil {
					pending = xerr
					continue
				}
				p.email, p.importID = w.Email, w.ImportID
				note = s.applySettings(ctx, orgID, w.CreatedBy.String(), accountID, p, mailboxSettings(w, p, w.AccountUpdated != nil && *w.AccountUpdated), false)
				changed = true
			}
			if err := s.repo.FinishRow(ctx, w.ImportID, w.Line, w.Attempts, models.ImportRowConnected, "", "", note, &accountID, false); err != nil {
				pending = err
				continue
			}
		}
		s.publish(ctx, orgID, w.ImportID, models.ImportRunning, true)
	}
	return changed, pending
}

// reconcileSignins catches a sign-in that connected a mailbox by any other path.
func (s *Service) reconcileSignins(ctx context.Context) {
	pending, err := s.repo.PendingSignins(ctx, 200)
	if err != nil {
		return
	}
	for _, p := range pending {
		if _, err := s.ResolveSignin(ctx, p.OrgID, p.Email, p.AccountID); err != nil {
			log.Warn().Err(err).Msg("mailbox import: reconciling sign-in rows failed")
		}
	}
}

// classifyHosts fills in where older mailboxes are hosted, one domain at a time.
func (s *Service) classifyHosts(ctx context.Context) {
	domains, xerr := s.mailboxes.ListUnclassifiedDomains(ctx, 50)
	if xerr != nil || len(domains) == 0 {
		return
	}
	for domain, det := range s.detector.DetectMany(ctx, domains) {
		host := det.Host
		if host == mailhost.Unknown {
			host = mailhost.Other
		}
		auth := mailhost.AuthMethodFor(host, det.PasswordAuth)
		if xerr := s.mailboxes.SetDomainMailHost(ctx, domain, string(host), auth); xerr != nil {
			return
		}
	}
}

// publish tells the workspace an import moved, at most once a second per import unless final;
// an update inside the second is sent at its end with the latest status, and a final one cancels it.
func (s *Service) publish(ctx context.Context, orgID, importID uuid.UUID, status string, force bool) {
	if s.publisher == nil {
		return
	}
	now := time.Now()
	if force {
		if v, ok := s.trailing.LoadAndDelete(importID); ok {
			v.(*deferredPublish).timer.Stop()
		}
	} else if last, ok := s.progress.Load(importID); ok {
		if wait := time.Second - now.Sub(last.(time.Time)); wait > 0 {
			d := &deferredPublish{}
			d.status.Store(status)
			// The timer exists before d is shared, so a final publish can always stop it; an
			// unregistered d fires into a CompareAndDelete that fails and does nothing.
			d.timer = time.AfterFunc(wait, func() {
				if s.trailing.CompareAndDelete(importID, d) {
					s.publish(context.WithoutCancel(ctx), orgID, importID, d.status.Load().(string), true)
				}
			})
			if v, pending := s.trailing.LoadOrStore(importID, d); pending {
				d.timer.Stop()
				v.(*deferredPublish).status.Store(status)
			}
			return
		}
	}
	s.progress.Store(importID, now)
	s.publisher.PublishMailboxImportProgress(ctx, orgID, importID, status)
}

// deferredPublish is a progress event waiting for the end of its one-second window.
type deferredPublish struct {
	status atomic.Value
	timer  *time.Timer
}

// fillVendorPasswords reads a vendor row's passwords from the vendor into the
// legs that have none, keeping the servers the row was fixed with.
func (s *Service) fillVendorPasswords(ctx context.Context, w repository.ImportWorkRow, p *payload) (string, string) {
	if s.vendors == nil {
		return causeInternal, causeInfo(causeInternal).Title
	}
	fields, xerr := s.vendors.Fields(ctx, w.OrgID, *p.VendorConnectionID, p.VendorMailboxID, w.Email, p.VendorProvider)
	if xerr != nil {
		if xerr.Identifier == ErrIDVendorUnauthorized {
			return causeVendorUnauthorized, xerr.Message
		}
		return causeVendorUnreachable, xerr.Message
	}
	host := mailhost.Host(p.MailHost)
	shared := mailhost.NormalizeAppPassword(host, firstNonEmpty(fields[models.ImportFieldAppPassword], fields[models.ImportFieldPassword]))
	if p.SMTP.Password == "" {
		p.SMTP.Password = firstNonEmpty(fields[models.ImportFieldSMTPPassword], shared)
	}
	if p.IMAP.Password == "" {
		p.IMAP.Password = firstNonEmpty(fields[models.ImportFieldIMAPPassword], shared)
	}
	if p.SMTP.Password == "" || p.IMAP.Password == "" {
		return causeInvalidValue, "The vendor returned no password for this mailbox. Add one to the row."
	}
	return "", ""
}

// forgetDomainSetup drops a finished import's once-per-domain marks, so the map
// does not grow for the life of the process and a reopened import sets up again.
func (s *Service) forgetDomainSetup(importID uuid.UUID) {
	prefix := importID.String() + "\x00"
	s.redirected.Range(func(k, _ any) bool {
		if key, _ := k.(string); strings.HasPrefix(key, prefix) {
			s.redirected.Delete(k)
		}
		return true
	})
}
