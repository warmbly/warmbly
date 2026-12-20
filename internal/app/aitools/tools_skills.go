package aitools

import (
	"context"
	"encoding/json"
	"strings"

	"github.com/warmbly/warmbly/internal/app/skills"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

func (d Deps) registerSkillTools(r *Registry) {
	if d.Skills == nil {
		return
	}
	r.Register(Tool{
		Name: "load_skill",
		Description: "Read the full content of one of this workspace's playbooks by name. Use when a playbook is relevant to the current task. " +
			"Call it with no name to list the enabled playbooks' names and descriptions; an unknown name returns that list too.",
		InputSchema: objectSchema(map[string]any{
			"name": strProp("The playbook name, exactly as listed. Omit to list the playbooks."),
		}),
		Risk:            generation.RiskRead,
		RequiredOrgPerm: models.PermUseAI,
		RequiredAPIPerm: models.APIPermAIAgent,
		Handler:         d.loadSkill,
	})
}

func (d Deps) loadSkill(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		Name string `json:"name"`
	}](args)
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(in.Name) == "" {
		return d.listSkills(ctx, inv, "")
	}
	sk, gerr := d.Skills.GetByName(ctx, inv.OrgID, in.Name)
	if gerr != nil {
		return "", gerr
	}
	if sk == nil {
		return d.listSkills(ctx, inv, "no enabled playbook with that name")
	}
	return jsonResult(map[string]any{"name": sk.Name, "content": sk.Content})
}

// listSkills names the workspace's enabled playbooks, with why when a lookup missed.
func (d Deps) listSkills(ctx context.Context, inv Invocation, miss string) (string, error) {
	all, xerr := d.Skills.List(ctx, inv.OrgID)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	out := make([]map[string]string, 0, len(all))
	for _, sk := range skills.WithDefaults(all) {
		if sk.Enabled {
			out = append(out, map[string]string{"name": sk.Name, "description": sk.Description})
		}
	}
	res := map[string]any{"playbooks": out}
	if miss != "" {
		res["error"] = miss
	}
	return jsonResult(res)
}
