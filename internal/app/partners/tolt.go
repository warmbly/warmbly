// Package partners reports referred signups and base subscription payments to Tolt.
package partners

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
)

const (
	defaultBaseURL = "https://platform.tolt.com/v2"
	requestTimeout = 5 * time.Second
	retrySettle    = 5 * time.Minute
	retryWindow    = 7 * 24 * time.Hour
	retryBatch     = 20
)

type Store interface {
	GetPartnerReferral(ctx context.Context, orgID uuid.UUID) (*models.PartnerReferral, error)
	MarkPartnerLeadReported(ctx context.Context, orgID uuid.UUID, customerID string) error
	ClaimPartnerLead(ctx context.Context, orgID uuid.UUID, clickID string) (bool, error)
	ListUnreportedPartnerReferrals(ctx context.Context, createdAfter, createdBefore time.Time, limit int) ([]models.PartnerReferral, error)
	RecordPartnerPayment(context.Context, models.PartnerPayment) error
	RefundPartnerPayment(context.Context, uuid.UUID, string) error
	ClaimPartnerPayments(context.Context, int) ([]models.PartnerPayment, error)
	MarkPartnerPaymentReported(context.Context, models.PartnerPayment) error
	MatchPartnerAccount(ctx context.Context, orgID uuid.UUID, partnerEmail string) (sameEmail bool, stripeCustomers []string, err error)
	SelfReferralTransactions(ctx context.Context, orgID uuid.UUID) ([]string, error)
	DeclinePartnerPayment(context.Context, models.PartnerPayment) error
	FinishPartnerDecline(context.Context, models.PartnerPayment) error
	HoldPartnerPayment(ctx context.Context, invoiceID string) error
	PartnerPaymentHeld(ctx context.Context, invoiceID string) (bool, error)
	ClaimPartnerErasures(context.Context, int) ([]models.PartnerErasure, error)
	FinishPartnerErasure(context.Context, uuid.UUID, string) error
}

type Customer struct {
	Email string `json:"email,omitempty"`
	Name  string `json:"name,omitempty"`
}

type Service struct {
	apiKey   string
	baseURL  string
	client   *http.Client
	store    Store
	payers   PayerMatcher
	notifier OperatorNotifier
}

func New(apiKey string, store Store) *Service {
	apiKey = strings.TrimSpace(apiKey)
	if apiKey == "" || store == nil {
		return nil
	}
	return &Service{apiKey: apiKey, baseURL: defaultBaseURL, client: &http.Client{Timeout: requestTimeout}, store: store}
}

var linkKey = regexp.MustCompile(`^[A-Za-z0-9._-]{1,255}$`)

type click struct {
	ID        string `json:"id"`
	PartnerID string `json:"partner_id"`
}

func (s *Service) RecordClick(ctx context.Context, key string) (string, error) {
	if !linkKey.MatchString(key) {
		return "", nil
	}
	var result click
	err := s.request(ctx, "/clicks", map[string]string{"param": "ref", "value": key}, &result)
	if err != nil {
		return "", err
	}
	if !strings.HasPrefix(result.ID, "clk_") {
		return "", errors.New("tolt: invalid click id")
	}
	return models.NormalizePartnerClickID(result.ID), nil
}

func (s *Service) RecordSignup(ctx context.Context, orgID uuid.UUID, clickID string, customer Customer) {
	clickID = models.NormalizePartnerClickID(clickID)
	if !strings.HasPrefix(clickID, "clk_") {
		return
	}
	bg := context.WithoutCancel(ctx)
	go func() {
		if err := s.reportLead(bg, orgID, clickID, customer); err != nil {
			errs.CaptureException(err)
		}
	}()
}

type lead struct {
	Email      string `json:"email"`
	Name       string `json:"name"`
	ID         string `json:"id"`
	CustomerID string `json:"customer_id"`
	ClickID    string `json:"click_id"`
	PartnerID  string `json:"partner_id"`
}

