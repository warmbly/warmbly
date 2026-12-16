package aitools

import (
	"context"
	"encoding/json"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/version"
)

// registerInstanceTools adds get_instance_info, which answers what GET /auth/instance tells any member.
func (d Deps) registerInstanceTools(r *Registry) {
	r.Register(Tool{
		Name: "get_instance_info",
		Description: "Which Warmbly this is: self_hosted, and on a self-hosted instance its version and commit, " +
			"so you know which tools and fields to expect. Warmbly Cloud answers self_hosted false and nothing else.",
		InputSchema: objectSchema(map[string]any{}),
		Risk:        generation.RiskRead,
		Handler:     instanceInfo,
	})
}

func instanceInfo(context.Context, Invocation, json.RawMessage) (string, error) {
	if !config.SelfHosted() {
		return jsonResult(map[string]any{"self_hosted": false})
	}
	return jsonResult(map[string]any{"self_hosted": true, "version": version.String(), "commit": version.ShortCommit()})
}
