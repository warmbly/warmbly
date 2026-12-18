package aitools

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/app/mailboximport"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/pkg/mailvendor"
)

func (d Deps) registerGraphKitTools(r *Registry) {
	register := func(name, description string, schema map[string]any, risk generation.RiskClass, handler Handler) {
		r.Register(Tool{
			Name: name, Description: description, InputSchema: schema, Risk: risk, Handler: handler,
			RequiredOrgPerm: models.PermManageEmails, RequiredAPIPerm: models.APIPermWriteEmails, NeedsAPI: true,
			DirectWrite: func(context.Context, Invocation, json.RawMessage) bool { return true },
		})
	}
	register("prepare_graphkit_mailbox_link",
		"Start linking the current Warmbly workspace to an authorized GraphKit workspace. Use workspace.id from GraphKit workspace_context. Pass the returned session_id and organization_id to GraphKit link_warmbly_mailboxes as sessionId and warmblyOrganizationId, then complete here.",
		objectSchema(map[string]any{"workspace_id": strProp("The GraphKit workspace UUID.")}, "workspace_id"),
		generation.RiskWrite, graphKitLinkStep("prepare"))
	register("complete_graphkit_mailbox_link",
		"Finish the link after GraphKit confirms the same pair. Existing addresses are imported separately. New non-admin mailboxes are added automatically by default. Safe to repeat.",
		objectSchema(map[string]any{"session_id": strProp("The mls_ session from prepare_graphkit_mailbox_link.")}, "session_id"),
		generation.RiskWrite, graphKitLinkStep("complete"))
	register("list_graphkit_mailboxes",
		"Check the GraphKit link and list active mailboxes. available_non_admin and available_admin count all pages. Follow next_offset. Use source IDs for import, import_id for progress and email_account_id with via_connection=true for batch changes.",
		objectSchema(map[string]any{
			"offset": intProp("Start at next_offset from the previous page. Defaults to zero."),
			"limit":  intProp("Page size from 1 to 100. Defaults to 50."),
		}), generation.RiskRead, listGraphKitMailboxes)
	register("import_graphkit_mailboxes",
		"Import active, unconnected GraphKit mailboxes with warmup off. Choose all_non_admin or up to 500 mailbox_ids. Include admins only on request. Ask in chat if the requested count would require admins. Follow the returned id with get_graphkit_import.",
		objectSchema(map[string]any{
			"all_non_admin": boolProp("Include every eligible non-admin mailbox, up to 500."),
			"mailbox_ids":   arrProp("Specific IDs from list_graphkit_mailboxes.", strProp("A GraphKit mailbox ID.")),
		}), generation.RiskWrite, importGraphKitMailboxes)
	register("set_graphkit_auto_add",
		"Turn automatic import of new GraphKit mailboxes on or off for the linked workspace. Admin and manually disconnected mailboxes are skipped.",
		objectSchema(map[string]any{
			"vendor_id": strProp("The vendor_id from list_graphkit_mailboxes."),
			"enabled":   boolProp("Whether to add new non-admin mailboxes automatically."),
		}, "vendor_id", "enabled"), generation.RiskWrite, setGraphKitAutoAdd)
	if d.Emails != nil {
		register("manage_graphkit_mailboxes",
			"Apply one change to 1 to 100 mailboxes imported through GraphKit. Verify addresses first. Only start or resume warmup or disconnect on explicit request. Disconnect removes the mailbox from Warmbly and keeps its subscription. Check each result.",
			objectSchema(map[string]any{
				"email_account_ids": arrProp("Warmbly email_account_id values, one per selected address.", strProp("A Warmbly mailbox UUID.")),
				"action":            enumProp("Use update with settings. Other actions take no settings.", "update", "start_warmup", "pause_warmup", "resume_warmup", "stop_warmup", "disconnect"),
				"settings":          objectSchema(mailboxSettingProps()),
			}, "email_account_ids", "action"), generation.RiskWrite, d.manageGraphKitMailboxes)
	}
	r.Register(Tool{
		Name:            "get_graphkit_import",
		Description:     "Check progress for a GraphKit import. Authorizing mailboxes connect automatically. Only needs_signin requires a sign-in. Use GET /emails/imports/{id}/rows for details.",
		InputSchema:     objectSchema(map[string]any{"import_id": strProp("The import UUID returned by import_graphkit_mailboxes or list_graphkit_mailboxes.")}, "import_id"),
		RequiredOrgPerm: models.PermManageEmails, RequiredAPIPerm: models.APIPermReadEmails, NeedsAPI: true,
		Risk: generation.RiskRead, Handler: getGraphKitImport,
	})
}

