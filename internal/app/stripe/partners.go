package stripe

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"
	"unicode"

	"github.com/google/uuid"
	"github.com/stripe/stripe-go/v86"
	"github.com/stripe/stripe-go/v86/creditnote"
	"github.com/stripe/stripe-go/v86/customer"
	"github.com/stripe/stripe-go/v86/dispute"
	"github.com/stripe/stripe-go/v86/invoice"
	"github.com/stripe/stripe-go/v86/invoicepayment"
	"github.com/stripe/stripe-go/v86/paymentmethod"
	"github.com/warmbly/warmbly/internal/models"
)

// Older webhook versions put price and tax amounts directly on the line.
type legacyPartnerLine struct {
	Price            *stripe.Price `json:"price"`
	Type             string        `json:"type"`
	Proration        bool          `json:"proration"`
	SubscriptionItem string        `json:"subscription_item"`
	TaxAmounts       []struct {
		Amount    int64 `json:"amount"`
		Inclusive bool  `json:"inclusive"`
	} `json:"tax_amounts"`
}

func (s *stripeService) partnerInvoice(ctx context.Context, orgID uuid.UUID, subID string, inv *stripe.Invoice, raw json.RawMessage) error {
	switch inv.BillingReason {
	case stripe.InvoiceBillingReasonSubscriptionCreate, stripe.InvoiceBillingReasonSubscriptionCycle, stripe.InvoiceBillingReasonSubscriptionUpdate:
	default:
		return nil
	}
	if inv.ID == "" || inv.Lines == nil {
		return nil
	}
	referred, err := s.partners.Referred(ctx, orgID)
	if err != nil || !referred {
		return err
	}
	var old struct {
		Lines struct {
			Data []legacyPartnerLine `json:"data"`
		} `json:"lines"`
	}
	lines := inv.Lines.Data
	if inv.Lines.HasMore {
		lines = nil
		it := invoice.ListLines(&stripe.InvoiceListLinesParams{Invoice: stripe.String(inv.ID), ListParams: stripe.ListParams{Context: ctx}})
		for it.Next() {
			lines = append(lines, it.InvoiceLineItem())
		}
		if err := it.Err(); err != nil {
			return err
		}
	} else if err := json.Unmarshal(raw, &old); err != nil {
		return err
	}

	p := models.PartnerPayment{OrganizationID: orgID, InvoiceID: inv.ID, PaidAt: time.Unix(inv.Created, 0).UTC()}
	if inv.StatusTransitions != nil && inv.StatusTransitions.PaidAt > 0 {
		p.PaidAt = time.Unix(inv.StatusTransitions.PaidAt, 0).UTC()
	}
	baseLines := make(map[string]bool)
	for i, line := range lines {
		if line == nil {
			continue
		}
		baseLines[line.ID] = false
		var legacy legacyPartnerLine
		if i < len(old.Lines.Data) {
			legacy = old.Lines.Data[i]
		}
		priceID := partnerPlanPrice(line, legacy, subID)
		if priceID == "" {
			continue
		}
		plan, err := s.planRepo.GetByStripePriceID(ctx, priceID)
		if err != nil {
			return err
		}
		// Never use the workspace's current plan as a fallback for an unknown price.
		if plan == nil || plan.IsAgencyPlan() {
			continue
		}
		amount := partnerLineAmount(line, legacy)
		baseLines[line.ID] = true
		p.AmountCents += amount
		if amount > 0 {
			p.Interval = models.DurationMonth
			if (plan.StripePriceIDYearly != nil && priceID == *plan.StripePriceIDYearly) || plan.Duration == models.DurationYear {
				p.Interval = models.DurationYear
			}
		}
	}
	if p.AmountCents > 0 && inv.PrePaymentCreditNotesAmount > 0 {
		credited, err := partnerPlanCredits(ctx, inv, baseLines)
		if err != nil {
			return err
		}
		p.AmountCents -= credited
	}
	p.AmountCents = min(p.AmountCents, inv.AmountPaid)
	if p.AmountCents <= 0 {
		return nil
	}
	return s.partners.RecordPayment(ctx, p)
}

