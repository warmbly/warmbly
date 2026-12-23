package aitools

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/app/skills"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/utils/validate"
)

// mergeVarsHelp is how campaign copy names contact and sender data, for every tool that writes copy.
const mergeVarsHelp = skills.CampaignCopyGuidance +
	" Other fields include {{.LastName}}, {{.Email}}, {{.Phone}} and {{.Sender.Name}}. Custom keys are case-sensitive. " +
	"Built-in fields also accept first_name, firstName and firstname spellings, but not other casings such as {{.FIRSTNAME}}. " +
	"Optional alternatives include {{contact.firstName}} and weighted {{spin:[3]Hi|[1]Hey}}. See read_doc guides/expressions for more helpers."

// campaignNameProp and campaignDescriptionProp carry the bounds validate.CampaignName enforces.
func campaignNameProp(desc string) map[string]any {
	return strLenProp(fmt.Sprintf("%s %d to %d bytes; a non-ASCII character counts as more than one.", desc, validate.CampaignNameMin, validate.CampaignNameMax),
		validate.CampaignNameMin, validate.CampaignNameMax)
}

func campaignDescriptionProp(desc string) map[string]any {
	return strLenProp(fmt.Sprintf("%s At most %d bytes.", desc, validate.CampaignDescriptionMax), 0, validate.CampaignDescriptionMax)
}

