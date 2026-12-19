package unibox

import (
	"context"
	"errors"
	"io"
	"slices"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/storage"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
	"github.com/warmbly/warmbly/internal/repository"
)

// Only an absent row falls back to the original mailbox owner's object.
func (s *uniboxService) GetBody(
	ctx context.Context,
	orgID, userID, emailID, id uuid.UUID,
) (*emsg.EmailBlob, error) {
	if s.bodies != nil {
		body, err := s.bodies.MailboxBody(ctx, orgID, emailID, id)
		if err != nil || body != nil {
			return body, err
		}
	}
	if s.blob == nil {
		return nil, errors.New("mailbox body storage unavailable")
	}
	key := config.StorageEndpointEmailBody(userID, emailID, id)
	body, err := s.blob.Get(ctx, key)
	if err != nil {
		return nil, err
	}
	defer body.Close()

	return emsg.DecodeBinary(body)
}

// GetFile returns one file of a message with its content, leaving the
// message's read state as it is.
func (s *uniboxService) GetFile(ctx context.Context, orgID, id uuid.UUID, fileID string) (*models.ReceivedFile, *errx.Error) {
	file, err := s.readFile(ctx, orgID, id, fileID)
	switch {
	case err == nil:
		return file, nil
	case errors.Is(err, repository.ErrEmailNotFound), errors.Is(err, storage.ErrNotFound):
		return nil, errx.New(errx.NotFound, "attachment not found, or left in the mailbox")
	}
	errs.CaptureException(err)
	return nil, errx.InternalError()
}

func (s *uniboxService) readFile(ctx context.Context, orgID, id uuid.UUID, fileID string) (*models.ReceivedFile, error) {
	msg, ownerID, err := s.uniboxRepository.GetByIDForOrg(ctx, orgID, id)
	if err != nil {
		return nil, err
	}
	body, err := s.GetBody(ctx, orgID, ownerID, msg.EmailID, id)
	if err != nil {
		return nil, err
	}
	i := slices.IndexFunc(body.ReceivedFiles, func(f models.ReceivedFile) bool { return f.ID == fileID && f.Available })
	if i < 0 {
		return nil, storage.ErrNotFound
	}
	stored, err := s.blob.Get(ctx, config.StorageEndpointReceivedFile(ownerID, msg.EmailID, id, fileID))
	if err != nil {
		return nil, err
	}
	defer stored.Close()
	sealed, err := io.ReadAll(stored)
	if err != nil {
		return nil, err
	}
	file := body.ReceivedFiles[i]
	file.Content, err = s.bodies.OpenFile(ctx, orgID, msg.EmailID, id, fileID, sealed)
	return &file, err
}
