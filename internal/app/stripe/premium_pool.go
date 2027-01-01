package stripe

import (
	"context"
	"errors"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/stripe/stripe-go/v86"
	"github.com/stripe/stripe-go/v86/invoice"
	"github.com/stripe/stripe-go/v86/product"
	"github.com/stripe/stripe-go/v86/subscription"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

// The Premium pool is a second item on the workspace's plan subscription,
// priced inline from the size catalogue so no Stripe price has to be set up by hand.
const (
	premiumPoolProductID = "warmbly_premium_pool"
	premiumPoolSizeKey   = "premium_pool_size"
)

// PremiumPoolQuote binds a server-priced change to its starting plan and purchased size.
type PremiumPoolQuote struct {
	PlanPriceID string
	CurrentSize int
	Size        int
	ChargeCents int64
	Yearly      bool
}

// PremiumPoolPreview is what changing the Premium pool size charges now and from the next invoice.
type PremiumPoolPreview struct {
	AmountDueCents  int64     `json:"amount_due_cents"`
	ProrationCents  int64     `json:"proration_cents"`
	Currency        string    `json:"currency"`
	NextBillingDate time.Time `json:"next_billing_date"`
}

func isPremiumPoolItem(it *stripe.SubscriptionItem) bool {
	if it == nil {
		return false
	}
	if _, ok := it.Metadata[premiumPoolSizeKey]; ok {
		return true
	}
	return it.Price != nil && it.Price.Product != nil && it.Price.Product.ID == premiumPoolProductID
}

// planItem is the subscription's plan item: the first that is not the Premium pool.
func planItem(sub *stripe.Subscription) *stripe.SubscriptionItem {
	if sub == nil || sub.Items == nil {
		return nil
	}
	for _, it := range sub.Items.Data {
		if !isPremiumPoolItem(it) {
			return it
		}
	}
	return nil
}

func premiumPoolItem(sub *stripe.Subscription) *stripe.SubscriptionItem {
	if sub == nil || sub.Items == nil {
		return nil
	}
	for _, it := range sub.Items.Data {
		if isPremiumPoolItem(it) {
			return it
		}
	}
	return nil
}

func premiumPoolItemSize(it *stripe.SubscriptionItem) int {
	if it == nil {
		return 0
	}
	n, _ := strconv.Atoi(it.Metadata[premiumPoolSizeKey])
	return max(n, 0)
}

func interval(yearly bool) string {
	if yearly {
		return "year"
	}
	return "month"
}

// premiumPoolItemParams sets the Premium pool item to size at chargeCents an
// interval, or removes it when nothing is charged.
func premiumPoolItemParams(existing *stripe.SubscriptionItem, size int, chargeCents int64, yearly bool) *stripe.SubscriptionItemsParams {
	if chargeCents <= 0 || size <= 0 {
		if existing == nil {
			return nil
		}
		return &stripe.SubscriptionItemsParams{ID: stripe.String(existing.ID), Deleted: stripe.Bool(true)}
	}
	p := &stripe.SubscriptionItemsParams{
		PriceData: &stripe.SubscriptionItemPriceDataParams{
			Currency:   stripe.String("usd"),
			Product:    stripe.String(premiumPoolProductID),
			Recurring:  &stripe.SubscriptionItemPriceDataRecurringParams{Interval: stripe.String(interval(yearly))},
			UnitAmount: stripe.Int64(chargeCents),
		},
		Quantity: stripe.Int64(1),
		Metadata: map[string]string{premiumPoolSizeKey: strconv.Itoa(size)},
	}
	if existing != nil {
		p.ID = stripe.String(existing.ID)
	}
	return p
}

// ensurePremiumPoolProduct creates the product the inline prices name, once per Stripe account.
func ensurePremiumPoolProduct() error {
	if _, err := product.Get(premiumPoolProductID, nil); err == nil {
		return nil
	} else {
		var se *stripe.Error
		if !errors.As(err, &se) || se.Code != stripe.ErrorCodeResourceMissing {
			return err
		}
	}
	_, err := product.New(&stripe.ProductParams{
		ID:          stripe.String(premiumPoolProductID),
		Name:        stripe.String("Premium warmup pool"),
		Description: stripe.String("Premium pool slots for warmup, by size."),
	})
	var se *stripe.Error
	if errors.As(err, &se) && se.Code == stripe.ErrorCodeResourceAlreadyExists {
		return nil
	}
	return err
}

func premiumPoolSizeChanged() *errx.Error {
	return errx.NewWithIdentifier(errx.Conflict, "premium_pool_change_in_progress", "Your Premium pool size changed. Review the current size and price before confirming.")
}

// A retry can find the requested item on Stripe before the change has been recorded locally.
func (q PremiumPoolQuote) itemChange(existing *stripe.SubscriptionItem) (*stripe.SubscriptionItemsParams, *errx.Error) {
	if premiumPoolItemIs(existing, q.Size, q.ChargeCents, q.Yearly) || (existing == nil && q.ChargeCents == 0) {
		return nil, nil
	}
	if premiumPoolItemSize(existing) != q.CurrentSize || (existing != nil && q.CurrentSize == 0) {
		return nil, premiumPoolSizeChanged()
	}
	return premiumPoolItemParams(existing, q.Size, q.ChargeCents, q.Yearly), nil
}

func (s *stripeService) premiumPoolSubscription(ctx context.Context, orgID uuid.UUID, q PremiumPoolQuote) (*models.Subscription, *stripe.Subscription, *errx.Error) {
	sub, err := s.subRepo.GetByOrganizationID(ctx, orgID)
	if err != nil {
		return nil, nil, errx.New(errx.Internal, "failed to get subscription")
	}
	if sub == nil || sub.StripeSubscriptionID == nil || strings.TrimSpace(*sub.StripeSubscriptionID) == "" {
		return nil, nil, errx.New(errx.BadRequest, "no active subscription")
	}
	if sub.PremiumPoolSize != q.CurrentSize {
		return nil, nil, premiumPoolSizeChanged()
	}
	stripeSub, xerr := s.GetSubscription(ctx, *sub.StripeSubscriptionID)
	if xerr != nil {
		return nil, nil, xerr
	}
	if it := planItem(stripeSub); it == nil || it.Price == nil || it.Price.ID != q.PlanPriceID {
		return nil, nil, errx.NewWithIdentifier(errx.Conflict, "premium_pool_change_in_progress", "This workspace's plan changed while the Premium pool was being priced. Reload and try again.")
	}
	return sub, stripeSub, nil
}

// PreviewPremiumPool previews the proration for the quoted change.
func (s *stripeService) PreviewPremiumPool(ctx context.Context, orgID uuid.UUID, q PremiumPoolQuote) (*PremiumPoolPreview, *errx.Error) {
	sub, stripeSub, xerr := s.premiumPoolSubscription(ctx, orgID, q)
	if xerr != nil {
		return nil, xerr
	}
	item, xerr := q.itemChange(premiumPoolItem(stripeSub))
	if xerr != nil {
		return nil, xerr
	}
	// An immediate proration invoice can end today, even when the plan renews later.
	nextBill := time.Unix(planItem(stripeSub).CurrentPeriodEnd, 0)
	if item == nil {
		return &PremiumPoolPreview{Currency: "usd", NextBillingDate: nextBill}, nil
	}
	if item.PriceData != nil {
		if err := ensurePremiumPoolProduct(); err != nil {
			return nil, errx.New(errx.Internal, "failed to prepare the Premium pool product")
		}
	}
	preview, err := invoice.CreatePreview(&stripe.InvoiceCreatePreviewParams{
		AutomaticTax: &stripe.InvoiceCreatePreviewAutomaticTaxParams{Enabled: stripe.Bool(false)},
		Customer:     stripe.String(sub.StripeCustomerID),
		Subscription: stripe.String(*sub.StripeSubscriptionID),
		SubscriptionDetails: &stripe.InvoiceCreatePreviewSubscriptionDetailsParams{
			Items:             []*stripe.InvoiceCreatePreviewSubscriptionDetailsItemParams{previewItem(item)},
			ProrationBehavior: stripe.String("always_invoice"),
		},
	})
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to preview the Premium pool change")
	}
	var proration int64
	for _, line := range preview.Lines.Data {
		if invoiceLineIsProration(line) {
			proration += line.Amount
		}
	}
	// The proration, less any credit the customer's balance applies to it.
	due := min(max(proration, 0), max(preview.AmountDue, 0))
	return &PremiumPoolPreview{
		AmountDueCents:  due,
		ProrationCents:  proration,
		Currency:        string(preview.Currency),
		NextBillingDate: nextBill,
	}, nil
}