func (d Deps) registerCampaignTools(r *Registry) {
	d.registerCampaignLaunchTools(r)
	registerSenderTools(r)
	r.Register(Tool{
		Name:        "list_campaigns",
		Description: "List the organization's campaigns, newest first, optionally filtered by status.",
		InputSchema: objectSchema(map[string]any{
			"status": enumProp("Optional status filter.", "draft", "active", "paused", "completed"),
			"query":  strProp("Optional name search."),
			"limit":  intProp("Max campaigns (1-50, default 20)."),
		}),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadCampaigns,
		Handler:         d.listCampaigns,
	})

	r.Register(Tool{
		Name:        "get_campaign_stats",
		Description: "Get send/open/click/reply stats for one campaign, including positive replies, interested leads and replies by classification, plus the same numbers and rates per sequence step. Give from and to together to read only the emails sent on those days (with every open, click, reply and bounce they earned, whenever it came); leave both out for the campaign's whole history.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
			"from":        strProp("Optional first day of the period, YYYY-MM-DD (UTC). Requires to."),
			"to":          strProp("Optional last day of the period, YYYY-MM-DD (UTC), included. Requires from."),
		}, "campaign_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewAnalytics,
		RequiredAPIPerm: models.APIPermReadAnalytics,
		Handler:         d.getCampaignStats,
	})

	r.Register(Tool{
		Name:        "list_campaign_leads",
		Description: "List one campaign's leads with their derived status and per-status totals. Statuses: pending (queued, nothing sent), active (mid-sequence), completed (every step sent, no reply — these are the leads that went cold and need a follow-up), replied, bounced, paused (flow held, by an out-of-office auto-reply or by hand), undeliverable (address verification refused it, so the campaign never sends to it), skipped (the campaign skips the lead's email provider), unsubscribed. Use THIS to find cold leads or follow-up candidates; the inbox only shows received mail.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID (from list_campaigns)."),
			"status":      enumProp("Optional lead-status filter.", "pending", "active", "completed", "replied", "bounced", "paused", "undeliverable", "skipped", "unsubscribed"),
			"limit":       intProp("Max leads (1-50, default 20)."),
		}, "campaign_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewContacts,
		RequiredAPIPerm: models.APIPermReadContacts,
		Handler:         d.listCampaignLeads,
	})

	r.Register(Tool{
		Name:        "remove_campaign_lead",
		Description: "Remove one contact from one campaign: no further steps are sent to them there. The contact itself is kept, and a segment linked to the campaign does not enrol them afterwards, including a member not enrolled yet. To pause instead, use set_lead_hold.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
			"contact_id":  strProp("The contact's UUID."),
		}, "campaign_id", "contact_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageContacts,
		RequiredAPIPerm: models.APIPermWriteContacts,
		Handler:         d.removeCampaignLead,
	})

	r.Register(Tool{
		Name:        "set_campaign_status",
		Description: "Start (activate) or stop (pause) a campaign. Starting resumes sending to remaining leads. Stopping pauses all sending. Check workspace permissions before starting.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
			"action":      enumProp("start to activate/resume, stop to pause.", "start", "stop"),
		}, "campaign_id", "action"),
		Risk:            generation.RiskWrite,
		AlwaysAsk:       true,
		RequiredOrgPerm: models.PermSendCampaigns,
		RequiredAPIPerm: models.APIPermSendCampaigns,
		Handler:         d.setCampaignStatus,
	})

	r.Register(Tool{
		Name:        "set_lead_hold",
		Description: "Hold or resume ONE contact's flow inside ONE campaign. Use this, not an unsubscribe and not the suppression list, when someone should simply not be emailed for a while: a hold leaves the contact subscribed and a lead of the campaign, and the sequence picks up where it stopped. Warmbly already holds a lead by itself when the recipient answers with an out-of-office auto-reply, so a lead whose status is 'paused' for that reason needs nothing. Requires user approval.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
			"contact_id":  strProp("The contact's UUID. Must already be a lead of the campaign."),
			"action":      enumProp("pause to hold the lead, resume to lift the hold now.", "pause", "resume"),
			"until":       strProp("For pause: RFC 3339 timestamp the hold lifts at, in the future and within a year. Omit for a hold only a resume lifts."),
			"reason":      strProp("For pause: a short note shown next to the hold."),
		}, "campaign_id", "contact_id", "action"),
		Risk:            generation.RiskWrite,
		AlwaysAsk:       true,
		RequiredOrgPerm: models.PermManageCampaigns,
		RequiredAPIPerm: models.APIPermWriteCampaigns,
		Handler:         d.setLeadHold,
	})

	r.Register(Tool{
		Name:        "create_campaign_draft",
		Description: "Create a new DRAFT campaign with optional starter email steps. It stays in draft. Use update_campaign for scheduling, then validate_campaign before an authorized launch. Returns a link to open it. " + mergeVarsHelp,
		InputSchema: objectSchema(map[string]any{
			"name":              campaignNameProp("Campaign name (required)."),
			"max_per_company":   companyLimitProp(),
			"priority":          priorityProp(),
			"allocation_mode":   allocationProp(),
			"allocation_weight": weightProp(),
			"reserved_slots":    reserveProp(),
			"exclude_contacted": excludeContactedProp(),
			"esp_match_mode":    espMatchModeProp(),
			"esp_rules":         espRulesProp(),
			"timezone_mode":     recipientClockProp(),
			"timezone":          strProp("Campaign IANA timezone, also the fallback when the lead's timezone is unknown."),
			"description":       campaignDescriptionProp("Optional description."),
			"steps": arrProp("Optional email steps to seed the sequence.", objectSchema(map[string]any{
				"subject":      strProp("Email subject; may contain merge variables. Threaded follow-ups keep the conversation subject."),
				"body":         strProp("Email body text; may contain merge variables."),
				"wait_days":    intProp("Days to wait before this step (0 for the first)."),
				"thread_reply": boolProp("Reply in the existing conversation, ignoring the variant subject. A new subject defaults to a new thread."),
				"variants": arrProp("A/B alternatives for this email. Original has relative weight 100 unless overridden with one control row.", objectSchema(map[string]any{
					"name":       strProp("Unique name within this step."),
					"weight":     map[string]any{"type": "integer", "minimum": 1, "maximum": 100, "description": "Relative weight among active arms."},
					"subject":    strProp("Replacement subject. Omit to keep the original."),
					"body_plain": strProp("Replacement plain text. Omit to keep the original."),
					"body_html":  strProp("Optional matching HTML. Defaults to HTML generated from body_plain."),
					"is_control": boolProp("Set the original email's share. Its existing copy is used."),
					"is_active":  boolProp("Participate in the split. Defaults to true."),
				}, "name", "weight")),
			}, "subject", "body")),
		}, "name"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageCampaigns,
		RequiredAPIPerm: models.APIPermWriteCampaigns,
		Handler:         d.createCampaignDraft,
	})

	r.Register(Tool{
		Name: "get_campaign",
		Description: "Get one campaign's full configuration (settings, schedule, tracking, ramp). effective_timezone is the zone the schedule is read in " +
			"and sending_schedule the weekly windows it sends on, by weekday.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
		}, "campaign_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadCampaigns,
		Handler:         d.getCampaign,
	})

	r.Register(Tool{
		Name: "update_campaign",
		Description: "Update a campaign's settings. Only provided fields change. Editing a draft is safe; changing an active campaign takes effect on the next sends. " +
			"The schedule is timezone plus either days with start_time and end_time (one window a day) or schedule_windows (per-day windows).",
		InputSchema: objectSchema(mergeProps(map[string]any{
			"campaign_id":        strProp("The campaign's UUID."),
			"name":               campaignNameProp("New name."),
			"description":        campaignDescriptionProp("New description."),
			"daily_limit":        intProp("Per-day send cap for the campaign."),
			"stop_on_reply":      boolProp("Stop sequencing a lead once they reply."),
			"stop_on_meeting":    boolProp("Stop sequencing a lead once they book a meeting."),
			"open_tracking":      boolProp("Track opens."),
			"link_tracking":      boolProp("Track link clicks."),
			"utm_tracking":       boolProp("Tag every link with UTM parameters automatically."),
			"utm_source":         strProp("utm_source override (empty means the default, warmbly)."),
			"utm_medium":         strProp("utm_medium override (empty means the default, email)."),
			"utm_campaign":       strProp("utm_campaign override (empty means the campaign name as a slug)."),
			"text_only":          boolProp("Send plain text only."),
			"unsubscribe_header": boolProp("Send the List-Unsubscribe header (one-click unsubscribe)."),
			"unsubscribe_mode":   strProp("In-body opt-out: inherit (workspace default), text (reply-to-opt-out line), link (unsubscribe link), off."),
			"ramp_enabled":       boolProp("Gradually ramp daily volume."),
			"ramp_start":         intProp("Ramp starting volume."),
			"ramp_increment":     intProp("Ramp daily increment."),
			"ramp_ceiling":       intProp("Ramp ceiling."),
			"warmup_graduation":  boolProp("Start mailboxes leaving warmup at 5 a day and raise them as campaign recipients reply. Off sends up to each mailbox's daily limit, or the ramp when it is on."),
			"entry_delay_minutes": intProp(
				"Minutes to wait before a contact's FIRST email, counted from when they entered the campaign. 0 sends it as soon as the schedule allows; max 129600 (90 days)."),
			"max_per_company":   companyLimitProp(),
			"priority":          priorityProp(),
			"allocation_mode":   allocationProp(),
			"allocation_weight": weightProp(),
			"reserved_slots":    reserveProp(),
			"exclude_contacted": excludeContactedProp(),
			"esp_match_mode":    espMatchModeProp(),
			"esp_rules":         espRulesProp(),
			"stop_on_company_reply": boolProp(
				"Also stop a lead when someone else at its company (same email domain, never a free mail provider like gmail.com) writes a new email to the mailbox that emailed it. Off by default."),
		}, scheduleProps()), "campaign_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageCampaigns,
		RequiredAPIPerm: models.APIPermWriteCampaigns,
		Handler:         d.updateCampaign,
	})

	r.Register(Tool{
		Name:        "delete_campaign",
		Description: "Delete a campaign. Destructive and not reversible; requires user approval.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
		}, "campaign_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageCampaigns,
		RequiredAPIPerm: models.APIPermWriteCampaigns,
		Handler:         d.deleteCampaign,
	})

	r.Register(Tool{
		Name:        "list_campaign_senders",
		Description: "List the mailboxes assigned to send a campaign, with their weight and enabled state.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
		}, "campaign_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadCampaigns,
		Handler:         d.listCampaignSenders,
	})

	r.Register(Tool{
		Name:        "set_campaign_senders",
		Description: "Replace the set of sender mailboxes for a campaign (each with an optional weight and enabled flag).",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
			"senders": arrProp("The full sender set to apply.", objectSchema(map[string]any{
				"email_account_id": strProp("Mailbox UUID."),
				"weight":           intProp("Relative send weight."),
				"enabled":          boolProp("Whether this sender is active."),
			}, "email_account_id")),
		}, "campaign_id", "senders"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageCampaigns,
		RequiredAPIPerm: models.APIPermWriteCampaigns,
		Handler:         d.setCampaignSenders,
	})

	r.Register(Tool{
		Name:        "verify_campaign_tracking_domain",
		Description: "Verify a campaign's custom tracking-domain CNAME.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
		}, "campaign_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageCampaigns,
		RequiredAPIPerm: models.APIPermWriteCampaigns,
		Handler:         d.verifyCampaignTrackingDomain,
	})

	r.Register(Tool{
		Name:        "get_campaign_logs",
		Description: "Read a campaign's recent send/event log entries.",
		InputSchema: objectSchema(map[string]any{
			"campaign_id": strProp("The campaign's UUID."),
			"limit":       intProp("Max log rows (1-100, default 50)."),
		}, "campaign_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadCampaigns,
		Handler:         d.getCampaignLogs,
	})
}

