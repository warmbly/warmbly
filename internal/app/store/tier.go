package store

import (
	"context"
	"fmt"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/app/instancesettings"
	"github.com/warmbly/warmbly/internal/models"
)

// Subscriptions resolves the plan a mailbox is priced at.
type Subscriptions interface {
	GetByOrganizationID(ctx context.Context, orgID uuid.UUID) (*models.Subscription, error)
}

// tierMonthly is the list price of a mailbox on the plan sub pays at.
func tierMonthly(r instancesettings.StoreRetail, sub *models.Subscription) int64 {
	switch sub.EffectivePlanID() {
	case models.AgencyProPlanID:
		return r.MailboxAgencyPro()
	case models.AgencyPlanID:
		return r.MailboxAgency()
	}
	return r.MailboxMonthly()
}

// mailboxMonthly is the monthly mailbox price at the plan the workspace pays at; an agency's client pays its agency's rate.
// A plan that cannot be read is an error, never the standard price.
func (s *Service) mailboxMonthly(ctx context.Context, orgID uuid.UUID) (int64, error) {
	r := s.retail(ctx)
	if s.Subscriptions == nil {
		return r.MailboxMonthly(), nil
	}
	sub, err := s.Subscriptions.GetByOrganizationID(ctx, orgID)
	if err != nil {
		return 0, err
	}
	return tierMonthly(r, sub), nil
}

// retier moves the workspace's mailboxes held at another plan's list price to the price of the plan it pays at now.
// A mailbox off the list (a provider rise carried over, an earlier list price) keeps its own price.
func (s *Service) retier(ctx context.Context, orgID uuid.UUID) {
	if s.Subscriptions == nil {
		return
	}
	price, err := s.mailboxMonthly(ctx, orgID)
	if err != nil {
		log.Warn().Err(err).Str("organization_id", orgID.String()).Msg("store: reading the plan for mailbox prices failed")
		return
	}
	r := s.retail(ctx)
	listed := map[int64]bool{r.MailboxMonthly(): true, r.MailboxAgency(): true, r.MailboxAgencyPro(): true}
	rows, err := s.Repo.OpenMailboxes(ctx, orgID)
	if err != nil {
		log.Warn().Err(err).Str("organization_id", orgID.String()).Msg("store: listing mailboxes to reprice failed")
		return
	}
	moved := 0
	for i := range rows {
		m := &rows[i]
		was := int64(m.MonthlyRetailMicros)
		if was == price || !listed[was] || !liveStatus(m.Status) {
			continue
		}
		if err := s.Repo.SetMailboxRetail(ctx, orgID, m.ID, models.Micro(price)); err != nil {
			log.Warn().Err(err).Str("store_mailbox_id", m.ID.String()).Msg("store: recording a plan price failed")
			continue
		}
		moved++
	}
	if moved == 0 || !s.metered() {
		return
	}
	rate := fmt.Sprintf("Your new plan covers %d mailboxes at no charge from their next renewal.", moved)
	if price > 0 {
		rate = fmt.Sprintf("The new plan rate applies to %d of your mailboxes at their next renewal. Each costs %s/month for its first year and %s/month after that.", moved, usd(price), usd(price+models.StoreMailboxIncreaseMicros))
	}
	s.notify(ctx, orgID, "Mailbox price changed with your plan", rate, mailboxesLink, "store_mailbox_tier")
}
