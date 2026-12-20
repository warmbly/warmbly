package twenty

import (
	"encoding/json"
	"errors"
	"strings"
)

// FieldDirection determines which side may write a mapped value.
type FieldDirection string

const (
	FieldPush FieldDirection = "push"
	FieldPull FieldDirection = "pull"
	FieldBoth FieldDirection = "both"
)

func (d FieldDirection) allowsPush() bool { return d == FieldPush || d == FieldBoth }
func (d FieldDirection) allowsPull() bool { return d == FieldPull || d == FieldBoth }

// MappingInput contains the last confirmed baseline and the two observed sides.
type MappingInput struct {
	Direction FieldDirection
	Baseline  FieldValue
	Local     FieldValue
	Remote    FieldValue
}

type MappingDecision string

const (
	MappingNoop          MappingDecision = "noop"
	MappingPush          MappingDecision = "push"
	MappingPull          MappingDecision = "pull"
	MappingConflict      MappingDecision = "conflict"
	MappingNeedsBaseline MappingDecision = "needs_baseline"
)

type MappingResult struct {
	Decision MappingDecision
	Value    FieldValue
	Reason   string
}

// ResolveMapping only applies a one-sided change when a confirmed baseline
// proves which side changed. Ambiguous or divergent edits never use timestamps
// as a substitute for field-level conflict evidence.
func ResolveMapping(in MappingInput) MappingResult {
	if in.Direction != FieldPush && in.Direction != FieldPull && in.Direction != FieldBoth {
		return MappingResult{Decision: MappingConflict, Reason: "unknown field direction"}
	}
	if !in.Baseline.Present {
		return MappingResult{Decision: MappingNeedsBaseline, Reason: "no confirmed baseline"}
	}
	localChanged := !sameFieldValue(in.Local, in.Baseline)
	remoteChanged := !sameFieldValue(in.Remote, in.Baseline)
	switch {
	case !localChanged && !remoteChanged:
		return MappingResult{Decision: MappingNoop, Value: in.Baseline}
	case localChanged && !remoteChanged && in.Direction.allowsPush():
		return MappingResult{Decision: MappingPush, Value: in.Local}
	case !localChanged && remoteChanged && in.Direction.allowsPull():
		return MappingResult{Decision: MappingPull, Value: in.Remote}
	case sameFieldValue(in.Local, in.Remote):
		return MappingResult{Decision: MappingNoop, Value: in.Local}
	default:
		return MappingResult{Decision: MappingConflict, Reason: "local and Twenty values diverged"}
	}
}

func sameFieldValue(a, b FieldValue) bool {
	if a.Present != b.Present || a.Null != b.Null {
		return false
	}
	if !a.Present || a.Null {
		return true
	}
	return strings.TrimSpace(valueString(a.Value)) == strings.TrimSpace(valueString(b.Value))
}

func valueString(v any) string {
	if v == nil {
		return ""
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return ""
	}
	return string(raw)
}

// NormalizeEmail is the only identity normalization used for default matching.
func NormalizeEmail(email string) string { return strings.ToLower(strings.TrimSpace(email)) }

// MatchPersonEmail returns a unique exact primary-email match. Additional
// addresses are preserved for mapping but never select a record implicitly.
func MatchPersonEmail(want string, people []Person) (*Person, error) {
	want = NormalizeEmail(want)
	if want == "" {
		return nil, errors.New("email is required")
	}
	var match *Person
	for i := range people {
		if NormalizeEmail(people[i].Emails.PrimaryEmail) != want {
			continue
		}
		if match != nil {
			return nil, errors.New("multiple Twenty people match the primary email")
		}
		match = &people[i]
	}
	return match, nil
}