func (d Deps) getCampaign(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
	}](args)
	if err != nil {
		return "", err
	}
	if _, err := parseUUIDArg(in.CampaignID); err != nil {
		return "", err
	}
	// Get scopes by org (the handler passes the org id as the first arg).
	camp, xerr := d.Campaigns.Get(ctx, inv.OrgID.String(), in.CampaignID)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	return withFields(camp, map[string]any{
		"sending_schedule": scheduleSummary(camp),
		"days_help":        "days is a bitmask with bit 0 Monday to bit 6 Sunday. sending_schedule follows effective_timezone unless timezone_mode is recipient, when each known lead uses their own local clock.",
	})
}

func (d Deps) removeCampaignLead(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
		ContactID  string `json:"contact_id"`
	}](args)
	if err != nil {
		return "", err
	}
	cid, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	contactID, err := parseUUIDArg(in.ContactID)
	if err != nil {
		return "", err
	}
	if _, xerr := d.Contacts.BulkUpdate(ctx, inv.UserID.String(), inv.OrgID, &models.BulkEditContactsData{
		ContactSelection: models.ContactSelection{Contacts: []string{contactID.String()}},
		RemoveCampaigns:  []string{cid.String()},
		// A linked-segment member not enrolled yet stays out too.
		HoldOutListed: true,
	}); xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionRemove, models.AuditEntityCampaign, &cid, map[string]string{"contact_id": contactID.String()})
	return jsonResult(map[string]any{"ok": true, "campaign_id": cid.String(), "contact_id": contactID.String()})
}

