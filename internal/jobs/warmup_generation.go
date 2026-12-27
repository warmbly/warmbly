package jobs

import (
	"context"
	"errors"
	"sync"
	"time"

	"github.com/warmbly/warmbly/internal/app/warmupcontent"
	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/repository"
)

// WarmupGenerationJob periodically tops up the warmup content bank toward the
// per-pool/segment targets in the admin settings. It is a thin scheduler around
// warmupcontent.Service.RunScheduled; all policy (enabled, cadence, caps,
// targets) lives in the settings so admins keep full control.
type WarmupGenerationJob struct {
	svc  warmupcontent.Service
	repo repository.WarmupContentRepository

	mu      sync.Mutex
	lastRun time.Time
}

// NewWarmupGenerationJob creates the job.
func NewWarmupGenerationJob(svc warmupcontent.Service, repo repository.WarmupContentRepository) *WarmupGenerationJob {
	return &WarmupGenerationJob{svc: svc, repo: repo}
}

// Run performs one top-up pass when scheduling is enabled and the configured
// cadence has elapsed. Safe to call frequently — it no-ops when there's nothing
// to do.
func (j *WarmupGenerationJob) Run(ctx context.Context) error {
	if j.svc == nil || j.repo == nil || !j.svc.Enabled() {
		return nil
	}
	// jobrun reports the returned error; capturing it here as well would file it twice.
	settings, err := j.repo.GetGenerationSettings(ctx)
	if err != nil {
		return err
	}
	if settings == nil || !settings.ScheduleEnabled {
		return nil
	}

	cadence := time.Duration(settings.CadenceHours) * time.Hour
	j.mu.Lock()
	defer j.mu.Unlock()
	if !j.lastRun.IsZero() && cadence > 0 && time.Since(j.lastRun) < cadence {
		return nil
	}

	if err := j.svc.RunScheduled(ctx); err != nil {
		if errors.Is(err, repository.ErrGenerationQuotaCooldown) {
			return nil
		}
		return err
	}
	j.lastRun = time.Now()
	return nil
}

// WarmupGenerationScheduler runs the job on a fixed interval (the per-run
// cadence gate inside Run honours the admin's configured cadence_hours).
type WarmupGenerationScheduler struct {
	job      *WarmupGenerationJob
	interval time.Duration
	stopCh   chan struct{}
}

// NewWarmupGenerationScheduler creates the scheduler.
func NewWarmupGenerationScheduler(job *WarmupGenerationJob, interval time.Duration) *WarmupGenerationScheduler {
	return &WarmupGenerationScheduler{
		job:      job,
		interval: interval,
		stopCh:   make(chan struct{}),
	}
}

// Start begins scheduled execution.
func (s *WarmupGenerationScheduler) Start(ctx context.Context) {
	ctx, cancel := stopContext(ctx, s.stopCh)
	defer cancel()
	jobrun.Loop(ctx, "warmup_generation", s.interval, false, s.job.Run)
}

// Stop halts the scheduled execution.
func (s *WarmupGenerationScheduler) Stop() {
	close(s.stopCh)
}