func setGraphKitAutoAdd(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		ID      uuid.UUID `json:"vendor_id"`
		Enabled *bool     `json:"enabled"`
	}](args)
	if err != nil || in.ID == uuid.Nil || in.Enabled == nil {
		return "", ErrInvalidArgs
	}
	body, err := json.Marshal(map[string]bool{"enabled": *in.Enabled})
	if err != nil {
		return "", err
	}
	status, resp, err := inv.API.Do(ctx, http.MethodPut, "/emails/vendors/"+in.ID.String()+"/auto-add", nil, body)
	if err != nil {
		return "", err
	}
	return apiResult(status, resp)
}

func (d Deps) manageGraphKitMailboxes(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		IDs      []uuid.UUID      `json:"email_account_ids"`
		Action   string           `json:"action"`
		Settings *mailboxSettings `json:"settings"`
	}](args)
	if err != nil || len(in.IDs) == 0 || len(in.IDs) > 100 || (in.Settings != nil) != (in.Action == "update") {
		return "", ErrInvalidArgs
	}
	body := map[string]any{"email_ids": in.IDs}
	var op string
	switch in.Action {
	case "disconnect":
		op = "delete"
	case "start_warmup", "pause_warmup", "resume_warmup", "stop_warmup":
		op = "warmup"
		body["action"] = strings.TrimSuffix(in.Action, "_warmup")
	case "update":
		if *in.Settings == (mailboxSettings{}) {
			return "", ErrInvalidArgs
		}
		op, body["changes"] = "update", in.Settings
	default:
		return "", ErrInvalidArgs
	}
	// Check every ID against the organization and vendor before changing any mailbox.
	mailboxes, xerr := d.Emails.Search(ctx, inv.OrgID.String(), "", "", "", strconv.Itoa(len(in.IDs)), in.IDs)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	if len(mailboxes.Data) != len(in.IDs) {
		return "", errors.New("choose each existing Warmbly mailbox once using its email_account_id")
	}
	for _, box := range mailboxes.Data {
		if box.Vendor != mailvendor.VendorGraphKit || box.VendorConnectionID == nil {
			return "", errors.New("choose only mailboxes imported through GraphKit for this batch")
		}
	}
	payload, err := json.Marshal(body)
	if err != nil {
		return "", err
	}
	status, resp, err := inv.API.Do(ctx, http.MethodPost, "/emails/bulk/"+op, nil, payload)
	if err != nil {
		return "", err
	}
	return apiResult(status, resp)
}

// Only a mailbox imported from GraphKit qualifies for direct changes in Remie.
func (d Deps) graphKitMailbox(ctx context.Context, inv Invocation, args json.RawMessage) bool {
	in, err := decodeArgs[struct {
		ID string `json:"email_account_id"`
	}](args)
	if err != nil {
		return false
	}
	id, err := parseUUIDArg(in.ID)
	if err != nil {
		return false
	}
	mb, xerr := d.Emails.Get(ctx, inv.OrgID.String(), id.String())
	return xerr == nil && mb != nil && mb.Vendor == mailvendor.VendorGraphKit && mb.VendorConnectionID != nil
}

func graphKitLinkStep(step string) Handler {
	return func(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
		status, resp, err := inv.API.Do(ctx, http.MethodPost, "/emails/vendors/graphkit/link/"+step, nil, args)
		if err != nil {
			return "", err
		}
		return apiResult(status, resp)
	}
}

type graphKitSources struct {
	Linked            bool                   `json:"linked"`
	ID                uuid.UUID              `json:"vendor_id,omitzero"`
	Label             string                 `json:"label,omitempty"`
	AutoAdd           bool                   `json:"auto_add"`
	AvailableNonAdmin int                    `json:"available_non_admin"`
	AvailableAdmin    int                    `json:"available_admin"`
	Data              []models.VendorMailbox `json:"data"`
	NextOffset        int                    `json:"next_offset,omitempty"`
}

// Decode before trimming the page for the model. The import selection spans the whole list.
func graphKitList[T any](ctx context.Context, inv Invocation, suffix string) ([]T, error) {
	status, resp, err := inv.API.Do(ctx, http.MethodGet, "/emails/vendors"+suffix, nil, nil)
	if err != nil {
		return nil, err
	}
	if status >= 400 {
		var failure struct {
			Code string `json:"code"`
		}
		if status == http.StatusBadRequest && json.Unmarshal(resp, &failure) == nil && failure.Code == mailboximport.ErrIDVendorUnauthorized {
			return nil, errGraphKitLinkRequired
		}
		_, err = apiResult(status, resp)
		return nil, err
	}
	var list struct {
		Data []T `json:"data"`
	}
	if err = json.Unmarshal(resp, &list); err != nil {
		return nil, err
	}
	return list.Data, nil
}

var errGraphKitLinkRequired = errors.New("link the GraphKit workspace first with prepare_graphkit_mailbox_link")

