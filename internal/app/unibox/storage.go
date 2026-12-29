package unibox

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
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
