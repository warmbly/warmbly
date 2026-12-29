package aitools

import (
	"bytes"
	"context"
	"encoding/json"
	"slices"
	"strconv"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/audit"
	"github.com/warmbly/warmbly/internal/app/campaign"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/repository"
)

type CampaignExperiments interface {
	OptimizeCampaign(ctx context.Context, orgID, campaignID uuid.UUID, stepID *uuid.UUID, apply bool) ([]models.ABStepDecision, *errx.Error)
}

// CampaignOptimization binds the existing campaign and split-test services after
// the Advisor is available. The Advisor itself has no direct write access.
type CampaignOptimization struct {
	Campaigns   campaign.CampaignService
	Audit       audit.AuditService
	Experiments CampaignExperiments
}

func (d Deps) registerOptimizationTools(r *Registry, services CampaignOptimization) {
	r.Register(Tool{
		Name:        "diagnose_deliverability",
		Description: "Inspect mailbox holds, domain authentication, warmup placement and 30-day outreach results across this workspace. Includes the sample sizes behind sender recommendations.",
		InputSchema: objectSchema(map[string]any{
			"offset": intProp("Zero-based offset into the mailbox list. Follow next_offset until absent."),
		}),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewAnalytics | models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadAnalytics | models.APIPermReadEmails,
		Handler:         d.diagnoseDeliverability,
	})
	r.Register(Tool{
		Name:        "rebalance_senders",
		Description: "Preview relative weight changes for an active campaign with explicit weighted senders. Favors healthy senders over higher-risk ones, without changing holds, pool membership or limits. Use apply=true only to commit.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("Campaign UUID."),
			"apply":       boolProp("Commit the proposed sender weights. Defaults to false."),
		}, "campaign_id"),
		Risk: generation.RiskWrite, AlwaysAsk: true,
		RequiredOrgPerm: models.PermViewAnalytics | models.PermManageCampaigns | models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadAnalytics | models.APIPermWriteCampaigns | models.APIPermReadCampaigns | models.APIPermReadEmails,
		Handler:         d.rebalanceSenders,
	})
	r.Register(Tool{
		Name:        "optimize_campaign",
		Description: "Check a campaign's A/B experiments. To promote one statistically significant winner, supply its step_id and apply=true. Never starts campaigns or reactivates a paused arm.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("Campaign UUID."),
			"step_id":     strProp("Step UUID. Required to apply. Omit to inspect splits in pages of 25."),
			"offset":      intProp("Zero-based page offset for previews only. Follow next_offset until absent."),
			"apply":       boolProp("Promote the selected step's winner now. Defaults to false."),
		}, "campaign_id"),
		Risk: generation.RiskWrite, AlwaysAsk: true,
		RequiredOrgPerm: models.PermViewAnalytics | models.PermViewCampaigns | models.PermManageCampaigns,
		RequiredAPIPerm: models.APIPermReadAnalytics | models.APIPermReadCampaigns | models.APIPermWriteCampaigns,
		Handler:         services.optimizeCampaign,
	})
}

// Use the Advisor's stricter 30-day complaint floor for any traffic shift.
// A low sample or a hold is never evidence in favor of a mailbox.
const senderSampleFloor = 100

func senderAssessment(m repository.AdvisorMailbox) string {
	switch {
	case m.Status != "active" || m.SendLifecycle != string(models.SendLifecycleActive) || m.AdvisorCap != nil || m.CampaignLimit <= 0:
		return "held"
	case m.PoolBlocked || m.PoolHealth == "blocked" || m.PoolHealth == "quarantined" || m.RiskBand == "quarantine" || m.AuthState == models.AuthStateFailing || m.UnresolvedErrs > 0:
		return "needs_review"
	case m.ColdSent30d < senderSampleFloor:
		return "insufficient_sample"
	}
	if m.RiskBand == "risky" {
		return "warning"
	}
	spam, delivered := m.WarmupPlacement.Judged()
	if delivered < 20 {
		spam = 0
	}
	return models.DeliverabilityBand(models.Rate(m.Bounces30d, m.ColdSent30d), models.Rate(m.Complaints30d, m.ColdSent30d), spam)
}