func (d Deps) updateCampaign(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID         string  `json:"campaign_id"`
		Name               *string `json:"name"`
		Description        *string `json:"description"`
		DailyLimit         *int    `json:"daily_limit"`
		StopOnReply        *bool   `json:"stop_on_reply"`
		StopOnMeeting      *bool   `json:"stop_on_meeting"`
		StopOnCompanyReply *bool   `json:"stop_on_company_reply"`
		models.AllocationPatch
		MaxPerCompany     *int             `json:"max_per_company"`
		ExcludeContacted  *bool            `json:"exclude_contacted"`
		ESPMatchMode      *string          `json:"esp_match_mode"`
		ESPRules          *models.ESPRules `json:"esp_rules"`
		OpenTracking      *bool            `json:"open_tracking"`
		LinkTracking      *bool            `json:"link_tracking"`
		UTMTracking       *bool            `json:"utm_tracking"`
		UTMSource         *string          `json:"utm_source"`
		UTMMedium         *string          `json:"utm_medium"`
		UTMCampaign       *string          `json:"utm_campaign"`
		TextOnly          *bool            `json:"text_only"`
		UnsubscribeHeader *bool            `json:"unsubscribe_header"`
		UnsubscribeMode   *string          `json:"unsubscribe_mode"`
		RampEnabled       *bool            `json:"ramp_enabled"`
		RampStart         *int             `json:"ramp_start"`
		RampIncrement     *int             `json:"ramp_increment"`
		RampCeiling       *int             `json:"ramp_ceiling"`
		WarmupGraduation  *bool            `json:"warmup_graduation"`
		EntryDelayMinutes *int             `json:"entry_delay_minutes"`
		scheduleArgs
	}](args)
	if err != nil {
		return "", err
	}
	cid, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	upd := &models.UpdateCampaign{
		Name:               in.Name,
		Description:        in.Description,
		DailyLimit:         in.DailyLimit,
		StopOnReply:        in.StopOnReply,
		StopOnMeeting:      in.StopOnMeeting,
		StopOnCompanyReply: in.StopOnCompanyReply,
		AllocationPatch:    in.AllocationPatch,
		MaxPerCompany:      in.MaxPerCompany,
		ExcludeContacted:   in.ExcludeContacted,
		ESPMatchMode:       in.ESPMatchMode,
		ESPRules:           in.ESPRules,
		OpenTracking:       in.OpenTracking,
		LinkTracking:       in.LinkTracking,
		UTMTracking:        in.UTMTracking,
		UTMSource:          in.UTMSource,
		UTMMedium:          in.UTMMedium,
		UTMCampaign:        in.UTMCampaign,
		TextOnly:           in.TextOnly,
		UnsubscribeHeader:  in.UnsubscribeHeader,
		UnsubscribeMode:    in.UnsubscribeMode,
		RampEnabled:        in.RampEnabled,
		RampStart:          in.RampStart,
		RampIncrement:      in.RampIncrement,
		RampCeiling:        in.RampCeiling,
		WarmupGraduation:   in.WarmupGraduation,
		EntryDelayMinutes:  in.EntryDelayMinutes,
	}
	if err := in.scheduleArgs.apply(ctx, d, inv.OrgID.String(), in.CampaignID, upd); err != nil {
		return "", err
	}
	camp, xerr := d.Campaigns.Update(ctx, inv.OrgID.String(), in.CampaignID, upd)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityCampaign, &cid, nil)
	if camp == nil {
		return jsonResult(camp)
	}
	return withFields(camp, map[string]any{"sending_schedule": scheduleSummary(camp)})
}

