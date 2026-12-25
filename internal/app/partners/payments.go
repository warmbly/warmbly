package partners

import (
	"context"
	"errors"
	"net/url"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
)

func (s *Service) Referred(ctx context.Context, orgID uuid.UUID) (bool, error) {
	ref, err := s.store.GetPartnerReferral(ctx, orgID)
	return ref != nil, err
}

func (s *Service) RecordPayment(ctx context.Context, p models.PartnerPayment) error {
	return s.store.RecordPartnerPayment(ctx, p)
}

func (s *Service) RefundPayment(ctx context.Context, orgID uuid.UUID, invoiceID string) error {
	return s.store.RefundPartnerPayment(ctx, orgID, invoiceID)
}

type transaction struct {
	ID         string `json:"id"`
	CustomerID string `json:"customer_id"`
	PartnerID  string `json:"partner_id"`
	ChargeID   string `json:"charge_id"`
	Status     string `json:"status"`
}

func (s *Service) sendPayments(ctx context.Context) {
	rows, err := s.store.ClaimPartnerPayments(ctx, retryBatch)
	if err != nil {
		errs.CaptureException(err)
		return
	}
	for _, p := range rows {
		if ctx.Err() != nil {
			return
		}
		if err := s.sendPayment(ctx, p); err != nil {
			errs.CaptureException(err)
		}
	}
}

func (s *Service) sendPayment(ctx context.Context, p models.PartnerPayment) error {
	var tx transaction
	if p.TransactionID == "" {
		body := struct {
			CustomerID  string          `json:"customer_id"`
			ChargeID    string          `json:"charge_id"`
			Amount      int64           `json:"amount"`
			BillingType string          `json:"billing_type"`
			Interval    models.Duration `json:"interval"`
			Source      string          `json:"source"`
			CreatedAt   time.Time       `json:"created_at"`
		}{p.CustomerID, p.InvoiceID, p.AmountCents, "subscription", p.Interval, "api", p.PaidAt}
		err := s.request(ctx, "/transactions", body, &tx)
		if errors.Is(err, errExists) {
			// Recover the id after a lost response. Tolt's search is a substring match.
			var matches []transaction
			query := url.Values{"customer_id": {p.CustomerID}, "search": {p.InvoiceID}}
			if err = s.request(ctx, "/transactions?"+query.Encode(), nil, &matches); err != nil {
				return err
			}
			for _, match := range matches {
				if match.CustomerID == p.CustomerID && match.ChargeID == p.InvoiceID {
					tx = match
					break
				}
			}
		} else if err != nil {
			return err
		}
		if tx.ID == "" || tx.CustomerID != p.CustomerID || tx.ChargeID != p.InvoiceID {
			return errors.New("tolt: transaction mismatch")
		}
		p.TransactionID = tx.ID
		if !p.Refunded && p.DeclineReason == "" {
			reason, err := s.selfReferral(ctx, p, tx.PartnerID)
			if err != nil {
				return err
			}
			if reason != "" {
				p.DeclineReason, p.DeclinePending = reason, true
				if err := s.store.DeclinePartnerPayment(ctx, p); err != nil {
					return err
				}
			}
		}
	}
	if p.Refunded {
		path := "/transactions/" + url.PathEscape(p.TransactionID)
		if tx.ID == "" {
			if err := s.request(ctx, path, nil, &tx); err != nil {
				return err
			}
		}
		if tx.CustomerID != p.CustomerID || tx.ChargeID != p.InvoiceID {
			return errors.New("tolt: refund mismatch")
		}
		if tx.Status != "refunded" {
			if err := s.request(ctx, path+"/refund", struct{}{}, &tx); err != nil {
				return err
			}
			if tx.Status != "refunded" {
				return errors.New("tolt: refund unconfirmed")
			}
		}
	} else if p.DeclinePending {
		done, err := s.declineCommission(ctx, p)
		if err != nil {
			return err
		}
		if done {
			if err := s.store.FinishPartnerDecline(ctx, p); err != nil {
				return err
			}
		}
	}
	return s.store.MarkPartnerPaymentReported(ctx, p)
}
