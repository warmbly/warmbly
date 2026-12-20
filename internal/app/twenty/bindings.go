package twenty

import (
	"errors"
	"fmt"
	"strings"

	"github.com/google/uuid"
)

// LeafMapping maps one local key onto a subfield of a Twenty composite field
// (such as name.firstName or emails.primaryEmail).
type LeafMapping struct {
	LocalKey       string         `json:"local_key"`
	RemoteSubfield string         `json:"remote_subfield"`
	Direction      FieldDirection `json:"direction"`
	ClearPolicy    string         `json:"clear_policy"`
}

// BindingRule is the validated, durable representation of one local-to-Twenty
// mapping. Provider labels are presentation only; UUIDs identify the target.
type BindingRule struct {
	ID               uuid.UUID
	LocalEntity      string
	LocalField       string
	ProviderObjectID uuid.UUID
	ProviderFieldID  uuid.UUID
	Direction        FieldDirection
	ClearPolicy      string
	Revision         int64
	StaticValue      *FieldValue
	Leaves           []LeafMapping
}

// CompiledBinding is safe to use for a single schema revision.
type CompiledBinding struct {
	Rule  BindingRule
	Field MetadataField
}

// CompileBindings validates all rules against one verified schema snapshot.
// It never resolves a provider field by label or API name.
func CompileBindings(schema SchemaSnapshot, rules []BindingRule) ([]CompiledBinding, error) {
	if len(rules) == 0 {
		return nil, errors.New("at least one binding is required")
	}
	seenLocal := make(map[string]struct{}, len(rules))
	seenRemote := make(map[string]struct{}, len(rules))
	out := make([]CompiledBinding, 0, len(rules))
	for i, rule := range rules {
		if rule.ID == uuid.Nil || rule.ProviderObjectID == uuid.Nil || rule.ProviderFieldID == uuid.Nil || rule.Revision <= 0 {
			return nil, fmt.Errorf("binding %d has incomplete identity", i)
		}
		if strings.TrimSpace(rule.LocalEntity) == "" || strings.TrimSpace(rule.LocalField) == "" {
			return nil, fmt.Errorf("binding %d has incomplete local field", i)
		}
		if rule.Direction != FieldPush && rule.Direction != FieldPull && rule.Direction != FieldBoth {
			return nil, fmt.Errorf("binding %d has invalid direction", i)
		}
		if rule.ClearPolicy != "never" && rule.ClearPolicy != "explicit" {
			return nil, fmt.Errorf("binding %d has invalid clear policy", i)
		}
		localKey := strings.ToLower(rule.LocalEntity + ":" + rule.LocalField)
		remoteKey := rule.ProviderObjectID.String() + ":" + rule.ProviderFieldID.String()
		if _, exists := seenLocal[localKey]; exists {
			return nil, fmt.Errorf("duplicate local binding %s", localKey)
		}
		if _, exists := seenRemote[remoteKey]; exists {
			return nil, fmt.Errorf("duplicate provider binding %s", remoteKey)
		}
		seenLocal[localKey] = struct{}{}
		seenRemote[remoteKey] = struct{}{}
		field := schema.FindField(rule.ProviderObjectID, rule.ProviderFieldID)
		if field == nil {
			return nil, fmt.Errorf("binding %s references an unknown provider field", localKey)
		}
		if !field.IsActive {
			return nil, fmt.Errorf("binding %s references an inactive field", localKey)
		}
		if field.IsUIReadOnly && rule.Direction.allowsPush() {
			return nil, fmt.Errorf("binding %s references a read-only field for push", localKey)
		}
		for _, leaf := range rule.Leaves {
			if strings.TrimSpace(leaf.LocalKey) == "" || strings.TrimSpace(leaf.RemoteSubfield) == "" {
				return nil, fmt.Errorf("binding %s has an incomplete composite leaf", localKey)
			}
			if leaf.Direction != FieldPush && leaf.Direction != FieldPull && leaf.Direction != FieldBoth {
				return nil, fmt.Errorf("binding %s leaf %s has invalid direction", localKey, leaf.LocalKey)
			}
			if leaf.Direction.allowsPush() && field.IsUIReadOnly {
				return nil, fmt.Errorf("binding %s leaf %s cannot push to read-only field", localKey, leaf.LocalKey)
			}
			leafLocal := strings.ToLower(rule.LocalEntity + ":" + leaf.LocalKey)
			leafRemote := remoteKey + "." + strings.ToLower(leaf.RemoteSubfield)
			if _, exists := seenLocal[leafLocal]; exists {
				return nil, fmt.Errorf("duplicate local leaf binding %s", leafLocal)
			}
			if _, exists := seenRemote[leafRemote]; exists {
				return nil, fmt.Errorf("duplicate remote leaf binding %s", leafRemote)
			}
			seenLocal[leafLocal] = struct{}{}
			seenRemote[leafRemote] = struct{}{}
		}
		out = append(out, CompiledBinding{Rule: rule, Field: *field})
	}
	return out, nil
}
