package campaign

import (
	"context"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/scheduler"
)

func (s *campaignService) SenderCapacity(ctx context.Context, org uuid.UUID, in models.CapacityQuery) (*models.SenderCapacity, *errx.Error) {
	if in.CampaignID == "" && (in.AccountID == "" || !in.AllocationPatch.Empty()) {
		return nil, errx.New(errx.BadRequest, "Supply a mailbox or campaign. Previewing a change requires a campaign.")
	}
	var campaign *models.Campaign
	var accounts []models.Email
	if in.CampaignID != "" {
		c, _, xerr := s.campaignForOrg(ctx, org, in.CampaignID)
		if xerr != nil {
			return nil, xerr
		}
		copy := *c
		if xerr := in.AllocationPatch.Apply(&copy); xerr != nil {
			return nil, xerr
		}
		pool, xerr := repository.ResolveCampaignSenderPool(ctx, s.emailRepo, c)
		if xerr != nil {
			return nil, xerr
		}
		campaign, accounts = c, pool.Accounts
	}
	if in.AccountID != "" {
		id, err := uuid.Parse(in.AccountID)
		if err != nil {
			return nil, errx.ErrUuid
		}
		if campaign == nil {
			a, xerr := s.emailRepo.GetByID(ctx, id)
			if xerr != nil || a == nil || a.OrganizationID == nil || *a.OrganizationID != org {
				return nil, errx.ErrNotFound
			}
			accounts = []models.Email{*a}
		} else {
			var chosen *models.Email
			for i := range accounts {
				if accounts[i].ID == id {
					chosen = &accounts[i]
					break
				}
			}
			if chosen == nil {
				return nil, errx.ErrNotFound
			}
			accounts = []models.Email{*chosen}
		}
	}
	planner, ok := s.scheduler.(scheduler.CapacityPlanner)
	if !ok {
		return nil, errx.InternalError()
	}
	out, err := planner.SenderCapacity(ctx, org, accounts, campaign, in.AllocationPatch, s.orgDailyLimit(ctx, org))
	if err != nil {
		return nil, errx.InternalError()
	}
	return out, nil
}
