// Package signin decides when a mail server's refused password is believed.
package signin

import (
	"sync"
	"time"

	"github.com/warmbly/warmbly/internal/config"
)

// Recheck holds the first refusal of a stored password for one more sign-in, because a server whose
// account database is briefly unavailable refuses valid passwords with the same words as wrong ones.
type Recheck struct {
	mu      sync.Mutex
	retryAt time.Time
}

// Refused reports when to sign in again, or held == false once a later sign-in was refused too.
func (r *Recheck) Refused(now time.Time) (retryAt time.Time, held bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.retryAt.IsZero() {
		r.retryAt = now.Add(config.SignInRecheckAfter)
	}
	return r.retryAt, now.Before(r.retryAt)
}

// Pending reports a recheck that is not due yet, so nothing signs in before it.
func (r *Recheck) Pending(now time.Time) (retryAt time.Time, held bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.retryAt, now.Before(r.retryAt)
}

// Accepted forgets an earlier refusal.
func (r *Recheck) Accepted() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.retryAt = time.Time{}
}
