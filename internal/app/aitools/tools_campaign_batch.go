package aitools

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

func (d Deps) registerCampaignBatch(r *Registry) {
	ids := arrProp("One to 100 contact UUIDs, in order.", strProp("Contact UUID."))
	ids["minItems"], ids["maxItems"] = 1, 100
	r.Register(Tool{
		Name:        "preview_campaign_batch",
		Description: "Render a saved email step for contacts, including per-lead edits, deterministic step variants, spintax, missing fields, AI block status, signature and opt-out. Does not send, assign legacy campaign variants or generate AI copy. Repeat with next_offset as offset and the original contact_ids until absent.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id":  strProp("Campaign UUID."),
			"step_id":      strProp("Saved email step UUID."),
			"contact_ids":  ids,
			"account_id":   strProp("Specific sender mailbox UUID. Defaults to the first enabled sender."),
			"include_html": boolProp("Also include rendered HTML. Off by default."),
			"offset":       intProp("Start at this contact index. Defaults to zero."),
		}, "campaign_id", "step_id", "contact_ids"),
		Risk: generation.RiskRead, RequiredOrgPerm: models.PermViewCampaigns | models.PermViewContacts,
		RequiredAPIPerm: models.APIPermReadCampaigns | models.APIPermReadContacts,
		NeedsAPI:        true, Handler: d.previewBatch,
	})
}

func (d Deps) previewBatch(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID  uuid.UUID   `json:"campaign_id"`
		StepID      uuid.UUID   `json:"step_id"`
		Contacts    []uuid.UUID `json:"contact_ids"`
		AccountID   string      `json:"account_id"`
		IncludeHTML bool        `json:"include_html"`
		Offset      int         `json:"offset"`
	}](args)
	if err != nil {
		return "", err
	}
	if inv.API == nil {
		return "", ErrToolForbidden
	}
	if in.CampaignID == uuid.Nil || in.StepID == uuid.Nil || len(in.Contacts) == 0 || len(in.Contacts) > 100 || in.Offset < 0 || in.Offset >= len(in.Contacts) {
		return "", errors.New("supply a campaign_id, step_id, 1 to 100 contact_ids and a valid offset")
	}
	sender, err := d.previewSender(ctx, inv, in.CampaignID.String(), in.AccountID)
	if err != nil {
		return "", err
	}
	body := map[string]any{"campaign_id": in.CampaignID, "step_id": in.StepID, "saved_copy": true}
	if sender != uuid.Nil {
		body["account_id"] = sender
	}

	var rows []json.RawMessage
	size := 0
	for i := in.Offset; i < min(len(in.Contacts), in.Offset+20); i++ {
		id := in.Contacts[i]
		body["contact_id"] = id
		raw, err := json.Marshal(body)
		if err != nil {
			return "", err
		}
		status, resp, err := inv.API.Do(ctx, http.MethodPost, "/campaign-template-preview", nil, raw)
		if err != nil {
			return "", err
		}
		var row map[string]any
		switch {
		case status == http.StatusNotFound:
			row = map[string]any{"error": "Campaign, contact or sender not found."}
		case status != http.StatusOK:
			return apiResult(status, resp)
		case json.Unmarshal(resp, &row) != nil || row == nil:
			return "", errors.New("invalid preview response")
		case row["saved_copy"] != true && row["errors"] == nil:
			return "", errors.New("saved copy preview is unavailable on this server")
		}
		row["contact_id"] = id
		if !in.IncludeHTML {
			delete(row, "body_html")
		}
		encoded, err := json.Marshal(redact(row))
		if err != nil {
			return "", err
		}
		if size+len(encoded) > apiResultBudget-512 {
			if len(rows) > 0 {
				break
			}
			encoded, err = json.Marshal(map[string]any{"contact_id": id, "error": fmt.Sprintf("Preview exceeds the response limit. Use POST /campaign-template-preview with saved_copy=true for contact %s.", id)})
			if err != nil {
				return "", err
			}
		}
		rows = append(rows, encoded)
		size += len(encoded) + 1
	}
	out := map[string]any{"results": rows, "total": len(in.Contacts)}
	if next := in.Offset + len(rows); next < len(in.Contacts) {
		out["next_offset"] = next
	}
	return jsonResult(out)
}