// Stripe leaves invoice lines unchanged when a credit note reduces the balance due.
func partnerPlanCredits(ctx context.Context, inv *stripe.Invoice, baseLines map[string]bool) (int64, error) {
	params := stripe.ListParams{Context: ctx}
	notes := creditnote.List(&stripe.CreditNoteListParams{Invoice: stripe.String(inv.ID), ListParams: params})
	var total, credited int64
	for notes.Next() {
		note := notes.CreditNote()
		if note.Status != stripe.CreditNoteStatusIssued || note.PrePaymentAmount == 0 {
			continue
		}
		total += note.PrePaymentAmount
		var lines []*stripe.CreditNoteLineItem
		if note.Lines != nil && !note.Lines.HasMore {
			lines = note.Lines.Data
		} else {
			it := creditnote.ListLines(&stripe.CreditNoteListLinesParams{CreditNote: stripe.String(note.ID), ListParams: params})
			for it.Next() {
				lines = append(lines, it.CreditNoteLineItem())
			}
			if err := it.Err(); err != nil {
				return 0, err
			}
		}
		var deduction int64
		for _, line := range lines {
			// Apply unallocated credits to the base first. An add-on credit only offsets that add-on.
			if eligible, known := baseLines[line.InvoiceLineItem]; known && !eligible && line.InvoiceLineItem != "" {
				continue
			}
			net := line.Amount
			if len(line.PretaxCreditAmounts) == 0 {
				net -= line.DiscountAmount
			}
			for _, credit := range line.PretaxCreditAmounts {
				net -= credit.Amount
			}
			for _, tax := range line.Taxes {
				if tax.TaxBehavior == "inclusive" {
					net -= tax.Amount
				}
			}
			deduction += net
		}
		credited += min(max(deduction, 0), note.PrePaymentAmount)
	}
	if err := notes.Err(); err != nil {
		return 0, err
	}
	if total != inv.PrePaymentCreditNotesAmount {
		return 0, errors.New("stripe: pending invoice credit note reconciliation")
	}
	return credited, nil
}

func partnerPlanPrice(line *stripe.InvoiceLineItem, legacy legacyPartnerLine, subID string) string {
	if line.Parent != nil {
		if d := line.Parent.SubscriptionItemDetails; d != nil {
			if d.Subscription != "" && d.Subscription != subID {
				return ""
			}
		} else if item := line.Parent.InvoiceItemDetails; item == nil || !item.Proration || item.Subscription != subID {
			return ""
		}
	} else if legacy.Type != "subscription" && !(legacy.Type == "invoiceitem" && legacy.Proration && legacy.SubscriptionItem != "" && line.Subscription != nil) {
		return ""
	}
	if line.Subscription != nil && line.Subscription.ID != subID {
		return ""
	}
	if line.Pricing != nil && line.Pricing.PriceDetails != nil && line.Pricing.PriceDetails.Price != nil {
		return line.Pricing.PriceDetails.Price.ID
	}
	if legacy.Price != nil {
		return legacy.Price.ID
	}
	return ""
}

func partnerLineAmount(line *stripe.InvoiceLineItem, legacy legacyPartnerLine) int64 {
	amount := line.Amount
	// Stripe includes discounts in pretax credits on current API versions.
	if len(line.PretaxCreditAmounts) > 0 {
		for _, credit := range line.PretaxCreditAmounts {
			if credit != nil {
				amount -= credit.Amount
			}
		}
	} else {
		for _, discount := range line.DiscountAmounts {
			if discount != nil {
				amount -= discount.Amount
			}
		}
	}
	for _, tax := range line.Taxes {
		if tax != nil && tax.TaxBehavior == "inclusive" {
			amount -= tax.Amount
		}
	}
	if len(line.Taxes) == 0 {
		for _, tax := range legacy.TaxAmounts {
			if tax.Inclusive {
				amount -= tax.Amount
			}
		}
	}
	return amount
}

