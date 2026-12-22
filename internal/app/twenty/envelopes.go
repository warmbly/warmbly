package twenty

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"

	"github.com/google/uuid"
)

// operationDescriptor defines one REST operation's response key and result shape.
// Twenty uses different keys for each operation, so callers must select a
// descriptor instead of searching a response for the first record-like value.
type operationVerb string

const (
	verbRead    operationVerb = "read"
	verbCreate  operationVerb = "create"
	verbUpdate  operationVerb = "update"
	verbDelete  operationVerb = "delete"
	verbRestore operationVerb = "restore"
	verbList    operationVerb = "list"
)

type operationDescriptor struct {
	Object        string
	Collection    string
	ReadKey       string
	CreateKey     string
	UpdateKey     string
	DeleteKey     string
	RestoreKey    string
	CollectionKey string
	ReadOnly      bool
}

func (d operationDescriptor) allows(v operationVerb) bool {
	if !d.ReadOnly {
		return true
	}
	return v == verbRead || v == verbList
}

func descriptor(object, collection string) operationDescriptor {
	return operationDescriptor{
		Object: object, Collection: collection,
		ReadKey: object, CreateKey: "create" + upperFirst(object),
		UpdateKey: "update" + upperFirst(object), DeleteKey: "delete" + upperFirst(object),
		RestoreKey: "restore" + upperFirst(object), CollectionKey: collection,
		ReadOnly: object == "workspaceMember",
	}
}

func upperFirst(value string) string {
	if value == "" {
		return value
	}
	if value[0] >= 'a' && value[0] <= 'z' {
		return string(value[0]-32) + value[1:]
	}
	return value
}

func decodeRecord(raw []byte, key string, expected uuid.UUID, out any) error {
	value, err := nestedDataValue(raw, key)
	if err != nil {
		return err
	}
	if len(value) == 0 || bytes.Equal(bytes.TrimSpace(value), []byte("null")) || value[0] == '[' {
		return errors.New("Twenty response did not contain one record")
	}
	if err := json.Unmarshal(value, out); err != nil {
		return errors.New("Twenty response contained an invalid record")
	}
	id, err := recordID(out)
	if err != nil {
		return err
	}
	if expected != uuid.Nil && id != expected {
		return errors.New("Twenty response record id did not match the requested record")
	}
	return nil
}

func decodeID(raw []byte, key string, expected uuid.UUID) error {
	value, err := nestedDataValue(raw, key)
	if err != nil {
		return err
	}
	if len(value) == 0 || bytes.Equal(bytes.TrimSpace(value), []byte("null")) || value[0] == '[' {
		return errors.New("Twenty response did not contain one deleted record")
	}
	var record struct {
		ID uuid.UUID `json:"id"`
	}
	if err := json.Unmarshal(value, &record); err != nil || record.ID == uuid.Nil {
		return errors.New("Twenty delete response did not contain a record id")
	}
	if expected != uuid.Nil && record.ID != expected {
		return errors.New("Twenty delete response id did not match the requested record")
	}
	return nil
}

func decodeCollection(raw []byte, key string, limit int, out any) (PageInfo, *int, error) {
	value, err := nestedDataValue(raw, key)
	if err != nil {
		return PageInfo{}, nil, err
	}
	if len(value) == 0 || bytes.Equal(bytes.TrimSpace(value), []byte("null")) || value[0] != '[' {
		return PageInfo{}, nil, errors.New("Twenty response did not contain a record list")
	}
	if limit > 0 {
		var count []json.RawMessage
		if err := json.Unmarshal(value, &count); err != nil || len(count) > limit {
			return PageInfo{}, nil, errors.New("Twenty response contained an oversized record list")
		}
	}
	if err := json.Unmarshal(value, out); err != nil {
		return PageInfo{}, nil, errors.New("Twenty response contained an invalid record list")
	}
	var envelope struct {
		PageInfo *struct {
			HasNextPage     *bool  `json:"hasNextPage"`
			HasPreviousPage bool   `json:"hasPreviousPage"`
			StartCursor     string `json:"startCursor,omitempty"`
			EndCursor       string `json:"endCursor,omitempty"`
		} `json:"pageInfo"`
		Total  *int            `json:"totalCount"`
		Errors json.RawMessage `json:"errors"`
	}
	if err := json.Unmarshal(raw, &envelope); err != nil || envelope.PageInfo == nil || envelope.PageInfo.HasNextPage == nil {
		return PageInfo{}, nil, errors.New("Twenty response did not contain a valid page envelope")
	}
	if hasProviderErrors(envelope.Errors) {
		return PageInfo{}, nil, errors.New("Twenty response did not contain a valid page envelope")
	}
	info := PageInfo{
		HasNextPage:     *envelope.PageInfo.HasNextPage,
		HasPreviousPage: envelope.PageInfo.HasPreviousPage,
		StartCursor:     envelope.PageInfo.StartCursor,
		EndCursor:       envelope.PageInfo.EndCursor,
	}
	if info.HasNextPage && info.EndCursor == "" {
		return PageInfo{}, nil, errors.New("Twenty response did not contain a continuation cursor")
	}
	return info, envelope.Total, nil
}

func hasProviderErrors(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return false
	}
	if trimmed[0] == '[' {
		var items []json.RawMessage
		if json.Unmarshal(trimmed, &items) == nil && len(items) == 0 {
			return false
		}
	}
	return true
}

func nestedDataValue(raw []byte, key string) (json.RawMessage, error) {
	var envelope struct {
		Data   map[string]json.RawMessage `json:"data"`
		Errors json.RawMessage            `json:"errors"`
	}
	if len(raw) == 0 || json.Unmarshal(raw, &envelope) != nil || envelope.Data == nil {
		return nil, errors.New("Twenty response did not contain a data object")
	}
	if hasProviderErrors(envelope.Errors) {
		return nil, errors.New("Twenty response contained provider errors")
	}
	value, ok := envelope.Data[key]
	if !ok {
		return nil, fmt.Errorf("Twenty response did not contain %s", key)
	}
	return value, nil
}

func recordID(value any) (uuid.UUID, error) {
	raw, err := json.Marshal(value)
	if err != nil {
		return uuid.Nil, errors.New("Twenty response record is invalid")
	}
	var record struct {
		ID uuid.UUID `json:"id"`
	}
	if json.Unmarshal(raw, &record) != nil || record.ID == uuid.Nil {
		return uuid.Nil, errors.New("Twenty response did not contain a record id")
	}
	return record.ID, nil
}
