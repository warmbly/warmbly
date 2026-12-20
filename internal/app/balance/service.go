// Package balance adds money to a workspace's balance on its saved card: the
// automatic reload when the balance falls under the workspace's threshold, and
// a one-click top-up. It also sends the low and empty balance notices. It hangs
// off the credits monitor hook and a sweep, so the credits package itself never
// depends on Stripe.
package balance

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/app/credits"
	"github.com/warmbly/warmbly/internal/app/stripe"
	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/infrastructure/pubsub"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

var (
	// ErrNoPaymentMethod means the workspace has no saved card to charge.
	ErrNoPaymentMethod = errors.New("no saved payment method")
	// ErrChargeInFlight means another charge has not settled yet.
	ErrChargeInFlight = repository.ErrChargeInFlight
)

// DeclinedError is a card refusal on a one-click top-up; the buyer can pay
// another way.
type DeclinedError struct{ Code string }

func (e *DeclinedError) Error() string { return "card declined: " + e.Code }

// After a soft decline the reload is retried this long after each attempt.
var retryAfter = []time.Duration{time.Hour, 6 * time.Hour, 18 * time.Hour}

const (
	opTimeout = 45 * time.Second
	lockTTL   = 2 * time.Minute
	lockKey   = "balance:charge:"
	// staleAfter is how long a pending charge may sit untouched (a crash
	// between steps) before the sweep resumes it.
	staleAfter = 5 * time.Minute
	// maxTries bounds the payment attempts on one charge, failed Stripe calls included.
	maxTries = 8
	// legacyPendingFor is how long a credit-pack charge the previous release started may stay pending.
	legacyPendingFor = 24 * time.Hour
)

// Card is the slice of the Stripe service a charge needs.
type Card interface {
	ChargeSavedCard(ctx context.Context, c *models.SavedCardCharge, tries int, offSession bool) (*stripe.SavedCardResult, error)
	VoidChargeInvoice(ctx context.Context, invoiceID string)
	DefaultPaymentMethod(ctx context.Context, customerID string) (*stripe.PaymentMethodSummary, error)
}

// Notifier tells the people who manage billing.
type Notifier interface {
	NotifyOrg(ctx context.Context, orgID uuid.UUID, perm models.OrganizationPermission, exclude uuid.UUID, category models.NotificationCategory, title, body, link string, meta map[string]any, groupKey string)
}

// AuditLogger fires AUDIT_CREATED so every teammate's billing views refresh.
type AuditLogger interface {
	LogAction(ctx context.Context, orgID, actorID uuid.UUID, action models.AuditAction, entityType models.AuditEntityType, entityID *uuid.UUID, ip, userAgent string, changes, metadata map[string]string)
}

type Service struct {
	credits         credits.CreditService
	settings        repository.AISettingsRepository
	charges         repository.SavedCardChargeRepository
	subs            repository.SubscriptionRepository
	card            Card
	cache           *cache.Cache
	publisher       *pubsub.StreamingPublisher
	notifier        Notifier
	audit           AuditLogger
	storeChargePaid func(context.Context, uuid.UUID, string)
}

// New builds the service. card nil (a process without Stripe, or billing
// off) leaves charging to whichever process has it; notices still go out.
func New(cr credits.CreditService, settings repository.AISettingsRepository, charges repository.SavedCardChargeRepository,
	subs repository.SubscriptionRepository, card Card, c *cache.Cache, publisher *pubsub.StreamingPublisher, notifier Notifier, audit AuditLogger) *Service {
	return &Service{credits: cr, settings: settings, charges: charges, subs: subs, card: card, cache: c, publisher: publisher, notifier: notifier, audit: audit}
}

// WireNotifier attaches the notifier once it exists (post-construction).
func (s *Service) WireNotifier(n Notifier) { s.notifier = n }

// WireStoreChargePaid attaches the store before the payment sweep or webhook server starts.
func (s *Service) WireStoreChargePaid(fn func(context.Context, uuid.UUID, string)) {
	s.storeChargePaid = fn
}

func monthStart(now time.Time) time.Time {
	now = now.UTC()
	return time.Date(now.Year(), now.Month(), 1, 0, 0, 0, 0, time.UTC)
}

