package store

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/app/balance"
	"github.com/warmbly/warmbly/internal/app/credits"
	"github.com/warmbly/warmbly/internal/app/instancesettings"
	"github.com/warmbly/warmbly/internal/models"
)

// Card charges are few and large: a store charge that needs the card tops the
// balance up by at least the store's minimum, and the store keeps the
// workspace's automatic reload sized to its mailboxes, so a month's bundle
// normally comes out of the balance with no card charge on the day.

// preBundleReload is how long before a billing run the balance is reloaded for it.
const preBundleReload = 48 * time.Hour

func (s *Service) reloadSettings(ctx context.Context, orgID uuid.UUID) *models.AISpendSettings {
	if s.Cards != nil {
		if st, err := s.Cards.State(ctx, orgID); err == nil && st != nil && st.Settings != nil {
			return st.Settings
		}
	}
	return nil
}

// cardFloor is the least a card is charged now: the store's minimum, or the reload amount when reload is on.
func (s *Service) cardFloor(ctx context.Context, cfg *models.AISpendSettings, mailboxRenewal bool) int64 {
	r := s.retail(ctx)
	if mailboxRenewal && (cfg == nil || !cfg.AutoReloadEnabled) {
		return mailboxRenewalTerms(r).MinCardChargeMicros
	}
	floor := r.MinCardCharge()
	if cfg != nil && cfg.AutoReloadEnabled {
		floor = max(floor, int64(cfg.AutoReloadAmount))
	}
	return floor
}

// reloadHeadroom is what a card charge adds so that, with automatic reload on,
// the store's debit does not leave the balance under the reload threshold and
// set off a second card charge minutes later: at most the reload that would
// follow (its amount, within the month's reload limit), 0 when none would.
// change is what the charge and the debit together do to the balance.
func (s *Service) reloadHeadroom(ctx context.Context, orgID uuid.UUID, cfg *models.AISpendSettings, change int64) int64 {
	if !cfg.AutoReloadEnabled || s.Cards == nil || s.Credits == nil {
		return 0
	}
	read := s.Credits.GetBalance
	if cfg.AutoReloadForMailboxes {
		read = s.Credits.GetPurchasedBalance
	}
	whole, xerr := read(ctx, orgID)
	if xerr != nil {
		return 0
	}
	after := int64(whole) + change
	if after >= int64(cfg.AutoReloadThreshold) {
		return 0
	}
	st, err := s.Cards.State(ctx, orgID)
	if err != nil || st == nil {
		return 0
	}
	reload := balance.ReloadAmount(cfg, models.Micro(after), st.ReloadedThisMonth)
	return ceilCent(min(int64(cfg.AutoReloadThreshold)-after, int64(reload)))
}

// neverConfigured reports automatic reload nobody has touched.
func neverConfigured(cfg *models.AISpendSettings) bool {
	def := credits.DefaultSpendSettings(cfg.OrgID)
	return !cfg.AutoReloadEnabled && cfg.AutoReloadThreshold == def.AutoReloadThreshold && cfg.AutoReloadAmount == def.AutoReloadAmount &&
		cfg.AutoReloadFailureCode == "" && cfg.AutoReloadFailedAt == nil
}

// monthlyMailboxes is what the workspace's mailboxes cost a month, the size of its next bundle.
func (s *Service) monthlyMailboxes(ctx context.Context, orgID uuid.UUID) int64 {
	boxes, err := s.Repo.OpenMailboxes(ctx, orgID)
	if err != nil {
		return 0
	}
	var total int64
	for i := range boxes {
		m := &boxes[i]
		if m.Status == "active" || m.Status == "suspended" || m.Status == "provisioning" || (m.Status == "cancelling" && m.UnpaidCancel) {
			total += int64(m.RenewalMicros())
		}
	}
	return total
}

// The mailbox bill is the trigger. The card minimum is how much to add for a small shortfall.
func (s *Service) reloadTargets(ctx context.Context, orgID uuid.UUID, cfg *models.AISpendSettings, addMonthly int64) (threshold, amount int64) {
	threshold = min(s.monthlyMailboxes(ctx, orgID)+addMonthly, int64(credits.ReloadThresholdMax))
	amount = ceilCent(max(s.retail(ctx).MinCardCharge(), int64(credits.AutoReloadMin)))
	if threshold < int64(credits.ReloadThresholdMin) || amount > int64(cfg.AutoReloadMonthlyMax) {
		return 0, 0
	}
	return threshold, amount
}

