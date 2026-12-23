package models

import (
	"database/sql/driver"
	"encoding/json"
	"fmt"
	"slices"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/pkg/mailhost"
)

// ESPRuleAction is what a campaign does with leads on one recipient provider.
type ESPRuleAction string

const (
	// ESPRuleDefault follows the campaign's esp_match_mode.
	ESPRuleDefault ESPRuleAction = "default"
	// ESPRuleAny lets every mailbox start the lead, whatever the match mode.
	ESPRuleAny ESPRuleAction = "any"
	// ESPRulePrefer uses the selected senders first and any mailbox when none is free.
	ESPRulePrefer ESPRuleAction = "prefer"
	// ESPRuleOnly waits for one of the selected senders.
	ESPRuleOnly ESPRuleAction = "only"
	// ESPRuleNever keeps the selected senders away from the lead.
	ESPRuleNever ESPRuleAction = "never"
	// ESPRuleSkip leaves the lead out of the campaign.
	ESPRuleSkip ESPRuleAction = "skip"
)

// SelectsSenders reports whether the action reads the rule's senders and mailboxes.
func (a ESPRuleAction) SelectsSenders() bool {
	return a == ESPRulePrefer || a == ESPRuleOnly || a == ESPRuleNever
}

// The provider families a rule may name beside a concrete mail_host. They are not
// contacts.esp_provider's values: "gmail" and "outlook" are the consumer hosts here.
const (
	ESPFamilyGoogle    = "google"
	ESPFamilyMicrosoft = "microsoft"
	ESPFamilyOther     = "other"
)

// ESPFamilies lists the families in display order.
var ESPFamilies = []string{ESPFamilyGoogle, ESPFamilyMicrosoft, ESPFamilyOther}

// ESPRuleFamily is the family a host falls under when it has no rule of its own.
func ESPRuleFamily(h mailhost.Host) string {
	switch {
	case h.Google():
		return ESPFamilyGoogle
	case h.Microsoft():
		return ESPFamilyMicrosoft
	}
	return ESPFamilyOther
}

// ESPRule is one recipient provider's rule.
type ESPRule struct {
	Action ESPRuleAction `json:"action"`
	// Senders are the sending providers the action applies to: families or mail_host values.
	Senders []string `json:"senders,omitempty"`
	// Mailboxes are single mailboxes the action applies to, added to Senders.
	Mailboxes []uuid.UUID `json:"mailboxes,omitempty"`
	// DailyLimit caps this campaign's emails a day to the provider; 0 is no cap.
	DailyLimit int `json:"daily_limit,omitempty"`
}

// Selects reports whether the rule names this mailbox, by id or by its provider.
func (r ESPRule) Selects(e Email) bool {
	if slices.Contains(r.Mailboxes, e.ID) {
		return true
	}
	h := mailhost.ForMailbox(e.MailHost, e.Provider, e.Email)
	return slices.Contains(r.Senders, ESPRuleFamily(h)) || (h != mailhost.Unknown && slices.Contains(r.Senders, string(h)))
}

// ESPRules maps a recipient provider (a family or a mail_host) to its rule. A
// host's own rule replaces its family's, and a lead with neither has no rule.
type ESPRules map[string]ESPRule

// ForHost is the rule that governs a recipient host, and the key it sits under.
func (r ESPRules) ForHost(h mailhost.Host) (string, ESPRule, bool) {
	for _, key := range []string{string(h), ESPRuleFamily(h)} {
		if rule, ok := r[key]; ok && key != "" {
			return key, rule, true
		}
	}
	return "", ESPRule{}, false
}

// HasDailyLimit reports whether any rule caps its provider.
func (r ESPRules) HasDailyLimit() bool {
	for _, rule := range r {
		if rule.DailyLimit > 0 {
			return true
		}
	}
	return false
}

// MailboxIDs lists every mailbox the rules name, once each.
func (r ESPRules) MailboxIDs() []uuid.UUID {
	out := []uuid.UUID{}
	for _, rule := range r {
		for _, id := range rule.Mailboxes {
			if !slices.Contains(out, id) {
				out = append(out, id)
			}
		}
	}
	return out
}

// WithoutMailboxes drops the single mailboxes, for a copy into a workspace that
// does not have them. A rule left with nobody selected falls back to default.
func (r ESPRules) WithoutMailboxes() ESPRules {
	out := make(ESPRules, len(r))
	for key, rule := range r {
		rule.Mailboxes = nil
		if rule.Action.SelectsSenders() && len(rule.Senders) == 0 {
			rule.Action = ESPRuleDefault
		}
		out[key] = rule
	}
	return out
}

// Value implements driver.Valuer; no rules is an empty object, never NULL.
func (r ESPRules) Value() (driver.Value, error) {
	if len(r) == 0 {
		return "{}", nil
	}
	b, err := json.Marshal(map[string]ESPRule(r))
	return string(b), err
}

// Scan implements sql.Scanner.
func (r *ESPRules) Scan(src any) error {
	var b []byte
	switch v := src.(type) {
	case nil:
	case []byte:
		b = v
	case string:
		b = []byte(v)
	default:
		return fmt.Errorf("ESPRules: unsupported scan type %T", src)
	}
	out := ESPRules{}
	if len(b) > 0 {
		if err := json.Unmarshal(b, &out); err != nil {
			return err
		}
	}
	*r = out
	return nil
}