func (s *Service) config(ctx context.Context, orgID uuid.UUID) *models.AISpendSettings {
	if cfg, err := s.settings.Get(ctx, orgID); err == nil && cfg != nil {
		return cfg
	}
	return credits.DefaultSpendSettings(orgID)
}

// OnBalanceChanged is the credits monitor hook, called on a detached goroutine
// after every fresh debit. Best-effort throughout.
func (s *Service) OnBalanceChanged(orgID uuid.UUID, before, after models.Micro) {
	ctx, cancel := context.WithTimeout(context.Background(), opTimeout)
	defer cancel()
	s.publisher.PublishCreditsChanged(ctx, orgID, after)

	cfg := s.config(ctx, orgID)
	available, canReload := after, cfg.AutoReloadEnabled
	if canReload && cfg.AutoReloadForMailboxes {
		funds, paidAt, err := s.reloadBalance(ctx, orgID, cfg)
		available, canReload = funds, err == nil && paidAt == nil
	}
	if canReload && available < cfg.AutoReloadThreshold {
		used, err := s.charges.ReloadedSince(ctx, orgID, monthStart(time.Now()))
		if err == nil && ReloadAmount(cfg, available, used) > 0 {
			if s.card != nil {
				if err := s.Reload(ctx, orgID); err != nil {
					log.Warn().Err(err).Str("org_id", orgID.String()).Msg("automatic reload failed")
				}
			}
			// The reload covers it (or the sweep starts it): no notice.
			return
		}
	}
	switch {
	case before >= credits.MinBalance && after < credits.MinBalance:
		s.notify(ctx, orgID, "out", after, cfg)
	case before >= cfg.LowBalanceThreshold && after < cfg.LowBalanceThreshold:
		s.notify(ctx, orgID, "low", after, cfg)
	}
}

func (s *Service) notify(ctx context.Context, orgID uuid.UUID, kind string, balance models.Micro, cfg *models.AISpendSettings) {
	won, err := s.settings.StampNotice(ctx, orgID, kind, monthStart(time.Now()))
	if err != nil || !won {
		return
	}
	s.publisher.PublishCreditsLow(ctx, orgID, balance, cfg.LowBalanceThreshold, kind == "out")
	if s.notifier == nil {
		return
	}
	title, body := "Your balance is running low", fmt.Sprintf("$%.2f is left. AI and data features stop when it runs out. Add money or turn on automatic reload.", balance.USD())
	if kind == "out" {
		title, body = "Your balance has run out", "AI and data features are paused until money is added. Add money or turn on automatic reload."
	}
	s.notifier.NotifyOrg(ctx, orgID, models.PermManageBilling, uuid.Nil, models.NotifBillingAlert, title, body,
		"/app/settings/billing/balance", map[string]any{"balance_usd": balance.USD()}, "balance_"+kind)
}

func (s *Service) lock(ctx context.Context, orgID uuid.UUID) (func(), bool) {
	if s.cache == nil {
		return func() {}, true
	}
	key := lockKey + orgID.String()
	ok, err := s.cache.SetNX(ctx, key, "1", lockTTL).Result()
	if err != nil || !ok {
		return nil, false
	}
	return func() { s.cache.Del(context.WithoutCancel(ctx), key) }, true
}

// ReloadMinimum also applies to the last top-up within the monthly limit.
func ReloadMinimum(cfg *models.AISpendSettings) models.Micro {
	if cfg.AutoReloadForMailboxes {
		return max(cfg.AutoReloadAmount, credits.AutoReloadMin)
	}
	// Preserve existing manual settings below $10 until the customer edits them.
	if cfg.AutoReloadAmount < credits.AutoReloadMin {
		return credits.TopUpMin
	}
	return credits.AutoReloadMin
}

// ReloadAmount covers the shortfall in whole cents without exceeding the monthly limit.
func ReloadAmount(cfg *models.AISpendSettings, available, used models.Micro) models.Micro {
	if !cfg.AutoReloadEnabled || available >= cfg.AutoReloadThreshold {
		return 0
	}
	floor := ReloadMinimum(cfg)
	cent := models.MicroFromCents(1)
	room := (cfg.AutoReloadMonthlyMax - used) / cent * cent
	if room < floor {
		return 0
	}
	gap := cfg.AutoReloadThreshold - max(available, 0)
	wanted := max(cfg.AutoReloadAmount, gap, floor)
	return min((wanted+cent-1)/cent*cent, room)
}