func (d Deps) deleteCampaign(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
	}](args)
	if err != nil {
		return "", err
	}
	cid, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	if _, xerr := d.Campaigns.Delete(ctx, inv.OrgID, in.CampaignID); xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionDelete, models.AuditEntityCampaign, &cid, nil)
	return jsonResult(map[string]any{"ok": true, "campaign_id": in.CampaignID})
}

func (d Deps) listCampaignSenders(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
	}](args)
	if err != nil {
		return "", err
	}
	if _, err := parseUUIDArg(in.CampaignID); err != nil {
		return "", err
	}
	senders, xerr := d.Campaigns.ListCampaignSenders(ctx, inv.OrgID, in.CampaignID)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	return jsonResult(map[string]any{"senders": senders, "count": len(senders)})
}

func (d Deps) setCampaignSenders(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
		Senders    []struct {
			EmailAccountID string `json:"email_account_id"`
			Weight         *int   `json:"weight"`
			Enabled        *bool  `json:"enabled"`
		} `json:"senders"`
	}](args)
	if err != nil {
		return "", err
	}
	cid, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	inputs := make([]models.CampaignSenderInput, 0, len(in.Senders))
	for _, s := range in.Senders {
		aid, perr := parseUUIDArg(s.EmailAccountID)
		if perr != nil {
			return "", perr
		}
		inputs = append(inputs, models.CampaignSenderInput{EmailAccountID: aid, Weight: s.Weight, Enabled: s.Enabled})
	}
	senders, xerr := d.Campaigns.ReplaceCampaignSenders(ctx, inv.OrgID, in.CampaignID, inputs)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityCampaign, &cid, nil)
	return jsonResult(map[string]any{"senders": senders, "count": len(senders)})
}

func (d Deps) verifyCampaignTrackingDomain(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
	}](args)
	if err != nil {
		return "", err
	}
	cid, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	status, xerr := d.Campaigns.VerifyCampaignTrackingDomain(ctx, inv.OrgID, in.CampaignID)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityCampaign, &cid, nil)
	return jsonResult(status)
}