func (s *stripeService) partnerRefund(ctx context.Context, orgID uuid.UUID, ch *stripe.Charge, raw json.RawMessage) error {
	var legacy struct {
		Invoice *stripe.Invoice `json:"invoice"`
	}
	if err := json.Unmarshal(raw, &legacy); err != nil {
		return err
	}
	if legacy.Invoice != nil && legacy.Invoice.ID != "" {
		return s.partners.RefundPayment(ctx, orgID, legacy.Invoice.ID)
	}
	if ch.PaymentIntent == nil || ch.PaymentIntent.ID == "" {
		return nil
	}
	invoices, err := invoicesPaidBy(ctx, ch.PaymentIntent.ID)
	if err != nil {
		return err
	}
	for _, id := range invoices {
		if err := s.partners.RefundPayment(ctx, orgID, id); err != nil {
			return err
		}
	}
	return nil
}

func invoicesPaidBy(ctx context.Context, paymentIntentID string) ([]string, error) {
	it := invoicepayment.List(&stripe.InvoicePaymentListParams{
		ListParams: stripe.ListParams{Context: ctx},
		Payment:    &stripe.InvoicePaymentListPaymentParams{Type: stripe.String("payment_intent"), PaymentIntent: stripe.String(paymentIntentID)},
	})
	var ids []string
	for it.Next() {
		if inv := it.InvoicePayment().Invoice; inv != nil && inv.ID != "" {
			ids = append(ids, inv.ID)
		}
	}
	return ids, it.Err()
}

// partnerDispute acts on the dispute's current state in Stripe, so the order events arrive in does not matter.
func (s *stripeService) partnerDispute(ctx context.Context, disputeID string) error {
	d, err := dispute.Get(disputeID, &stripe.DisputeParams{Params: stripe.Params{Context: ctx, Expand: []*string{stripe.String("charge")}}})
	if err != nil {
		return err
	}
	if d.PaymentIntent == nil || d.PaymentIntent.ID == "" || d.Charge == nil {
		return nil
	}
	switch d.Status {
	case stripe.DisputeStatusNeedsResponse, stripe.DisputeStatusUnderReview, stripe.DisputeStatusLost, stripe.DisputeStatusWon:
	default:
		// An inquiry never took the money.
		return nil
	}
	invoices, err := invoicesPaidBy(ctx, d.PaymentIntent.ID)
	if err != nil || len(invoices) == 0 {
		return err
	}
	// A partial loss stays with a person, like a partial refund.
	reverse := d.Status == stripe.DisputeStatusLost && d.Amount+d.Charge.AmountRefunded >= d.Charge.Amount
	var orgID uuid.UUID
	if reverse && d.Charge.Customer != nil {
		sub, err := s.subRepo.GetByStripeCustomerID(ctx, d.Charge.Customer.ID)
		if err != nil {
			return err
		}
		if sub != nil {
			orgID = sub.OrganizationID
		}
	}
	for _, id := range invoices {
		if reverse {
			if err := s.partners.RefundPayment(ctx, orgID, id); err != nil {
				return err
			}
			continue
		}
		if d.Status != stripe.DisputeStatusWon {
			if err := s.partners.HoldPayment(ctx, id); err != nil {
				return err
			}
		}
		if d.Status == stripe.DisputeStatusWon || d.Status == stripe.DisputeStatusLost {
			if err := s.partners.ReviewPayment(ctx, id); err != nil {
				return err
			}
		}
	}
	return nil
}

