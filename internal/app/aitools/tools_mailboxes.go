package aitools

import (
	"context"
	"encoding/json"
	"strings"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

// Mailbox (email-account) management tools. Reads run as the user over their
// mailboxes; writes require PermManageEmails. Connecting a mailbox (OAuth /
// SMTP+IMAP onboarding) is deliberately NOT exposed: it is an interactive
// credential flow with no API-permission gate, so it stays a human action.
func (d Deps) registerMailboxTools(r *Registry) {
	if d.Emails == nil {
		return
	}

	r.Register(Tool{
		Name: "get_mailbox",
		Description: "Get one sender mailbox's full configuration (status, sending limits, warmup settings, signature). " +
			"signature_appended says whether its signature is added under every campaign and inbox email it sends.",
		InputSchema: objectSchema(map[string]any{
			"email_account_id": strProp("The mailbox UUID (from list_mailboxes)."),
		}, "email_account_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadEmails,
		Handler:         d.getMailbox,
	})

	r.Register(Tool{
		Name:            "update_mailbox",
		Description:     "Update a mailbox's settings: display name, reply-to, signature, cold-send cap (campaign_limit), minimum gap between sends, status, warmup parameters, and whether another service warms it. Only provided fields change.",
		InputSchema:     objectSchema(mergeProps(mailboxSettingProps(), map[string]any{"email_account_id": strProp("The mailbox UUID.")}), "email_account_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageEmails,
		RequiredAPIPerm: models.APIPermWriteEmails,
		DirectWrite:     d.graphKitMailbox,
		Handler:         d.updateMailbox,
	})

	r.Register(Tool{
		Name:        "set_mailbox_warmup",
		Description: "Start, pause, resume, or stop warmup on a mailbox. start/resume preserve ramp progress; stop disables warmup.",
		InputSchema: objectSchema(map[string]any{
			"email_account_id": strProp("The mailbox UUID."),
			"action":           enumProp("Warmup lifecycle action.", "start", "pause", "resume", "stop"),
		}, "email_account_id", "action"),
		Risk:            generation.RiskWrite,
		AlwaysAsk:       true,
		RequiredOrgPerm: models.PermManageEmails,
		RequiredAPIPerm: models.APIPermWriteEmails,
		DirectWrite:     d.graphKitMailbox,
		Handler:         d.setMailboxWarmup,
	})

	r.Register(Tool{
		Name:        "set_mailbox_send_hold",
		Description: "Hold a mailbox out of campaign sending, or release the hold. Warmup keeps running either way; use this, not status, to stop cold sending while a mailbox recovers.",
		InputSchema: objectSchema(map[string]any{
			"email_account_id": strProp("The mailbox UUID."),
			"hold":             boolProp("true holds the mailbox out of campaigns, false puts it back."),
		}, "email_account_id", "hold"),
		Risk:            generation.RiskWrite,
		AlwaysAsk:       true,
		RequiredOrgPerm: models.PermManageEmails,
		RequiredAPIPerm: models.APIPermWriteEmails,
		Handler:         d.setMailboxSendHold,
	})

	r.Register(Tool{
		Name:        "set_mailbox_tracking_domain",
		Description: "Set (and verify) a mailbox's custom tracking domain via its CNAME.",
		InputSchema: objectSchema(map[string]any{
			"email_account_id": strProp("The mailbox UUID."),
			"domain":           strProp("The custom tracking domain to use."),
		}, "email_account_id", "domain"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageEmails,
		RequiredAPIPerm: models.APIPermWriteEmails,
		Handler:         d.setMailboxTrackingDomain,
	})

	r.Register(Tool{
		Name:        "get_warmup_ban_status",
		Description: "Read a mailbox's warmup pool standing (healthy, watched, throttled, quarantined, or blocked) and any ban reason.",
		InputSchema: objectSchema(map[string]any{
			"email_account_id": strProp("The mailbox UUID."),
		}, "email_account_id"),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermViewCampaigns,
		RequiredAPIPerm: models.APIPermReadEmails,
		Handler:         d.getWarmupBanStatus,
	})

	r.Register(Tool{
		Name:        "submit_warmup_appeal",
		Description: "Appeal a mailbox's warmup pool ban with a reason.",
		InputSchema: objectSchema(map[string]any{
			"email_account_id": strProp("The mailbox UUID."),
			"reason":           strProp("Why the ban should be lifted."),
		}, "email_account_id", "reason"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageEmails,
		RequiredAPIPerm: models.APIPermWriteEmails,
		Handler:         d.submitWarmupAppeal,
	})

	r.Register(Tool{
		Name:        "disconnect_mailbox",
		Description: "Remove a mailbox from Warmbly and stop all sending from it. Only on explicit request. Verify the address first and ask in chat if the selection is unclear. This leaves its provider subscription intact.",
		InputSchema: objectSchema(map[string]any{
			"email_account_id": strProp("The mailbox UUID."),
		}, "email_account_id"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageEmails,
		RequiredAPIPerm: models.APIPermWriteEmails,
		DirectWrite:     d.graphKitMailbox,
		Handler:         d.disconnectMailbox,
	})
}

func (d Deps) getMailbox(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		EmailAccountID string `json:"email_account_id"`
	}](args)
	if err != nil {
		return "", err
	}
	if _, err := parseUUIDArg(in.EmailAccountID); err != nil {
		return "", err
	}
	mb, xerr := d.Emails.Get(ctx, inv.OrgID.String(), in.EmailAccountID)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	appended := mb.SignatureSync && (strings.TrimSpace(mb.SignatureHTML) != "" || strings.TrimSpace(mb.SignaturePlain) != "")
	return withFields(mb, map[string]any{"signature_appended": appended})
}

func mailboxSettingProps() map[string]any {
	return map[string]any{
		"name":            strProp("Display name."),
		"reply_to":        strProp("Reply-to address."),
		"signature_html":  strProp("Signature added under HTML email, as HTML such as <p>Best,<br>Ana</p>. An empty string removes it."),
		"signature_plain": strProp("Signature added under plain-text email, as plain text with \\n line breaks. An empty string removes it."),
		"signature_sync": boolProp("Append the signature to every campaign and inbox email this mailbox sends. " +
			"Set both signature_html and signature_plain when turning it on, since a campaign sends both parts."),
		"status":                enumProp("Mailbox status. inactive switches the mailbox off entirely: no sending, warmup or sync. To stop only cold sending, use set_mailbox_send_hold.", "active", "inactive"),
		"campaign_limit":        intProp("Cold-email safety ceiling across all campaigns, 0 to 5000, default 50. Separate from the configurable daily sending-plan target (new mailboxes: 28-32/day, about 30). The lower limit wins."),
		"min_wait_time":         intProp("Minimum seconds between sends."),
		"warmup":                boolProp("Enable or disable warmup."),
		"warmup_volume_mode":    enumProp("auto lets Warmbly run the recommended ramp and give live campaigns the send slots they need; manual follows warmup_base, warmup_increase and warmup_max exactly. Setting any of those three switches to manual.", "auto", "manual"),
		"warmup_base":           intProp("Warmup starting emails/day. Switches the mailbox to manual."),
		"warmup_max":            intProp("Warmup ceiling emails/day. Switches the mailbox to manual."),
		"warmup_increase":       intProp("Warmup daily ramp increment. Switches the mailbox to manual."),
		"warmup_reply_rate":     intProp("Warmup reply rate percent."),
		"warmup_days":           intProp("Warmup active days bitmask."),
		"warmup_placement":      enumProp("Where warmup mail is filed in the mailbox itself.", "folder", "inbox", "archive"),
		"warmup_folder":         strProp("Folder (Gmail label) for warmup mail when warmup_placement is folder. Empty string means the instance default, Warmbly."),
		"warmup_retention_days": intProp("Days warmup mail stays in the mailbox before Warmbly deletes it, wherever warmup_placement keeps it: 3 to 3650, or 0 to follow the instance setting."),
		"external_warmup":       boolProp("true marks the mailbox as warmed by another service, so the Advisor stops flagging it for cold sending with Warmbly warmup off. Changes nothing else."),
	}
}

type mailboxSettings struct {
	Name            *string `json:"name"`
	ReplyTo         *string `json:"reply_to"`
	SignatureHTML   *string `json:"signature_html"`
	SignaturePlain  *string `json:"signature_plain"`
	SignatureSync   *bool   `json:"signature_sync"`
	Status          *string `json:"status"`
	CampaignLimit   *int    `json:"campaign_limit"`
	MinWaitTime     *int    `json:"min_wait_time"`
	Warmup          *bool   `json:"warmup"`
	WarmupMode      *string `json:"warmup_volume_mode"`
	WarmupBase      *int    `json:"warmup_base"`
	WarmupMax       *int    `json:"warmup_max"`
	WarmupIncrease  *int    `json:"warmup_increase"`
	WarmupReplyRate *int    `json:"warmup_reply_rate"`
	WarmupDays      *int    `json:"warmup_days"`
	WarmupPlacement *string `json:"warmup_placement"`
	WarmupFolder    *string `json:"warmup_folder"`
	WarmupRetention *int    `json:"warmup_retention_days"`
	ExternalWarmup  *bool   `json:"external_warmup"`
}

func (d Deps) updateMailbox(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		EmailAccountID string `json:"email_account_id"`
		mailboxSettings
	}](args)
	if err != nil {
		return "", err
	}
	aid, err := parseUUIDArg(in.EmailAccountID)
	if err != nil {
		return "", err
	}
	upd := &models.UpdateEmail{
		Name:                in.Name,
		ReplyTo:             in.ReplyTo,
		SignatureHTML:       in.SignatureHTML,
		SignaturePlain:      in.SignaturePlain,
		SignatureSync:       in.SignatureSync,
		Status:              in.Status,
		CampaignLimit:       in.CampaignLimit,
		MinWaitTime:         in.MinWaitTime,
		Warmup:              in.Warmup,
		WarmupBase:          in.WarmupBase,
		WarmupMax:           in.WarmupMax,
		WarmupIncrease:      in.WarmupIncrease,
		WarmupReplyRate:     in.WarmupReplyRate,
		WarmupDays:          in.WarmupDays,
		WarmupPlacement:     in.WarmupPlacement,
		WarmupFolder:        in.WarmupFolder,
		WarmupRetentionDays: in.WarmupRetention,
		ExternalWarmup:      in.ExternalWarmup,
	}
	if in.WarmupMode != nil {
		mode := models.WarmupVolumeMode(*in.WarmupMode)
		if !mode.Valid() {
			return "", fromErrx(errx.ErrEmailWarmupVolumeMode)
		}
		upd.WarmupVolumeMode = &mode
	}
	mb, xerr := d.Emails.Update(ctx, inv.OrgID.String(), inv.UserID.String(), in.EmailAccountID, upd)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	if in.Status != nil && *in.Status == "active" {
		d.seedWarmup(ctx, aid)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityEmailAccount, &aid, nil)
	return jsonResult(mb)
}

func (d Deps) setMailboxWarmup(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		EmailAccountID string `json:"email_account_id"`
		Action         string `json:"action"`
	}](args)
	if err != nil {
		return "", err
	}
	aid, err := parseUUIDArg(in.EmailAccountID)
	if err != nil {
		return "", err
	}
	var action models.AuditAction
	switch in.Action {
	case "start":
		action = models.AuditActionStart
	case "pause":
		action = models.AuditActionPause
	case "resume":
		action = models.AuditActionResume
	case "stop":
		action = models.AuditActionStop
	default:
		return "", ErrInvalidArgs
	}
	mb, xerr := d.Emails.SetWarmupLifecycle(ctx, inv.OrgID.String(), in.EmailAccountID, in.Action)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	if in.Action == "start" || in.Action == "resume" {
		d.seedWarmup(ctx, aid)
	}
	d.logAudit(ctx, inv, action, models.AuditEntityEmailAccount, &aid, map[string]string{"warmup": in.Action})
	return jsonResult(mb)
}