// Only added funds can pay for mailboxes. The plan's AI allowance cannot.
func (s *Service) reloadBalance(ctx context.Context, orgID uuid.UUID, cfg *models.AISpendSettings) (available models.Micro, paidAt *time.Time, err error) {
	if cfg.AutoReloadForMailboxes {
		ledger, xerr := s.credits.GetLedger(ctx, orgID)
		if xerr != nil {
			return 0, nil, xerr
		}
		return ledger.Purchased, ledger.MailboxRenewalDebitedAt, nil
	}
	bal, xerr := s.credits.GetBalance(ctx, orgID)
	if xerr != nil {
		return 0, nil, xerr
	}
	return bal, nil, nil
}

// Reload starts or resumes one automatic top-up under the workspace's card lock.
func (s *Service) Reload(ctx context.Context, orgID uuid.UUID) error {
	return s.reload(ctx, orgID, false)
}

// ReloadForBundle shares the balance lock, pending invoice and budget with ordinary top-ups.
func (s *Service) ReloadForBundle(ctx context.Context, orgID uuid.UUID) error {
	return s.reload(ctx, orgID, true)
}

func (s *Service) reload(ctx context.Context, orgID uuid.UUID, beforeBundle bool) error {
	if s.card == nil {
		return nil
	}
	unlock, ok := s.lock(ctx, orgID)
	if !ok {
		return nil
	}
	defer unlock()

	if pending, err := s.charges.Pending(ctx, orgID); err != nil {
		return err
	} else if pending != nil {
		if pending.Legacy || pending.Kind != models.SavedCardAutoReload || (pending.RetryAt != nil && pending.RetryAt.After(time.Now())) {
			return nil
		}
		return s.run(ctx, pending, true)
	}
	cfg := s.config(ctx, orgID)
	if !cfg.AutoReloadEnabled {
		return nil
	}
	bal, paidAt, err := s.reloadBalance(ctx, orgID, cfg)
	if err != nil {
		return err
	}
	// A paid bundle must not immediately trigger an advance for the following month.
	if bal >= cfg.AutoReloadThreshold || (paidAt != nil && !beforeBundle) {
		return nil
	}
	used, err := s.charges.ReloadedSince(ctx, orgID, monthStart(time.Now()))
	if err != nil {
		return err
	}
	amount := ReloadAmount(cfg, bal, used)
	if amount == 0 {
		return nil
	}
	customerID, pm, err := s.paymentMethod(ctx, orgID)
	if err != nil {
		return err
	}
	if pm == nil {
		s.disable(ctx, orgID, models.ReloadNoPaymentMethod)
		return nil
	}
	c, err := s.charges.Create(ctx, &models.SavedCardCharge{
		OrgID: orgID, Kind: models.SavedCardAutoReload, Amount: amount, AmountCents: chargedCents(models.SavedCardAutoReload, amount),
		Currency: "usd", CustomerID: customerID, PaymentMethodID: pm.ID,
	})
	if errors.Is(err, repository.ErrChargeInFlight) {
		return nil
	}
	if err != nil {
		return err
	}
	return s.run(ctx, c, true)
}

// chargedCents is what a charge puts on the card: a balance top-up adds the processing fee, a store charge pays its order as priced.
func chargedCents(kind string, amount models.Micro) int64 {
	if kind == models.SavedCardStore {
		return amount.Cents()
	}
	_, total := models.TopUpCharge(amount.Cents())
	return total
}

func (s *Service) paymentMethod(ctx context.Context, orgID uuid.UUID) (string, *stripe.PaymentMethodSummary, error) {
	sub, err := s.subs.GetByOrganizationID(ctx, orgID)
	if err != nil {
		return "", nil, err
	}
	if sub == nil || sub.StripeCustomerID == "" {
		return "", nil, nil
	}
	pm, err := s.card.DefaultPaymentMethod(ctx, sub.StripeCustomerID)
	return sub.StripeCustomerID, pm, err
}