// MatchPayer compares the card, tax ID and full billing address on a paid invoice with the customers' own.
func (s *stripeService) MatchPayer(ctx context.Context, invoiceID string, customerIDs []string) (models.PartnerDecline, error) {
	paid, disputed, err := paidCards(ctx, invoiceID)
	if err != nil {
		return "", err
	}
	// A dispute can reach the webhook before the payment it holds is recorded.
	if disputed {
		return models.PartnerDeclineDispute, nil
	}
	if len(customerIDs) == 0 {
		return "", nil
	}
	inv, err := invoice.Get(invoiceID, &stripe.InvoiceParams{Params: stripe.Params{Context: ctx}})
	if err != nil {
		return "", err
	}
	taxIDs := make(map[string]bool)
	for _, id := range inv.CustomerTaxIDs {
		if value := billingText(id.Value); value != "" {
			taxIDs[value] = true
		}
	}
	address := fullAddress(inv.CustomerAddress)
	for _, customerID := range customerIDs {
		reason, err := matchCustomer(ctx, customerID, paid, taxIDs, address)
		var serr *stripe.Error
		if errors.As(err, &serr) && serr.Code == stripe.ErrorCodeResourceMissing {
			continue
		}
		if err != nil || reason != "" {
			return reason, err
		}
	}
	return "", nil
}

func matchCustomer(ctx context.Context, customerID string, paid, taxIDs map[string]bool, address string) (models.PartnerDecline, error) {
	if len(paid) > 0 {
		cards := paymentmethod.List(&stripe.PaymentMethodListParams{
			ListParams: stripe.ListParams{Context: ctx},
			Customer:   stripe.String(customerID),
			Type:       stripe.String("card"),
		})
		for cards.Next() {
			if card := cards.PaymentMethod().Card; card != nil && paid[card.Fingerprint] {
				return models.PartnerDeclineCard, nil
			}
		}
		if err := cards.Err(); err != nil {
			return "", err
		}
	}
	if len(taxIDs) == 0 && address == "" {
		return "", nil
	}
	cust, err := customer.Get(customerID, &stripe.CustomerParams{
		Params: stripe.Params{Context: ctx, Expand: []*string{stripe.String("tax_ids")}},
	})
	if err != nil {
		return "", err
	}
	if cust.TaxIDs != nil {
		for _, id := range cust.TaxIDs.Data {
			if taxIDs[billingText(id.Value)] {
				return models.PartnerDeclineTaxID, nil
			}
		}
	}
	if address != "" && fullAddress(cust.Address) == address {
		return models.PartnerDeclineAddress, nil
	}
	return "", nil
}

// paidCards returns Stripe's card fingerprints, which are the same for one card across customers, and whether a charge is disputed.
func paidCards(ctx context.Context, invoiceID string) (paid map[string]bool, disputed bool, err error) {
	payments := invoicepayment.List(&stripe.InvoicePaymentListParams{
		ListParams: stripe.ListParams{Context: ctx},
		Invoice:    stripe.String(invoiceID),
		Status:     stripe.String("paid"),
		Expand:     []*string{stripe.String("data.payment.payment_intent.latest_charge"), stripe.String("data.payment.charge")},
	})
	paid = make(map[string]bool)
	for payments.Next() {
		payment := payments.InvoicePayment().Payment
		if payment == nil {
			continue
		}
		ch := payment.Charge
		if payment.PaymentIntent != nil {
			ch = payment.PaymentIntent.LatestCharge
		}
		if ch == nil {
			continue
		}
		disputed = disputed || ch.Disputed
		if ch.PaymentMethodDetails != nil && ch.PaymentMethodDetails.Card != nil && ch.PaymentMethodDetails.Card.Fingerprint != "" {
			paid[ch.PaymentMethodDetails.Card.Fingerprint] = true
		}
	}
	return paid, disputed, payments.Err()
}

// fullAddress returns "" unless the address names a street and a town, so a bare country or postcode never matches.
func fullAddress(a *stripe.Address) string {
	if a == nil || a.Country == "" || billingText(a.Line1) == "" || billingText(a.City+a.PostalCode) == "" {
		return ""
	}
	// Towns share names across states, and a postcode already settles which one.
	area := billingText(a.PostalCode)
	if area == "" {
		area = billingText(a.State)
	}
	return strings.Join([]string{billingText(a.Line1 + a.Line2), billingText(a.City), area, billingText(a.Country)}, "|")
}

// billingText drops case, spacing and punctuation.
func billingText(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsLetter(r) || unicode.IsNumber(r) {
			return unicode.ToLower(r)
		}
		return -1
	}, s)
}
