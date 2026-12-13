package unibox

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/utils/paging"
)

func (s *uniboxService) PendingVerifications(ctx context.Context, orgID uuid.UUID, allowed []uuid.UUID, cursor string, limit int) (*models.MailSearchResult, *errx.Error) {
	at, id, xerr := paging.DecodeTimeCursor(cursor)
	if xerr != nil {
		return nil, xerr
	}
	if cursor != "" && id == uuid.Nil {
		return nil, errx.New(errx.BadRequest, "invalid cursor")
	}
	if limit < LimitMin {
		limit = DefaultLimit
	}
	page, err := s.uniboxRepository.PendingVerifications(ctx, orgID, allowed, at, id, min(limit, LimitMax))
	if err != nil {
		return nil, errx.InternalError()
	}
	return page, nil
}

func (s *uniboxService) ResolveVerification(ctx context.Context, orgID, id uuid.UUID) (*uuid.UUID, bool, *errx.Error) {
	campaign, changed, err := s.uniboxRepository.ResolveVerification(ctx, orgID, id)
	if errors.Is(err, repository.ErrEmailNotFound) {
		return nil, false, errx.New(errx.NotFound, "verification not found")
	}
	if err != nil {
		return nil, false, errx.InternalError()
	}
	return campaign, changed, nil
}