func graphKitMailboxes(ctx context.Context, inv Invocation) (graphKitSources, error) {
	out := graphKitSources{Data: []models.VendorMailbox{}}
	vendors, err := graphKitList[models.VendorConnection](ctx, inv, "")
	if err != nil {
		return out, err
	}
	for _, vendor := range vendors {
		if vendor.Vendor != mailvendor.VendorGraphKit || vendor.Status != "active" {
			continue
		}
		boxes, err := graphKitList[models.VendorMailbox](ctx, inv, "/"+vendor.ID.String()+"/mailboxes")
		if errors.Is(err, errGraphKitLinkRequired) {
			return out, nil
		}
		if err != nil {
			return out, err
		}
		out.ID, out.Linked, out.Label, out.AutoAdd = vendor.ID, true, vendor.Label, vendor.AutoAdd
		for _, box := range boxes {
			if box.Status != "active" {
				continue
			}
			out.Data = append(out.Data, box)
			if box.Connected || box.ImportID != nil {
				continue
			}
			if box.Admin {
				out.AvailableAdmin++
			} else {
				out.AvailableNonAdmin++
			}
		}
		break
	}
	return out, nil
}

func listGraphKitMailboxes(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		Offset int `json:"offset"`
		Limit  int `json:"limit"`
	}](args)
	if err != nil || in.Offset < 0 || in.Limit < 0 || in.Limit > 100 {
		return "", ErrInvalidArgs
	}
	if in.Limit == 0 {
		in.Limit = 50
	}
	out, err := graphKitMailboxes(ctx, inv)
	if err != nil {
		return "", err
	}
	start := min(in.Offset, len(out.Data))
	end := min(start+in.Limit, len(out.Data))
	if end < len(out.Data) {
		out.NextOffset = end
	}
	out.Data = out.Data[start:end]
	return jsonResult(out)
}

func importGraphKitMailboxes(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		IDs []string `json:"mailbox_ids"`
		All bool     `json:"all_non_admin"`
	}](args)
	if err != nil || in.All == (len(in.IDs) > 0) || len(in.IDs) > 500 {
		return "", errors.New("choose all_non_admin=true or 1 to 500 mailbox_ids")
	}
	sources, err := graphKitMailboxes(ctx, inv)
	if err != nil {
		return "", err
	}
	if !sources.Linked {
		return "", errGraphKitLinkRequired
	}
	allowed := make(map[string]bool)
	for _, box := range sources.Data {
		if box.Connected || box.ImportID != nil {
			continue
		}
		allowed[box.ID] = true
		if in.All && !box.Admin {
			in.IDs = append(in.IDs, box.ID)
		}
	}
	if len(in.IDs) == 0 {
		return "", errors.New("no new active non-admin mailboxes to import. Check import_id in list_graphkit_mailboxes for existing jobs")
	}
	if len(in.IDs) > 500 {
		return "", errors.New("more than 500 mailboxes are available. Choose batches of up to 500 mailbox_ids from list_graphkit_mailboxes")
	}
	for _, id := range in.IDs {
		if !allowed[id] {
			return "", errors.New("choose each active, unconnected GraphKit mailbox once. Track any existing import_id with get_graphkit_import")
		}
		delete(allowed, id)
	}
	body, err := json.Marshal(map[string]any{"mailbox_ids": in.IDs, "options": map[string]any{
		"on_existing": "skip", "settings": map[string]bool{"warmup": false},
	}})
	if err != nil {
		return "", err
	}
	status, resp, err := inv.API.Do(ctx, http.MethodPost, "/emails/vendors/"+sources.ID.String()+"/import", nil, body)
	if err != nil {
		return "", err
	}
	return graphKitImportResult(status, resp)
}

func getGraphKitImport(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		ID uuid.UUID `json:"import_id"`
	}](args)
	if err != nil || in.ID == uuid.Nil {
		return "", ErrInvalidArgs
	}
	status, resp, err := inv.API.Do(ctx, http.MethodGet, "/emails/imports/"+in.ID.String(), nil, nil)
	if err != nil {
		return "", err
	}
	return graphKitImportResult(status, resp)
}

func graphKitImportResult(status int, resp []byte) (string, error) {
	if status >= 400 {
		return apiResult(status, resp)
	}
	var job models.MailboxImport
	if json.Unmarshal(resp, &job) != nil || job.ID == uuid.Nil || job.Source != "vendor" || job.Vendor != mailvendor.VendorGraphKit {
		return "", errors.New("expected a GraphKit mailbox import")
	}
	n := job.Counts
	authorizing := 0
	for _, count := range job.Authorizing {
		authorizing += count
	}
	authorizing = min(authorizing, n.NeedsSignin)
	return jsonResult(map[string]any{
		"id": job.ID, "status": job.Status, "total": job.Total, "connected": n.Connected + n.Updated,
		"pending": n.Queued + n.Running, "authorizing": authorizing, "needs_signin": n.NeedsSignin - authorizing,
		"failed": n.Failed, "skipped": n.Skipped, "cancelled": n.Cancelled,
	})
}
