// Package premiumpool decides which mailboxes warm in the Premium pool: a
// workspace's slots come from its plan and the size it bought, and the sweep
// fills them with its mailboxes that clear the bar.
package premiumpool

import (
	"cmp"
	"context"
	"log"
	"slices"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/stripe"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// applyChunk bounds one transaction of the sweep.
const applyChunk = 1000

// Settings is the instance switch for the tier.
type Settings interface {
	PremiumPoolEnabled(ctx context.Context) bool
}

// Billing is the slice of the Stripe service that charges for a size.
type Billing interface {
	PreviewPremiumPool(ctx context.Context, orgID uuid.UUID, planPriceID string, size int, chargeCents int64, yearly bool) (*stripe.PremiumPoolPreview, *errx.Error)
	SetPremiumPool(ctx context.Context, orgID uuid.UUID, planPriceID string, size int, chargeCents int64, yearly bool) (*string, *errx.Error)
}

type Service struct {
	pool     repository.PremiumPoolRepository
	subs     repository.SubscriptionRepository
	plans    repository.PlanRepository
	settings Settings
	billing  Billing

	mu      sync.Mutex
	sweptAt *time.Time
}

// NewService builds the service; billing nil means the size cannot be bought here.
func NewService(pool repository.PremiumPoolRepository, subs repository.SubscriptionRepository, plans repository.PlanRepository, settings Settings, billing Billing) *Service {
	return &Service{pool: pool, subs: subs, plans: plans, settings: settings, billing: billing}
}

func (s *Service) enabled(ctx context.Context) bool {
	return s.billing != nil && s.settings != nil && s.settings.PremiumPoolEnabled(ctx)
}

// entitlement is what one workspace holds and which unit its slots belong to.
// An agency's client workspaces share the agency's included slots.
type entitlement struct {
	unit     uuid.UUID
	slots    int
	size     int
	included int
}

func (s *Service) entitlement(ctx context.Context, sub *models.Subscription, cache map[uuid.UUID]*models.Plan) (entitlement, error) {
	if sub == nil || sub.OrganizationID == uuid.Nil {
		return entitlement{}, nil
	}
	e := entitlement{unit: sub.OrganizationID}
	if !sub.HasPaidSubscription() {
		return e, nil
	}
	plan, err := s.plan(ctx, sub.EffectivePlanID(), cache)
	if err != nil {
		return e, err
	}
	if plan != nil {
		e.included = plan.PremiumPoolIncluded
	}
	if sub.IsManaged() && sub.ManagedByAgencyID != nil {
		e.unit = *sub.ManagedByAgencyID
		e.slots = e.included
		return e, nil
	}
	e.size = sub.PremiumPoolSize
	e.slots = max(e.size, e.included)
	return e, nil
}

func (s *Service) plan(ctx context.Context, id uuid.UUID, cache map[uuid.UUID]*models.Plan) (*models.Plan, error) {
	if p, ok := cache[id]; ok {
		return p, nil
	}
	p, err := s.plans.GetByID(ctx, id)
	if err != nil {
		return nil, err
	}
	if cache != nil {
		cache[id] = p
	}
	return p, nil
}

// shareCap limits fixed allocations against what every unit could fill.
func shareCap(demand int) int {
	return max(config.WarmupTopShareFloor, demand*config.WarmupTopMaxSharePercent/100)
}

// rank orders a unit's qualifying mailboxes: the owner's picks, then those
// already in, then the busiest, then the best placed.
func rank(c []repository.PremiumPoolCandidate) {
	slices.SortStableFunc(c, func(a, b repository.PremiumPoolCandidate) int {
		ap, bp := a.Preference == models.PremiumPoolPreferencePrefer, b.Preference == models.PremiumPoolPreferencePrefer
		if ap != bp {
			if ap {
				return -1
			}
			return 1
		}
		if a.Admitted != b.Admitted {
			if a.Admitted {
				return -1
			}
			return 1
		}
		if a.Sends7d != b.Sends7d {
			return cmp.Compare(b.Sends7d, a.Sends7d)
		}
		return cmp.Compare(b.InboxRate(), a.InboxRate())
	})
}

// Sweep admits and releases mailboxes so every unit holds at most its slots,
// filled with mailboxes that clear the bar. With the tier off it releases everyone.
func (s *Service) Sweep(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	admitted, err := s.pool.Admitted(ctx)
	if err != nil {
		return err
	}
	desired := make(map[uuid.UUID]bool)
	if s.enabled(ctx) {
		if desired, err = s.desired(ctx); err != nil {
			return err
		}
	}
	var admit, release []uuid.UUID
	for id := range admitted {
		if !desired[id] {
			release = append(release, id)
		}
	}
	for id := range desired {
		if _, ok := admitted[id]; !ok {
			admit = append(admit, id)
		}
	}
	for len(admit) > 0 || len(release) > 0 {
		a, r := admit[:min(len(admit), applyChunk)], release[:min(len(release), applyChunk)]
		if err := s.pool.Apply(ctx, a, r); err != nil {
			return err
		}
		admit, release = admit[len(a):], release[len(r):]
	}
	now := time.Now()
	s.sweptAt = &now
	return nil
}

func (s *Service) desired(ctx context.Context) (map[uuid.UUID]bool, error) {
	orgs, err := s.pool.Organizations(ctx)
	if err != nil {
		return nil, err
	}
	plans := make(map[uuid.UUID]*models.Plan)
	slots := make(map[uuid.UUID]int)
	unitOf := make(map[uuid.UUID]uuid.UUID, len(orgs))
	var entitled []uuid.UUID
	for _, org := range orgs {
		sub, err := s.subs.GetByOrganizationID(ctx, org)
		if err != nil {
			return nil, err
		}
		e, err := s.entitlement(ctx, sub, plans)
		if err != nil {
			return nil, err
		}
		if e.slots <= 0 {
			continue
		}
		unitOf[org] = e.unit
		slots[e.unit] = max(slots[e.unit], e.slots)
		entitled = append(entitled, org)
	}
	cands, err := s.pool.Candidates(ctx, entitled)
	if err != nil {
		return nil, err
	}
	byUnit := make(map[uuid.UUID][]repository.PremiumPoolCandidate)
	for _, c := range cands {
		if c.Qualifies() {
			u := unitOf[c.OrganizationID]
			byUnit[u] = append(byUnit[u], c)
		}
	}
	demand := 0
	for u, cs := range byUnit {
		demand += min(slots[u], len(cs))
	}
	limit := shareCap(demand)
	out := make(map[uuid.UUID]bool)
	for u, cs := range byUnit {
		if n := min(slots[u], limit); slots[u] != models.PremiumPoolUnlimited && len(cs) > n {
			rank(cs)
			cs = cs[:n]
		}
		for _, c := range cs {
			out[c.ID] = true
		}
	}
	return out, nil
}

// Status is the workspace's Premium pool as its billing page shows it.
func (s *Service) Status(ctx context.Context, orgID uuid.UUID) (*models.PremiumPoolStatus, *errx.Error) {
	st := &models.PremiumPoolStatus{}
	s.mu.Lock()
	st.SweptAt = s.sweptAt
	s.mu.Unlock()
	if !s.enabled(ctx) {
		st.Reason = "The Premium pool is not offered on this instance."
		return st, nil
	}
	st.Available = true
	sub, err := s.subs.GetByOrganizationID(ctx, orgID)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to load the subscription")
	}
	e, err := s.entitlement(ctx, sub, nil)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to load the plan")
	}
	st.Size, st.Included, st.Effective = e.size, e.included, e.slots
	st.Unlimited = e.slots == models.PremiumPoolUnlimited
	plan, yearly, reason := s.purchasable(ctx, sub)
	st.Purchasable, st.Reason, st.Yearly = reason == "", reason, yearly
	if plan == nil {
		plan = &models.Plan{PremiumPoolIncluded: e.included}
	} else {
		st.CurrentChargeCents, _ = plan.ExistingPremiumPoolCharge(e.size, yearly)
	}
	for _, size := range models.PremiumPoolSizes {
		charge, _ := plan.PremiumPoolCharge(size.Mailboxes, yearly)
		st.Sizes = append(st.Sizes, models.PremiumPoolSizeOffer{
			Mailboxes:        size.Mailboxes,
			Unlimited:        size.Mailboxes == models.PremiumPoolUnlimited,
			MonthlyCents:     size.MonthlyCents,
			YearlyCents:      size.MonthlyCents * models.PremiumPoolYearlyMonths,
			ChargeCents:      charge,
			BusinessDiscount: size.Mailboxes == models.PremiumPoolUnlimited && plan.IsBusiness(),
			Included:         size.Mailboxes <= plan.PremiumPoolIncluded,
		})
	}

	cands, err := s.pool.Candidates(ctx, []uuid.UUID{orgID})
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to count qualifying mailboxes")
	}
	for _, c := range cands {
		if c.Admitted {
			st.Admitted++
		}
		if c.Qualifies() {
			st.Qualifying++
		}
	}
	if st.Unlimited {
		return st, nil
	}
	all, err := s.pool.Admitted(ctx)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to count the Premium pool")
	}
	st.ShareCap = shareCap(len(all) - st.Admitted + min(st.Effective, st.Qualifying))
	return st, nil
}

