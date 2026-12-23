package aitools

import (
	"context"
	"encoding/json"
	"strconv"
	"strings"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/pkg/mailhost"
)

func companyLimitProp() map[string]any {
	prop := intProp("Limit distinct people contacted per company across this workspace's campaigns. 1 contacts one person, 0 disables the limit. Use a consistent custom_fields.linkedin_company_id or company_domain, otherwise work email domain or company name.")
	prop["minimum"], prop["maximum"] = 0, 10000
	return prop
}

func excludeContactedProp() map[string]any {
	return boolProp("Skip contacts already reached or reserved by other campaigns in this workspace, including social outreach. Defaults to false.")
}

func espMatchModeProp() map[string]any {
	return enumProp("Match the sending mailbox to the recipient's provider: off uses any mailbox, prefer uses a same-provider one when free, strict waits for one. Defaults to off.", "off", "prefer", "strict")
}

func espRulesProp() map[string]any {
	providers := append([]string{}, models.ESPFamilies...)
	for _, h := range mailhost.Hosts() {
		if h != mailhost.Other {
			providers = append(providers, string(h))
		}
	}
	mailboxes := arrProp("Single mailboxes the action applies to, beside senders.", strProp("Mailbox UUID from this workspace."))
	limit := intProp("Most emails a day this campaign sends to the provider. 0 is no limit.")
	limit["minimum"], limit["maximum"] = 0, config.LimitMax
	return map[string]any{
		"type": "object",
		"description": "Rules per recipient email provider, replacing the whole set; {} removes them all. Keys are google (every Google inbox), microsoft, other, or one provider: " + strings.Join(providers[len(models.ESPFamilies):], ", ") +
			". A provider's own rule beats its family's. Leads with no rule follow esp_match_mode. Rules choose the mailbox for a lead's first email; skip and daily_limit cover every step.",
		"additionalProperties": map[string]any{
			"type": "object",
			"properties": map[string]any{
				"action": enumProp("default follows esp_match_mode, any uses every mailbox, prefer uses the selected senders first, only waits for a selected sender, never keeps the selected senders away, skip leaves these leads out.",
					string(models.ESPRuleDefault), string(models.ESPRuleAny), string(models.ESPRulePrefer), string(models.ESPRuleOnly), string(models.ESPRuleNever), string(models.ESPRuleSkip)),
				"senders":     arrProp("Sending providers for prefer, only and never. These three need senders or mailboxes.", enumProp("Sending provider.", providers...)),
				"mailboxes":   mailboxes,
				"daily_limit": limit,
			},
			"required":             []string{"action"},
			"additionalProperties": false,
		},
	}
}

func recipientClockProp() map[string]any {
	return enumProp("Run the schedule in the campaign timezone or each recipient's local timezone. Set custom_fields.timezone to an IANA zone for exact local time. Missing zones use location inference, then the campaign timezone.", string(models.TimezoneModeCampaign), string(models.TimezoneModeRecipient))
}

func (d Deps) registerCampaignLaunchTools(r *Registry) {
	contacts := arrProp("Contact IDs from this workspace, up to 500. Duplicates count once.", strProp("Contact UUID."))
	contacts["minItems"], contacts["maxItems"] = 1, addContactsMax
	r.Register(Tool{
		Name:        "enroll_campaign_leads",
		Description: "Add contacts to one campaign. An active or continuous campaign can start sending to them immediately. Returns total membership among the requested contacts, including existing members, and any skipped IDs. Check skipped_contact_ids before launching.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id":                    strProp("The campaign's UUID."),
			"contact_ids":                    contacts,
			"skip_active_in_other_campaigns": boolProp("Skip contacts already active in another campaign. Defaults to true."),
		}, "campaign_id", "contact_ids"),
		Risk:            generation.RiskWrite,
		AlwaysAsk:       true,
		RequiredOrgPerm: models.PermManageContacts | models.PermManageCampaigns | models.PermSendCampaigns,
		RequiredAPIPerm: models.APIPermWriteContacts | models.APIPermWriteCampaigns | models.APIPermSendCampaigns,
		Handler:         d.enrollCampaignLeads,
	})
	input := objectSchema(map[string]any{"campaign_id": strProp("The campaign's UUID.")}, "campaign_id")
	r.Register(Tool{
		Name:            "plan_campaign",
		Description:     "Project today's email capacity as if this campaign were active. Shows the schedule, recipient timezones, competing campaigns, sender limits and lead supply. Does not launch.",
		InputSchema:     input,
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadCampaigns,
		Handler:         d.planCampaign,
	})
	r.Register(Tool{
		Name:            "validate_campaign",
		Description:     "Run the launch checks without changing the campaign. If ready is false, fix the first blocker and check again. A successful check does not grant launch permission.",
		InputSchema:     input,
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadCampaigns,
		Handler:         d.validateCampaign,
	})
	r.Register(Tool{
		Name:            "launch_campaign",
		Description:     "Start or resume this campaign. Runs the launch checks again and can send real emails or social actions. Use plan_campaign and validate_campaign first.",
		InputSchema:     input,
		Risk:            generation.RiskWrite,
		AlwaysAsk:       true,
		RequiredOrgPerm: models.PermSendCampaigns,
		RequiredAPIPerm: models.APIPermSendCampaigns,
		Handler:         d.launchCampaign,
	})
}