// run makes one payment attempt on a pending charge and acts on how it ended.
func (s *Service) run(ctx context.Context, c *models.SavedCardCharge, offSession bool) error {
	if c.Kind == models.SavedCardAutoReload {
		// An automatic reload is charged only while reload is on and the balance under its threshold.
		if wanted, err := s.reloadWanted(ctx, c); err != nil {
			return err
		} else if !wanted {
			return s.cancel(ctx, c)
		}
		// A card changed while a soft decline waited is the one to retry on.
		if c.Tries > 0 {
			if _, pm, err := s.paymentMethod(ctx, c.OrgID); err == nil && pm != nil && pm.ID != c.PaymentMethodID {
				if err := s.charges.SetPaymentMethod(ctx, c.ID, pm.ID); err == nil {
					c.PaymentMethodID = pm.ID
				}
			}
		}
	}
	tries, err := s.charges.BumpTries(ctx, c.ID)
	if err != nil {
		return err
	}
	res, err := s.card.ChargeSavedCard(ctx, c, tries, offSession)
	if err != nil && tries < maxTries {
		return err // left pending; the sweep resumes it
	}
	if err != nil {
		return s.giveUp(ctx, c, err)
	}
	c.InvoiceID = res.InvoiceID
	switch {
	case res.Paid:
		return s.settle(ctx, c, res.InvoiceID)
	case res.Declined != "" && res.Soft && c.Kind == models.SavedCardAutoReload && tries <= len(retryAfter):
		at := time.Now().Add(retryAfter[tries-1])
		if err := s.charges.Snooze(ctx, c.ID, at, res.Declined); err != nil {
			return err
		}
		s.changed(ctx, c.OrgID)
		return nil
	case res.Declined != "":
		s.card.VoidChargeInvoice(ctx, res.InvoiceID)
		if err := s.charges.MarkFailed(ctx, c.ID, res.Declined); err != nil {
			return err
		}
		if c.Kind == models.SavedCardAutoReload {
			s.disable(ctx, c.OrgID, res.Declined)
		}
		s.changed(ctx, c.OrgID)
		return &DeclinedError{Code: res.Declined}
	}
	// Open but not yet paid (a slow card network): invoice.paid settles it.
	return nil
}

func (s *Service) reloadWanted(ctx context.Context, c *models.SavedCardCharge) (bool, error) {
	cfg, err := s.settings.Get(ctx, c.OrgID)
	if err != nil {
		return false, err
	}
	if cfg == nil || !cfg.AutoReloadEnabled {
		return false, nil
	}
	bal, paidAt, err := s.reloadBalance(ctx, c.OrgID, cfg)
	if err != nil {
		return false, err
	}
	if bal >= cfg.AutoReloadThreshold || c.Amount < ReloadMinimum(cfg) || (paidAt != nil && !paidAt.Before(c.CreatedAt)) {
		return false, nil
	}
	// Pending charges already count towards the month in which they were created.
	start := monthStart(time.Now())
	used, err := s.charges.ReloadedSince(ctx, c.OrgID, start)
	if err != nil {
		return false, err
	}
	if !c.CreatedAt.Before(start) {
		used -= c.Amount
	}
	if c.Amount > cfg.AutoReloadMonthlyMax-used {
		return false, nil
	}
	// A new or declined invoice can be replaced if the shortfall changed.
	if (c.Tries == 0 || c.RetryAt != nil) && c.Amount != ReloadAmount(cfg, bal, used) {
		return false, nil
	}
	return true, nil
}

// cancel closes a pending charge nothing should collect any more.
func (s *Service) cancel(ctx context.Context, c *models.SavedCardCharge) error {
	if s.card != nil {
		s.card.VoidChargeInvoice(ctx, c.InvoiceID)
	}
	if err := s.charges.MarkFailed(ctx, c.ID, models.ChargeCanceled); err != nil {
		return err
	}
	s.changed(ctx, c.OrgID)
	return nil
}

