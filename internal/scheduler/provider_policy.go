package scheduler

import "github.com/warmbly/warmbly/internal/models"

// providerPolicy is which mailboxes may start one lead, from the campaign's
// provider rule for them or, without one, its ESP match mode.
type providerPolicy struct {
	// strict waits for a matching mailbox; otherwise matching ones only go first.
	strict bool
	// match is nil when every mailbox will do.
	match func(models.Email) bool
	// key names the group of leads sharing this policy; "" when match is nil.
	key string
}

func (p providerPolicy) allows(acct models.Email) bool { return p.match == nil || p.match(acct) }

// campaignProviderPolicy resolves the policy for a lead governed by ruleKey (""
// for no rule) whose ESP matching family is recipientESP ("" matches everyone).
func campaignProviderPolicy(c *models.Campaign, ruleKey, recipientESP string) providerPolicy {
	rule, key := c.ESPRules[ruleKey], "rule:"+ruleKey
	switch rule.Action {
	case models.ESPRuleAny, models.ESPRuleSkip:
		return providerPolicy{}
	case models.ESPRuleOnly:
		return providerPolicy{strict: true, match: rule.Selects, key: key}
	case models.ESPRulePrefer:
		return providerPolicy{match: rule.Selects, key: key}
	case models.ESPRuleNever:
		return providerPolicy{strict: true, match: func(a models.Email) bool { return !rule.Selects(a) }, key: key}
	}
	strict := c.ESPMatchMode == "strict"
	if (!strict && c.ESPMatchMode != "prefer") || recipientESP == "" {
		return providerPolicy{}
	}
	return providerPolicy{strict: strict, key: recipientESP, match: func(a models.Email) bool {
		esp := senderESP(a)
		// An smtp_imap mailbox has no known family: a wildcard under prefer, never the same provider under strict.
		return esp == recipientESP || (esp == "smtp_imap" && !strict)
	}}
}
