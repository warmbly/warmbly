package advisor

import (
	"context"
	"encoding/json"
	"log"
	"slices"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/aitools"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// WithCampaignExperiments makes previews available without recording a write
// operation on every sweep. Promotions still go through the agent registry.
func WithCampaignExperiments(experiments aitools.CampaignExperiments) Option {
	return func(s *service) {
		s.previewSplits = func(ctx context.Context, orgID, campaignID uuid.UUID) ([]models.ABStepDecision, *errx.Error) {
			return experiments.OptimizeCampaign(ctx, orgID, campaignID, nil, false)
		}
	}
}

func (s *service) optimizeCampaigns(ctx context.Context, inv aitools.Invocation, settings *models.AdvisorSettings, snapshot *repository.AdvisorSnapshot, remaining int) int {
	if remaining <= 0 || s.previewSplits == nil || s.tools == nil || snapshot == nil || snapshot.SectionFailed(repository.AdvisorSectionCampaigns) ||
		slices.Contains(settings.MutedCategories, string(models.AdvisorCategoryCampaign)) ||
		!inv.Policy.Allows("advisor", "optimization") || !inv.OrgPerms.HasPermission(models.PermManageCampaigns|models.PermViewCampaigns|models.PermViewAnalytics) {
		return 0
	}

	var ids []uuid.UUID
	for _, campaign := range snapshot.Campaigns {
		if campaign.Status == "active" && campaign.VariantCount > 0 {
			ids = append(ids, campaign.ID)
		}
	}
	// Rotate the starting point each scheduled sweep, bounding the number of
	// expensive split analyses even for workspaces with hundreds of campaigns.
	applied := 0
	epoch := max(snapshot.Now.Unix(), 0) / int64(defaultStaleness/time.Second)
	for i := 0; i < min(len(ids), models.AutopilotMaxPerRun) && applied < remaining && ctx.Err() == nil; i++ {
		id := ids[(int(epoch)*models.AutopilotMaxPerRun+i)%len(ids)]
		steps, xerr := s.previewSplits(ctx, inv.OrgID, id)
		if xerr != nil {
			log.Printf("advisor: cannot review campaign %s: %s", id, xerr.Message)
			continue
		}
		for _, step := range steps {
			if step.Action != "would_promote" || applied >= remaining {
				continue
			}
			// A member may have paused Autopilot or changed its actor while we
			// analyzed the split. The registry checks agent policy again too.
			current, err := s.repo.GetSettings(ctx, inv.OrgID)
			if err != nil || !current.Enabled || !current.Autopilot || current.AutopilotActorID == nil || *current.AutopilotActorID != inv.UserID || !current.UpdatedAt.Equal(settings.UpdatedAt) {
				return applied
			}
			args, _ := json.Marshal(map[string]any{"campaign_id": id, "step_id": step.StepID, "apply": true})
			raw, err := s.tools.Call(ctx, inv, "optimize_campaign", args)
			if err != nil {
				log.Printf("advisor: cannot promote split %s: %v", step.StepID, err)
				continue
			}
			var result struct {
				Applied bool `json:"applied"`
			}
			if json.Unmarshal([]byte(raw), &result) == nil && result.Applied {
				applied++
			}
		}
	}
	return applied
}
