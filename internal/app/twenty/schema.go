package twenty

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"sort"
	"strings"

	"github.com/google/uuid"
)

// SchemaSnapshot is a bounded, deterministic view of the verified workspace
// schema. It is evidence for configuration diagnostics, never write authority.
type SchemaSnapshot struct {
	WorkspaceID string           `json:"workspace_id"`
	Objects     []MetadataObject `json:"objects"`
	Fingerprint string           `json:"fingerprint"`
}

// BuildSchemaSnapshot validates and canonicalizes metadata pages before they
// replace a last-known-good snapshot. Object and field IDs remain the identity;
// labels and API names may change on refresh.
func BuildSchemaSnapshot(workspaceID uuid.UUID, pages []MetadataPage) (SchemaSnapshot, error) {
	if workspaceID == uuid.Nil || len(pages) == 0 {
		return SchemaSnapshot{}, errors.New("incomplete Twenty schema")
	}
	objects := make([]MetadataObject, 0)
	seenObjects := make(map[uuid.UUID]struct{})
	for _, page := range pages {
		for _, object := range page.Data {
			if object.WorkspaceID != workspaceID {
				return SchemaSnapshot{}, errors.New("metadata belongs to another workspace")
			}
			if _, exists := seenObjects[object.ID]; exists {
				return SchemaSnapshot{}, errors.New("duplicate metadata object")
			}
			seenObjects[object.ID] = struct{}{}
			sort.Slice(object.Fields, func(i, j int) bool { return object.Fields[i].ID.String() < object.Fields[j].ID.String() })
			objects = append(objects, object)
		}
	}
	if len(objects) == 0 {
		return SchemaSnapshot{}, errors.New("metadata contains no objects")
	}
	sort.Slice(objects, func(i, j int) bool { return objects[i].ID.String() < objects[j].ID.String() })
	canonical := make([]canonicalObject, 0, len(objects))
	for _, object := range objects {
		fields := make([]canonicalField, 0, len(object.Fields))
		for _, field := range object.Fields {
			optKeys := make([]string, 0, len(field.Options))
			for _, opt := range field.Options {
				optKeys = append(optKeys, opt.Value)
			}
			sort.Strings(optKeys)
			relTarget := ""
			if field.RelationTargetID != nil {
				relTarget = field.RelationTargetID.String()
			}
			fields = append(fields, canonicalField{
				ID: field.ID.String(), ObjectID: field.ObjectMetadataID.String(), Type: strings.ToUpper(field.Type),
				Name: field.Name, Nullable: field.IsNullable, Active: field.IsActive, ReadOnly: field.IsUIReadOnly,
				Options: optKeys, RelationTarget: relTarget, DefaultValue: string(field.DefaultValue),
			})
		}
		canonical = append(canonical, canonicalObject{ID: object.ID.String(), Singular: object.NameSingular, Plural: object.NamePlural, Fields: fields})
	}
	raw, err := json.Marshal(canonical)
	if err != nil {
		return SchemaSnapshot{}, err
	}
	digest := sha256.Sum256(raw)
	return SchemaSnapshot{WorkspaceID: workspaceID.String(), Objects: objects, Fingerprint: hex.EncodeToString(digest[:])}, nil
}

type canonicalObject struct {
	ID       string           `json:"id"`
	Singular string           `json:"singular"`
	Plural   string           `json:"plural"`
	Fields   []canonicalField `json:"fields"`
}

type canonicalField struct {
	ID             string   `json:"id"`
	ObjectID       string   `json:"object_id"`
	Type           string   `json:"type"`
	Name           string   `json:"name"`
	Nullable       bool     `json:"nullable"`
	Active         bool     `json:"active"`
	ReadOnly       bool     `json:"read_only"`
	Options        []string `json:"options,omitempty"`
	RelationTarget string   `json:"relation_target,omitempty"`
	DefaultValue   string   `json:"default_value,omitempty"`
}

// FindObject and FindField resolve only IDs from the verified snapshot.
func (s SchemaSnapshot) FindObject(id uuid.UUID) *MetadataObject {
	for i := range s.Objects {
		if s.Objects[i].ID == id {
			return &s.Objects[i]
		}
	}
	return nil
}

func (s SchemaSnapshot) FindField(objectID, fieldID uuid.UUID) *MetadataField {
	object := s.FindObject(objectID)
	if object == nil {
		return nil
	}
	for i := range object.Fields {
		if object.Fields[i].ID == fieldID {
			return &object.Fields[i]
		}
	}
	return nil
}
