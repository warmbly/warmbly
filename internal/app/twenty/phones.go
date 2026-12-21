package twenty

import (
	"strings"
	"unicode"
)

type callingCodeEntry struct {
	prefix  string
	country string
}

// callingCodeTable maps ITU calling code digits to default ISO 3166-1 alpha-2
// country codes, ordered longest-prefix first for deterministic matching.
var callingCodeTable = []callingCodeEntry{
	// 3-digit codes
	{"212", "MA"},
	{"234", "NG"},
	{"254", "KE"},
	{"351", "PT"},
	{"352", "LU"},
	{"353", "IE"},
	{"354", "IS"},
	{"358", "FI"},
	{"359", "BG"},
	{"370", "LT"},
	{"371", "LV"},
	{"372", "EE"},
	{"380", "UA"},
	{"385", "HR"},
	{"386", "SI"},
	{"420", "CZ"},
	{"421", "SK"},
	{"852", "HK"},
	{"886", "TW"},
	{"966", "SA"},
	{"971", "AE"},
	{"972", "IL"},
	// 2-digit codes
	{"20", "EG"},
	{"27", "ZA"},
	{"30", "GR"},
	{"31", "NL"},
	{"32", "BE"},
	{"33", "FR"},
	{"34", "ES"},
	{"36", "HU"},
	{"39", "IT"},
	{"40", "RO"},
	{"41", "CH"},
	{"43", "AT"},
	{"44", "GB"},
	{"45", "DK"},
	{"46", "SE"},
	{"47", "NO"},
	{"48", "PL"},
	{"49", "DE"},
	{"51", "PE"},
	{"52", "MX"},
	{"54", "AR"},
	{"55", "BR"},
	{"56", "CL"},
	{"57", "CO"},
	{"58", "VE"},
	{"60", "MY"},
	{"61", "AU"},
	{"62", "ID"},
	{"63", "PH"},
	{"64", "NZ"},
	{"65", "SG"},
	{"66", "TH"},
	{"81", "JP"},
	{"82", "KR"},
	{"84", "VN"},
	{"86", "CN"},
	{"90", "TR"},
	{"91", "IN"},
	{"92", "PK"},
	{"94", "LK"},
	{"98", "IR"},
	// 1-digit codes
	{"1", "US"},
	{"7", "RU"},
}

// parsePersonPhones normalizes a free-form phone string into Twenty's
// PersonPhones composite. Returns (PersonPhones{}, false) for empty or
// unparseable strings so callers can omit phones instead of failing with 400.
func parsePersonPhones(raw string) (PersonPhones, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return PersonPhones{}, false
	}

	hasPlus := strings.HasPrefix(trimmed, "+")
	var b strings.Builder
	b.Grow(len(trimmed))
	for _, r := range trimmed {
		if unicode.IsLetter(r) {
			return PersonPhones{}, false
		}
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	digits := b.String()
	if len(digits) < 7 || len(digits) > 15 {
		return PersonPhones{}, false
	}

	if hasPlus {
		for _, entry := range callingCodeTable {
			if !strings.HasPrefix(digits, entry.prefix) {
				continue
			}
			national := digits[len(entry.prefix):]
			if entry.prefix == "1" {
				if len(national) != 10 || national[0] < '2' || national[0] > '9' {
					return PersonPhones{}, false
				}
			} else if len(national) < 6 {
				return PersonPhones{}, false
			}
			return PersonPhones{
				PrimaryPhoneNumber:      national,
				PrimaryPhoneCountryCode: entry.country,
				PrimaryPhoneCallingCode: "+" + entry.prefix,
			}, true
		}
		return PersonPhones{}, false
	}

	// National 10-digit NANP number without leading '+'.
	if len(digits) == 10 && digits[0] >= '2' && digits[0] <= '9' {
		return PersonPhones{
			PrimaryPhoneNumber:      digits,
			PrimaryPhoneCountryCode: "US",
			PrimaryPhoneCallingCode: "+1",
		}, true
	}

	return PersonPhones{}, false
}

// formatPersonPhone reconstructs a single phone string from Twenty's
// PersonPhones composite, preserving the calling code prefix when present.
func formatPersonPhone(phones PersonPhones) string {
	num := strings.TrimSpace(phones.PrimaryPhoneNumber)
	if num == "" {
		return ""
	}
	calling := strings.TrimSpace(phones.PrimaryPhoneCallingCode)
	if calling != "" && !strings.HasPrefix(num, "+") {
		return calling + num
	}
	return num
}

// samePersonPhones compares two PersonPhones composites by normalized calling
// code and digits so equivalent representations do not trigger spurious updates.
func samePersonPhones(a, b PersonPhones) bool {
	return phoneDigits(formatPersonPhone(a)) == phoneDigits(formatPersonPhone(b))
}

func phoneDigits(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	return b.String()
}
