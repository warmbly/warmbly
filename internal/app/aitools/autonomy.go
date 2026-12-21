package aitools

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/repository"
)

// Unclassified writes, access changes, secrets and arbitrary API calls never opt in implicitly.
func AgentAction(name string) string {
	switch name {
	case "add_contact", "add_contacts", "update_contact_fields", "add_tag", "remove_tag", "bulk_edit_contacts", "create_segment", "update_segment", "set_segment_members", "add_suppressions":
		return "contacts"
	case "create_task", "update_task", "complete_task", "create_deal", "update_deal", "move_deal_stage", "add_contact_note", "update_contact_note", "draft_reply", "set_thread_labels", "mark_thread_seen", "snooze_thread", "unsnooze_thread":
		return "records"
	case "create_campaign_draft", "update_campaign", "add_campaign_step", "update_campaign_step", "set_campaign_senders", "verify_campaign_tracking_domain":
		return "campaigns"
	case "launch_campaign", "set_campaign_status", "set_lead_hold", "set_campaign_segments", "add_segment_to_campaign", "remove_campaign_lead", "enroll_campaign_leads":
		return "launch"
	case "compose_email":
		return "compose"
	case "send_reply":
		return "replies"
	case "set_mailbox_warmup", "update_mailbox", "set_mailbox_send_hold", "set_mailbox_tracking_domain":
		return "warmup"
	case "run_placement_test", "run_placement_batch":
		return "placement"
	case "create_automation_draft", "update_automation", "set_automation_enabled":
		return "automations"
	case "rebalance_senders", "optimize_campaign":
		return "optimization"
	case "create_store_quote", "place_store_order":
		return "purchase"
	case "call_graphkit_tool", "import_graphkit_mailboxes", "set_graphkit_auto_add", "manage_graphkit_mailboxes":
		return "graphkit"
	}
	return ""
}

func (inv Invocation) CanSend(t Tool) bool {
	if t.Risk != generation.RiskSend {
		return true
	}
	if !inv.IsAPIKey || inv.AgencyKeyID != uuid.Nil || !models.HasAPIPermission(inv.APIPerms, models.APIPermSendCampaigns) {
		return false
	}
	if inv.GraphKitWorkspace && (inv.Policy.Mode == "" || inv.Policy.Mode == "legacy") {
		return !inv.Policy.Paused
	}
	return inv.ActsForMember && inv.OrgPerms.HasPermission(models.PermSendCampaigns) && inv.Policy.Allows(inv.Agent, AgentAction(t.Name))
}

func (r *Registry) BindPolicy(ctx context.Context, inv *Invocation) error {
	if inv.Agent == "" {
		switch {
		case inv.AgencyKeyID != uuid.Nil:
			inv.Agent = "agency:" + inv.AgencyKeyID.String()
		case inv.IsAPIKey:
			inv.Agent = "external"
		case inv.ToolSurface:
			inv.Agent = "dashboard"
		case inv.ViaDashboardSession:
			inv.Agent = "remie"
		default:
			inv.Agent = "slack"
		}
	}
	if r.Autonomy == nil {
		return nil
	}
	p, err := r.Autonomy.Policy(ctx, inv.OrgID)
	if err != nil {
		return errors.New("agent permissions unavailable, retry later")
	}
	inv.Policy = p
	return nil
}

func (inv Invocation) Automatic(t Tool) bool {
	if t.Risk == generation.RiskRead {
		return true
	}
	if inv.Policy.Paused {
		return false
	}
	if inv.Policy.Mode == "" || inv.Policy.Mode == "legacy" {
		return inv.ToolSurface && inv.CanSend(t)
	}
	if inv.Agent == "advisor" && !inv.ToolSurface && !inv.IsAPIKey && t.Risk == generation.RiskWrite {
		switch t.Name {
		case "update_mailbox", "update_campaign", "optimize_campaign":
			return inv.Policy.Allows("advisor", "optimization")
		default:
			return false
		}
	}
	if t.Name == "place_store_order" && inv.Policy.MonthlyMicros == 0 {
		return false
	}
	return inv.Policy.Allows(inv.Agent, AgentAction(t.Name)) && (!inv.ToolSurface || inv.CanSend(t))
}

func (inv Invocation) Decision(t Tool) string {
	if inv.Automatic(t) {
		return "automatic"
	}
	if inv.Policy.Paused {
		return "paused"
	}
	if inv.ToolSurface {
		return "blocked"
	}
	return "approval"
}

func (inv Invocation) Describe(t Tool) Tool {
	if t.Risk == generation.RiskRead {
		return t
	}
	t.Description += " Execution: " + inv.Decision(t) + "."
	schema := maps.Clone(t.InputSchema)
	if schema == nil {
		schema = objectSchema(map[string]any{})
	}
	props, _ := schema["properties"].(map[string]any)
	schema["properties"] = mergeProps(props, map[string]any{
		"agent_request_id": strProp("Supply a fresh UUID for each operation. Reuse it only to check a retry of the same request."),
		"agent_dry_run":    boolProp("Check policy and spending without executing. This does not validate every business rule."),
	})
	t.InputSchema = schema
	return t
}

type controlArgs struct {
	RequestID uuid.UUID `json:"agent_request_id"`
	DryRun    bool      `json:"agent_dry_run"`
}

