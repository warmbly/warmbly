package aitools

import (
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"strings"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

// registerControlPlaneTools exposes recipient review over the MCP/REST tool
// surface. Each tool calls the public control-plane API as the caller, so the
// same route permissions and tenant scoping apply.
func (d Deps) registerControlPlaneTools(r *Registry) {
	r.Register(Tool{
		Name:        "list_control_plane_drafts",
		Description: "List recipient-level review drafts for a campaign, including pending, approved, rejected, revision-requested, quality and verification state.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id":   strProp("Campaign UUID to filter by."),
			"review_state":  enumProp("Review state.", "pending_review", "approved", "rejected", "revision_requested"),
			"quality_state": enumProp("Quality state.", "pending", "passed", "warned", "blocked", "error"),
			"limit":         intProp("Maximum drafts to return (default 200)."),
		}),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadControlPlaneDrafts,
		NeedsAPI:        true,
		Handler:         controlPlaneCall("GET", "/controlplane/drafts"),
	})

	r.Register(Tool{
		Name:        "get_control_plane_draft",
		Description: "Read one recipient review draft with its current revision, quality findings, approval fingerprint and release eligibility.",
		InputSchema: objectSchema(map[string]any{
			"draft_id": strProp("Draft UUID."),
		}, "draft_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadControlPlaneDrafts,
		NeedsAPI:        true,
		Handler:         controlPlanePathCall("GET", "/controlplane/drafts/", "draft_id", ""),
	})

	r.Register(Tool{
		Name:        "approve_control_plane_draft",
		Description: "Approve the exact reviewed revision so its lead can send. Requires the append-only revision id and explicit warning acknowledgement.",
		InputSchema: objectSchema(map[string]any{
			"draft_id":             strProp("Draft UUID."),
			"expected_revision_id": strProp("Current revision UUID."),
			"acknowledge_warnings": boolProp("Acknowledge quality warnings."),
		}, "draft_id", "expected_revision_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermApproveCampaigns,
		RequiredAPIPerm: models.APIPermApproveControlPlaneDrafts,
		NeedsAPI:        true,
		AlwaysAsk:       true,
		Handler:         controlPlanePathCall("POST", "/controlplane/drafts/", "draft_id", "/approve"),
	})

	r.Register(Tool{
		Name:        "request_control_plane_revision",
		Description: "Reject a review draft or request a revision, with a reason that stays on the review trail.",
		InputSchema: objectSchema(map[string]any{
			"draft_id":             strProp("Draft UUID."),
			"expected_revision_id": strProp("Current revision UUID."),
			"reason":               strProp("Why the revision is needed."),
			"reject":               boolProp("True to reject; false to request a revision."),
		}, "draft_id", "expected_revision_id", "reason"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermReviewCampaigns,
		RequiredAPIPerm: models.APIPermWriteControlPlaneDrafts,
		NeedsAPI:        true,
		Handler:         controlPlaneDecisionCall,
	})

	r.Register(Tool{
		Name:        "set_control_plane_risk_override",
		Description: "Create a scoped, expiring risk override for a draft. Confirmed invalid addresses and suppressions can never be overridden.",
		InputSchema: objectSchema(map[string]any{
			"draft_id":         strProp("Draft UUID."),
			"reason":           strProp("Why this recipient is safe to contact."),
			"expires_in_hours": intProp("Hours until the override expires (default 24, max 720)."),
		}, "draft_id", "reason"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageCampaigns,
		RequiredAPIPerm: models.APIPermManageControlPlanePolicies,
		NeedsAPI:        true,
		Handler:         controlPlaneRiskOverrideCall,
	})

	r.Register(Tool{
		Name:        "get_control_plane_metrics",
		Description: "Read a reviewed campaign's delivery metrics over a window: sends, hard bounces, complaints, rates and sample size.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("Campaign UUID."),
			"window_days": intProp("Days to include (default 30)."),
		}, "campaign_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadControlPlaneDrafts,
		NeedsAPI:        true,
		Handler:         controlPlanePathCall("GET", "/controlplane/campaigns/", "campaign_id", "/metrics"),
	})
}

func controlPlaneCall(method, path string) Handler {
	return func(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
		var raw map[string]any
		if len(args) > 0 {
			_ = json.Unmarshal(args, &raw)
		}
		query := url.Values{}
		body := []byte(nil)
		if method == "GET" {
			for k, v := range raw {
				if v != nil && fmt.Sprint(v) != "" {
					query.Set(k, fmt.Sprint(v))
				}
			}
		} else {
			body, _ = json.Marshal(raw)
		}
		status, resp, err := inv.API.Do(ctx, method, path, query, body)
		if err != nil {
			return "", err
		}
		if status >= 300 {
			return "", fmt.Errorf("%s", strings.TrimSpace(string(resp)))
		}
		return string(resp), nil
	}
}

func controlPlanePathCall(method, prefix, idKey, suffix string) Handler {
	return func(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
		var raw map[string]any
		if err := json.Unmarshal(args, &raw); err != nil {
			return "", ErrInvalidArgs
		}
		id, _ := raw[idKey].(string)
		if strings.TrimSpace(id) == "" {
			return "", ErrInvalidArgs
		}
		delete(raw, idKey)
		query := url.Values{}
		body := []byte(nil)
		if method == "GET" {
			for k, v := range raw {
				if v != nil && fmt.Sprint(v) != "" {
					query.Set(k, fmt.Sprint(v))
				}
			}
		} else {
			body, _ = json.Marshal(raw)
		}
		status, resp, err := inv.API.Do(ctx, method, prefix+id+suffix, query, body)
		if err != nil {
			return "", err
		}
		if status >= 300 {
			return "", fmt.Errorf("%s", strings.TrimSpace(string(resp)))
		}
		return string(resp), nil
	}
}

func controlPlaneDecisionCall(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	var in struct {
		DraftID            string `json:"draft_id"`
		ExpectedRevisionID string `json:"expected_revision_id"`
		Reason             string `json:"reason"`
		Reject             bool   `json:"reject"`
	}
	if err := json.Unmarshal(args, &in); err != nil || in.DraftID == "" || in.ExpectedRevisionID == "" || strings.TrimSpace(in.Reason) == "" {
		return "", ErrInvalidArgs
	}
	path := "/controlplane/drafts/" + in.DraftID + "/request-revision"
	if in.Reject {
		path = "/controlplane/drafts/" + in.DraftID + "/reject"
	}
	body, _ := json.Marshal(map[string]any{"expected_revision_id": in.ExpectedRevisionID, "reason": in.Reason})
	status, resp, err := inv.API.Do(ctx, "POST", path, nil, body)
	if err != nil {
		return "", err
	}
	if status >= 300 {
		return "", fmt.Errorf("%s", strings.TrimSpace(string(resp)))
	}
	return string(resp), nil
}

func controlPlaneRiskOverrideCall(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	var in struct {
		DraftID string `json:"draft_id"`
		Reason  string `json:"reason"`
		Hours   int    `json:"expires_in_hours"`
	}
	if err := json.Unmarshal(args, &in); err != nil || in.DraftID == "" || strings.TrimSpace(in.Reason) == "" {
		return "", ErrInvalidArgs
	}
	body, _ := json.Marshal(map[string]any{"reason": in.Reason, "expires_in_hours": in.Hours})
	status, resp, err := inv.API.Do(ctx, "POST", "/controlplane/drafts/"+in.DraftID+"/risk-override", nil, body)
	if err != nil {
		return "", err
	}
	if status >= 300 {
		return "", fmt.Errorf("%s", strings.TrimSpace(string(resp)))
	}
	return string(resp), nil
}