func previewItem(p *stripe.SubscriptionItemsParams) *stripe.InvoiceCreatePreviewSubscriptionDetailsItemParams {
	out := &stripe.InvoiceCreatePreviewSubscriptionDetailsItemParams{ID: p.ID, Deleted: p.Deleted, Quantity: p.Quantity, Metadata: p.Metadata}
	if p.PriceData != nil {
		out.PriceData = &stripe.InvoiceCreatePreviewSubscriptionDetailsItemPriceDataParams{
			Currency:   p.PriceData.Currency,
			Product:    p.PriceData.Product,
			UnitAmount: p.PriceData.UnitAmount,
			Recurring: &stripe.InvoiceCreatePreviewSubscriptionDetailsItemPriceDataRecurringParams{
				Interval: p.PriceData.Recurring.Interval,
			},
		}
	}
	return out
}

// SetPremiumPool validates and applies the quote under the workspace's billing lock.
func (s *stripeService) SetPremiumPool(ctx context.Context, orgID uuid.UUID, q PremiumPoolQuote) (*string, *errx.Error) {
	var (
		itemID *string
		xerr   *errx.Error
	)
	lockErr := s.subRepo.LockPremiumPool(ctx, orgID, func(record func(int, *string) error) error {
		itemID, xerr = s.setPremiumPool(ctx, orgID, q, record)
		return nil
	})
	if xerr != nil {
		return nil, xerr
	}
	if lockErr != nil {
		return nil, errx.New(errx.Internal, "failed to record the Premium pool size")
	}
	return itemID, nil
}

