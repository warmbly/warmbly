package twenty

import (
	"errors"
	"strings"
)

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
