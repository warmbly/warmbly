package dnsauth

import (
	"fmt"
	"net/netip"
	"strconv"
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

// spfMaxLookups is the DNS lookup limit of RFC 7208 section 4.6.4, which counts the records an include leads to.
const spfMaxLookups = 10

// mergeSPF combines SPF records into one that allows every sender any of them allows, ending in the softest of
// their "all" terms. It returns "" for anything whose meaning could change in the merge, a term that is not valid
// and a result past the lookup limit, so a person decides.
func mergeSPF(records []string, lookup lookupFunc) string {
	softness := map[string]int{"-all": 0, "~all": 1, "?all": 2}
	terms, seen := []string{"v=spf1"}, map[string]bool{}
	all := "-all"
	for _, record := range records {
		// A record with no "all" answers neutral for every other sender.
		ending := "?all"
		for _, term := range strings.Fields(record)[1:] {
			t := strings.ToLower(term)
			if _, ok := softness[t]; ok {
				ending = t
				break // RFC 7208 section 5.1: nothing after "all" is evaluated.
			}
			t = strings.TrimPrefix(t, "+")
			if !validSPFMechanism(t) {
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
	budget := spfMaxLookups
	if len(terms) == 1 || !spendSPFLookups(terms[1:], lookup, &budget) {
		return ""
	}
	return strings.Join(append(terms, all), " ")
}

// validSPFMechanism accepts a plain sender mechanism with well-formed arguments. Modifiers, macros, negative
// qualifiers, "+all" and unknown terms are refused.
func validSPFMechanism(t string) bool {
	if strings.ContainsAny(t, "%=") {
		return false
	}
	name, arg, hasArg := strings.Cut(t, ":")
	switch name {
	case "ip4", "ip6":
		addr, err := netip.ParseAddr(arg)
		if strings.Contains(arg, "/") {
			var prefix netip.Prefix
			prefix, err = netip.ParsePrefix(arg)
			addr = prefix.Addr()
		}
		return err == nil && addr.Is4() == (name == "ip4") && addr.Zone() == ""
	case "include", "exists":
		return spfDomain(arg)
	}
	host, cidr, hasCIDR := strings.Cut(t, "/")
	name, arg, hasArg = strings.Cut(host, ":")
	if (name != "a" && name != "mx" && name != "ptr") || (hasArg && !spfDomain(arg)) {
		return false
	}
	return !hasCIDR || (name != "ptr" && validDualCIDR(cidr))
}

// validDualCIDR reads what follows the first slash of a or mx: "24", "24//64" or "/64".
func validDualCIDR(s string) bool {
	four, six, hasSix := strings.Cut(s, "//")
	if !hasSix {
		four, six, hasSix = strings.Cut(s, "/")
		if hasSix && four != "" {
			return false
		}
	}
	within := func(v string, most int) bool {
		n, err := strconv.Atoi(v)
		return err == nil && n >= 0 && n <= most && strconv.Itoa(n) == v
	}
	return (four == "" && hasSix || within(four, 32)) && (!hasSix || within(six, 128))
}

func spfDomain(s string) bool {
	s = strings.TrimSuffix(s, ".")
	if len(s) > 253 || !strings.Contains(s, ".") {
		return false
	}
	for _, label := range strings.Split(s, ".") {
		if label == "" || len(label) > 63 || strings.Trim(label, "abcdefghijklmnopqrstuvwxyz0123456789-_") != "" {
			return false
		}
	}
	return true
}

// spendSPFLookups takes the DNS lookups the terms cost, nested records included, from budget. It reports false
// when they do not fit or cannot be counted.
func spendSPFLookups(terms []string, lookup lookupFunc, budget *int) bool {
	for _, term := range terms {
		t := strings.TrimLeft(strings.ToLower(term), "+-~?")
		name, target, _ := strings.Cut(t, ":")
		name, _, _ = strings.Cut(name, "/")
		if rest, ok := strings.CutPrefix(t, "redirect="); ok {
			name, target = "redirect", rest
		}
		switch name {
		case "a", "mx", "ptr", "exists", "include", "redirect":
		default:
			continue
		}
		if *budget--; *budget < 0 {
			return false
		}
		if name != "include" && name != "redirect" {
			continue
		}
		if !spfDomain(target) {
			return false
		}
		txts, transient := lookup(target)
		var nested []string
		for _, txt := range txts {
			if isSPF(txt) {
				nested = append(nested, txt)
			}
		}
		if transient || len(nested) != 1 || !spendSPFLookups(strings.Fields(nested[0])[1:], lookup, budget) {
			return false
		}
	}
	return true
}
