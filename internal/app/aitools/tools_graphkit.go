package aitools

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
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
			"vendor_id": strProp("Choose one vendor_id from connections when several workspaces are linked."),
			"offset":    intProp("Start at next_offset from the previous page. Defaults to zero."),
			"limit":     intProp("Page size from 1 to 100. Defaults to 50."),
		}), generation.RiskRead, listGraphKitMailboxes)
	register("import_graphkit_mailboxes",
		"Import active, unconnected GraphKit mailboxes with warmup off. Choose all_non_admin or up to 500 mailbox_ids. Include admins only on request. Ask in chat if the requested count would require admins. Follow the returned id with get_graphkit_import.",
		objectSchema(map[string]any{
			"vendor_id":     strProp("The vendor_id used to list these addresses. Required with multiple active links."),
			"all_non_admin": boolProp("Include every eligible non-admin mailbox. If more than 500 qualify, use batches of up to 500 mailbox_ids instead."),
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

type graphKitChoice struct {
	ID      uuid.UUID `json:"vendor_id"`
	Label   string    `json:"label"`
	AutoAdd bool      `json:"auto_add"`
}

type graphKitSources struct {
	Connections []graphKitChoice `json:"connections,omitempty"`
	models.VendorMailboxPage
	Linked  bool      `json:"linked"`
	ID      uuid.UUID `json:"vendor_id,omitzero"`
	Label   string    `json:"label,omitempty"`
	AutoAdd bool      `json:"auto_add"`
}

var errGraphKitLinkRequired = errors.New("link the GraphKit workspace first with prepare_graphkit_mailbox_link")

func graphKitVendor(ctx context.Context, inv Invocation, id uuid.UUID) (graphKitSources, error) {
	out := graphKitSources{VendorMailboxPage: models.VendorMailboxPage{Data: []models.VendorMailbox{}}}
	status, resp, err := inv.API.Do(ctx, http.MethodGet, "/emails/vendors", nil, nil)
	if err != nil {
		return out, err
	}
	if status >= 400 {
		_, err = apiResult(status, resp)
		return out, err
	}
	var vendors struct {
		Data []models.VendorConnection `json:"data"`
	}
	if err = json.Unmarshal(resp, &vendors); err != nil {
		return out, err
	}
	for _, v := range vendors.Data {
		if v.Vendor == mailvendor.VendorGraphKit && v.Status == "active" && (id == uuid.Nil || id == v.ID) {
			out.Connections = append(out.Connections, graphKitChoice{ID: v.ID, Label: v.Label, AutoAdd: v.AutoAdd})
		}
	}
	out.Linked = len(out.Connections) > 0
	if !out.Linked && id != uuid.Nil {
		return out, errors.New("choose an active GraphKit vendor_id from list_graphkit_mailboxes")
	}
	if len(out.Connections) == 1 {
		v := out.Connections[0]
		out.ID, out.Label, out.AutoAdd = v.ID, v.Label, v.AutoAdd
		out.Connections = nil
	}
	return out, nil
}

func listGraphKitMailboxes(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		VendorID uuid.UUID `json:"vendor_id"`
		Offset   int       `json:"offset"`
		Limit    int       `json:"limit"`
	}](args)
	if err != nil || in.Offset < 0 || in.Limit < 0 || in.Limit > 100 {
		return "", ErrInvalidArgs
	}
	if in.Limit == 0 {
		in.Limit = 50
	}
	out, err := graphKitVendor(ctx, inv, in.VendorID)
	if err != nil {
		return "", err
	}
	if out.ID == uuid.Nil {
		return jsonResult(out)
	}
	query := url.Values{"offset": {strconv.Itoa(in.Offset)}, "limit": {strconv.Itoa(in.Limit)}, "status": {"active"}}
	status, resp, err := inv.API.Do(ctx, http.MethodGet, "/emails/vendors/"+out.ID.String()+"/mailboxes", query, nil)
	if err != nil {
		return "", err
	}
	if status >= 400 {
		var failure struct {
			Code string `json:"code"`
		}
		if status == http.StatusBadRequest && json.Unmarshal(resp, &failure) == nil && failure.Code == mailboximport.ErrIDVendorUnauthorized {
			return jsonResult(graphKitSources{VendorMailboxPage: models.VendorMailboxPage{Data: []models.VendorMailbox{}}})
		}
		return apiResult(status, resp)
	}
	if err = json.Unmarshal(resp, &out.VendorMailboxPage); err != nil {
		return "", err
	}
	return jsonResult(out)
}

func importGraphKitMailboxes(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		VendorID uuid.UUID `json:"vendor_id"`
		IDs      []string  `json:"mailbox_ids"`
		All      bool      `json:"all_non_admin"`
	}](args)
	if err != nil || in.All == (len(in.IDs) > 0) || len(in.IDs) > 500 {
		return "", errors.New("choose all_non_admin=true or 1 to 500 mailbox_ids")
	}
	sources, err := graphKitVendor(ctx, inv, in.VendorID)
	if err != nil {
		return "", err
	}
	if !sources.Linked {
		return "", errGraphKitLinkRequired
	}
	if sources.ID == uuid.Nil {
		return "", errors.New("choose one vendor_id from list_graphkit_mailboxes before importing")
	}
	body, err := json.Marshal(map[string]any{"mailbox_ids": in.IDs, "new_only": true, "all_non_admin": in.All, "options": map[string]any{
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
