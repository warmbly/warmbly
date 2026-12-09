package jobs

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/infrastructure/storage"
	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/repository"
)

// WorkspaceObjectErasureJob finishes what deleting a workspace starts: the
// delete removes the rows and records each campaign attachment and email image
// they named in workspace_object_erasures, and this removes the objects from
// the blob store. Durable for the same reason as MailboxErasureJob: a restart
// must not leave a customer's files in the bucket with nothing recording that
// they are owed deletion.
type WorkspaceObjectErasureJob struct {
	repo  repository.WorkspaceObjectErasureRepository
	blobs storage.Store
}

func NewWorkspaceObjectErasureJob(repo repository.WorkspaceObjectErasureRepository, blobs storage.Store) *WorkspaceObjectErasureJob {
	return &WorkspaceObjectErasureJob{repo: repo, blobs: blobs}
}

const (
	// objectErasureBatch is how many objects one pass claims. Each is one
	// delete call, and the pass stops at erasureBatchBudget.
	objectErasureBatch = 200
	// objectDeleteTimeout bounds one delete. The S3 client sets no request
	// timeout, so an endpoint that accepts the connection and never answers
	// would otherwise hold the pass, which checks its budget only between
	// objects, until shutdown. A single-key delete normally takes well under a
	// second; this leaves room for a slow endpoint, and the budget plus one
	// delete stays inside erasureLease.
	objectDeleteTimeout = 30 * time.Second
)

// Run works one batch. A failed object is recorded against its row and does
// not stop the others.
func (j *WorkspaceObjectErasureJob) Run(ctx context.Context) error {
	if j.repo == nil {
		return nil
	}
	if j.blobs == nil {
		// Nothing is claimed, so every row stays owed and the stale count
		// below reports it rather than the job finishing silently.
		return j.reportStale(ctx, errors.New("no blob store wired: deleted workspaces' files cannot be erased"))
	}

	due, err := j.repo.Claim(ctx, objectErasureBatch, erasureLease)
	if err != nil {
		return fmt.Errorf("claim workspace object erasures: %w", err)
	}

	deadline := time.Now().Add(erasureBatchBudget)
	erased := 0
	for i := range due {
		// A cancelled context is a shutdown, not a failed erasure.
		if ctx.Err() != nil {
			return nil
		}
		if time.Now().After(deadline) {
			log.Info().Int("remaining", len(due)-i).Msg("workspace object erasure: batch budget reached, resuming next tick")
			break
		}
		if j.erase(ctx, &due[i]) {
			erased++
		}
	}
	if erased > 0 {
		log.Info().Int("objects", erased).Msg("deleted workspaces' stored files erased")
	}
	return j.reportStale(ctx, nil)
}

// erase deletes one object and clears its row, reporting whether it went.
func (j *WorkspaceObjectErasureJob) erase(ctx context.Context, e *repository.WorkspaceObjectErasure) bool {
	// Deleting a missing key is not an error, so a retry after a delete whose
	// row could not be cleared is harmless. The batch context stays for Fail
	// and Complete, so a delete that timed out is still recorded.
	dctx, cancel := context.WithTimeout(ctx, objectDeleteTimeout)
	err := j.blobs.Delete(dctx, e.ObjectKey)
	cancel()
	if err != nil {
		// A cancelled context is a shutdown, not a failed erasure: the lease
		// returns the row, without spending an attempt.
		if ctx.Err() != nil {
			return false
		}
		retryAt := time.Now().Add(retryDelay(e.Attempts))
		log.Warn().Err(err).
			Str("organization_id", e.OrganizationID.String()).
			Int("attempts", e.Attempts+1).
			Time("retry_at", retryAt).
			Msg("workspace object erasure failed")
		// A file we said we deleted and did not is raised, not only logged.
		if e.Attempts+1 >= erasureAlertAfterAttempts {
			errs.CaptureExceptionContext(ctx, err, errs.Tag("organization_id", e.OrganizationID.String()))
		}
		if ferr := j.repo.Fail(ctx, e.ID, err.Error(), retryAt); ferr != nil {
			log.Error().Err(ferr).Str("organization_id", e.OrganizationID.String()).Msg("could not record a failed workspace object erasure")
		}
		return false
	}
	if err := j.repo.Complete(ctx, e.ID); err != nil {
		log.Error().Err(err).Str("organization_id", e.OrganizationID.String()).Msg("workspace object erased but the queue row could not be cleared")
		return false
	}
	return true
}

// reportStale returns cause, or an error naming the erasures outstanding past
// erasureStaleAfter, so either reaches the admin job list and error tracking.
func (j *WorkspaceObjectErasureJob) reportStale(ctx context.Context, cause error) error {
	stale, err := j.repo.PendingOlderThan(ctx, erasureStaleAfter)
	if err != nil {
		return errors.Join(cause, fmt.Errorf("count outstanding workspace object erasures: %w", err))
	}
	if stale > 0 {
		return errors.Join(cause, fmt.Errorf("%d workspace object erasures still outstanding after %s", stale, erasureStaleAfter))
	}
	return cause
}

// Start runs the job on boot and then on the interval until ctx ends.
func (j *WorkspaceObjectErasureJob) Start(ctx context.Context, interval time.Duration) {
	jobrun.Loop(ctx, "workspace_object_erasure", interval, true, j.Run)
}
