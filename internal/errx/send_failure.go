package errx

import (
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/config"
)

// SendFailure contains protocol evidence, never provider response bodies.
type SendFailure struct {
	Provider       string     `json:"provider,omitempty" avro:"provider"`
	Protocol       string     `json:"protocol,omitempty" avro:"protocol"`
	Status         int        `json:"status,omitempty" avro:"status"`
	EnhancedStatus string     `json:"enhanced_status,omitempty" avro:"enhanced_status"`
	Cause          string     `json:"cause,omitempty" avro:"cause"`
	Stage          string     `json:"stage,omitempty" avro:"stage"`
	Disposition    string     `json:"disposition,omitempty" avro:"disposition"`
	Scope          string     `json:"scope,omitempty" avro:"scope"`
	ObservedAt     time.Time  `json:"observed_at" avro:"observed_at"`
	RetryAt        *time.Time `json:"retry_at,omitempty" avro:"retry_at"`
}

const (
	SendRetry     = "retry"
	SendPermanent = "permanent"
	SendAuth      = "authentication"
	SendThrottle  = "throttle"
	SendAmbiguous = "ambiguous"
)

// SendCauseServerPacing marks a failure caused by the server limiting the worker's address, never the mailbox.
const SendCauseServerPacing = "server_pacing"

const (
	// SendStageToken is a send that stopped at the access token, before any request left the worker.
	SendStageToken = "token"
	// SendStageAuth is a send that stopped at the SMTP sign-in, before a sender or recipient was offered.
	SendStageAuth = "auth"
	// SendCauseAccessRefused marks a token the provider or the control plane refused, or a password the server refused once.
	SendCauseAccessRefused = "access_refused"
)

// NoTokenFailure is the evidence of a send that never got an access token; a refused one rests the mailbox for longer than a blip.
func NoTokenFailure(provider string, refused bool, now time.Time) SendFailure {
	f := SendFailure{Provider: provider, Protocol: "http", Stage: SendStageToken, Scope: "mailbox", Disposition: SendRetry, ObservedAt: now}
	if refused {
		at := now.Add(config.SendAccessRefusedPause)
		f.Cause, f.RetryAt = SendCauseAccessRefused, &at
	}
	return f
}

func RetryAfterAt(value string, now time.Time) *time.Time {
	value = strings.TrimSpace(value)
	if seconds, err := strconv.ParseInt(value, 10, 64); err == nil {
		if seconds < 0 || seconds > int64((1<<63-1)/time.Second) {
			return nil
		}
		at := now.Add(time.Duration(seconds) * time.Second)
		return &at
	}
	if at, err := http.ParseTime(value); err == nil {
		if at.Before(now) {
			at = now
		}
		return &at
	}
	return nil
}

// SafeProviderCode permits identifiers, not arbitrary messages or addresses.
func SafeProviderCode(value string) string {
	if len(value) == 0 || len(value) > 96 {
		return ""
	}
	for _, c := range value {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '.' || c == '-') {
			return ""
		}
	}
	return value
}

func WithSendFailure(base *MailError, failure SendFailure) *MailError {
	result := *base
	result.Failure = &failure
	if failure.RetryAt != nil {
		result.RetryAfter = failure.RetryAt.Sub(failure.ObservedAt)
	}
	return &result
}