func (d Deps) getCampaignLogs(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
		Limit      int    `json:"limit"`
	}](args)
	if err != nil {
		return "", err
	}
	if _, err := parseUUIDArg(in.CampaignID); err != nil {
		return "", err
	}
	limit := in.Limit
	if limit <= 0 || limit > 100 {
		limit = 50
	}
	res, xerr := d.Campaigns.GetLogs(ctx, inv.OrgID.String(), in.CampaignID, limit, nil)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	return jsonResult(res)
}

func (d Deps) listCampaigns(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		Status string `json:"status"`
		Query  string `json:"query"`
		Limit  int    `json:"limit"`
	}](args)
	if err != nil {
		return "", err
	}
	limit := in.Limit
	if limit <= 0 || limit > 50 {
		limit = 20
	}
	res, xerr := d.Campaigns.Search(ctx, inv.OrgID.String(), in.Query, "", "", in.Status, fmt.Sprintf("%d", limit), nil)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	out := make([]map[string]string, 0, len(res.Data))
	for _, c := range res.Data {
		out = append(out, map[string]string{"id": c.ID.String(), "name": c.Name, "status": c.Status})
	}
	return jsonResult(map[string]any{"campaigns": out, "count": len(out)})
}

func (d Deps) getCampaignStats(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
		From       string `json:"from"`
		To         string `json:"to"`
	}](args)
	if err != nil {
		return "", err
	}
	cid, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	period, err := parseDayRangeArgs(in.From, in.To)
	if err != nil {
		return "", err
	}
	a, xerr := d.Analytics.GetCampaignAnalytics(ctx, inv.OrgID, cid, period)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	s := a.Summary
	// Per-step rates are what answer "which touch is working"; the counts
	// alone cannot be compared across steps that reached different numbers.
	steps := make([]map[string]any, 0, len(a.Sequences))
	for _, st := range a.Sequences {
		steps = append(steps, map[string]any{
			"step_id":             st.SequenceID.String(),
			"name":                st.Name,
			"position":            st.Position,
			"emails_sent":         st.EmailsSent,
			"opens":               st.Opens,
			"machine_opens":       st.MachineOpens,
			"clicks":              st.Clicks,
			"machine_clicks":      st.MachineClicks,
			"replies":             st.Replies,
			"positive_replies":    st.PositiveReplies,
			"bounces":             st.Bounces,
			"open_rate":           st.OpenRate,
			"click_rate":          st.ClickRate,
			"reply_rate":          st.ReplyRate,
			"positive_reply_rate": st.PositiveReplyRate,
			"bounce_rate":         st.BounceRate,
		})
	}
	return jsonResult(map[string]any{
		"campaign_id":         a.CampaignID.String(),
		"name":                a.Name,
		"status":              a.Status,
		"from":                a.DateRange.From.Format("2006-01-02"),
		"to":                  a.DateRange.To.Format("2006-01-02"),
		"total_contacts":      s.TotalContacts,
		"emails_sent":         s.EmailsSent,
		"unique_opens":        s.UniqueOpens,
		"machine_opens":       s.MachineOpens,
		"unique_clicks":       s.UniqueClicks,
		"machine_clicks":      s.MachineClicks,
		"replies":             s.Replies,
		"positive_replies":    s.PositiveReplies,
		"interested_leads":    s.InterestedLeads,
		"reply_breakdown":     s.ReplyBreakdown,
		"bounces":             s.Bounces,
		"open_rate":           s.OpenRate,
		"click_rate":          s.ClickRate,
		"reply_rate":          s.ReplyRate,
		"positive_reply_rate": s.PositiveReplyRate,
		"bounce_rate":         s.BounceRate,
		"steps":               steps,
	})
}

// parseDayRangeArgs reads an optional from/to pair of whole days; both empty
// is nil (all time).
func parseDayRangeArgs(from, to string) (*models.DateRange, error) {
	period, err := models.ParseDayRange(from, to)
	if err != nil {
		return nil, fmt.Errorf("%w: %s", ErrInvalidArgs, err.Error())
	}
	return period, nil
}