func (d Deps) diagnoseDeliverability(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		Offset int `json:"offset"`
	}](args)
	if err != nil || in.Offset < 0 {
		return "", ErrInvalidArgs
	}
	mailboxes, xerr := d.Advisor.SenderHealth(ctx, inv.OrgID)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	slices.SortFunc(mailboxes, func(a, b repository.AdvisorMailbox) int { return bytes.Compare(a.ID[:], b.ID[:]) })
	start := min(in.Offset, len(mailboxes))
	end := min(start+25, len(mailboxes))
	rows := make([]map[string]any, 0, end-start)
	for _, m := range mailboxes[start:end] {
		rows = append(rows, map[string]any{
			"email_account_id": m.ID, "email": m.Email, "status": m.Status, "send_lifecycle": m.SendLifecycle,
			"advisor_cap": m.AdvisorCap, "campaign_limit": m.CampaignLimit, "assessment": senderAssessment(m),
			"authentication": m.AuthState, "risk_band": m.RiskBand, "warmup_health": m.PoolHealth,
			"sent_30d": m.ColdSent30d, "hard_bounces_30d": m.Bounces30d, "complaints_30d": m.Complaints30d,
			"major_provider_deliveries_7d": m.WarmupPlacement.MajorDelivered, "major_provider_spam_7d": m.WarmupPlacement.MajorSpam,
		})
	}
	out := map[string]any{"mailboxes": rows, "total": len(mailboxes), "minimum_sends_for_rebalancing": senderSampleFloor}
	if end < len(mailboxes) {
		out["next_offset"] = end
	}
	return jsonResult(out)
}

func (d Deps) rebalanceSenders(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
		Apply      bool   `json:"apply"`
	}](args)
	if err != nil {
		return "", err
	}
	id, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	c, xerr := d.Campaigns.Get(ctx, inv.OrgID.String(), id.String())
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	out := map[string]any{"campaign_id": id, "applied": false}
	if c.Status != "active" || c.SenderStrategy != "explicit" || c.RotationMode != "weighted" {
		out["reason"] = "requires_active_explicit_weighted_campaign"
		return jsonResult(out)
	}
	senders, xerr := d.Campaigns.ListCampaignSenders(ctx, inv.OrgID, id.String())
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	mailboxes, xerr := d.Advisor.SenderHealth(ctx, inv.OrgID)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	ratings := make(map[uuid.UUID]string, len(mailboxes))
	for _, m := range mailboxes {
		ratings[m.ID] = senderAssessment(m)
	}
	weights := map[uuid.UUID]int{}
	changes := make([]map[string]any, 0)
	eligible, healthy := 0, 0
	for _, s := range senders {
		if !s.Enabled {
			continue
		}
		rating := ratings[s.EmailAccountID]
		var target int
		switch rating {
		case "healthy":
			target = max(s.Weight, 2)
			healthy++
		case "warning", "quarantine", "blocked":
			target = 1
		default:
			continue
		}
		eligible++
		if s.Weight != target {
			weights[s.EmailAccountID] = target
			if len(changes) < 100 {
				changes = append(changes, map[string]any{"email_account_id": s.EmailAccountID, "from": s.Weight, "to": target, "assessment": rating})
			}
		}
	}
	out["eligible"], out["ineligible"] = eligible, len(senders)-eligible
	if healthy == 0 || healthy == eligible {
		out["reason"] = "no_contrast_between_eligible_senders"
		return jsonResult(out)
	}
	out["changes"], out["change_count"] = changes, len(weights)
	if len(weights) > len(changes) {
		out["omitted_changes"] = len(weights) - len(changes)
	}
	if in.Apply && len(weights) > 0 {
		if xerr := d.Campaigns.ReweightSenders(ctx, inv.OrgID, id, c.UpdatedAt, weights); xerr != nil {
			return "", fromErrx(xerr)
		}
		d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityCampaign, &id, map[string]string{"scope": "rebalance_senders", "changed": strconv.Itoa(len(weights))})
		out["applied"] = true
	}
	return jsonResult(out)
}

func (s CampaignOptimization) optimizeCampaign(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string     `json:"campaign_id"`
		StepID     *uuid.UUID `json:"step_id"`
		Offset     int        `json:"offset"`
		Apply      bool       `json:"apply"`
	}](args)
	if err != nil {
		return "", err
	}
	id, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	if in.Offset < 0 || (in.Offset != 0 && (in.Apply || in.StepID != nil)) {
		return "", ErrInvalidArgs
	}
	decisions, xerr := s.Experiments.OptimizeCampaign(ctx, inv.OrgID, id, in.StepID, in.Apply)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	applied := false
	for _, step := range decisions {
		if step.Action == "promoted" {
			applied = true
			d := Deps{Audit: s.Audit}
			d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityCampaign, &id, map[string]string{
				"scope": "ab_winner_promoted", "step_id": step.StepID.String(), "winner": step.Winner.Name,
				"winning_rule": step.WinningRule, "confidence": step.Confidence,
			})
		}
	}
	slices.SortFunc(decisions, func(a, b models.ABStepDecision) int { return bytes.Compare(a.StepID[:], b.StepID[:]) })
	start := min(in.Offset, len(decisions))
	end := min(start+25, len(decisions))
	out := map[string]any{"campaign_id": id, "applied": applied, "steps": decisions[start:end], "total": len(decisions)}
	if end < len(decisions) {
		out["next_offset"] = end
	}
	return jsonResult(out)
}
