package unibox

import (
	"context"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
)

// A campaign or contact filter outside the organization answers as not found.
var (
	ErrSearchCampaignNotFound = errx.New(errx.NotFound, "Campaign not found.")
	ErrSearchContactNotFound  = errx.New(errx.NotFound, "Contact not found.")
)

// Search searches emails with filters
func (s *uniboxService) Search(
	ctx context.Context,
	orgID uuid.UUID,
	params *models.MailSearchParams,
) (*models.MailSearchResult, *errx.Error) {
	// Validate page size
	if params.PageSize < LimitMin {
		params.PageSize = DefaultLimit
	}
	if params.PageSize > LimitMax {
		params.PageSize = LimitMax
	}

	if xerr := s.searchScopeOwned(ctx, orgID, params); xerr != nil {
		return nil, xerr
	}

	// Everything goes through Search: it collapses messages into one row
	// per thread and attaches per-thread counts + labels. The old
	// sender-only fast path (GetBySender) returned un-collapsed,
	// label-less rows, so it can't serve the stacked list anymore — the
	// sender filter is handled inside Search via params.Sender.
	resp, err := s.uniboxRepository.Search(ctx, orgID, params)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}

	return resp, nil
}

// SearchThreadIDs is Search for a caller that needs only which conversations match.
func (s *uniboxService) SearchThreadIDs(ctx context.Context, orgID uuid.UUID, params *models.MailSearchParams) (*models.ThreadIDResult, *errx.Error) {
	if params.PageSize < LimitMin || params.PageSize > ThreadIDLimitMax {
		params.PageSize = ThreadIDLimitMax
	}
	if xerr := s.searchScopeOwned(ctx, orgID, params); xerr != nil {
		return nil, xerr
	}
	resp, err := s.uniboxRepository.SearchThreadIDs(ctx, orgID, params)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	return resp, nil
}

// searchScopeOwned refuses a campaign or contact filter naming another organization's record.
func (s *uniboxService) searchScopeOwned(ctx context.Context, orgID uuid.UUID, params *models.MailSearchParams) *errx.Error {
	if len(params.CampaignIDs) == 0 && params.ContactID == nil {
		return nil
	}
	campaign, contact, err := s.uniboxRepository.SearchScopeOwned(ctx, orgID, params.CampaignIDs, params.ContactID)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}
	if !campaign {
		return ErrSearchCampaignNotFound
	}
	if !contact {
		return ErrSearchContactNotFound
	}
	return nil
}

// GetUnseenCount returns the count of unseen emails; callers asking for the same count at once share it.
func (s *uniboxService) GetUnseenCount(
	ctx context.Context,
	orgID uuid.UUID,
	emailAccountID *uuid.UUID,
) (int64, *errx.Error) {
	scope := overviewScope{OrgID: orgID}
	if emailAccountID != nil {
		scope.OneMailbox, scope.MailboxID = true, *emailAccountID
	}
	var (
		count int64
		err   error
	)
	if s.unseen != nil {
		count, err = s.unseen.get(ctx, scope)
	} else {
		count, err = s.computeUnseen(ctx, scope)
	}
	if err != nil {
		errs.CaptureException(err)
		return 0, errx.InternalError()
	}

	return count, nil
}
