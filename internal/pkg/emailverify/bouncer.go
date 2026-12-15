package emailverify

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// Bouncer is the paid verifier backed by Bouncer's email verification API.
// A key pool lets an account rotate across several keys when one is exhausted.
type Bouncer struct {
	keys    []string
	baseURL string
	client  *http.Client
}

const (
	bouncerAPI     = "https://api.usebouncer.com"
	bouncerTimeout = 20 * time.Second
)

func NewBouncer(keys []string, baseURL string) *Bouncer {
	clean := make([]string, 0, len(keys))
	for _, key := range keys {
		if k := strings.TrimSpace(key); k != "" {
			clean = append(clean, k)
		}
	}
	if baseURL == "" {
		baseURL = bouncerAPI
	}
	return &Bouncer{keys: clean, baseURL: strings.TrimRight(baseURL, "/"), client: &http.Client{Timeout: bouncerTimeout, CheckRedirect: refuseInsecureRedirect}}
}

type bouncerResponse struct {
	Status string `json:"status"`
	Reason string `json:"reason"`
	Email  string `json:"email"`
}

func (b *Bouncer) Verify(ctx context.Context, email string) Result {
	res, _ := b.Check(ctx, email)
	return res
}

func (b *Bouncer) Check(ctx context.Context, email string) (Result, error) {
	now := time.Now().UTC()
	res := Result{Email: strings.ToLower(strings.TrimSpace(email)), CheckedAt: now, Status: StatusUnknown, Provider: ProviderBouncer}
	if len(b.keys) == 0 {
		res.Reason = "bouncer has no API key"
		return res, fmt.Errorf("bouncer: no API key")
	}
	q := url.Values{}
	q.Set("email", res.Email)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, b.baseURL+"/v1.1/email/verify?"+q.Encode(), nil)
	if err != nil {
		res.Reason = "bouncer request failed"
		return res, err
	}
	req.Header.Set("x-api-key", b.keys[now.UnixNano()%int64(len(b.keys))])
	resp, err := b.client.Do(req)
	if err != nil {
		res.Reason = "bouncer unreachable"
		return res, err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden || resp.StatusCode == http.StatusTooManyRequests {
		res.Reason = "bouncer refused the key"
		return res, fmt.Errorf("bouncer: status %d", resp.StatusCode)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		res.Reason = "bouncer returned an error"
		return res, fmt.Errorf("bouncer: status %d", resp.StatusCode)
	}
	var out bouncerResponse
	if err := json.Unmarshal(body, &out); err != nil {
		res.Reason = "bouncer response was not JSON"
		return res, err
	}
	if v, ok := NormalizeExternal(ProviderBouncer, out.Status); ok {
		res.Status, res.SubStatus = v.Status, v.SubStatus
		res.IsCatchAll = v.SubStatus == SubStatusCatchAll
	}
	res.Reason = strings.TrimSpace(out.Reason)
	return res, nil
}

// Account reads the remaining verification credits from Bouncer.
func (b *Bouncer) Account(ctx context.Context) (*int, error) {
	if len(b.keys) == 0 {
		return nil, fmt.Errorf("bouncer: no API key")
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, b.baseURL+"/v1.1/credits", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("x-api-key", b.keys[time.Now().UnixNano()%int64(len(b.keys))])
	resp, err := b.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("bouncer: status %d", resp.StatusCode)
	}
	var out struct {
		Credits int `json:"credits"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 32*1024)).Decode(&out); err != nil {
		return nil, err
	}
	return &out.Credits, nil
}

// ObservesBalance reports that Bouncer exposes its remaining credits.
func (b *Bouncer) ObservesBalance() bool { return true }
