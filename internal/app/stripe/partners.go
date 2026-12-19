package stripe

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/stripe/stripe-go/v86"
	"github.com/stripe/stripe-go/v86/creditnote"
	"github.com/stripe/stripe-go/v86/invoice"
	"github.com/stripe/stripe-go/v86/invoicepayment"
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
	if orgID != uuid.Nil {
		referred, err := s.partners.Referred(ctx, orgID)
		if err != nil || !referred {
			return err
		}
	}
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
	it := invoicepayment.List(&stripe.InvoicePaymentListParams{
		ListParams: stripe.ListParams{Context: ctx},
		Payment:    &stripe.InvoicePaymentListPaymentParams{Type: stripe.String("payment_intent"), PaymentIntent: stripe.String(ch.PaymentIntent.ID)},
	})
	for it.Next() {
		if inv := it.InvoicePayment().Invoice; inv != nil && inv.ID != "" {
			if err := s.partners.RefundPayment(ctx, orgID, inv.ID); err != nil {
				return err
			}
		}
	}
	return it.Err()
}
