package partners

import (
	"context"
	"errors"
	"net/http"
	"net/url"
	"slices"

	"github.com/warmbly/warmbly/internal/models"
)

// PayerMatcher compares billing details through the billing provider, so none are stored here.
type PayerMatcher interface {
	// MatchPayer returns PartnerDeclineDispute for a disputed payment, or the billing detail the paid
	// invoice shares with any of the customers, or "".
	MatchPayer(ctx context.Context, invoiceID string, customerIDs []string) (models.PartnerDecline, error)
}

type OperatorNotifier interface {
	NotifyOperator(key, title, summary string, fields map[string]string)
}

func (s *Service) WirePayerMatcher(m PayerMatcher) { s.payers = m }

func (s *Service) WireOperatorNotifier(n OperatorNotifier) { s.notifier = n }

const eventCommission = "affiliate.commission_review"

const approveHint = " The customer's payment is unaffected. If the referral is legitimate, approve the commission in Tolt and later payments from this customer will earn too."

var declineSummary = map[models.PartnerDecline]string{
	models.PartnerDeclineEmail:   "The affiliate and the paying workspace's owner have the same email address, ignoring any +tag." + approveHint,
	models.PartnerDeclineCard:    "The payment used a card saved on the affiliate's own Warmbly account." + approveHint,
	models.PartnerDeclineTaxID:   "The invoice carries the same business tax ID as the affiliate's own Warmbly account." + approveHint,
	models.PartnerDeclineAddress: "The invoice has the same full billing address as the affiliate's own Warmbly account." + approveHint,
	models.PartnerDeclineDispute: "The customer's bank disputed the payment. Losing it for the full charge reverses the commission automatically. If you win or lose only part of it, approve the commission in Tolt if the affiliate should be paid.",
}

type commission struct {
	ID            string `json:"id"`
	Status        string `json:"status"`
	TransactionID string `json:"transaction_id"`
}

// declineReason asks whether the payment is disputed and the payer is the affiliate. Customers are never compared with each other.
func (s *Service) declineReason(ctx context.Context, p models.PartnerPayment, partnerID string) (models.PartnerDecline, error) {
	if partnerID == "" {
		return "", nil
	}
	var partner struct {
		Email string `json:"email"`
	}
	if err := s.request(ctx, "/partners/"+url.PathEscape(partnerID), nil, &partner); err != nil {
		var status *statusError
		if errors.As(err, &status) && status.status == http.StatusNotFound {
			return "", nil
		}
		return "", err
	}
	if partner.Email == "" {
		return "", nil
	}
	sameEmail, customers, err := s.store.MatchPartnerAccount(ctx, p.OrganizationID, partner.Email)
	if err != nil {
		return "", err
	}
	var reason models.PartnerDecline
	if s.payers != nil {
		if reason, err = s.payers.MatchPayer(ctx, p.InvoiceID, customers); err != nil {
			return "", err
		}
	}
	// An earlier approval covers who the payer is, never a dispute.
	if reason == models.PartnerDeclineDispute {
		return reason, nil
	}
	if sameEmail {
		reason = models.PartnerDeclineEmail
	}
	if reason == "" {
		return "", nil
	}
	allowed, err := s.approvedBefore(ctx, p)
	if err != nil || allowed {
		return "", err
	}
	return reason, nil
}

// approvedBefore reports whether someone approved an earlier commission this check declined.
func (s *Service) approvedBefore(ctx context.Context, p models.PartnerPayment) (bool, error) {
	declined, err := s.store.SelfReferralTransactions(ctx, p.OrganizationID)
	if err != nil {
		return false, err
	}
	for _, id := range declined {
		rows, err := s.commissions(ctx, id)
		if err != nil {
			return false, err
		}
		if slices.ContainsFunc(rows, func(c commission) bool { return c.Status == "approved" || c.Status == "paid" }) {
			return true, nil
		}
	}
	return false, nil
}

func (s *Service) commissions(ctx context.Context, transactionID string) ([]commission, error) {
	var rows []commission
	query := url.Values{"transaction_id": {transactionID}, "limit": {"100"}}
	if err := s.request(ctx, "/commissions?"+query.Encode(), nil, &rows); err != nil {
		return nil, err
	}
	return slices.DeleteFunc(rows, func(c commission) bool { return c.ID == "" || c.TransactionID != transactionID }), nil
}

// declineCommission does nothing until Tolt's flows have created the commission.
func (s *Service) declineCommission(ctx context.Context, p models.PartnerPayment) error {
	rows, err := s.commissions(ctx, p.TransactionID)
	if err != nil || len(rows) == 0 {
		return err
	}
	declined := false
	for _, c := range rows {
		// A paid commission can only be taken back by a refund.
		if c.Status == "pending" || c.Status == "approved" {
			var result commission
			if err := s.request(ctx, "/commissions/"+url.PathEscape(c.ID)+"/decline", struct{}{}, &result); err != nil {
				return err
			}
			if result.ID != c.ID || result.Status != "rejected" {
				return errors.New("tolt: decline unconfirmed")
			}
			c = result
		}
		declined = declined || c.Status == "rejected"
	}
	if err := s.store.FinishPartnerDecline(ctx, p); err != nil {
		return err
	}
	// Only now is an approval safe from the next retry.
	if declined {
		s.notify("Affiliate commission declined", declineSummary[p.DeclineReason], p.InvoiceID)
	}
	return nil
}

// HoldPayment declines the commission on a disputed payment. Its alert says what to do when the dispute closes.
func (s *Service) HoldPayment(ctx context.Context, invoiceID string) error {
	return s.store.HoldPartnerPayment(ctx, invoiceID)
}

func (s *Service) notify(title, summary, invoiceID string) {
	if s.notifier != nil {
		s.notifier.NotifyOperator(eventCommission, title, summary, map[string]string{"Stripe invoice": invoiceID})
	}
}
