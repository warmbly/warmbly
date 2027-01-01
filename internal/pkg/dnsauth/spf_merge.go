package dnsauth

import (
	"fmt"
	"strings"
)

// spfDuplicateNote is how Summary, and so the stored auth_reason, names a domain with more than one SPF record.
const spfDuplicateNote = "SPF records found, and receivers accept only one per domain"

// SPFDuplicated reports whether a stored Summary says the domain publishes more than one SPF record.
func SPFDuplicated(summary string) bool {
	return strings.Contains(summary, spfDuplicateNote)
}

func spfDuplicateSummary(n int) string {
	return fmt.Sprintf("%d %s: combine them into a single record", n, spfDuplicateNote)
}

// spfMaxLookups is the DNS lookup limit of RFC 7208 section 4.6.4.
const spfMaxLookups = 10

// mergeSPF combines SPF records into one that allows every sender any of them allows, ending in the softest of
// their "all" terms. It returns "" for anything whose meaning could change in the merge, so a person decides.
func mergeSPF(records []string) string {
	softness := map[string]int{"-all": 0, "~all": 1, "?all": 2}
	terms, seen := []string{"v=spf1"}, map[string]bool{}
	lookups, all := 0, "-all"
	for _, record := range records {
		// A record with no "all" answers neutral for every other sender.
		ending := "?all"
		for _, term := range strings.Fields(record)[1:] {
			t := strings.ToLower(term)
			if t == "all" || t == "+all" {
				return ""
			}
			if _, ok := softness[t]; ok {
				ending = t
				break // RFC 7208 section 5.1: nothing after "all" is evaluated.
			}
			t = strings.TrimPrefix(t, "+")
			name, _, _ := strings.Cut(t, ":")
			name, _, _ = strings.Cut(name, "/")
			switch name {
			case "ip4", "ip6":
			case "include", "a", "mx", "ptr", "exists":
				if !seen[t] {
					lookups++
				}
			default:
				return "" // a modifier, a negative qualifier or an unknown term
			}
			if strings.Contains(t, "%") {
				return ""
			}
			if !seen[t] {
				seen[t] = true
				terms = append(terms, t)
			}
		}
		if softness[ending] > softness[all] {
			all = ending
		}
	}
	if len(terms) == 1 || lookups > spfMaxLookups {
		return ""
	}
	return strings.Join(append(terms, all), " ")
}
