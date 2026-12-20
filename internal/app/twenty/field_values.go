package twenty

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"math/big"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
)

// FieldValue is deliberately presence-aware. An omitted value is not the same
// as an explicit null, empty string, zero, or false.
type FieldValue struct {
	Present bool
	Null    bool
	Value   any
}

// CurrencyAmount models Twenty's {amountMicros, currencyCode} composite.
type CurrencyAmount struct {
	AmountMicros int64  `json:"amountMicros"`
	CurrencyCode string `json:"currencyCode"`
}

// RichTextV2 models Twenty's bodyV2 {markdown, tiptap, blocknote} composite.
type RichTextV2 struct {
	Markdown  string `json:"markdown,omitempty"`
	Tiptap    string `json:"tiptap,omitempty"`
	Blocknote string `json:"blocknote,omitempty"`
}

// EncodeFieldValue validates one explicitly supported Twenty scalar or composite field.
// Unsupported rich, relation, formula, file and multi-select fields are refused.
func EncodeFieldValue(field MetadataField, value FieldValue) (json.RawMessage, error) {
	if !value.Present {
		return nil, nil
	}
	if value.Null {
		if !field.IsNullable {
			return nil, fmt.Errorf("field %s is not nullable", field.Name)
		}
		return json.RawMessage("null"), nil
	}

	switch strings.ToUpper(strings.TrimSpace(field.Type)) {
	case "TEXT", "EMAIL", "PHONE":
		s, ok := value.Value.(string)
		if !ok {
			return nil, fmt.Errorf("field %s expects text", field.Name)
		}
		return json.Marshal(s)
	case "LINKS":
		switch v := value.Value.(type) {
		case PersonLinks:
			return json.Marshal(v)
		case *PersonLinks:
			if v == nil {
				return json.RawMessage("null"), nil
			}
			return json.Marshal(v)
		case string:
			return json.Marshal(PersonLinks{PrimaryLinkURL: strings.TrimSpace(v)})
		default:
			return nil, fmt.Errorf("field %s expects links composite or URL string", field.Name)
		}
	case "RICH_TEXT_V2":
		switch v := value.Value.(type) {
		case RichTextV2:
			return json.Marshal(RichTextV2{Markdown: v.Markdown})
		case *RichTextV2:
			if v == nil {
				return json.RawMessage("null"), nil
			}
			return json.Marshal(RichTextV2{Markdown: v.Markdown})
		case string:
			return json.Marshal(RichTextV2{Markdown: v})
		default:
			return nil, fmt.Errorf("field %s expects rich text", field.Name)
		}
	case "UUID":
		s, ok := value.Value.(string)
		if !ok {
			return nil, fmt.Errorf("field %s expects UUID string", field.Name)
		}
		id, err := uuid.Parse(strings.TrimSpace(s))
		if err != nil || id == uuid.Nil {
			return nil, fmt.Errorf("field %s expects a valid nonzero UUID", field.Name)
		}
		return json.Marshal(id.String())
	case "BOOLEAN":
		b, ok := value.Value.(bool)
		if !ok {
			return nil, fmt.Errorf("field %s expects boolean", field.Name)
		}
		return json.Marshal(b)
	case "NUMBER", "RATING":
		n, err := exactNumber(value.Value)
		if err != nil {
			return nil, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return json.Marshal(n)
	case "CURRENCY":
		cur, err := encodeCurrencyValue(value.Value)
		if err != nil {
			return nil, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return json.Marshal(cur)
	case "DATE":
		d, err := parseCalendarDate(value.Value)
		if err != nil {
			return nil, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return json.Marshal(d)
	case "DATE_TIME", "DATETIME":
		t, err := parseTime(value.Value)
		if err != nil {
			return nil, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return json.Marshal(t.UTC().Format(time.RFC3339Nano))
	case "SELECT", "SINGLE_SELECT":
		s, ok := value.Value.(string)
		if !ok || strings.TrimSpace(s) == "" {
			return nil, fmt.Errorf("field %s expects a non-empty option key", field.Name)
		}
		if len(field.Options) > 0 && !field.HasActiveOption(s) {
			return nil, fmt.Errorf("field %s option %q is not an active option", field.Name, s)
		}
		return json.Marshal(s)
	default:
		return nil, fmt.Errorf("field %s has unsupported type %q", field.Name, field.Type)
	}
}

// DecodeFieldValue decodes a raw JSON value from Twenty according to field metadata.
func DecodeFieldValue(field MetadataField, raw json.RawMessage) (FieldValue, error) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return FieldValue{Present: false}, nil
	}
	if trimmed == "null" {
		return FieldValue{Present: true, Null: true}, nil
	}
	switch strings.ToUpper(strings.TrimSpace(field.Type)) {
	case "TEXT", "EMAIL", "PHONE", "SELECT", "SINGLE_SELECT":
		var s string
		if err := json.Unmarshal(raw, &s); err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return FieldValue{Present: true, Value: s}, nil
	case "LINKS":
		var links PersonLinks
		if err := json.Unmarshal(raw, &links); err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return FieldValue{Present: true, Value: links}, nil
	case "RICH_TEXT_V2":
		var rt RichTextV2
		if err := json.Unmarshal(raw, &rt); err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return FieldValue{Present: true, Value: rt}, nil
	case "UUID":
		var s string
		if err := json.Unmarshal(raw, &s); err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		id, err := uuid.Parse(strings.TrimSpace(s))
		if err != nil {
			return FieldValue{}, fmt.Errorf("field %s: invalid uuid", field.Name)
		}
		return FieldValue{Present: true, Value: id.String()}, nil
	case "BOOLEAN":
		var b bool
		if err := json.Unmarshal(raw, &b); err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return FieldValue{Present: true, Value: b}, nil
	case "NUMBER", "RATING":
		var n json.Number
		if err := json.Unmarshal(raw, &n); err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return FieldValue{Present: true, Value: n}, nil
	case "CURRENCY":
		cur, err := DecodeCurrencyJSON(raw)
		if err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return FieldValue{Present: true, Value: cur}, nil
	case "DATE":
		var s string
		if err := json.Unmarshal(raw, &s); err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		d, err := parseCalendarDate(s)
		if err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return FieldValue{Present: true, Value: d}, nil
	case "DATE_TIME", "DATETIME":
		var s string
		if err := json.Unmarshal(raw, &s); err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		t, err := parseTime(s)
		if err != nil {
			return FieldValue{}, fmt.Errorf("field %s: %w", field.Name, err)
		}
		return FieldValue{Present: true, Value: t.UTC().Format(time.RFC3339Nano)}, nil
	default:
		return FieldValue{}, fmt.Errorf("field %s has unsupported type %q", field.Name, field.Type)
	}
}

// MajorToMicros converts decimal major currency units (or numeric values) to exact integer millionths.
func MajorToMicros(major any) (int64, error) {
	n, err := exactNumber(major)
	if err != nil {
		return 0, err
	}
	rat, ok := new(big.Rat).SetString(string(n))
	if !ok {
		return 0, errors.New("invalid decimal currency amount")
	}
	scaled := new(big.Rat).Mul(rat, big.NewRat(1_000_000, 1))
	if !scaled.IsInt() {
		return 0, errors.New("currency amount has fractional micros")
	}
	num := scaled.Num()
	if !num.IsInt64() {
		return 0, errors.New("currency amount overflows int64 micros")
	}
	return num.Int64(), nil
}

// MicrosToMajor converts integer micros to float64 major units for Warmbly's local Deal.Value.
func MicrosToMajor(micros int64) float64 {
	return float64(micros) / 1_000_000.0
}

// DecodeCurrencyJSON parses Twenty's currency composite, accepting both integer JSON
// numbers and quoted integer strings for amountMicros.
func DecodeCurrencyJSON(raw json.RawMessage) (CurrencyAmount, error) {
	var wire struct {
		AmountMicros json.RawMessage `json:"amountMicros"`
		CurrencyCode string          `json:"currencyCode"`
	}
	if err := json.Unmarshal(raw, &wire); err != nil {
		return CurrencyAmount{}, err
	}
	code := strings.ToUpper(strings.TrimSpace(wire.CurrencyCode))
	if len(code) != 3 {
		return CurrencyAmount{}, errors.New("currencyCode must be a 3-letter code")
	}
	micros, err := parseMicrosRaw(wire.AmountMicros)
	if err != nil {
		return CurrencyAmount{}, err
	}
	return CurrencyAmount{AmountMicros: micros, CurrencyCode: code}, nil
}

func parseMicrosRaw(raw json.RawMessage) (int64, error) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return 0, errors.New("amountMicros is required")
	}
	if strings.HasPrefix(trimmed, "\"") {
		var s string
		if err := json.Unmarshal(raw, &s); err != nil {
			return 0, errors.New("invalid quoted amountMicros")
		}
		trimmed = strings.TrimSpace(s)
	}
	v, err := strconv.ParseInt(trimmed, 10, 64)
	if err != nil {
		return 0, errors.New("amountMicros must be an exact integer")
	}
	return v, nil
}

