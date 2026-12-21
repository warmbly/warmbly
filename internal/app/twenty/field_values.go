package twenty

import (
	"encoding/json"
	"errors"
	"math"
	"math/big"
	"strconv"
	"strings"
	"time"
)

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

func exactNumber(value any) (json.Number, error) {
	var text string
	switch v := value.(type) {
	case json.Number:
		text = strings.TrimSpace(v.String())
	case string:
		text = strings.TrimSpace(v)
	case int:
		text = strconv.Itoa(v)
	case int64:
		text = strconv.FormatInt(v, 10)
	case float64:
		if math.IsNaN(v) || math.IsInf(v, 0) {
			return "", errors.New("number must be finite")
		}
		text = strconv.FormatFloat(v, 'f', -1, 64)
	default:
		return "", errors.New("value must be numeric")
	}
	if text == "" {
		return "", errors.New("number is required")
	}
	if _, ok := new(big.Rat).SetString(text); !ok {
		return "", errors.New("number is invalid")
	}
	return json.Number(text), nil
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

// LabelOrName returns the human label for a metadata field, falling back to its API name.
func (f MetadataField) LabelOrName() string {
	if strings.TrimSpace(f.Label) != "" {
		return f.Label
	}
	return f.Name
}
