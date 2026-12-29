package msgraph

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/errx"
)

func deltaExpired(err error) bool {
	var mailErr *errx.MailError
	if !errors.As(err, &mailErr) || mailErr.Failure == nil {
		return false
	}
	failure := mailErr.Failure
	return failure.Status == http.StatusGone ||
		(failure.Status == http.StatusBadRequest || failure.Status == http.StatusNotFound) && strings.EqualFold(failure.Cause, "syncStateNotFound")
}

// graphErrorEnvelope is Graph's standard error shape.
type graphErrorEnvelope struct {
	Error struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

// HandleError maps a non-2xx Graph response to a MailError. It classifies by
// HTTP status so the send/sync retry loop can tell transient (retryable) from
// critical (needs re-auth / stop) failures:
//   - 401 -> authentication failed (token expired/revoked, re-consent)
//   - 403 -> authorization failed (missing scope / mailbox disabled)
//   - 404 -> resource not found (a folder the tenant does not have, a message
//     already gone); its own code so a caller can skip what is absent without
//     also skipping on a 503
//   - 429 -> sending too fast (throttled; Retry-After honored by the caller loop)
//   - 5xx / other -> server unreachable (retry)
func HandleError(resp *http.Response) *errx.MailError {
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	var env graphErrorEnvelope
	_ = json.Unmarshal(body, &env)

	now := time.Now().UTC()
	failure := errx.SendFailure{Provider: "microsoft", Protocol: "http", Status: resp.StatusCode,
		Cause: errx.SafeProviderCode(env.Error.Code), Scope: "mailbox", ObservedAt: now,
		Disposition: errx.SendRetry, RetryAt: errx.RetryAfterAt(resp.Header.Get("Retry-After"), now)}
	base := errx.ErrMailServerUnreachable
	// A spent quota or a sending restriction arrives as a 400 or 403 but is no reason to re-authorize.
	switch errx.ClassifySendPause("", &errx.SendFailure{Cause: failure.Cause, Disposition: errx.SendPermanent}) {
	case errx.SendPauseDailyLimit, errx.SendPauseRateLimited:
		failure.Disposition = errx.SendThrottle
		return errx.WithSendFailure(errx.ErrMailSendingTooFast, failure)
	case errx.SendPauseSenderBlocked:
		failure.Disposition = errx.SendPermanent
		return errx.WithSendFailure(errx.ErrMailSendRejected("The provider is not letting this mailbox send right now"), failure)
	}
	switch resp.StatusCode {
	case http.StatusUnauthorized:
		base, failure.Disposition = errx.ErrMailAuthenticationFailed, errx.SendAuth
	case http.StatusForbidden:
		base, failure.Disposition = errx.ErrMailAuthorizationFailed, errx.SendAuth
	case http.StatusNotFound:
		base, failure.Disposition = errx.ErrMailResourceNotFound, errx.SendPermanent
	case http.StatusTooManyRequests:
		base, failure.Disposition = errx.ErrMailSendingTooFast, errx.SendThrottle
	default:
		if resp.StatusCode >= 400 && resp.StatusCode < 500 {
			failure.Disposition = errx.SendPermanent
		}
	}
	return errx.WithSendFailure(base, failure)
}

func retryAfter(value string, now time.Time) time.Duration {
	if at := errx.RetryAfterAt(value, now); at != nil {
		return at.Sub(now)
	}
	return 0
}
