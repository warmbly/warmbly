package twenty

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/google/uuid"
)

const (
	maxMetadataObjects = 500
	maxMetadataFields  = 200
	maxMetadataBytes   = 1 << 20
)

// MetadataPage is the bounded, provider-shaped response used while discovering
// a workspace schema. Raw settings are retained only for verified field codecs.
type MetadataPage struct {
	Data     []MetadataObject `json:"data"`
	PageInfo PageInfo         `json:"pageInfo"`
}

// MetadataObject is the normalized schema descriptor required by mappings.
type MetadataObject struct {
	ID                  uuid.UUID       `json:"id"`
	UniversalIdentifier uuid.UUID       `json:"universalIdentifier"`
	WorkspaceID         uuid.UUID       `json:"workspaceId"`
	NameSingular        string          `json:"nameSingular"`
	NamePlural          string          `json:"namePlural"`
	LabelSingular       string          `json:"labelSingular"`
	LabelPlural         string          `json:"labelPlural"`
	IsActive            bool            `json:"isActive"`
	IsSystem            bool            `json:"isSystem"`
	IsUIEditable        bool            `json:"isUIEditable"`
	IsUICreatable       bool            `json:"isUICreatable"`
	IsUIReadOnly        bool            `json:"isUIReadOnly"`
	Fields              []MetadataField `json:"fields"`
}

// MetadataField is a normalized field descriptor. Settings are opaque until a
// field type receives an explicitly verified codec.
// MetadataOption is a select/enum option returned on a field's metadata.
type MetadataOption struct {
	ID       uuid.UUID `json:"id,omitempty"`
	Value    string    `json:"value"`
	Label    string    `json:"label"`
	Color    string    `json:"color,omitempty"`
	Position int       `json:"position,omitempty"`
	IsActive *bool     `json:"isActive,omitempty"`
}

type MetadataField struct {
	ID                  uuid.UUID        `json:"id"`
	UniversalIdentifier uuid.UUID        `json:"universalIdentifier"`
	ObjectMetadataID    uuid.UUID        `json:"objectMetadataId"`
	WorkspaceID         uuid.UUID        `json:"workspaceId"`
	Type                string           `json:"type"`
	Name                string           `json:"name"`
	Label               string           `json:"label"`
	Description         string           `json:"description"`
	IsActive            bool             `json:"isActive"`
	IsSystem            bool             `json:"isSystem"`
	IsUIEditable        bool             `json:"isUIEditable"`
	IsUIReadOnly        bool             `json:"isUIReadOnly"`
	IsNullable          bool             `json:"isNullable"`
	IsUnique            bool             `json:"isUnique"`
	Options             []MetadataOption `json:"options,omitempty"`
	RelationTargetID    *uuid.UUID       `json:"relationTargetObjectMetadataId,omitempty"`
	DefaultValue        json.RawMessage  `json:"defaultValue"`
	Settings            json.RawMessage  `json:"settings"`
	Formula             json.RawMessage  `json:"formula"`
}

// DecodeMetadataPage validates one bounded metadata page before it can replace
// a last-known-good snapshot. It accepts both the direct {data: [...]} format
// and the legacy {data: {objects: [...]}} metadata envelope.
func DecodeMetadataPage(raw []byte, previousEnd string) (MetadataPage, error) {
	if len(raw) == 0 || len(raw) > maxMetadataBytes {
		return MetadataPage{}, errors.New("metadata response is empty or too large")
	}
	var probe struct {
		Data     json.RawMessage `json:"data"`
		PageInfo *PageInfo       `json:"pageInfo"`
		Errors   json.RawMessage `json:"errors"`
	}
	if err := json.Unmarshal(raw, &probe); err != nil || len(probe.Data) == 0 {
		return MetadataPage{}, errors.New("metadata response did not contain a data envelope")
	}
	if len(probe.Errors) > 0 && string(probe.Errors) != "null" {
		return MetadataPage{}, errors.New("metadata response contained provider errors")
	}
	var objects []MetadataObject
	trimmed := strings.TrimSpace(string(probe.Data))
	switch {
	case strings.HasPrefix(trimmed, "["):
		if err := json.Unmarshal(probe.Data, &objects); err != nil {
			return MetadataPage{}, fmt.Errorf("decode metadata objects: %w", err)
		}
	case strings.HasPrefix(trimmed, "{"):
		var legacy struct {
			Objects []MetadataObject `json:"objects"`
		}
		if err := json.Unmarshal(probe.Data, &legacy); err != nil || legacy.Objects == nil {
			return MetadataPage{}, errors.New("metadata response did not contain an objects list")
		}
		objects = legacy.Objects
	default:
		return MetadataPage{}, errors.New("metadata response data shape is unrecognized")
	}
	page := MetadataPage{Data: objects}
	if probe.PageInfo != nil {
		page.PageInfo = *probe.PageInfo
	}
	if len(page.Data) > maxMetadataObjects {
		return MetadataPage{}, errors.New("metadata page contains too many objects")
	}
	if page.PageInfo.HasNextPage {
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == previousEnd {
			return MetadataPage{}, errors.New("metadata cursor did not make progress")
		}
	}
	for i := range page.Data {
		if err := validateMetadataObject(&page.Data[i]); err != nil {
			return MetadataPage{}, fmt.Errorf("metadata object %d: %w", i, err)
		}
	}
	return page, nil
}

func validateMetadataObject(object *MetadataObject) error {
	if object.ID == uuid.Nil || object.WorkspaceID == uuid.Nil {
		return errors.New("object identity is incomplete")
	}
	if strings.TrimSpace(object.NamePlural) == "" || strings.TrimSpace(object.NameSingular) == "" {
		return errors.New("object API names are incomplete")
	}
	if len(object.Fields) > maxMetadataFields {
		return errors.New("object contains too many fields")
	}
	seen := make(map[string]struct{}, len(object.Fields))
	for i := range object.Fields {
		field := &object.Fields[i]
		if err := validateMetadataField(field, object.ID, object.WorkspaceID); err != nil {
			return fmt.Errorf("field %d: %w", i, err)
		}
		name := strings.ToLower(field.Name)
		if _, exists := seen[name]; exists {
			return fmt.Errorf("duplicate field API name %q", field.Name)
		}
		seen[name] = struct{}{}
	}
	return nil
}

func validateMetadataField(field *MetadataField, objectID, workspaceID uuid.UUID) error {
	if field.ID == uuid.Nil || field.WorkspaceID != workspaceID || field.ObjectMetadataID != objectID {
		return errors.New("field identity does not match its object")
	}
	if strings.TrimSpace(field.Name) == "" || strings.TrimSpace(field.Type) == "" {
		return errors.New("field name or type is empty")
	}
	return nil
}