func (d Deps) createCampaignDraft(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		Name        string `json:"name"`
		Description string `json:"description"`
		models.AllocationPatch
		MaxPerCompany    *int             `json:"max_per_company"`
		ExcludeContacted *bool            `json:"exclude_contacted"`
		ESPMatchMode     *string          `json:"esp_match_mode"`
		ESPRules         *models.ESPRules `json:"esp_rules"`
		TimezoneMode     *string          `json:"timezone_mode"`
		Timezone         *string          `json:"timezone"`
		Steps            []struct {
			Subject     string                                  `json:"subject"`
			Body        string                                  `json:"body"`
			WaitDays    *int                                    `json:"wait_days"`
			ThreadReply *bool                                   `json:"thread_reply"`
			Variants    []models.CreateCampaignABVariantRequest `json:"variants"`
		} `json:"steps"`
	}](args)
	if err != nil {
		return "", err
	}
	if in.Name == "" {
		return "", ErrInvalidArgs
	}

	seqs := make([]models.CreateSequenceInput, 0, len(in.Steps))
	for i, st := range in.Steps {
		seqs = append(seqs, models.CreateSequenceInput{
			Name:        fmt.Sprintf("Step %d", i+1),
			Subject:     st.Subject,
			BodyPlain:   st.Body,
			WaitAfter:   st.WaitDays,
			ThreadReply: st.ThreadReply,
			Variants:    st.Variants,
		})
	}

	orgID := inv.OrgID
	camp, xerr := d.Campaigns.Create(ctx, inv.UserID.String(), &orgID, &models.CreateCampaign{
		Name:             in.Name,
		Description:      in.Description,
		Sequences:        seqs,
		AllocationPatch:  in.AllocationPatch,
		MaxPerCompany:    in.MaxPerCompany,
		ExcludeContacted: in.ExcludeContacted,
		ESPMatchMode:     in.ESPMatchMode,
		ESPRules:         in.ESPRules,
		TimezoneMode:     in.TimezoneMode,
		Timezone:         in.Timezone,
	})
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionCreate, models.AuditEntityCampaign, &camp.ID, map[string]string{"name": camp.Name})
	return jsonResult(map[string]any{
		"ok":          true,
		"campaign_id": camp.ID.String(),
		"status":      camp.Status,
		"open_url":    d.link("/app/campaigns/" + camp.ID.String()),
	})
}

func (d Deps) listCampaignLeads(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
		Status     string `json:"status"`
		Limit      int    `json:"limit"`
	}](args)
	if err != nil {
		return "", err
	}
	if _, err := parseUUIDArg(in.CampaignID); err != nil {
		return "", err
	}
	if in.Status != "" && !models.ValidLeadStatus(in.Status) {
		return "", ErrInvalidArgs
	}
	limit := in.Limit
	if limit <= 0 || limit > 50 {
		limit = 20
	}

	counts, xerr := d.Contacts.CampaignLeadCounts(ctx, inv.OrgID.String(), in.CampaignID)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	res, xerr := d.Contacts.Search(ctx, inv.OrgID.String(), "", "", fmt.Sprintf("%d", limit), models.SearchContacts{
		CampaignIDs: []string{in.CampaignID},
		LeadStatus:  in.Status,
	})
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	leads := make([]map[string]any, 0, len(res.Data))
	for _, c := range res.Data {
		row := map[string]any{
			"contact_id": c.ID.String(),
			"name":       fullName(c.FirstName, c.LastName),
			"email":      c.Email,
			"company":    c.Company,
		}
		if lp := c.CampaignLead; lp != nil {
			row["status"] = lp.Status
			row["steps_sent"] = lp.Sent
			row["opened"] = lp.Opened
			row["replied"] = lp.Replied
			row["current_step"] = lp.CurrentStep
			if lp.Sender != "" {
				// The mailbox this lead's whole sequence sends from.
				row["sender"] = lp.Sender
			}
			if lp.LastActivityAt != nil {
				row["last_activity_at"] = lp.LastActivityAt
			}
			if lp.Hold != nil {
				// Why this lead is not being emailed, so the model does not
				// "fix" a hold by unsubscribing or re-adding the contact.
				row["hold"] = map[string]any{
					"source": lp.Hold.Source, "until": lp.Hold.Until, "reason": lp.Hold.Reason,
				}
			}
		}
		leads = append(leads, row)
	}
	return jsonResult(map[string]any{
		"counts": map[string]int{
			"total":        counts.Total,
			"pending":      counts.Queued,
			"active":       counts.Processing,
			"completed":    counts.Completed,
			"replied":      counts.Replied,
			"bounced":      counts.Bounced,
			"paused":       counts.Paused,
			"unsubscribed": counts.Unsubscribed,
			"skipped":      counts.Skipped,
		},
		"leads": leads,
		"count": len(leads),
	})
}

