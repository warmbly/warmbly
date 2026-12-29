package models

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
)

// These are ceilings. They never add a role permission or an OAuth scope.
type AgentPolicy struct {
	Revision      int64               `json:"revision"`
	Mode          string              `json:"mode"`
	Paused        bool                `json:"paused"`
	Actions       []string            `json:"actions"`
	Agents        map[string][]string `json:"agents"`
	MonthlyMicros int64               `json:"monthly_micros"`
}
type AgentOperation struct {
	ID         uuid.UUID  `json:"id"`
	RequestKey uuid.UUID  `json:"request_id"`
	Agent      string     `json:"agent"`
	Tool       string     `json:"tool"`
	State      string     `json:"state"`
	Reserved   int64      `json:"reserved_micros"`
	CreatedAt  time.Time  `json:"created_at"`
	FinishedAt *time.Time `json:"finished_at,omitempty"`
}

var AgentActions = []string{"contacts", "records", "campaigns", "launch", "replies", "compose", "warmup", "placement", "automations", "optimization", "purchase", "graphkit"}

func (p AgentPolicy) Validate() error {
	if !slices.Contains([]string{"legacy", "assistant", "custom", "autonomous"}, p.Mode) || p.Revision < 0 || p.MonthlyMicros < 0 || p.MonthlyMicros > 50000*int64(MicroPerUSD) || len(p.Agents) > 500 {
		return fmt.Errorf("invalid agent mode, revision or monthly budget")
	}
	valid := func(actions []string) bool {
		if len(actions) > len(AgentActions) {
			return false
		}
		for _, a := range actions {
			if !slices.Contains(AgentActions, a) {
				return false
			}
		}
		return true
	}
	if !valid(p.Actions) {
		return fmt.Errorf("unknown workspace action")
	}
	for key, v := range p.Agents {
		switch key {
		case "remie", "inbox", "advisor", "slack", "dashboard":
		default:
			kind, id, _ := strings.Cut(key, ":")
			parsed, err := uuid.Parse(id)
			if (kind != "oauth" && kind != "key" && kind != "agency") || err != nil || parsed.String() != id {
				return fmt.Errorf("invalid agent ID")
			}
		}
		if v == nil || !valid(v) {
			return fmt.Errorf("unknown agent action")
		}
	}
	return nil
}

func (p AgentPolicy) Allows(agent, action string) bool {
	if p.Paused || !slices.Contains(AgentActions, action) {
		return false
	}
	if p.Mode != "autonomous" && (p.Mode != "custom" || !slices.Contains(p.Actions, action)) {
		return false
	}
	if actions, ok := p.Agents[agent]; ok && !slices.Contains(actions, action) {
		return false
	}
	return true
}

type AgentIdentity struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}