// cancelPendingReload closes the workspace's pending automatic reload, if any.
func (s *Service) cancelPendingReload(ctx context.Context, orgID uuid.UUID) {
	c, err := s.charges.Pending(ctx, orgID)
	if err != nil || c == nil || c.Legacy || c.Kind != models.SavedCardAutoReload {
		return
	}
	if err := s.cancel(ctx, c); err != nil {
		log.Warn().Err(err).Str("charge_id", c.ID.String()).Msg("cancel pending automatic reload")
	}
}

// giveUp fails a charge whose Stripe calls kept failing for maxTries attempts.
func (s *Service) giveUp(ctx context.Context, c *models.SavedCardCharge, cause error) error {
	if cur, err := s.charges.Get(ctx, c.ID); err == nil && cur != nil {
		c.InvoiceID = cur.InvoiceID
	}
	s.card.VoidChargeInvoice(ctx, c.InvoiceID)
	if err := s.charges.MarkFailed(ctx, c.ID, models.ReloadUnavailable); err != nil {
		return err
	}
	if c.Kind == models.SavedCardAutoReload {
		s.disable(ctx, c.OrgID, models.ReloadUnavailable)
	}
	s.changed(ctx, c.OrgID)
	return fmt.Errorf("charge %s failed after %d tries: %w", c.ID, maxTries, cause)
}

// disable stops automatic reload after a permanent failure and alerts billing managers.
func (s *Service) disable(ctx context.Context, orgID uuid.UUID, code string) {
	s.cancelPendingReload(ctx, orgID)
	turnedOff, err := s.settings.DisableAutoReload(ctx, orgID, code)
	if err != nil || !turnedOff {
		return
	}
	if s.audit != nil {
		s.audit.LogAction(ctx, orgID, uuid.Nil, models.AuditActionUpdate, models.AuditEntityCreditGrant, nil, "", "", nil, map[string]string{
			"auto_reload": "off", "reason": code,
		})
	}
	if s.notifier != nil {
		s.notifier.NotifyOrg(ctx, orgID, models.PermManageBilling, uuid.Nil, models.NotifBillingAlert,
			"Automatic reload is off", reloadFailureCopy(code), "/app/settings/billing/balance", map[string]any{"reason": code}, "balance_reload_failed")
	}
}

func reloadFailureCopy(code string) string {
	switch code {
	case models.ReloadAuthenticationRequired:
		return "Your bank asked to confirm the last automatic reload, which can't happen without you. Automatic reload is off. Existing subscriptions still renew. Add money once to confirm the card, then turn it back on."
	case models.ReloadNoPaymentMethod:
		return "There is no saved card to charge. Automatic reload is off. Add a card, then turn it back on."
	case models.ReloadCardDeclined:
		return "The card on file was declined. Automatic reload is off. Existing subscriptions still renew. Update the card, then turn it back on."
	}
	return "The last automatic reload could not be charged. Automatic reload is off. Existing subscriptions still renew. Check the card, then turn it back on."
}

// SettleChargeInvoice settles a charge whose invoice Stripe reports paid.
func (s *Service) SettleChargeInvoice(ctx context.Context, chargeID uuid.UUID, invoiceID string) error {
	c, err := s.charges.Get(ctx, chargeID)
	if err != nil {
		return err
	}
	if c == nil {
		return fmt.Errorf("unknown balance charge %s", chargeID)
	}
	return s.settle(ctx, c, invoiceID)
}

// settle adds a paid charge to the balance. The grant is keyed on the invoice,
// so whichever of the request, the sweep or the webhook sees it paid first adds
// it, and the others change nothing.
func (s *Service) settle(ctx context.Context, c *models.SavedCardCharge, invoiceID string) error {
	reason := "balance_top_up"
	switch c.Kind {
	case models.SavedCardAutoReload:
		reason = "auto_reload"
	case models.SavedCardStore:
		reason = "store_card_charge"
	}
	if _, err := s.credits.GrantPurchased(ctx, c.OrgID, c.Amount, reason, "invoice:"+invoiceID); err != nil {
		return err
	}
	won, err := s.charges.MarkSucceeded(ctx, c.ID)
	if err != nil {
		return err
	}
	if !won {
		return nil
	}
	if c.Kind == models.SavedCardStore && s.storeChargePaid != nil {
		s.storeChargePaid(ctx, c.OrgID, c.ChargeKey)
	}
	_ = s.settings.RearmNotices(ctx, c.OrgID)
	if c.Kind == models.SavedCardStore && s.notifier != nil {
		// Once per charge, whichever of the request, the sweep or the webhook settled it.
		s.notifier.NotifyOrg(ctx, c.OrgID, models.PermManageBilling, uuid.Nil, models.NotifBillingAlert,
			fmt.Sprintf("You were charged $%.2f", c.Amount.USD()), chargedCopy(c), "/app/settings/billing",
			map[string]any{"charge_id": c.ID.String()}, "store_card_charge_"+c.ID.String())
	}
	if s.audit != nil {
		s.audit.LogAction(ctx, c.OrgID, uuid.Nil, models.AuditActionCreate, models.AuditEntityCreditPurchase, nil, "", "", nil, map[string]string{
			"amount_usd": fmt.Sprintf("%.2f", c.Amount.USD()), "kind": c.Kind,
		})
	}
	s.changed(ctx, c.OrgID)
	return nil
}

