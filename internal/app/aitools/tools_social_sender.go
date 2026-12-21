package aitools

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

func registerSocialSenderTools(r *Registry) {
	for _, spec := range []struct {
		name, desc string
		preview    bool
	}{
		{"get_social_sender_capacity", "Show today's action limits, campaign shares and estimated queue on a Warmbly social account.", false},
		{"preview_social_sender_allocation", "Estimate today's social sends and the impact on other campaigns if this saved campaign starts. Requires an attached social account. Does not launch the campaign.", true},
	} {
		props := map[string]any{"account_id": strProp("Warmbly social account UUID from /social/accounts.")}
		required := []string{"account_id"}
		if spec.preview {
			props["campaign_id"] = strProp("Saved campaign UUID.")
			required = append(required, "campaign_id")
		}
		r.Register(Tool{
			Name: spec.name, Description: spec.desc, InputSchema: objectSchema(props, required...),
			NeedsAPI: true, Risk: generation.RiskRead,
			RequiredOrgPerm: models.PermManageEmails | models.PermViewCampaigns,
			RequiredAPIPerm: models.APIPermReadSocial | models.APIPermReadCampaigns,
			Handler: func(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
				in, err := decodeArgs[struct {
					AccountID  string `json:"account_id"`
					CampaignID string `json:"campaign_id"`
				}](args)
				if err != nil {
					return "", err
				}
				id, err := parseUUIDArg(in.AccountID)
				if err != nil {
					return "", err
				}
				q := url.Values{}
				if spec.preview {
					cid, err := parseUUIDArg(in.CampaignID)
					if err != nil {
						return "", err
					}
					q.Set("campaign_id", cid.String())
				}
				status, resp, err := inv.API.Do(ctx, http.MethodGet, "/social/accounts/"+id.String()+"/capacity", q, nil)
				if err != nil {
					return "", err
				}
				return apiResult(status, resp)
			},
		})
	}
}