// purchasable is the plan the workspace pays for and its interval, or why
// its size cannot be changed here.
func (s *Service) purchasable(ctx context.Context, sub *models.Subscription) (*models.Plan, bool, string) {
	if sub.IsManaged() {
		if sub.ManagedByAgencyID != nil {
			return nil, false, "This workspace uses the Premium pool slots of the agency that manages it."
		}
		return nil, false, "This workspace's plan is managed by Warmbly. Contact support to change the Premium pool."
	}
	if sub == nil || sub.StripeSubscriptionID == nil || *sub.StripeSubscriptionID == "" || !sub.Status.IsActive() {
		return nil, false, "A paid plan is needed to add the Premium pool."
	}
	plan, err := s.plans.GetByID(ctx, sub.PlanID)
	if err != nil || plan == nil {
		return nil, false, "This workspace's plan could not be read."
	}
	yearly := sub.StripePriceID != nil && plan.StripePriceIDYearly != nil && *sub.StripePriceID == *plan.StripePriceIDYearly
	return plan, yearly, ""
}

// premiumPoolQuote is a size priced against the plan price Stripe must still bill when it is applied.
type premiumPoolQuote struct {
	planPriceID string
	currentSize int
	charge      int64
	yearly      bool
}

// quote validates size and prices it for this workspace.
func (s *Service) quote(ctx context.Context, orgID uuid.UUID, size int) (premiumPoolQuote, *errx.Error) {
	if !s.enabled(ctx) {
		return premiumPoolQuote{}, errx.NewWithIdentifier(errx.Conflict, "premium_pool_unavailable", "The Premium pool is not offered on this instance.")
	}
	sub, err := s.subs.GetByOrganizationID(ctx, orgID)
	if err != nil {
		return premiumPoolQuote{}, errx.New(errx.Internal, "failed to load the subscription")
	}
	plan, yearly, reason := s.purchasable(ctx, sub)
	if reason != "" {
		return premiumPoolQuote{}, errx.NewWithIdentifier(errx.Conflict, "premium_pool_unavailable", reason)
	}
	charge, ok := plan.PremiumPoolCharge(size, yearly)
	if !ok {
		return premiumPoolQuote{}, errx.NewWithIdentifier(errx.BadRequest, "premium_pool_invalid_size", "Choose 250 slots, Unlimited, or remove the Premium pool add-on.")
	}
	q := premiumPoolQuote{currentSize: sub.PremiumPoolSize, yearly: yearly, charge: charge}
	if sub.StripePriceID != nil {
		q.planPriceID = *sub.StripePriceID
	}
	return q, nil
}

