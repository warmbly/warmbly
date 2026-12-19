package partners

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
)

type LegacyStore interface {
	RecordLegacyReferral(context.Context, uuid.UUID, string) error
	ClaimLegacyReferrals(context.Context, int) ([]models.PartnerReferral, error)
	MarkLegacyReferralReported(context.Context, uuid.UUID) error
}

// Signups drains old links and registration sessions without sending any payments to Dub.
type Signups struct {
	Tolt   *Service
	DubKey string
	Store  LegacyStore
}

func (s *Signups) RecordSignup(ctx context.Context, orgID uuid.UUID, clickID string, customer Customer) {
	if strings.HasPrefix(clickID, "clk_") {
		if s.Tolt != nil {
			s.Tolt.RecordSignup(ctx, orgID, clickID, customer)
		}
		return
	}
	if s.DubKey != "" && models.NormalizePartnerClickID(clickID) != "" {
		if err := s.Store.RecordLegacyReferral(ctx, orgID, clickID); err != nil {
			errs.CaptureException(err)
		}
	}
}

func (s *Signups) DrainLegacy(ctx context.Context) {
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			rows, err := s.Store.ClaimLegacyReferrals(ctx, retryBatch)
			if err != nil {
				errs.CaptureException(err)
				continue
			}
			for _, row := range rows {
				if err := s.sendLegacyLead(ctx, row); err != nil {
					errs.CaptureException(err)
				}
			}
		}
	}
}

func (s *Signups) sendLegacyLead(ctx context.Context, row models.PartnerReferral) error {
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	body, err := json.Marshal(map[string]string{
		"clickId": row.ClickID, "eventName": "Sign up", "customerExternalId": row.OrganizationID.String(), "mode": "wait",
	})
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://api.dub.co/track/lead", bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+s.DubKey)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("legacy signup: status %d", resp.StatusCode)
	}
	return s.Store.MarkLegacyReferralReported(ctx, row.OrganizationID)
}
