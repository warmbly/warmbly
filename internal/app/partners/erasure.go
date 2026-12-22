package partners

import (
	"context"
	"errors"
	"net/http"
	"net/url"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
)

func (s *Service) eraseCustomers(ctx context.Context) {
	rows, err := s.store.ClaimPartnerErasures(ctx, retryBatch)
	if err != nil {
		errs.CaptureException(err)
		return
	}
	for _, row := range rows {
		if ctx.Err() != nil {
			return
		}
		if err := s.eraseCustomer(ctx, row); err != nil {
			errs.CaptureException(err)
		}
	}
}

// Tolt keeps the transaction history for refunds and requires a unique, nonempty email on updates.
func (s *Service) eraseCustomer(ctx context.Context, row models.PartnerErasure) error {
	ctx, cancel := context.WithTimeout(ctx, 4*requestTimeout)
	defer cancel()
	id := row.ExternalID.String()
	if row.CustomerID == "" {
		var matches []lead
		if err := s.request(ctx, "/customers?customer_id="+id, nil, &matches); err != nil {
			return err
		}
		if len(matches) == 0 {
			if row.NeedsCustomer {
				// Complete outstanding attribution without the former owner's identity.
				return s.createLead(ctx, row.ExternalID, row.ClickID, Customer{})
			}
			return s.store.FinishPartnerErasure(ctx, row.ExternalID, "")
		}
		if len(matches) != 1 || matches[0].CustomerID != id || matches[0].ID == "" {
			return errors.New("tolt: ambiguous customer during erasure")
		}
		row.CustomerID = matches[0].ID
	}
	email := "deleted-" + id + "@example.invalid"
	body := map[string]any{"email": email, "name": nil}
	var result lead
	if err := s.do(ctx, http.MethodPut, "/customers/"+url.PathEscape(row.CustomerID), body, &result); err != nil {
		return err
	}
	if result.ID != row.CustomerID || result.CustomerID != id || result.Email != email || result.Name != "" {
		return errors.New("tolt: erasure customer mismatch")
	}
	return s.store.FinishPartnerErasure(ctx, row.ExternalID, row.CustomerID)
}
