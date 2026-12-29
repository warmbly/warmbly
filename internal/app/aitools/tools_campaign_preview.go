package aitools

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

// registerCampaignPreviewTools adds preview_campaign_step, which renders through POST /campaign-template-preview as the caller.
func (d Deps) registerCampaignPreviewTools(r *Registry) {
	if d.Sequences == nil || d.Campaigns == nil {
		return
	}
	d.registerCampaignBatch(r)
	r.Register(Tool{
		Name: "preview_campaign_step",
		Description: "Render one campaign email step for a real contact exactly as it would be sent: subject, HTML and plain body " +
			"with merge variables filled in, then the sending mailbox's signature and the campaign's opt-out footer added in send order. " +
			"unresolved lists template tokens that did not render and errors lists template mistakes that block sending; " +
			"an empty value for a field the contact lacks renders as nothing, so read the body too. Sends nothing.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
			"step_id":     strProp("The step's UUID, from list_campaign_steps."),
			"contact_id":  strProp("The contact to render for."),
			"account_id":  strProp("The sending mailbox whose signature and name to use. Defaults to the campaign's first enabled sender from list_campaign_senders; with none the preview carries no signature."),
		}, "campaign_id", "step_id", "contact_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns | models.PermViewContacts,
		RequiredAPIPerm: models.APIPermReadCampaigns | models.APIPermReadContacts,
		NeedsAPI:        true,
		Handler:         d.previewCampaignStep,
	})
}

func (d Deps) previewCampaignStep(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
		StepID     string `json:"step_id"`
		ContactID  string `json:"contact_id"`
		AccountID  string `json:"account_id"`
	}](args)
	if err != nil {
		return "", err
	}
	campaignID, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	stepID, err := parseUUIDArg(in.StepID)
	if err != nil {
		return "", err
	}
	contactID, err := parseUUIDArg(in.ContactID)
	if err != nil {
		return "", err
	}
	if inv.API == nil {
		return "", ErrToolForbidden
	}
	steps, xerr := d.Sequences.Get(ctx, inv.OrgID.String(), in.CampaignID)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	idx := -1
	for i := range steps {
		if steps[i].ID == stepID {
			idx = i
			break
		}
	}
	if idx < 0 {
		return "", errors.New("no step with that id in this campaign; list_campaign_steps lists them")
	}
	step := steps[idx]
	if step.Kind != "" && step.Kind != "email" {
		return "", errors.New("that step is a " + step.Kind + " step and sends no email")
	}
	accountID, err := d.previewSender(ctx, inv, in.CampaignID, in.AccountID)
	if err != nil {
		return "", err
	}
	body := map[string]any{
		"campaign_id": campaignID,
		"step_id":     stepID,
		"contact_id":  contactID,
		"saved_copy":  true,
		"subject":     models.StepSubject(steps, idx),
		"body_html":   step.BodyHTML,
		"body_plain":  step.BodyPlain,
	}
	if accountID != uuid.Nil {
		body["account_id"] = accountID
	}
	raw, err := json.Marshal(body)
	if err != nil {
		return "", err
	}
	status, resp, err := inv.API.Do(ctx, http.MethodPost, "/campaign-template-preview", nil, raw)
	if err != nil {
		return "", err
	}
	return apiResult(status, resp)
}

// previewSender is the named mailbox, else the campaign's first enabled sender; uuid.Nil when it has none.
func (d Deps) previewSender(ctx context.Context, inv Invocation, campaignID, accountID string) (uuid.UUID, error) {
	if accountID != "" {
		return parseUUIDArg(accountID)
	}
	senders, xerr := d.Campaigns.ListCampaignSenders(ctx, inv.OrgID, campaignID)
	if xerr != nil {
		return uuid.Nil, fromErrx(xerr)
	}
	for _, s := range senders {
		if s.Enabled {
			return s.EmailAccountID, nil
		}
	}
	return uuid.Nil, nil
}
