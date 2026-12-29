package unibox

import (
	"context"
	"fmt"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
)

const (
	// overviewFreshFor stays below the dashboard's REFRESH_DELAY_MS so a post-event refresh never reads pre-event counts.
	overviewFreshFor = time.Second
	// overviewComputeTimeout matches the interactive read bound; the flight is also cancelled once nobody waits.
	overviewComputeTimeout = 30 * time.Second
)

// overviewScope is every input a shared count reads and so the cache key; a new narrowing input belongs here.
type overviewScope struct {
	OrgID uuid.UUID
	// OneMailbox narrows the unread count to MailboxID, whatever id the caller named.
	OneMailbox bool
	MailboxID  uuid.UUID
}

type countFlight[V any] struct {
	started time.Time
	done    chan struct{}
	cancel  context.CancelFunc
	// waiters counts callers still waiting; guarded by countCache.mu.
	waiters int
	val     V
	err     error
}

type countEntry[V any] struct {
	started time.Time
	val     V
}

// countCache shares one computation per scope and serves it until overviewFreshFor after it started; values are read-only.
type countCache[V any] struct {
	compute func(context.Context, overviewScope) (V, error)
	now     func() time.Time

	mu        sync.Mutex
	entries   map[overviewScope]countEntry[V]
	flights   map[overviewScope]*countFlight[V]
	lastSweep time.Time
}

// overviewCache is the cache the overview is read through.
type overviewCache = countCache[*models.UniboxOverview]

func newOverviewCache(compute func(context.Context, overviewScope) (*models.UniboxOverview, error)) *overviewCache {
	return newCountCache(compute)
}

func newCountCache[V any](compute func(context.Context, overviewScope) (V, error)) *countCache[V] {
	return &countCache[V]{
		compute: compute,
		now:     time.Now,
		entries: map[overviewScope]countEntry[V]{},
		flights: map[overviewScope]*countFlight[V]{},
	}
}

// get joins or starts a fresh computation; it returns on ctx's end while the computation carries on for others.
func (c *countCache[V]) get(ctx context.Context, scope overviewScope) (V, error) {
	c.mu.Lock()
	now := c.now()
	if e, ok := c.entries[scope]; ok && now.Sub(e.started) < overviewFreshFor {
		c.mu.Unlock()
		return e.val, nil
	}
	// Freshness bounds a completed entry, not an active flight: a caller joins an in-flight
	// computation regardless of its age rather than starting a second overlapping one. A new
	// flight begins only when none exists, so forget (which drops the flight) admits exactly
	// one replacement per explicit invalidation.
	f, ok := c.flights[scope]
	if !ok {
		flightCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), overviewComputeTimeout)
		f = &countFlight[V]{started: now, done: make(chan struct{}), cancel: cancel}
		c.flights[scope] = f
		go c.run(flightCtx, scope, f)
	}
	f.waiters++
	c.mu.Unlock()

	select {
	case <-f.done:
		return f.val, f.err
	case <-ctx.Done():
		c.leave(scope, f)
		var none V
		return none, ctx.Err()
	}
}

// leave drops a departing caller; the last one out cancels the flight and stops new callers joining it.
func (c *countCache[V]) leave(scope overviewScope, f *countFlight[V]) {
	c.mu.Lock()
	defer c.mu.Unlock()
	f.waiters--
	if f.waiters > 0 {
		return
	}
	if c.flights[scope] == f {
		delete(c.flights, scope)
	}
	f.cancel()
}

func (c *countCache[V]) run(ctx context.Context, scope overviewScope, f *countFlight[V]) {
	defer f.cancel()
	val, err := c.safeCompute(ctx, scope)

	c.mu.Lock()
	f.val, f.err = val, err
	// A flight that was forgotten, superseded or abandoned must not overwrite a newer answer.
	if c.flights[scope] == f {
		delete(c.flights, scope)
		if err == nil && ctx.Err() == nil {
			c.entries[scope] = countEntry[V]{started: f.started, val: val}
		}
	}
	c.sweepLocked()
	c.mu.Unlock()
	close(f.done)
}

func (c *countCache[V]) safeCompute(ctx context.Context, scope overviewScope) (val V, err error) {
	defer func() {
		if r := recover(); r != nil {
			var none V
			val, err = none, fmt.Errorf("unibox count: panic: %v", r)
		}
	}()
	return c.compute(ctx, scope)
}

// forget makes the organization's next read compute afresh; callers already waiting keep their flight.
func (c *countCache[V]) forget(orgID uuid.UUID) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for scope := range c.entries {
		if scope.OrgID == orgID {
			delete(c.entries, scope)
		}
	}
	for scope := range c.flights {
		if scope.OrgID == orgID {
			delete(c.flights, scope)
		}
	}
}

// sweepLocked evicts expired entries, at most once per freshness window.
func (c *countCache[V]) sweepLocked() {
	now := c.now()
	if now.Sub(c.lastSweep) < overviewFreshFor {
		return
	}
	c.lastSweep = now
	for scope, e := range c.entries {
		if now.Sub(e.started) >= overviewFreshFor {
			delete(c.entries, scope)
		}
	}
}
