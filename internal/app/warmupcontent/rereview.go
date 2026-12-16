package warmupcontent

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/pkg/warmlint"
	"github.com/warmbly/warmbly/internal/repository"
)

// rereviewBefore is when judgeNaturalnessFloor shipped; threads the reviewer
// rejected before it are judged once more under the corrected rule.
var rereviewBefore = time.Date(2026, 12, 4, 6, 0, 0, 0, time.UTC)

const (
	rereviewPerRun      = 150
	rereviewConcurrency = 4
)

// RereviewRejected judges a slice of the threads rejected before
// rereviewBefore again and activates those that pass now.
func (s *service) RereviewRejected(ctx context.Context) error {
	if s.gen == nil || s.judge == nil {
		return nil
	}
	settings, err := s.repo.GetGenerationSettings(ctx)
	if err != nil || settings == nil || !settings.GenerationEnabled {
		return err
	}
	rows, err := s.repo.RejectedForRereview(ctx, generation.WarmupScenarioVersion, generation.CanonicalRenderingVersion, rereviewBefore, rereviewPerRun)
	if err != nil || len(rows) == 0 {
		return err
	}

	var (
		mu                           sync.Mutex
		approved, kept, failed, dups int
		lastErr                      error
		wg                           sync.WaitGroup
		slots                        = make(chan struct{}, rereviewConcurrency)
	)
	for _, row := range rows {
		wg.Add(1)
		slots <- struct{}{}
		go func(c models.WarmupConversation) {
			defer func() { <-slots; wg.Done() }()
			approve, err := s.rereviewPasses(ctx, c)
			if err == nil {
				err = s.repo.ResolveRereview(ctx, c.ID, c.UpdatedAt, approve)
			}
			mu.Lock()
			defer mu.Unlock()
			switch {
			case errors.Is(err, repository.ErrWarmupConversationDuplicate):
				dups++
			case err != nil:
				failed++
				lastErr = err
			case approve:
				approved++
			default:
				kept++
			}
		}(row)
	}
	wg.Wait()

	log.Info().Int("approved", approved).Int("kept_rejected", kept).Int("duplicates", dups).Int("failed", failed).
		Msg("warmup content: re-reviewed threads rejected before the naturalness fix")
	if failed == len(rows) {
		return fmt.Errorf("warmup content re-review: every review failed: %w", lastErr)
	}
	return nil
}

// rereviewPasses runs the stored thread through the same gates a fresh batch
// result passes. An error means the review could not be made, not a verdict.
func (s *service) rereviewPasses(ctx context.Context, c models.WarmupConversation) (bool, error) {
	thread := generation.Conversation{Subject: c.Subject, Description: c.Description, Messages: c.Messages}
	if generation.ValidateFreshWarmup(thread) != nil {
		return false, nil
	}
	rendered, err := generation.RenderDiagnostic(thread, [2]string{"Alex", "Sam"})
	if err != nil {
		return false, nil
	}
	if warmlint.Check(c.Subject, rendered.Description+"\n\n"+strings.Join(rendered.Messages, "\n"), false) != nil {
		return false, nil
	}
	// Over the limit fails the same way every time, so it is a verdict.
	length := len([]rune(rendered.Subject)) + len([]rune(rendered.Description))
	for _, m := range rendered.Messages {
		length += len([]rune(m))
	}
	if length > judgeStateLimit {
		return false, nil
	}
	judgment, err := judgeThread(ctx, s.judge, rendered.Subject, rendered.Description, rendered.Messages)
	if err != nil {
		return false, err
	}
	reject, _ := judgment.Reject()
	return !reject, nil
}