func encodeCurrencyValue(val any) (CurrencyAmount, error) {
	switch v := val.(type) {
	case CurrencyAmount:
		code := strings.ToUpper(strings.TrimSpace(v.CurrencyCode))
		if len(code) != 3 {
			return CurrencyAmount{}, errors.New("currencyCode is required")
		}
		return CurrencyAmount{AmountMicros: v.AmountMicros, CurrencyCode: code}, nil
	case *CurrencyAmount:
		if v == nil {
			return CurrencyAmount{}, errors.New("currency amount is nil")
		}
		return encodeCurrencyValue(*v)
	case map[string]any:
		raw, err := json.Marshal(v)
		if err != nil {
			return CurrencyAmount{}, err
		}
		return DecodeCurrencyJSON(raw)
	default:
		micros, err := MajorToMicros(val)
		if err != nil {
			return CurrencyAmount{}, err
		}
		return CurrencyAmount{AmountMicros: micros, CurrencyCode: "USD"}, nil
	}
}

func (f MetadataField) HasActiveOption(val string) bool {
	for _, opt := range f.Options {
		if opt.Value == val {
			if opt.IsActive != nil && !*opt.IsActive {
				return false
			}
			return true
		}
	}
	return false
}

func exactNumber(value any) (json.Number, error) {
	var text string
	switch v := value.(type) {
	case json.Number:
		text = string(v)
	case string:
		text = strings.TrimSpace(v)
	case int:
		text = strconv.Itoa(v)
	case int64:
		text = strconv.FormatInt(v, 10)
	case float64:
		if math.IsNaN(v) || math.IsInf(v, 0) {
			return "", errors.New("number is not finite")
		}
		text = strconv.FormatFloat(v, 'f', -1, 64)
	default:
		return "", errors.New("number is invalid")
	}
	if text == "" {
		return "", errors.New("number is invalid")
	}
	if _, ok := new(big.Rat).SetString(text); !ok {
		return "", errors.New("number is invalid")
	}
	return json.Number(text), nil
}

