package aitools

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strconv"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

func priorityProp() map[string]any {
	return enumProp("Breaks equal shares. With automatic weighted allocation, high, normal and low use 20, 10 and 5.", "low", "normal", "high")
}
func allocationProp() map[string]any {
	return enumProp("Daily mailbox split after follow-ups. Smart gives equal shares. Weighted uses relative weights. Reserved protects a minimum when capacity allows.", "smart", "weighted", "reserved")
}
func weightProp() map[string]any {
	return intProp("Relative weight from 1 to 100. Use 0 for automatic priority weights.")
}
func reserveProp() map[string]any {
	return intProp("Minimum daily slots per sender when available, from 0 to 1000.")
}

func registerSenderTools(r *Registry) {
	registerSocialSenderTools(r)
	for _, spec := range []struct{ name, desc, required string }{
		{"get_sender_capacity", "Show today's mailbox capacity, warmup activity, competing campaigns and expected volume.", "account_id"},
		{"get_sender_queue", "Show the next estimated actions on a mailbox across campaigns, with due follow-ups first.", "account_id"},
		{"explain_campaign_delivery", "Explain today's sending forecast and blockers by mailbox, assuming this campaign is active.", "campaign_id"},
		{"preview_sender_allocation", "Compare a campaign's proposed shares and expected sends with current allocations, as if launched. Does not change the campaign.", "campaign_id"},
		{"set_sender_allocation", "Set a campaign's priority and allocation on the mailboxes it uses. Preview the impact first.", "campaign_id"},
	} {
		props := map[string]any{spec.required: strProp("UUID of the selected mailbox or campaign.")}
		write := spec.name == "set_sender_allocation"
		if write || spec.name == "preview_sender_allocation" {
			props["priority"] = priorityProp()
			props["allocation_mode"] = allocationProp()
			props["allocation_weight"] = weightProp()
			props["reserved_slots"] = reserveProp()
		}
		tool := Tool{Name: spec.name, Description: spec.desc, InputSchema: objectSchema(props, spec.required), NeedsAPI: true, Risk: generation.RiskRead, RequiredOrgPerm: models.PermViewCampaigns, RequiredAPIPerm: models.APIPermReadCampaigns}
		if write {
			tool.Risk = generation.RiskWrite
			tool.RequiredOrgPerm = models.PermManageCampaigns
			tool.RequiredAPIPerm = models.APIPermWriteCampaigns
		}
		tool.Handler = func(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
			in, err := decodeArgs[models.CapacityQuery](args)
			if err != nil {
				return "", err
			}
			id := in.CampaignID
			if spec.required == "account_id" {
				id = in.AccountID
			}
			parsed, err := parseUUIDArg(id)
			if err != nil {
				return "", err
			}
			if write {
				if in.AllocationPatch.Empty() {
					return "", ErrInvalidArgs
				}
				raw, err := json.Marshal(in.AllocationPatch)
				if err != nil {
					return "", err
				}
				status, resp, err := inv.API.Do(ctx, http.MethodPatch, "/campaigns/"+parsed.String(), nil, raw)
				if err != nil {
					return "", err
				}
				return apiResult(status, resp)
			}
			q := url.Values{}
			q.Set(spec.required, parsed.String())
			if in.Priority != nil {
				q.Set("priority", *in.Priority)
			}
			if in.AllocationMode != nil {
				q.Set("allocation_mode", *in.AllocationMode)
			}
			if in.AllocationWeight != nil {
				q.Set("allocation_weight", strconv.Itoa(*in.AllocationWeight))
			}
			if in.ReservedSlots != nil {
				q.Set("reserved_slots", strconv.Itoa(*in.ReservedSlots))
			}
			status, resp, err := inv.API.Do(ctx, http.MethodGet, "/campaigns/sender-capacity", q, nil)
			if err != nil {
				return "", err
			}
			return apiResult(status, resp)
		}
		r.Register(tool)
	}
}