func splitControl(raw json.RawMessage) (controlArgs, json.RawMessage, error) {
	var c controlArgs
	if len(raw) == 0 {
		return c, json.RawMessage("{}"), nil
	}
	var m map[string]json.RawMessage
	if json.Unmarshal(raw, &m) != nil || m == nil {
		return c, nil, ErrInvalidArgs
	}
	if v, ok := m["agent_request_id"]; ok {
		if json.Unmarshal(v, &c.RequestID) != nil || c.RequestID == uuid.Nil {
			return c, nil, ErrInvalidArgs
		}
		delete(m, "agent_request_id")
	}
	if v, ok := m["agent_dry_run"]; ok {
		if string(v) != "true" && string(v) != "false" {
			return c, nil, ErrInvalidArgs
		}
		c.DryRun = string(v) == "true"
		delete(m, "agent_dry_run")
	}
	clean, err := json.Marshal(m)
	return c, clean, err
}

func agentCost(name string, args json.RawMessage) (int64, error) {
	switch name {
	case "place_store_order":
		in, err := decodeArgs[struct {
			Expected *int64 `json:"expected_due_now_micros"`
		}](args)
		if err != nil || in.Expected == nil || *in.Expected < 0 {
			return 0, ErrInvalidArgs
		}
		return *in.Expected, nil
	case "run_placement_test", "run_placement_batch":
		in, err := decodeArgs[struct {
			Max int64 `json:"max_spend_micros"`
		}](args)
		if err != nil || in.Max < 0 {
			return 0, ErrInvalidArgs
		}
		return in.Max, nil
	}
	return 0, nil
}

func (r *Registry) run(ctx context.Context, inv Invocation, t Tool, args json.RawMessage) (string, error) {
	if t.Risk == generation.RiskRead || inv.Agent == "" && !inv.ToolSurface {
		return t.run(ctx, inv, args)
	}
	previous := inv.Policy
	if err := r.BindPolicy(ctx, &inv); err != nil {
		return "", err
	}
	if previous.Mode != "" && previous.Revision != inv.Policy.Revision {
		return "", repository.ErrAgentPolicyChanged
	}
	controls, clean, err := splitControl(args)
	if err != nil {
		return "", err
	}
	cost, err := agentCost(t.Name, clean)
	if err != nil {
		return "", err
	}
	legacy := inv.Policy.Mode == "" || inv.Policy.Mode == "legacy"
	if controls.DryRun {
		result := map[string]any{"dry_run": true, "action": AgentAction(t.Name), "decision": inv.Decision(t), "max_spend_micros": cost, "budget_micros": inv.Policy.MonthlyMicros}
		if cost > 0 && !legacy && r.Autonomy != nil {
			used, e := r.Autonomy.MonthReserved(ctx, inv.OrgID)
			if e != nil {
				return "", e
			}
			result["within_budget"] = cost <= inv.Policy.MonthlyMicros-used
		}
		if t.Preview != nil {
			preview, _, e := t.Preview(ctx, inv, clean)
			if e != nil {
				return "", e
			}
			result["preview"] = preview
		}
		return jsonResult(result)
	}
	if inv.Policy.Paused {
		return "", errors.New("agent actions are paused in Settings > Workspace")
	}
	if !inv.Approved && (!legacy || inv.ToolSurface) && !inv.Automatic(t) {
		return "", fmt.Errorf("workspace policy blocks %s for this agent; use get_agent_permissions", t.Name)
	}
	if t.FreshAuth && !inv.IsAPIKey && !inv.FreshAuthed {
		return "", ErrToolNeedsFreshAuth
	}
	if legacy && (t.Name == "run_placement_test" || t.Name == "run_placement_batch") && cost > 0 {
		return "", errors.New("set an agent budget before using paid placement tests")
	}
	execute := func() (string, error) {
		if t.Risk == generation.RiskSend && t.Preview != nil && !inv.Approved {
			_, pinned, e := t.Preview(ctx, inv, clean)
			if e != nil {
				return "", e
			}
			if len(pinned) == 0 {
				return "", errors.New("cannot verify this send")
			}
			return t.run(ctx, inv, pinned)
		}
		return t.run(ctx, inv, clean)
	}
	if r.Autonomy == nil || legacy && controls.RequestID == uuid.Nil {
		return execute()
	}
	if controls.RequestID == uuid.Nil {
		controls.RequestID = uuid.New()
	}
	if legacy || inv.Approved {
		cost = 0
	}
	fp := sha256.Sum256(append([]byte(t.Name+"\x00"), clean...))
	op, claimed, err := r.Autonomy.Claim(ctx, repository.AgentRequest{Org: inv.OrgID, Actor: inv.UserID, Agent: inv.Agent, Tool: t.Name, Key: controls.RequestID, Fingerprint: fp[:], Reserved: cost, Revision: inv.Policy.Revision})
	if err != nil {
		return "", err
	}
	if !claimed {
		return jsonResult(map[string]any{"replayed": true, "operation": op})
	}
	out, runErr := execute()
	state := "completed"
	if runErr != nil {
		state = "failed"
		if _, ok := PublicMessage(runErr); !ok {
			state = "unknown"
		}
	}
	finish, cancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
	defer cancel()
	if err = r.Autonomy.Finish(finish, inv.OrgID, op.ID, state); err != nil {
		return "", fmt.Errorf("outcome uncertain; check request %s before retrying", op.RequestKey)
	}
	if runErr != nil {
		return "", runErr
	}
	var result map[string]json.RawMessage
	if json.Unmarshal([]byte(out), &result) == nil && result != nil {
		result["agent_request_id"], _ = json.Marshal(op.RequestKey)
		return jsonResult(result)
	}
	return out, nil
}
