// Package twentyrest provides the small, origin-pinned HTTP transport shared by
// the Twenty integration and CRM adapter.
package twentyrest

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/pkg/safehttp"
)

const (
	maxRequestBody    = 1 << 20
	maxResponseBody   = 8 << 20
	requestsPerWindow = 60
	limitWindow       = 10 * time.Second
)

// Origin is an immutable, canonical Twenty API origin. It deliberately cannot
// contain a path because route prefixes are selected by a verified profile.
type Origin struct {
	value string
}

// ParseOrigin validates the customer-supplied Twenty API origin. Routes are
// appended by the caller from a verified profile, never from user input.
func ParseOrigin(raw string) (Origin, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" || len(raw) > 2048 {
		return Origin{}, errors.New("origin is required")
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil ||
		u.Path != "" && u.Path != "/" || u.RawPath != "" || strings.ContainsAny(raw, "?#%") ||
		u.Opaque != "" || strings.HasSuffix(u.Host, ":") {
		return Origin{}, errors.New("origin must be an HTTPS host without path, credentials, query or fragment")
	}
	if u.Hostname() == "" || strings.ContainsAny(u.Hostname(), " \t\r\n") {
		return Origin{}, errors.New("origin has an invalid hostname")
	}
	port := u.Port()
	if port != "" && port != "443" && port != "8443" {
		return Origin{}, errors.New("origin must use HTTPS port 443 or 8443")
	}
	host := strings.ToLower(u.Hostname())
	for _, r := range host {
		if r > 127 {
			return Origin{}, errors.New("origin hostname must use ASCII")
		}
	}
	if port == "8443" {
		host = net.JoinHostPort(host, port)
	} else if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	return Origin{value: "https://" + host}, nil
}

// String returns the canonical origin without credentials or a route prefix.
func (o Origin) String() string { return o.value }

// Category classifies failures without exposing provider payloads or URLs.
type Category string

const (
	CategoryInvalid       Category = "invalid"
	CategoryUnauthorized  Category = "unauthorized"
	CategoryForbidden     Category = "forbidden"
	CategoryNotFound      Category = "not_found"
	CategoryValidation    Category = "validation"
	CategoryRateLimited   Category = "rate_limited"
	CategoryUnavailable   Category = "unavailable"
	CategoryProtocolError Category = "protocol"
)

// Error is a sanitized provider failure. It contains no response body, token or
// full request URL.
type Error struct {
	Status     int
	Category   Category
	RetryAfter time.Duration
	Ambiguous  bool
}

func (e *Error) Error() string {
	if e == nil {
		return ""
	}
	if e.Status == 0 {
		return "twenty request failed"
	}
	return fmt.Sprintf("twenty request failed (%s)", e.Category)
}

// Client sends authenticated requests to one validated Twenty origin.
type Client struct {
	origin       Origin
	token        string
	workspaceKey string
	http         *http.Client
	limiter      *limiter
}

// New creates an origin-pinned client. The token is retained only by the
// client and is never included in errors or logs.
func New(origin Origin, token string, timeout time.Duration) (*Client, error) {
	return newWithHTTP(origin, token, "", timeout, nil, nil)
}

// NewWithCache creates an origin-pinned client with an optional Redis-backed
// per-workspace rate limiter.
func NewWithCache(origin Origin, token string, timeout time.Duration, rc *cache.Cache) (*Client, error) {
	return newWithHTTP(origin, token, "", timeout, nil, rc)
}

// NewForWorkspace creates an origin-pinned client scoped to a stable workspace
// identifier so distinct workspaces at the same origin do not share one budget.
func NewForWorkspace(origin Origin, token, workspaceKey string, timeout time.Duration, rc *cache.Cache) (*Client, error) {
	return newWithHTTP(origin, token, workspaceKey, timeout, nil, rc)
}

func newWithHTTP(origin Origin, token, workspaceKey string, timeout time.Duration, httpClient *http.Client, rc *cache.Cache) (*Client, error) {
	if origin.value == "" || strings.TrimSpace(token) == "" {
		return nil, errors.New("origin and token are required")
	}
	if timeout <= 0 || timeout > 15*time.Second {
		timeout = 15 * time.Second
	}
	if httpClient == nil {
		httpClient = safehttp.Client(timeout)
	}
	client := *httpClient
	if client.Timeout <= 0 || client.Timeout > timeout {
		client.Timeout = timeout
	}
	client.CheckRedirect = func(_ *http.Request, _ []*http.Request) error {
		return http.ErrUseLastResponse
	}
	wsKey := strings.TrimSpace(workspaceKey)
	if wsKey == "" {
		sum := sha256.Sum256([]byte(token))
		wsKey = hex.EncodeToString(sum[:8])
	}
	return &Client{origin: origin, token: token, workspaceKey: wsKey, http: &client, limiter: newLimiter(rc)}, nil
}