// reloadPlan is the workspace's automatic reload as it stands after a purchase adding addMonthly.
func (s *Service) reloadPlan(ctx context.Context, orgID uuid.UUID, cfg *models.AISpendSettings, card bool, addMonthly int64) AutoReload {
	acct, err := s.Repo.GetAccount(ctx, orgID)
	switch {
	case acct != nil && acct.ReloadManaged && cfg.AutoReloadForMailboxes:
		thr, amt := s.reloadTargets(ctx, orgID, cfg, addMonthly)
		return AutoReload{Enabled: amt > 0, ThresholdMicros: thr, AmountMicros: amt, StoreManaged: true}
	case err == nil && (acct == nil || !acct.ReloadDecided) && card && neverConfigured(cfg):
		thr, amt := s.reloadTargets(ctx, orgID, cfg, addMonthly)
		return AutoReload{Enabled: amt > 0, ThresholdMicros: thr, AmountMicros: amt, StoreManaged: true}
	}
	return AutoReload{Enabled: cfg.AutoReloadEnabled, ThresholdMicros: int64(cfg.AutoReloadThreshold), AmountMicros: int64(cfg.AutoReloadAmount)}
}

// adoptAutoReload turns automatic reload on with a workspace's first store
// purchase, unless the buyer said not to or the workspace set it up itself.
func (s *Service) adoptAutoReload(ctx context.Context, orgID uuid.UUID, want *bool) {
	if !s.metered() || s.Cards == nil {
		return
	}
	acct, err := s.Repo.GetAccount(ctx, orgID)
	if err != nil || acct == nil || acct.ReloadDecided {
		return
	}
	cfg := s.reloadSettings(ctx, orgID)
	if (want != nil && !*want) || (cfg != nil && !neverConfigured(cfg)) {
		_ = s.Repo.SetReloadState(ctx, orgID, false, 0, 0)
		return
	}
	if cfg == nil {
		return
	}
	thr, amt := s.reloadTargets(ctx, orgID, cfg, 0)
	if amt <= 0 {
		return
	}
	if err := s.Cards.SetMailboxReload(ctx, orgID, models.Micro(thr), models.Micro(amt), cfg.AutoReloadMonthlyMax); err != nil {
		// No card yet: the next purchase decides again.
		log.Info().Str("org_id", orgID.String()).Str("reason", reasonOf(err)).Msg("store: automatic reload not turned on")
	}
}

// syncAutoReload keeps a store-managed reload sized to the mailboxes, and
// lets go of it for good once the workspace changed it by hand.
func (s *Service) syncAutoReload(ctx context.Context, orgID uuid.UUID) {
	if !s.metered() || s.Cards == nil {
		return
	}
	acct, err := s.Repo.GetAccount(ctx, orgID)
	if err != nil || acct == nil || !acct.ReloadManaged {
		return
	}
	st, err := s.Cards.State(ctx, orgID)
	if err != nil || st == nil || st.Settings == nil {
		return
	}
	cfg := st.Settings
	if !cfg.AutoReloadEnabled || !cfg.AutoReloadForMailboxes {
		_ = s.Repo.SetReloadState(ctx, orgID, false, 0, 0)
		return
	}
	thr, amt := s.reloadTargets(ctx, orgID, cfg, 0)
	if amt == 0 || (models.Micro(thr) == cfg.AutoReloadThreshold && models.Micro(amt) == cfg.AutoReloadAmount) {
		return
	}
	if err := s.Cards.SetMailboxReload(ctx, orgID, models.Micro(thr), models.Micro(amt), cfg.AutoReloadMonthlyMax); err != nil {
		log.Info().Str("org_id", orgID.String()).Str("reason", reasonOf(err)).Msg("store: resizing automatic reload failed")
	}
}

func mailboxRenewalTerms(r instancesettings.StoreRetail) MailboxRenewalTerms {
	return MailboxRenewalTerms{
		LeadDays:            max(7, r.MailboxBillLead()),
		MinCardChargeMicros: ceilCent(max(int64(credits.AutoReloadMin), r.MinCardCharge())),
	}
}

// prepareBundle reloads when enabled and reports whether to collect the mailbox bill early.
func (s *Service) prepareBundle(ctx context.Context, acct *models.StoreAccount, remaining, lead time.Duration, window time.Time) bool {
	if !s.metered() {
		return false
	}
	if !acct.AutoReloadEnabled {
		return remaining <= mailboxRenewalTerms(s.retail(ctx)).lead()
	}
	if s.Cards == nil || remaining > lead+preBundleReload {
		return false
	}
	// A known mailbox bill needs no seat forecast to trigger the balance check.
	rows, err := s.Repo.MailboxesDue(ctx, acct.OrganizationID, window, s.now())
	if err != nil {
		return false
	}
	if len(rows) == 0 {
		sc := s.socialAddon()
		if sc == nil {
			return false
		}
		if seats, err := sc.SeatsDue(ctx, acct.OrganizationID, window); err != nil || seats.Count == 0 {
			return false
		}
	}
	if err := s.Cards.ReloadForBundle(ctx, acct.OrganizationID); err != nil {
		log.Info().Str("org_id", acct.OrganizationID.String()).Str("reason", reasonOf(err)).Msg("store: reload before the mailbox bundle failed")
	}
	return false
}

func (t MailboxRenewalTerms) lead() time.Duration {
	return time.Duration(t.LeadDays) * 24 * time.Hour
}
