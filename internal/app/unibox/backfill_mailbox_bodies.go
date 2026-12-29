package unibox

import (
	"context"
	"errors"
	"io"
	"time"

	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/infrastructure/storage"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
	"github.com/warmbly/warmbly/internal/repository"
)

const mailboxBodyPage = 32

// Only the elected backend reads legacy objects. Restarts resume the committed page.
func (s *uniboxService) StartMailboxBodyBackfill(ctx context.Context) {
	if s.bodies == nil || s.blob == nil {
		log.Warn().Msg("mailbox body migration requires both stores")
		return
	}
	for ctx.Err() == nil {
		if err := s.backfillMailboxBodies(ctx); err != nil && ctx.Err() == nil {
			log.Warn().Err(err).Msg("mailbox body migration paused, retrying")
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(time.Minute):
		}
	}
}

func (s *uniboxService) backfillMailboxBodies(ctx context.Context) error {
	progress, err := s.bodies.BeginMailboxBodyBackfill(ctx)
	if err != nil {
		return err
	}
	var processed, deferred int
	lastReport := time.Now()
	for ctx.Err() == nil {
		// Reserve half the page for history even when older workers keep writing blobs.
		limit := mailboxBodyPage
		if !progress.Done {
			limit /= 2
		}
		targets, err := s.bodies.DueMailboxBodies(ctx, limit)
		if err != nil {
			return err
		}
		scanning := !progress.Done
		if scanning {
			remaining := mailboxBodyPage - len(targets)
			page, err := s.bodies.MailboxBodyPage(ctx, progress.After, remaining)
			if err != nil {
				return err
			}
			if len(page) > 0 {
				progress.After = page[len(page)-1].ID
			}
			progress.Done = len(page) < remaining
			targets = append(targets, page...)
		}
		for _, t := range targets {
			if t.Skip {
				continue
			}
			failure, err := s.copyMailboxBody(ctx, t.UniboxBodyTarget)
			if err != nil {
				return err
			}
			if failure == "" {
				processed++
				continue
			}
			if err := s.bodies.DeferMailboxBody(ctx, t.UniboxBodyTarget, failure); err != nil {
				return err
			}
			deferred++
		}
		// Before advancing, every original is stored, queued for retry or no longer owned.
		if scanning {
			if err := s.bodies.SaveMailboxBodyBackfill(ctx, progress); err != nil {
				return err
			}
		}
		idle := progress.Done && len(targets) == 0
		if (scanning && progress.Done) || (processed+deferred > 0 && (idle || time.Since(lastReport) >= time.Minute)) {
			log.Info().Int("processed", processed).Int("deferred", deferred).Bool("scanned", progress.Done).
				Msg("mailbox body migration progress")
			processed, deferred, lastReport = 0, 0, time.Now()
		}
		delay := time.Second
		if idle {
			delay = time.Minute
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(delay):
		}
	}
	return ctx.Err()
}

func (s *uniboxService) copyMailboxBody(ctx context.Context, t repository.UniboxBodyTarget) (repository.MailboxBodyFailure, error) {
	readCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	body, err := s.blob.Get(readCtx, config.StorageEndpointEmailBody(t.UserID, t.EmailID, t.ID))
	if errors.Is(err, storage.ErrNotFound) {
		return repository.MailboxBodyMissing, nil
	}
	if err != nil {
		return repository.MailboxBodyRead, nil
	}
	// Include one extra byte so an oversized object cannot look like a valid prefix.
	data, err := io.ReadAll(io.LimitReader(body, emsg.MaxMailboxBodySize(config.MaxEmailBodySize)+1))
	_ = body.Close()
	if err != nil {
		return repository.MailboxBodyRead, nil
	}
	if emsg.ValidateMailboxBody(data, config.MaxEmailBodySize) != nil {
		return repository.MailboxBodyInvalid, nil
	}
	err = s.bodies.CopyMailboxBody(ctx, t, data)
	if errors.Is(err, repository.ErrMailboxBodyKey) {
		return repository.MailboxBodyKey, nil
	}
	return "", err
}