func (s *stripeService) setPremiumPool(ctx context.Context, orgID uuid.UUID, q PremiumPoolQuote, record func(int, *string) error) (*string, *errx.Error) {
	_, stripeSub, xerr := s.premiumPoolSubscription(ctx, orgID, q)
	if xerr != nil {
		return nil, xerr
	}
	existing := premiumPoolItem(stripeSub)
	item, xerr := q.itemChange(existing)
	if xerr != nil {
		return nil, xerr
	}
	if item == nil {
		if err := recordPremiumPoolItem(record, existing); err != nil {
			return nil, errx.New(errx.Internal, "failed to record the Premium pool size")
		}
		if existing != nil {
			return &existing.ID, nil
		}
		return nil, nil
	}
	if item.PriceData != nil {
		if err := ensurePremiumPoolProduct(); err != nil {
			return nil, errx.New(errx.Internal, "failed to prepare the Premium pool product")
		}
	}
	var current int64
	if existing != nil && existing.Price != nil {
		current = existing.Price.UnitAmount
	}
	params := &stripe.SubscriptionParams{
		Items:             []*stripe.SubscriptionItemsParams{item},
		ProrationBehavior: stripe.String("create_prorations"),
		AutomaticTax:      &stripe.SubscriptionAutomaticTaxParams{Enabled: stripe.Bool(false)},
	}
	if q.ChargeCents > current {
		params.ProrationBehavior = stripe.String("always_invoice")
		params.PaymentBehavior = stripe.String("error_if_incomplete")
	}
	params.SetIdempotencyKey(premiumPoolChangeKey(stripeSub, existing))
	updated, err := subscription.Update(stripeSub.ID, params)
	if err != nil {
		var se *stripe.Error
		if errors.As(err, &se) && se.Type == stripe.ErrorTypeCard {
			return nil, errx.NewWithIdentifier(errx.PaymentRequired, "premium_pool_payment_failed", "The card on file was declined, so the Premium pool size was not changed.")
		}
		if errors.As(err, &se) && se.Type == stripe.ErrorTypeIdempotency {
			return nil, errx.NewWithIdentifier(errx.Conflict, "premium_pool_change_in_progress", "Another Premium pool change for this workspace was made at the same time. Reload and try again.")
		}
		return nil, errx.New(errx.Internal, "failed to update the Premium pool")
	}
	// Nothing else changes the item while the lock is held, so the answer is current.
	it := premiumPoolItem(updated)
	if err := recordPremiumPoolItem(record, it); err != nil {
		return nil, errx.New(errx.Internal, "failed to record the Premium pool size")
	}
	if it != nil {
		return &it.ID, nil
	}
	return nil, nil
}