// chargedCopy says what a store card charge paid for.
func chargedCopy(c *models.SavedCardCharge) string {
	if c.Description == "" {
		return fmt.Sprintf("Your card was charged $%.2f for domains and mailboxes. The receipt is with your invoices.", c.Amount.USD())
	}
	return fmt.Sprintf("Your card was charged $%.2f for %s. The receipt is with your invoices.", c.Amount.USD(), c.Description)
}

func (s *Service) changed(ctx context.Context, orgID uuid.UUID) {
	if bal, xerr := s.credits.GetBalance(ctx, orgID); xerr == nil {
		s.publisher.PublishCreditsChanged(ctx, orgID, bal)
	}
}

// TopUpResult is how a one-click top-up ended: "paid", or "processing" while the
// charge is still pending and the webhook or the sweep will finish it.
type TopUpResult struct {
	Status string
	Amount models.Micro
	// ChargedCents is what the card pays, the processing fee included.
	ChargedCents int64
}

// TopUp charges the saved card now, with the buyer present. A refusal comes
// back as *DeclinedError so the dashboard can offer Checkout instead.
func (s *Service) TopUp(ctx context.Context, orgID uuid.UUID, amount models.Micro) (*TopUpResult, error) {
	return s.chargeCard(ctx, &models.SavedCardCharge{OrgID: orgID, Kind: models.SavedCardTopUp, Amount: amount}, false)
}

// ChargeStore adds amount to the balance from the saved card for a store
// purchase or renewal, whatever the workspace's automatic reload says. key is
// the store charge's own key: a retry with it resumes or reports the charge it
// started instead of charging the card again, which is what makes a crash
// between the card and the debit safe. offSession is a renewal nobody is
// present for; the receipt carries description.
func (s *Service) ChargeStore(ctx context.Context, orgID uuid.UUID, amount models.Micro, key, description string, offSession bool) (*TopUpResult, error) {
	if key == "" {
		return nil, errors.New("a store charge needs a key")
	}
	return s.chargeCard(ctx, &models.SavedCardCharge{OrgID: orgID, Kind: models.SavedCardStore, Amount: amount,
		ChargeKey: key, Description: description}, offSession)
}

// StoreChargeStatus reads an existing store payment without attempting another charge.
func (s *Service) StoreChargeStatus(ctx context.Context, orgID uuid.UUID, key string) (string, error) {
	c, err := s.charges.GetByKey(ctx, orgID, key)
	if err != nil || c == nil || c.Kind != models.SavedCardStore {
		return "", err
	}
	return c.Status, nil
}