// Preview is what moving to size would charge now and from the next invoice.
func (s *Service) Preview(ctx context.Context, orgID uuid.UUID, size int) (*stripe.PremiumPoolPreview, *errx.Error) {
	q, xerr := s.quote(ctx, orgID, size)
	if xerr != nil {
		return nil, xerr
	}
	return s.billing.PreviewPremiumPool(ctx, orgID, q.planPriceID, size, q.charge, q.yearly)
}

// SetSize charges for size and records it; the next sweep fills the slots.
func (s *Service) SetSize(ctx context.Context, orgID uuid.UUID, size int, expectedChargeCents *int64) (*models.PremiumPoolStatus, *errx.Error) {
	q, xerr := s.quote(ctx, orgID, size)
	if xerr != nil {
		return nil, xerr
	}
	// Old clients can still add and remove 250 slots, but cannot confirm Unlimited or leaving a retired size.
	if expectedChargeCents == nil && (size == models.PremiumPoolUnlimited || q.currentSize > models.PremiumPoolFixedSize) {
		return nil, errx.NewWithIdentifier(errx.Conflict, "premium_pool_change_in_progress", "Reload Billing to review the current Premium pool prices before confirming.")
	}
	if expectedChargeCents != nil && q.charge != *expectedChargeCents {
		return nil, errx.NewWithIdentifier(errx.Conflict, "premium_pool_change_in_progress", "Your Premium pool rate changed. Review the new price before confirming.")
	}
	// Billing refuses the quote if the plan it was priced on is no longer billed, and records the result.
	if _, xerr := s.billing.SetPremiumPool(ctx, orgID, q.planPriceID, size, q.charge, q.yearly); xerr != nil {
		return nil, xerr
	}
	go func() {
		if err := s.Sweep(context.WithoutCancel(ctx)); err != nil {
			log.Printf("premium pool sweep after a size change failed: %v", err)
		}
	}()
	return s.Status(ctx, orgID)
}