func (d Deps) enrollCampaignLeads(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string   `json:"campaign_id"`
		ContactIDs []string `json:"contact_ids"`
		SkipActive *bool    `json:"skip_active_in_other_campaigns"`
	}](args)
	if err != nil || len(in.ContactIDs) == 0 || len(in.ContactIDs) > addContactsMax {
		return "", ErrInvalidArgs
	}
	cid, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	ids := make([]string, 0, len(in.ContactIDs))
	pending := make(map[string]bool, len(in.ContactIDs))
	for _, raw := range in.ContactIDs {
		contactID, err := parseUUIDArg(raw)
		if err != nil {
			return "", err
		}
		id := contactID.String()
		if !pending[id] {
			ids = append(ids, id)
			pending[id] = true
		}
	}
	if _, xerr := d.Campaigns.Get(ctx, inv.OrgID.String(), cid.String()); xerr != nil {
		return "", fromErrx(xerr)
	}
	updated, xerr := d.Contacts.BulkUpdate(ctx, inv.UserID.String(), inv.OrgID, &models.BulkEditContactsData{
		ContactSelection:           models.ContactSelection{Contacts: ids},
		AddCampaigns:               []string{cid.String()},
		SkipActiveInOtherCampaigns: in.SkipActive == nil || *in.SkipActive,
	})
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	// BulkUpdate returns every matched contact, even those skipped by the active-campaign filter.
	for _, contact := range updated {
		for _, campaign := range contact.Campaigns {
			if campaign.ID == cid.String() {
				delete(pending, contact.ID.String())
				break
			}
		}
	}
	skipped := make([]string, 0, len(pending))
	for _, id := range ids {
		if pending[id] {
			skipped = append(skipped, id)
		}
	}
	enrolled := len(ids) - len(skipped)
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityCampaign, &cid, map[string]string{
		"enrolled": strconv.Itoa(enrolled), "skipped": strconv.Itoa(len(skipped)),
	})
	return jsonResult(map[string]any{"campaign_id": cid, "requested": len(ids), "enrolled": enrolled, "skipped_contact_ids": skipped})
}

func campaignLaunchID(args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
	}](args)
	if err != nil {
		return "", err
	}
	id, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	return id.String(), nil
}

func (d Deps) planCampaign(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	id, err := campaignLaunchID(args)
	if err != nil {
		return "", err
	}
	c, xerr := d.Campaigns.Get(ctx, inv.OrgID.String(), id)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	plan, xerr := d.Campaigns.LaunchPlan(ctx, inv.OrgID, id)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	zones, xerr := d.Campaigns.LeadTimezones(ctx, inv.OrgID, id)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	out := map[string]any{
		"campaign_id": id, "status": c.Status, "as_if_active": true,
		"priority": c.Priority, "allocation_mode": c.AllocationMode, "allocation_weight": c.AllocationWeight, "reserved_slots": c.ReservedSlots,
		"projected_today": plan.Projected, "sent_today": plan.SentToday, "expected_remaining": plan.ExpectedRemaining,
		"day": plan.Day, "computed_at": plan.ComputedAt, "bottleneck": plan.Bottleneck, "limits": plan.Limits,
		"window": plan.Window, "leads": plan.Leads, "organization": plan.Organization, "mailbox_count": len(plan.Mailboxes),
		"sending_schedule": scheduleSummary(c), "timezone_mode": c.TimezoneMode, "effective_timezone": c.ClockTimezone(),
		"max_per_company": c.MaxPerCompany, "exclude_contacted": c.ExcludeContacted, "esp_match_mode": c.ESPMatchMode, "esp_rules": c.ESPRules, "lead_timezones": zones,
	}
	if len(zones.Zones) > 100 {
		out["omitted_zones"] = len(zones.Zones) - 100
		zones.Zones = zones.Zones[:100]
	}
	if c.MaxPerCompany > 0 || c.ExcludeContacted {
		out["projection_note"] = "This is an upper bound. Each reservation rechecks contacts and company limits against other sends."
	}
	return jsonResult(out)
}

func (d Deps) validateCampaign(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	id, err := campaignLaunchID(args)
	if err != nil {
		return "", err
	}
	if xerr := d.Campaigns.ValidateLaunch(ctx, inv.OrgID, id); xerr != nil {
		if xerr.Code != errx.BadRequest && xerr.Code != errx.Forbidden {
			return "", fromErrx(xerr)
		}
		return jsonResult(map[string]any{"campaign_id": id, "ready": false, "code": xerr.ResponseCode(), "message": xerr.Message})
	}
	return jsonResult(map[string]any{"campaign_id": id, "ready": true})
}

func (d Deps) launchCampaign(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	id, err := campaignLaunchID(args)
	if err != nil {
		return "", err
	}
	return d.changeCampaignStatus(ctx, inv, id, "start")
}