// chargeCard runs one saved-card charge to the end it reaches now: paid, still
// processing (the webhook or the sweep finishes it), or refused.
func (s *Service) chargeCard(ctx context.Context, in *models.SavedCardCharge, offSession bool) (*TopUpResult, error) {
	if s.card == nil {
		return nil, ErrNoPaymentMethod
	}
	unlock, ok := s.lock(ctx, in.OrgID)
	if !ok {
		return nil, ErrChargeInFlight
	}
	defer unlock()
	var c *models.SavedCardCharge
	if in.ChargeKey != "" {
		prior, err := s.charges.GetByKey(ctx, in.OrgID, in.ChargeKey)
		if err != nil {
			return nil, err
		}
		c = prior
	}
	var runErr error
	switch {
	case c == nil:
		customerID, pm, err := s.paymentMethod(ctx, in.OrgID)
		if err != nil {
			return nil, err
		}
		if pm == nil {
			return nil, ErrNoPaymentMethod
		}
		in.AmountCents, in.Currency, in.CustomerID, in.PaymentMethodID = chargedCents(in.Kind, in.Amount), "usd", customerID, pm.ID
		c, err = s.charges.Create(ctx, in)
		if errors.Is(err, ErrChargeInFlight) && s.supersedeSnoozedReload(ctx, in.OrgID) {
			c, err = s.charges.Create(ctx, in)
		}
		if err != nil {
			return nil, err
		}
		runErr = s.run(ctx, c, offSession)
	case c.Status == "pending":
		runErr = s.run(ctx, c, offSession)
	}
	var declined *DeclinedError
	if errors.As(runErr, &declined) {
		return nil, runErr
	}
	done, err := s.charges.Get(ctx, c.ID)
	if err != nil {
		return nil, errors.Join(runErr, err)
	}
	if done == nil {
		return nil, errors.Join(runErr, fmt.Errorf("charge %s is gone", c.ID))
	}
	switch done.Status {
	case "succeeded":
		return &TopUpResult{Status: "paid", Amount: done.Amount, ChargedCents: done.AmountCents}, nil
	case "pending":
		if runErr != nil {
			log.Warn().Err(runErr).Str("charge_id", c.ID.String()).Msg("card charge left for the sweep to finish")
		}
		return &TopUpResult{Status: "processing", Amount: done.Amount, ChargedCents: done.AmountCents}, nil
	case "failed":
		// Final for its key, whatever ended it, so the caller moves on rather than waiting on it.
		return nil, &DeclinedError{Code: chargeFailureCode(done.FailureCode)}
	}
	return nil, errors.Join(runErr, fmt.Errorf("charge %s ended %s", c.ID, done.Status))
}

// chargeFailureCode is the refusal a failed charge reports: the card's own, or payment_failed.
func chargeFailureCode(code string) string {
	switch code {
	case "", models.ReloadUnavailable, models.ChargeCanceled, models.ChargeExpired:
		return models.ReloadPaymentFailed
	}
	return code
}

// supersedeSnoozedReload closes an automatic reload waiting out a soft decline, so a
// charge someone needs now is not held for hours behind it; true when it closed one.
func (s *Service) supersedeSnoozedReload(ctx context.Context, orgID uuid.UUID) bool {
	c, err := s.charges.Pending(ctx, orgID)
	if err != nil || c == nil || c.Legacy || c.Kind != models.SavedCardAutoReload || c.RetryAt == nil || !c.RetryAt.After(time.Now()) {
		return false
	}
	return s.cancel(ctx, c) == nil
}

// SetAutoReload saves automatic reload. Turning it on needs a saved card, and
// starts a reload right away when the balance is already under the threshold;
// turning it off cancels a reload still pending.
func (s *Service) SetAutoReload(ctx context.Context, orgID uuid.UUID, enabled bool, threshold, amount, monthlyLimit models.Micro) (*models.AISpendSettings, error) {
	return s.setAutoReload(ctx, orgID, enabled, threshold, amount, monthlyLimit, false)
}

// SetMailboxReload tracks the mailbox bill until someone changes the settings by hand.
func (s *Service) SetMailboxReload(ctx context.Context, orgID uuid.UUID, threshold, amount, monthlyLimit models.Micro) error {
	_, err := s.setAutoReload(ctx, orgID, true, threshold, amount, monthlyLimit, true)
	return err
}

