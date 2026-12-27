package repository

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/nodeauth"
)

// GrantRecoveryClient parks a sealed refreshed token with the control plane when the event bus cannot take it.
type GrantRecoveryClient interface {
	ParkGrant(ctx context.Context, request models.GrantRecoveryRequest) error
}

type httpGrantRecoveryClient struct {
	baseURL string
	token   string
	client  *http.Client
}

// NewHTTPGrantRecoveryClient returns the client for POST {BaseURL}/api/v1/internal/worker/grant-recovery.
func NewHTTPGrantRecoveryClient(baseURL, token string, opts ...ControlPlaneOption) (GrantRecoveryClient, error) {
	if baseURL == "" {
		return nil, errors.New("grant_recovery.http: baseURL is required")
	}
	if token == "" {
		return nil, errors.New("grant_recovery.http: token is required")
	}
	return &httpGrantRecoveryClient{
		baseURL: strings.TrimRight(baseURL, "/"),
		token:   token,
		client:  newControlPlaneClient(10*time.Second, opts),
	}, nil
}

func (r *httpGrantRecoveryClient) ParkGrant(ctx context.Context, request models.GrantRecoveryRequest) error {
	body, err := json.Marshal(request)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, r.baseURL+"/api/v1/internal/worker/grant-recovery", bytes.NewReader(body))
	if err != nil {
		return err
	}
	nodeauth.Authorize(req, r.token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "warmbly-worker/grant-recovery-http")
	resp, err := r.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusNoContent {
		return &ControlPlaneHTTPError{Status: resp.StatusCode}
	}
	return nil
}