// NewForTest injects an offline HTTP transport while retaining origin pinning.
// It is intentionally separate from New so production callers cannot bypass
// the safe HTTP client defaults accidentally.
func NewForTest(origin Origin, token string, httpClient *http.Client) (*Client, error) {
	return newWithHTTP(origin, token, "", 15*time.Second, httpClient, nil)
}

type limiter struct {
	rc *cache.Cache
}

func newLimiter(rc *cache.Cache) *limiter {
	if rc == nil {
		return nil
	}
	return &limiter{rc: rc}
}

func limiterKey(origin, workspaceKey string, slot int64) string {
	return fmt.Sprintf("twenty:rl:%s:%s:%d", origin, workspaceKey, slot)
}

func (l *limiter) wait(ctx context.Context, origin, workspaceKey string) error {
	if l == nil || l.rc == nil {
		return nil
	}
	for {
		slot := time.Now().UnixNano() / int64(limitWindow)
		key := limiterKey(origin, workspaceKey, slot)
		allowed, err := l.rc.ReserveAttempt(ctx, key, requestsPerWindow, limitWindow+time.Second)
		if err != nil || allowed {
			return nil
		}
		next := time.Unix(0, (slot+1)*int64(limitWindow))
		wait := time.Until(next)
		if wait <= 0 {
			wait = 100 * time.Millisecond
		}
		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
}

// Do performs one request against a verified relative route. The route must
// begin with a slash and cannot contain an absolute URL or query injection.
func (c *Client) Do(ctx context.Context, method, route string, query url.Values, input any, output any) error {
	if c == nil || c.http == nil || c.origin.value == "" {
		return &Error{Category: CategoryInvalid}
	}
	callerCtx := ctx
	if c.http.Timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, c.http.Timeout)
		defer cancel()
	}
	if err := c.limiter.wait(ctx, c.origin.value, c.workspaceKey); err != nil {
		if errors.Is(err, context.DeadlineExceeded) && callerCtx.Err() == nil {
			return &Error{Category: CategoryRateLimited}
		}
		return &Error{Category: CategoryUnavailable}
	}
	path, err := routeURL(c.origin, route, query)
	if err != nil {
		return &Error{Category: CategoryInvalid}
	}
	var body io.Reader
	if input != nil {
		raw, err := json.Marshal(input)
		if err != nil || len(raw) > maxRequestBody {
			return &Error{Category: CategoryInvalid}
		}
		body = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, path, body)
	if err != nil {
		return &Error{Category: CategoryInvalid}
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Authorization", "Bearer "+c.token)
	if input != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return &Error{Category: CategoryUnavailable, Ambiguous: method != http.MethodGet && method != http.MethodHead}
	}
	defer resp.Body.Close()
	limited := io.LimitReader(resp.Body, maxResponseBody+1)
	raw, err := io.ReadAll(limited)
	if err != nil || len(raw) > maxResponseBody {
		return &Error{Status: resp.StatusCode, Category: CategoryProtocolError, Ambiguous: method != http.MethodGet && method != http.MethodHead}
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return responseError(resp)
	}
	if output == nil {
		return nil
	}
	if bytes.Equal(bytes.TrimSpace(raw), []byte("null")) || json.Unmarshal(raw, output) != nil {
		return &Error{Status: resp.StatusCode, Category: CategoryProtocolError, Ambiguous: method != http.MethodGet && method != http.MethodHead}
	}
	return nil
}

func routeURL(origin Origin, route string, query url.Values) (string, error) {
	if route == "" || !strings.HasPrefix(route, "/") || strings.HasPrefix(route, "//") {
		return "", errors.New("route must be relative")
	}
	u, err := url.Parse(route)
	if err != nil || u.IsAbs() || u.Host != "" || u.User != nil || strings.ContainsAny(route, "?#") {
		return "", errors.New("invalid route")
	}
	if query != nil {
		u.RawQuery = query.Encode()
	}
	return strings.TrimRight(origin.value, "/") + u.EscapedPath() +
		map[bool]string{true: "?" + u.RawQuery, false: ""}[u.RawQuery != ""], nil
}

func responseError(resp *http.Response) *Error {
	category := CategoryUnavailable
	switch resp.StatusCode {
	case http.StatusUnauthorized:
		category = CategoryUnauthorized
	case http.StatusForbidden:
		category = CategoryForbidden
	case http.StatusNotFound:
		category = CategoryNotFound
	case http.StatusBadRequest, http.StatusUnprocessableEntity, http.StatusConflict:
		category = CategoryValidation
	case http.StatusTooManyRequests:
		category = CategoryRateLimited
	}
	return &Error{Status: resp.StatusCode, Category: category, RetryAfter: retryAfter(resp)}
}

func retryAfter(resp *http.Response) time.Duration {
	value := strings.TrimSpace(resp.Header.Get("Retry-After"))
	if value == "" {
		return 0
	}
	if seconds, err := time.ParseDuration(value + "s"); err == nil && seconds > 0 {
		return seconds
	}
	if at, err := http.ParseTime(value); err == nil {
		if delay := time.Until(at); delay > 0 {
			return delay
		}
	}
	return 0
}