func (s *Service) setAutoReload(ctx context.Context, orgID uuid.UUID, enabled bool, threshold, amount, monthlyLimit models.Micro, forMailboxes bool) (*models.AISpendSettings, error) {
	if enabled && s.card != nil {
		if _, pm, err := s.paymentMethod(ctx, orgID); err != nil {
			return nil, err
		} else if pm == nil {
			return nil, ErrNoPaymentMethod
		}
	}
	out, err := s.settings.UpsertAutoReload(ctx, orgID, enabled, threshold, amount, monthlyLimit, forMailboxes)
	if err != nil || out == nil {
		return nil, err
	}
	if !enabled {
		s.cancelPendingReload(ctx, orgID)
		return out, nil
	}
	go func() {
		rctx, cancel := context.WithTimeout(context.Background(), opTimeout)
		defer cancel()
		if err := s.Reload(rctx, orgID); err != nil {
			log.Warn().Err(err).Str("org_id", orgID.String()).Msg("automatic reload after enabling failed")
		}
	}()
	return out, nil
}

// Start resumes charges that are due (a soft decline's retry time, or one a
// crash left half done) and starts reloads the per-charge hook could not, such
// as for work charged in a process without Stripe. Runs until ctx ends.
func (s *Service) Start(ctx context.Context) {
	if s.card == nil {
		return
	}
	t := time.NewTicker(time.Minute)
	defer t.Stop()
	for {
		s.sweep(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

func (s *Service) sweep(ctx context.Context) {
	// A yearly subscription's allowance still refreshes every month.
	if n, err := s.credits.RefreshAnnualAllowances(ctx); err != nil {
		log.Warn().Err(err).Msg("balance sweep: refresh annual allowances")
	} else if n > 0 {
		log.Info().Int("count", n).Msg("balance sweep: refreshed annual allowances")
	}
	if n, err := s.charges.CloseLegacy(ctx, time.Now().Add(-legacyPendingFor), models.ChargeExpired); err != nil {
		log.Warn().Err(err).Msg("balance sweep: close legacy charges")
	} else if n > 0 {
		log.Info().Int64("count", n).Msg("balance sweep: closed legacy charges")
	}
	due, err := s.charges.Due(ctx, time.Now(), staleAfter, 50)
	if err != nil {
		log.Warn().Err(err).Msg("balance sweep: list due charges")
	}
	for i := range due {
		c := due[i]
		func() {
			unlock, ok := s.lock(ctx, c.OrgID)
			if !ok {
				return
			}
			defer unlock()
			cctx, cancel := context.WithTimeout(ctx, opTimeout)
			defer cancel()
			if err := s.run(cctx, &c, true); err != nil {
				var declined *DeclinedError
				if !errors.As(err, &declined) {
					log.Warn().Err(err).Str("charge_id", c.ID.String()).Msg("balance sweep: resume charge")
				}
			}
		}()
	}
	orgs, err := s.settings.AutoReloadDue(ctx, 100)
	if err != nil {
		log.Warn().Err(err).Msg("balance sweep: list reloads due")
		return
	}
	for _, orgID := range orgs {
		cctx, cancel := context.WithTimeout(ctx, opTimeout)
		if err := s.Reload(cctx, orgID); err != nil {
			var declined *DeclinedError
			if !errors.As(err, &declined) {
				log.Warn().Err(err).Str("org_id", orgID.String()).Msg("balance sweep: reload")
			}
		}
		cancel()
	}
}

// State is everything the balance page shows about paying.
type State struct {
	Settings          *models.AISpendSettings
	PaymentMethod     *stripe.PaymentMethodSummary
	ReloadedThisMonth models.Micro
	LastReload        *models.SavedCardCharge
	Pending           *models.SavedCardCharge
}

func (s *Service) State(ctx context.Context, orgID uuid.UUID) (*State, error) {
	cfg, err := s.settings.Get(ctx, orgID)
	if err != nil {
		return nil, err
	}
	if cfg == nil {
		cfg = credits.DefaultSpendSettings(orgID)
	}
	out := &State{Settings: cfg}
	if s.card != nil {
		if _, pm, err := s.paymentMethod(ctx, orgID); err == nil {
			out.PaymentMethod = pm
		}
	}
	if out.ReloadedThisMonth, err = s.charges.ReloadedSince(ctx, orgID, monthStart(time.Now())); err != nil {
		return nil, err
	}
	if out.LastReload, err = s.charges.LastSucceeded(ctx, orgID, models.SavedCardAutoReload); err != nil {
		return nil, err
	}
	if out.Pending, err = s.charges.Pending(ctx, orgID); err != nil {
		return nil, err
	}
	return out, nil
}