// premiumPoolItemIs reports whether the item already charges chargeCents an interval for size.
func premiumPoolItemIs(it *stripe.SubscriptionItem, size int, chargeCents int64, yearly bool) bool {
	if it == nil || it.Price == nil || it.Price.Recurring == nil || chargeCents <= 0 {
		return false
	}
	return premiumPoolItemSize(it) == size && it.Price.UnitAmount == chargeCents && string(it.Price.Recurring.Interval) == interval(yearly)
}

// premiumPoolChangeKey names one change by the state it starts from, so a retry
// replays it, two changes racing from one state collide, and a later change gets
// a new key: every change gives the item a new inline price, and every add invoices.
func premiumPoolChangeKey(sub *stripe.Subscription, existing *stripe.SubscriptionItem) string {
	if existing != nil && existing.Price != nil {
		return "premium-pool:" + sub.ID + ":" + existing.ID + ":" + existing.Price.ID
	}
	latest := "none"
	if sub.LatestInvoice != nil {
		latest = sub.LatestInvoice.ID
	}
	return "premium-pool:" + sub.ID + ":add:" + latest
}

// planChangePremiumPool keeps the Premium pool item on a plan change: re-priced
// for the new plan's included size and interval, or removed when the plan covers it.
func planChangePremiumPool(stripeSub *stripe.Subscription, newPlan *models.Plan, yearly bool) (*stripe.SubscriptionItemsParams, *errx.Error) {
	existing := premiumPoolItem(stripeSub)
	if existing == nil {
		return nil, nil
	}
	size := premiumPoolItemSize(existing)
	charge, ok := newPlan.ExistingPremiumPoolCharge(size, yearly)
	if !ok || size == 0 {
		return nil, errx.NewWithIdentifier(errx.Conflict, "premium_pool_unavailable", "The current Premium pool size could not be priced. Contact support before changing plans.")
	}
	if charge > 0 {
		if err := ensurePremiumPoolProduct(); err != nil {
			return nil, errx.New(errx.Internal, "failed to prepare the Premium pool product")
		}
	}
	return premiumPoolItemParams(existing, size, charge, yearly), nil
}

// recordPremiumPool mirrors the subscription's Premium pool item onto the workspace.
// An event that agrees with the record writes nothing; one that disagrees is settled
// from Stripe's current state, so an event delivered out of order records nothing stale.
func (s *stripeService) recordPremiumPool(ctx context.Context, sub *models.Subscription, stripeSub *stripe.Subscription) error {
	if premiumPoolRecorded(sub, premiumPoolItem(stripeSub)) {
		return nil
	}
	return s.syncPremiumPool(ctx, sub.OrganizationID, stripeSub.ID)
}

// syncPremiumPool records the Premium pool item Stripe holds now, read under the workspace's lock.
func (s *stripeService) syncPremiumPool(ctx context.Context, orgID uuid.UUID, stripeSubID string) error {
	return s.subRepo.LockPremiumPool(ctx, orgID, func(record func(int, *string) error) error {
		current, err := subscription.Get(stripeSubID, nil)
		if err != nil {
			return err
		}
		return recordPremiumPoolItem(record, premiumPoolItem(current))
	})
}

func recordPremiumPoolItem(record func(int, *string) error, it *stripe.SubscriptionItem) error {
	if it == nil {
		return record(0, nil)
	}
	return record(premiumPoolItemSize(it), &it.ID)
}

func premiumPoolRecorded(sub *models.Subscription, it *stripe.SubscriptionItem) bool {
	if it == nil {
		return sub.PremiumPoolSize == 0 && sub.PremiumPoolStripeItemID == nil
	}
	return sub.PremiumPoolStripeItemID != nil && *sub.PremiumPoolStripeItemID == it.ID && sub.PremiumPoolSize == premiumPoolItemSize(it)
}