func parseCalendarDate(value any) (string, error) {
	s, ok := value.(string)
	if !ok || strings.TrimSpace(s) == "" {
		return "", errors.New("calendar date is invalid")
	}
	s = strings.TrimSpace(s)
	if t, err := time.Parse("2006-01-02", s); err == nil {
		return t.Format("2006-01-02"), nil
	}
	if t, err := parseTime(s); err == nil {
		return t.UTC().Format("2006-01-02"), nil
	}
	return "", errors.New("calendar date is invalid")
}

func parseTime(value any) (time.Time, error) {
	s, ok := value.(string)
	if !ok || strings.TrimSpace(s) == "" {
		return time.Time{}, errors.New("date-time is invalid")
	}
	for _, layout := range []string{time.RFC3339Nano, time.RFC3339, "2006-01-02"} {
		if t, err := time.Parse(layout, strings.TrimSpace(s)); err == nil {
			return t, nil
		}
	}
	return time.Time{}, errors.New("date-time is invalid")
}

// ValidateRequiredFields reports required writable fields without a usable
// default before a create is attempted.
func ValidateRequiredFields(fields []MetadataField, values map[string]FieldValue) []string {
	missing := make([]string, 0)
	for _, field := range fields {
		if field.IsNullable || len(field.DefaultValue) > 0 && string(field.DefaultValue) != "null" || !field.IsActive || field.IsUIReadOnly {
			continue
		}
		value, ok := values[field.Name]
		if !ok || !value.Present || value.Null {
			missing = append(missing, field.LabelOrName())
		}
	}
	return missing
}

func (f MetadataField) LabelOrName() string {
	if strings.TrimSpace(f.Label) != "" {
		return f.Label
	}
	return f.Name
}