// seedWarmup starts a mailbox's warmup chain now; the reconciler is the backstop.
func (d Deps) seedWarmup(ctx context.Context, accountID uuid.UUID) {
	if d.WarmupScheduler != nil {
		_ = d.WarmupScheduler(ctx, accountID)
	}
}

func (d Deps) setMailboxSendHold(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		EmailAccountID string `json:"email_account_id"`
		Hold           *bool  `json:"hold"`
	}](args)
	if err != nil {
		return "", err
	}
	aid, err := parseUUIDArg(in.EmailAccountID)
	if err != nil {
		return "", err
	}
	if in.Hold == nil {
		return "", ErrInvalidArgs
	}
	state, xerr := d.Emails.SetSendHold(ctx, inv.OrgID.String(), in.EmailAccountID, *in.Hold)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	action := "released"
	if *in.Hold {
		action = "held"
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityEmailAccount, &aid, map[string]string{"send_hold": action})
	return jsonResult(state)
}

func (d Deps) setMailboxTrackingDomain(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		EmailAccountID string `json:"email_account_id"`
		Domain         string `json:"domain"`
	}](args)
	if err != nil {
		return "", err
	}
	aid, err := parseUUIDArg(in.EmailAccountID)
	if err != nil {
		return "", err
	}
	if in.Domain == "" {
		return "", ErrInvalidArgs
	}
	status, xerr := d.Emails.UpdateTrackingDomain(ctx, inv.OrgID.String(), in.EmailAccountID, in.Domain)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityEmailAccount, &aid, nil)
	return jsonResult(status)
}

