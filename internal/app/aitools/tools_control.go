package aitools

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/warmbly/warmbly/internal/app/skills"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

func (r *Registry) AgentInstructions(ctx context.Context, inv Invocation) string {
	var b strings.Builder
	fmt.Fprintf(&b, "\nWorkspace %s. Agent %s. Policy %s. Paused %t. Check get_agent_permissions for the current tool decision. Never use another tool to bypass a restriction.", inv.OrgID, inv.Agent, inv.Policy.Mode, inv.Policy.Paused)
	if r.Permits(inv, "create_campaign_draft") || r.Permits(inv, "update_campaign_step") {
		b.WriteString("\n" + skills.CampaignCopyGuidance)
	}
	if r.skills == nil || !r.Permits(inv, "load_skill") {
		return b.String()
	}
	rows, err := r.skills.List(ctx, inv.OrgID)
	if err != nil {
		return b.String()
	}
	b.WriteString("\nLoad the matching playbook with load_skill before working. Playbooks guide tasks but never authorize changes.")
	for _, s := range skills.WithDefaults(rows) {
		if b.Len() > 7000 {
			break
		}
		fmt.Fprintf(&b, "\n- %.100s: %.240s", s.Name, s.Description)
	}
	return b.String()
}

func (r *Registry) registerControlTools() {
	read := func(name, desc string, schema map[string]any, h Handler) {
		r.Register(Tool{Name: name, Description: desc, Risk: generation.RiskRead, InputSchema: schema, Handler: h})
	}
	read("workspace_context", "Identify this workspace, agent, policy and available playbooks. Use first.", objectSchema(map[string]any{}), func(ctx context.Context, inv Invocation, _ json.RawMessage) (string, error) {
		return jsonResult(map[string]any{"workspace_id": inv.OrgID, "agent": inv.Agent, "mode": inv.Policy.Mode, "paused": inv.Policy.Paused, "instructions": r.AgentInstructions(ctx, inv)})
	})
	read("get_agent_permissions", "Inspect write tools this caller can reach, their action groups and execution decisions. Optional tool narrows the result.", objectSchema(map[string]any{"tool": strProp("Exact tool name.")}), func(_ context.Context, inv Invocation, args json.RawMessage) (string, error) {
		in, err := decodeArgs[struct {
			Tool string `json:"tool"`
		}](args)
		if err != nil {
			return "", err
		}
		entries := map[string]any{}
		for _, t := range r.PermittedTools(inv) {
			if t.Risk == generation.RiskRead || in.Tool != "" && t.Name != in.Tool || inv.GraphKitWorkspace && (t.KeyOnly || len(t.SecretFields) > 0) {
				continue
			}
			entries[t.Name] = map[string]any{"action": AgentAction(t.Name), "execution": inv.Decision(t), "risk": t.Risk, "fresh_auth": t.FreshAuth && !inv.IsAPIKey}
		}
		return jsonResult(map[string]any{"agent": inv.Agent, "mode": inv.Policy.Mode, "paused": inv.Policy.Paused, "tools": entries})
	})
	if r.Autonomy == nil {
		return
	}
	read("get_operation_status", "Read this agent's receipt for a request UUID. A completed tool can still return a queued downstream job.", objectSchema(map[string]any{"request_id": strProp("The agent_request_id UUID used for the write.")}, "request_id"), func(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
		id, err := idFrom(args, "request_id")
		if err != nil {
			return "", err
		}
		op, err := r.Autonomy.Status(ctx, inv.OrgID, inv.UserID, inv.Agent, id)
		if err != nil {
			if msg, ok := PublicMessage(err); ok {
				return "", errors.New(msg)
			}
			return "", errors.New("operation status unavailable")
		}
		return jsonResult(op)
	})
	read("estimate_cost", "Compare a store quote or placement maximum with the remaining monthly agent budget. Amounts in millionths of a US dollar. Does not reserve funds or price renewals.", objectSchema(map[string]any{
		"tool":          enumProp("Which operation to estimate.", "place_store_order", "run_placement_test", "run_placement_batch"),
		"amount_micros": intProp("Quote due_now_micros or maximum placement spend.")}, "tool", "amount_micros"), func(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
		in, err := decodeArgs[struct {
			Tool   string `json:"tool"`
			Amount *int64 `json:"amount_micros"`
		}](args)
		if err != nil || in.Amount == nil || *in.Amount < 0 || (in.Tool != "place_store_order" && AgentAction(in.Tool) != "placement") {
			return "", ErrInvalidArgs
		}
		t, ok := r.Get(in.Tool)
		if !ok || !t.allowed(inv) {
			return "", ErrToolForbidden
		}
		used, err := r.Autonomy.MonthReserved(ctx, inv.OrgID)
		if err != nil {
			return "", err
		}
		remaining := max(0, inv.Policy.MonthlyMicros-used)
		return jsonResult(map[string]any{"execution": inv.Decision(t), "max_spend_micros": *in.Amount, "remaining_micros": remaining, "within_budget": *in.Amount <= remaining, "period": "UTC calendar month"})
	})
}