func (d Deps) setCampaignStatus(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
		Action     string `json:"action"`
	}](args)
	if err != nil {
		return "", err
	}
	return d.changeCampaignStatus(ctx, inv, in.CampaignID, in.Action)
}

func (d Deps) changeCampaignStatus(ctx context.Context, inv Invocation, campaignID, action string) (string, error) {
	cid, err := parseUUIDArg(campaignID)
	if err != nil {
		return "", err
	}
	switch action {
	case "start":
		if xerr := d.Campaigns.StartCampaign(ctx, inv.OrgID, campaignID, models.StartCampaignOptions{}); xerr != nil {
			return "", fromErrx(xerr)
		}
		d.logAudit(ctx, inv, models.AuditActionStart, models.AuditEntityCampaign, &cid, nil)
		return jsonResult(map[string]any{"ok": true, "campaign_id": campaignID, "status": "active"})
	case "stop":
		if xerr := d.Campaigns.StopCampaign(ctx, inv.OrgID, campaignID); xerr != nil {
			return "", fromErrx(xerr)
		}
		d.logAudit(ctx, inv, models.AuditActionStop, models.AuditEntityCampaign, &cid, nil)
		return jsonResult(map[string]any{"ok": true, "campaign_id": campaignID, "status": "paused"})
	default:
		return "", ErrInvalidArgs
	}
}

func (d Deps) setLeadHold(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		CampaignID string `json:"campaign_id"`
		ContactID  string `json:"contact_id"`
		Action     string `json:"action"`
		Until      string `json:"until"`
		Reason     string `json:"reason"`
	}](args)
	if err != nil {
		return "", err
	}
	cid, err := parseUUIDArg(in.CampaignID)
	if err != nil {
		return "", err
	}
	ctID, err := parseUUIDArg(in.ContactID)
	if err != nil {
		return "", err
	}
	meta := map[string]string{"campaign_id": in.CampaignID}
	switch in.Action {
	case "pause":
		var until *time.Time
		if raw := strings.TrimSpace(in.Until); raw != "" {
			at, perr := time.Parse(time.RFC3339, raw)
			if perr != nil {
				return "", ErrInvalidArgs
			}
			until = &at
		}
		hold, xerr := d.Campaigns.PauseLead(ctx, inv.OrgID, cid, ctID, until, in.Reason)
		if xerr != nil {
			return "", fromErrx(xerr)
		}
		d.logAudit(ctx, inv, models.AuditActionPause, models.AuditEntityCampaignLead, &ctID, meta)
		return jsonResult(map[string]any{
			"ok": true, "campaign_id": in.CampaignID, "contact_id": in.ContactID, "hold": hold,
		})
	case "resume":
		if xerr := d.Campaigns.ResumeLead(ctx, inv.OrgID, cid, ctID); xerr != nil {
			return "", fromErrx(xerr)
		}
		d.logAudit(ctx, inv, models.AuditActionResume, models.AuditEntityCampaignLead, &ctID, meta)
		return jsonResult(map[string]any{
			"ok": true, "campaign_id": in.CampaignID, "contact_id": in.ContactID, "hold": nil,
		})
	default:
		return "", ErrInvalidArgs
	}
}

// link builds an absolute dashboard URL when AppBaseURL is set, else a relative
// path the client can resolve.
func (d Deps) link(path string) string {
	if d.AppBaseURL == "" {
		return path
	}
	return d.AppBaseURL + path
}