func (d Deps) getWarmupBanStatus(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if d.Warmup == nil {
		return "", ErrToolNotFound
	}
	in, err := decodeArgs[struct {
		EmailAccountID string `json:"email_account_id"`
	}](args)
	if err != nil {
		return "", err
	}
	aid, err := parseUUIDArg(in.EmailAccountID)
	if err != nil {
		return "", err
	}
	status, xerr := d.Warmup.GetBanStatus(ctx, inv.OrgID, aid)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	return jsonResult(status)
}

func (d Deps) submitWarmupAppeal(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	if d.Warmup == nil {
		return "", ErrToolNotFound
	}
	in, err := decodeArgs[struct {
		EmailAccountID string `json:"email_account_id"`
		Reason         string `json:"reason"`
	}](args)
	if err != nil {
		return "", err
	}
	aid, err := parseUUIDArg(in.EmailAccountID)
	if err != nil {
		return "", err
	}
	if in.Reason == "" {
		return "", ErrInvalidArgs
	}
	appealID, xerr := d.Warmup.SubmitAppeal(ctx, inv.OrgID, inv.UserID, aid, in.Reason)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionUpdate, models.AuditEntityEmailAccount, &aid, nil)
	return jsonResult(map[string]any{"ok": true, "appeal_id": appealID.String()})
}

func (d Deps) disconnectMailbox(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		EmailAccountID string `json:"email_account_id"`
	}](args)
	if err != nil {
		return "", err
	}
	aid, err := parseUUIDArg(in.EmailAccountID)
	if err != nil {
		return "", err
	}
	if d.MailboxLock != nil && *d.MailboxLock != nil {
		if xerr := (*d.MailboxLock)(ctx, inv.OrgID, aid); xerr != nil {
			return "", fromErrx(xerr)
		}
	}
	if xerr := d.Emails.Delete(ctx, inv.OrgID.String(), in.EmailAccountID); xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionDisconnect, models.AuditEntityEmailAccount, &aid, nil)
	return jsonResult(map[string]any{"ok": true, "email_account_id": in.EmailAccountID})
}