// SetPreference records the owner's say over one mailbox's slot.
func (s *Service) SetPreference(ctx context.Context, orgID, mailboxID uuid.UUID, preference string) *errx.Error {
	if !models.ValidPremiumPoolPreference(preference) {
		return errx.NewWithIdentifier(errx.BadRequest, "invalid_premium_pool_preference", "Preference must be auto, prefer or never.")
	}
	ok, err := s.pool.SetPreference(ctx, orgID, mailboxID, preference)
	if err != nil {
		return errx.New(errx.Internal, "failed to save the Premium pool preference")
	}
	if !ok {
		return errx.New(errx.NotFound, "mailbox not found")
	}
	if preference == models.PremiumPoolPreferenceNever {
		if err := s.pool.Apply(ctx, nil, []uuid.UUID{mailboxID}); err != nil {
			return errx.New(errx.Internal, "failed to leave the Premium pool")
		}
	}
	return nil
}

// Tiers is the operator's readout: members and placement per tier, and the traffic between them.
type Tiers struct {
	Since time.Time                        `json:"since"`
	Tiers []repository.PremiumPoolTierStat `json:"tiers"`
	Flows []repository.PremiumPoolFlow     `json:"flows"`
}

func (s *Service) Tiers(ctx context.Context) (*Tiers, *errx.Error) {
	since := time.Now().AddDate(0, 0, -models.WarmupPlacementWindowDays)
	stats, err := s.pool.TierStats(ctx, since)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to read warmup tiers")
	}
	flows, err := s.pool.Flows(ctx, since)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to read warmup tier flows")
	}
	return &Tiers{Since: since, Tiers: stats, Flows: flows}, nil
}
