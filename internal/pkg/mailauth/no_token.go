package mailauth

import (
	"errors"
	"net/http"

	"golang.org/x/oauth2"
)

// NoTokenError is a failure to get an access token, so the request it was for never left.
type NoTokenError struct{ Err error }

func (e *NoTokenError) Error() string { return e.Err.Error() }
func (e *NoTokenError) Unwrap() error { return e.Err }

// MarkNoToken wraps a token source so its failures stay distinguishable from the request's own.
func MarkNoToken(ts oauth2.TokenSource) oauth2.TokenSource { return markedSource{ts} }

type markedSource struct{ oauth2.TokenSource }

func (s markedSource) Token() (*oauth2.Token, error) {
	t, err := s.TokenSource.Token()
	if err != nil {
		return nil, &NoTokenError{Err: err}
	}
	return t, nil
}

// NoToken reports whether err is a missing access token, and whether the provider or the control plane refused it rather than failing to answer.
func NoToken(err error) (missing, refused bool) {
	var none *NoTokenError
	if !errors.As(err, &none) {
		return false, false
	}
	var definitive interface{ TokenRefused() bool }
	if errors.As(none.Err, &definitive) {
		return true, definitive.TokenRefused()
	}
	f := ClassifyTokenError(none.Err)
	return true, f.Refused() && f.Status != http.StatusTooManyRequests && f.Status < 500
}