func (s *Service) reportLead(ctx context.Context, orgID uuid.UUID, clickID string, customer Customer) error {
	ctx, cancel := context.WithTimeout(ctx, 4*requestTimeout)
	defer cancel()
	claimed, err := s.store.ClaimPartnerLead(ctx, orgID, clickID)
	if err != nil || !claimed {
		return err
	}
	return s.createLead(ctx, orgID, clickID, customer)
}

func (s *Service) createLead(ctx context.Context, orgID uuid.UUID, clickID string, customer Customer) error {
	var c click
	// Resolve the partner from the click in our own account, never from a browser-supplied partner id.
	if err := s.request(ctx, "/clicks/"+url.PathEscape(clickID), nil, &c); err != nil {
		return err
	}
	if c.ID != clickID || c.PartnerID == "" {
		return errors.New("tolt: invalid click")
	}
	if len(customer.Email) > 255 {
		customer.Email = ""
	}
	if name := []rune(customer.Name); len(name) > 255 {
		customer.Name = string(name[:255])
	}
	body := struct {
		Customer
		CustomerID string `json:"customer_id"`
		ClickID    string `json:"click_id"`
		PartnerID  string `json:"partner_id"`
	}{customer, orgID.String(), clickID, c.PartnerID}
	var result lead
	err := s.request(ctx, "/customers", body, &result)
	if errors.Is(err, errExists) {
		var matches []lead
		if err = s.request(ctx, "/customers?customer_id="+orgID.String(), nil, &matches); err != nil {
			return err
		}
		if len(matches) != 1 {
			return errors.New("tolt: customer conflict")
		}
		result = matches[0]
	} else if err != nil {
		return err
	}
	if result.ID == "" || result.CustomerID != orgID.String() || result.PartnerID != c.PartnerID || result.ClickID != clickID {
		return errors.New("tolt: customer attribution mismatch")
	}
	return s.store.MarkPartnerLeadReported(ctx, orgID, result.ID)
}

func (s *Service) Start(ctx context.Context, every time.Duration) {
	ticker := time.NewTicker(every)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			s.eraseCustomers(ctx)
			s.sendPayments(ctx)
			s.retryUnreported(ctx, time.Now())
		}
	}
}

func (s *Service) retryUnreported(ctx context.Context, now time.Time) {
	refs, err := s.store.ListUnreportedPartnerReferrals(ctx, now.Add(-retryWindow), now.Add(-retrySettle), retryBatch)
	if err != nil {
		errs.CaptureException(err)
		return
	}
	for _, ref := range refs {
		if ctx.Err() != nil {
			return
		}
		_ = s.reportLead(ctx, ref.OrganizationID, ref.ClickID, Customer{Email: ref.OwnerEmail, Name: ref.OwnerName})
	}
}

var errExists = errors.New("tolt: already exists")

// statusError carries only the status and code, because Tolt responses can echo personal data.
type statusError struct {
	method string
	status int
	code   string
}

func (e *statusError) Error() string {
	return fmt.Sprintf("tolt %s: status %d (%s)", e.method, e.status, e.code)
}

func (s *Service) request(ctx context.Context, path string, body, out any) error {
	method := http.MethodGet
	if body != nil {
		method = http.MethodPost
	}
	return s.do(ctx, method, path, body, out)
}

func (s *Service) do(ctx context.Context, method, path string, body, out any) error {
	var reader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, s.baseURL+path, reader)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+s.apiKey)
	req.Header.Set("Content-Type", "application/json")
	resp, err := s.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	var envelope struct {
		Success bool            `json:"success"`
		Code    string          `json:"code"`
		Data    json.RawMessage `json:"data"`
	}
	err = json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&envelope)
	if resp.StatusCode == http.StatusConflict && envelope.Code == "already_exists" {
		return errExists
	}
	if err != nil || resp.StatusCode < 200 || resp.StatusCode >= 300 || !envelope.Success {
		if !linkKey.MatchString(envelope.Code) {
			envelope.Code = "unknown"
		}
		return &statusError{method: method, status: resp.StatusCode, code: envelope.Code}
	}
	return json.Unmarshal(envelope.Data, out)
}
