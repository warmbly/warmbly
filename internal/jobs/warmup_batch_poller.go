package jobs

import (
	"context"
	"errors"
	"time"

	"github.com/warmbly/warmbly/internal/observability/errs"

	"github.com/warmbly/warmbly/internal/app/warmupcontent"
	"github.com/warmbly/warmbly/internal/jobrun"
)

// WarmupBatchPoller reconciles in-flight OpenAI Batch API warmup-generation jobs:
// it polls each active batch, ingests what each finished one produced into the
// content bank, and marks empty ones failed. It is a thin scheduler around
// warmupcontent.Service.PollBatches and RereviewRejected; all policy lives in the service. Batches run
// async (up to a 24h window) so a coarse 5-minute tick is plenty.
type WarmupBatchPoller struct {
	svc      warmupcontent.Service
	interval time.Duration
	stopCh   chan struct{}
}

// NewWarmupBatchPoller creates the poller.
func NewWarmupBatchPoller(svc warmupcontent.Service, interval time.Duration) *WarmupBatchPoller {
	if interval <= 0 {
		interval = 5 * time.Minute
	}
	return &WarmupBatchPoller{
		svc:      svc,
		interval: interval,
		stopCh:   make(chan struct{}),
	}
}

// Run performs one reconciliation pass. Safe to call frequently — PollBatches
// no-ops when generation is unconfigured or there are no active batch jobs.
func (p *WarmupBatchPoller) Run(ctx context.Context) error {
	if p.svc == nil || !p.svc.Enabled() {
		return nil
	}
	pollErr := p.svc.PollBatches(ctx)
	if pollErr != nil {
		errs.CaptureException(pollErr)
	}
	rereviewErr := p.svc.RereviewRejected(ctx)
	if rereviewErr != nil {
		errs.CaptureException(rereviewErr)
	}
	return errors.Join(pollErr, rereviewErr)
}

// Start begins scheduled execution on the configured interval.
func (p *WarmupBatchPoller) Start(ctx context.Context) {
	ctx, cancel := stopContext(ctx, p.stopCh)
	defer cancel()
	jobrun.Loop(ctx, "warmup_batch_poller", p.interval, false, p.Run)
}

// Stop halts scheduled execution.
func (p *WarmupBatchPoller) Stop() {
	close(p.stopCh)
}
