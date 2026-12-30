package advisor

import (
	"fmt"
	"math"

	"golang.org/x/net/publicsuffix"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/freemail"
	"github.com/warmbly/warmbly/internal/pkg/mailhost"
	"github.com/warmbly/warmbly/internal/repository"
)

// deliveryPathDetectors cover what decides placement around a mailbox rather
// than in it: how its warmup leaves Google, how many mailboxes share its
// domain, and the filter its own domain runs.
func deliveryPathDetectors() []Detector {
	return []Detector{
		{
			Key:      "gmail_full_access_missing",
			Category: models.AdvisorCategoryDeliverability,
			About:    "Google mailboxes whose warmup still goes out through the Gmail API because full mail access is not on record for their sign-in, or Google is not accepting it for their domain's delegation entry. With it, warmup goes out over smtp.gmail.com the way a mail client sends. Better access removes a disadvantage; it does not guarantee inbox placement.",
			Run:      detectGmailFullAccessMissing,
		},
		{
			Key:      "crowded_domain_spam",
			Category: models.AdvisorCategoryDeliverability,
			About:    "One registered domain, its subdomains included, that carries many mailboxes and is landing in spam at Google, Microsoft and Yahoo. Providers weigh the domain's reputation, so the mailboxes on it share the result. Many mailboxes alone is not flagged; the spam placement is what raises it.",
			Run:      detectCrowdedDomainSpam,
		},
		{
			Key:      "recipient_filter_strict",
			Category: models.AdvisorCategoryDeliverability,
			About:    "A mailbox domain at Google or Microsoft that junks far more incoming warmup than the same senders see at the provider's other domains. That points at the domain's own anti-spam policy, which can catch replies from real people too. It says nothing about how the domain's outgoing mail lands.",
			Run:      detectStrictRecipientFilter,
		},
	}
}

// domainGroup is the mailboxes of one workspace on one domain. The first
// one is where the finding links to; the domain is its identity.
type domainGroup struct {
	domain    string
	mailboxes []repository.AdvisorMailbox
}

// groupByDomain keeps snapshot order. key returns "" to leave a mailbox out.
func groupByDomain(mailboxes []repository.AdvisorMailbox, key func(repository.AdvisorMailbox) string) []domainGroup {
	index := map[string]int{}
	var out []domainGroup
	for _, m := range mailboxes {
		k := key(m)
		if k == "" {
			continue
		}
		i, ok := index[k]
		if !ok {
			i = len(out)
			index[k] = i
			out = append(out, domainGroup{domain: k})
		}
		out[i].mailboxes = append(out[i].mailboxes, m)
	}
	return out
}

// registeredDomain is the domain providers attach reputation to: mail.acme.com
// and acme.com are both acme.com.
func registeredDomain(m repository.AdvisorMailbox) string {
	domain := models.EmailDomain(m.Email)
	if root, err := publicsuffix.EffectiveTLDPlusOne(domain); err == nil {
		return root
	}
	return domain
}

func detectGmailFullAccessMissing(s *repository.AdvisorSnapshot) []Finding {
	out := []Finding{}
	for _, method := range []string{models.MailAuthDelegated, models.MailAuthOAuth} {
		groups := groupByDomain(s.Mailboxes, func(m repository.AdvisorMailbox) string {
			// A sign-in recorded with full access is on the API for another reason, which a reconnect does not fix.
			if m.AuthMethod != method || m.Status != "active" || !m.WarmupActive || m.CloudOwnsWarmup || m.GoogleFullAccess {
				return ""
			}
			// An API send whose Message-ID could not be read back looks like SMTP, so a few do not prove access.
			if m.WarmupViaAPI7d < minAPISendsForAccess || rate(m.WarmupViaSMTP7d, m.WarmupViaAPI7d+m.WarmupViaSMTP7d) >= smtpShareProvesAccess {
				return ""
			}
			return models.EmailDomain(m.Email)
		})
		for _, g := range groups {
			first := g.mailboxes[0]
			count := plural(len(g.mailboxes), "mailbox", "mailboxes")
			f := Finding{
				Key:         "gmail_full_access_missing",
				GroupTitle:  "{count} domains send Google warmup without full mail access",
				Category:    models.AdvisorCategoryDeliverability,
				Severity:    models.AdvisorMedium,
				Surface:     models.AdvisorSurfaceMailboxes,
				EntityType:  "email_account",
				EntityID:    ref(first.ID),
				EntityLabel: g.domain,
				Identity:    method + ":" + g.domain,
				Impact:      clampImpact(40 + len(g.mailboxes)),
				Title:       fmt.Sprintf("Warmup from %s on %s is not using full mail access", count, g.domain),
				Evidence: map[string]any{
					"domain":        g.domain,
					"mailboxes":     len(g.mailboxes),
					"sign_in":       method,
					"missing_scope": models.GoogleFullMailScope,
				},
			}
			const why = "So their warmup goes out through the Gmail API. With full mail access it goes out over smtp.gmail.com, the way a mail client sends, and warmup sent that way has landed in Gmail's spam folder less often across the pool."
			if method == models.MailAuthDelegated {
				f.Detail = fmt.Sprintf("The Google mailboxes on %s (%d here) connect through a domain-wide delegation entry, and Google is not accepting full mail access for them. Most often the entry does not list it. %s", g.domain, len(g.mailboxes), why)
				f.Remedy = "Have a super admin of the domain add one scope to the existing delegation entry. Nothing has to be reconnected, and the mailboxes keep working throughout."
				f.Steps = []string{
					"Sign in to admin.google.com as a super admin of the domain.",
					"Open Security, then Access and data control, then API controls, then Manage domain-wide delegation.",
					"Find the entry with Warmbly's Client ID and choose Edit.",
					"Add the scope below next to the ones already listed. Leave the existing scopes in place; the grant stops working without them.",
					"Save. Google can take up to a day to apply it, and Warmbly tries again within about six hours of that.",
					"If the scope is already listed, check that IMAP access is turned on for users under Apps, Google Workspace, Gmail, End User Access.",
				}
				f.Snippets = []models.AdvisorSnippet{{Label: "Scope to add", Value: models.GoogleFullMailScope}}
			} else {
				f.Detail = fmt.Sprintf("The Google mailboxes on %s (%d here) have no full mail access on record, usually because they signed in before Warmbly asked for it. %s", g.domain, len(g.mailboxes), why)
				f.Remedy = "Reconnect with Google and leave full mail access ticked. History, campaigns and warmup progress stay as they are."
				f.Steps = []string{
					"Open Accounts and choose one of the mailboxes on this domain.",
					"In its Sign-in section choose Reconnect with Google, and sign in as that mailbox.",
					"On Google's permission screen, leave full mail access ticked.",
					"Repeat for any other mailbox on the domain.",
					"If a reconnected mailbox still shows here after a week, ask the domain's administrator whether IMAP access is turned off for it.",
				}
			}
			out = append(out, f)
		}
	}
	return out
}

func detectCrowdedDomainSpam(s *repository.AdvisorSnapshot) []Finding {
	out := []Finding{}
	groups := groupByDomain(s.Mailboxes, func(m repository.AdvisorMailbox) string {
		if m.Status != "active" {
			return ""
		}
		// A free address shares its provider's domain with everyone on it.
		root := registeredDomain(m)
		if mailhost.SharedProvider(root) || freemail.IsDomain(root) {
			return ""
		}
		return root
	})
	for _, g := range groups {
		if len(g.mailboxes) < crowdedDomainMailboxes {
			continue
		}
		var p models.WarmupPlacementEvidence
		hosts := map[string]struct{}{}
		cold := false
		for _, m := range g.mailboxes {
			p.MajorDelivered += m.WarmupPlacement.MajorDelivered
			p.MajorSpam += m.WarmupPlacement.MajorSpam
			hosts[models.EmailDomain(m.Email)] = struct{}{}
			cold = cold || m.SendingCold()
		}
		r, delivered := p.Judged()
		if delivered < crowdedDomainMinDeliveries || r < spamPlacementWarn {
			continue
		}
		severity := models.AdvisorMedium
		if r >= spamPlacementSlowdown {
			severity = models.AdvisorHigh
		}
		spread := ""
		if len(hosts) > 1 {
			spread = fmt.Sprintf(" They are spread over %d domains and subdomains, but providers weigh the registered domain, so splitting it further does not separate them.", len(hosts))
		}
		out = append(out, Finding{
			Key:         "crowded_domain_spam",
			GroupTitle:  "{count} domains with many mailboxes are landing in spam",
			Category:    models.AdvisorCategoryDeliverability,
			Severity:    severity,
			Surface:     models.AdvisorSurfaceDeliverability,
			EntityType:  "email_account",
			EntityID:    ref(g.mailboxes[0].ID),
			EntityLabel: g.domain,
			Identity:    "domain:" + g.domain,
			Impact:      clampImpact(45 + int(r)),
			Title:       fmt.Sprintf("%s carries %d mailboxes and lands in spam %s of the time", g.domain, len(g.mailboxes), pct(r)),
			Detail: fmt.Sprintf(
				"Over the last 7 days %d of %d warmup messages from the %d mailboxes on %s delivered at Google, Microsoft and Yahoo went to spam. Mailboxes on one domain share its reputation, so each one's mail affects the rest.%s",
				p.MajorSpam, p.MajorDelivered, len(g.mailboxes), g.domain, spread),
			Remedy: "Stop adding mailboxes to this domain and send less through it until placement recovers. Run new mailboxes on another domain, a few to each.",
			Steps: []string{
				"Do not connect more mailboxes on this domain or on its subdomains.",
				"Pick the mailboxes that matter most and take the others out of campaigns, so the domain sends less in total.",
				"Leave warmup running on the mailboxes you keep, without raising its volume.",
				"Set up new mailboxes on a separate registered domain, around five or fewer on each, and warm them before they send cold mail.",
				"Watch the domain's placement on Deliverability before giving it more volume.",
			},
			Evidence: map[string]any{
				"domain":                      g.domain,
				"mailboxes":                   len(g.mailboxes),
				"domains_and_subdomains":      len(hosts),
				"major_provider_spam_7d":      p.MajorSpam,
				"major_provider_delivered_7d": p.MajorDelivered,
				"spam_placement_percent":      band(r),
				"currently_sending_cold":      cold,
			},
		})
	}
	return out
}

func detectStrictRecipientFilter(s *repository.AdvisorSnapshot) []Finding {
	out := []Finding{}
	groups := groupByDomain(s.Mailboxes, func(m repository.AdvisorMailbox) string {
		if m.Status != "active" || m.StrictDomainDelivered <= 0 {
			return ""
		}
		return models.EmailDomain(m.Email)
	})
	for _, g := range groups {
		m := g.mailboxes[0]
		junked := rate(m.StrictDomainSpam, m.StrictDomainDelivered)
		// Whole messages, so every number shown is in the evidence that refreshes the copy.
		expectedSpam := int(math.Round(m.StrictDomainExpectedSpam))
		expected := rate(expectedSpam, m.StrictDomainDelivered)
		provider := models.WarmupRecipientGroupLabel(m.StrictDomainGroup)
		steps := []string{
			"Ask whoever administers mail for this domain to open its inbound anti-spam settings.",
			"Look through the junk folder and quarantine for replies or messages from real people, and report wrongly junked ones to the provider.",
			"Look for rules stricter than the provider's defaults and relax the ones nobody needs. Do not turn spam filtering off.",
		}
		switch m.StrictDomainGroup {
		case models.WarmupRecipientMicrosoft:
			steps[0] = "Ask a Microsoft 365 administrator to open security.microsoft.com, then Email & collaboration, Policies & rules, Threat policies, Anti-spam."
			steps[2] = "In the inbound policy, compare the bulk email threshold and the Mark as spam options with Microsoft's defaults, check Exchange mail flow rules that raise the spam score, and relax what nobody needs. Do not turn spam filtering off."
		case models.WarmupRecipientGoogle:
			steps[0] = "Ask a Google Workspace administrator to open admin.google.com, then Apps, Google Workspace, Gmail, Spam, phishing and malware."
			steps[2] = "Check for aggressive spam filtering and for compliance or routing rules that send mail to spam, and relax what nobody needs. Do not turn spam filtering off."
		}
		out = append(out, Finding{
			Key:         "recipient_filter_strict",
			GroupTitle:  "{count} domains junk far more incoming mail than usual",
			Category:    models.AdvisorCategoryDeliverability,
			Severity:    models.AdvisorMedium,
			Surface:     models.AdvisorSurfaceDeliverability,
			EntityType:  "email_account",
			EntityID:    ref(m.ID),
			EntityLabel: g.domain,
			Identity:    "domain:" + g.domain,
			Impact:      clampImpact(35 + int(junked)),
			Title:       fmt.Sprintf("%s junks %s of the warmup mail it receives", g.domain, pct(junked)),
			Detail: fmt.Sprintf(
				"In the last 7 days %s put %s of incoming warmup mail in junk. The same senders had about %s junked at other %s domains, so the difference comes from this domain's own filter. Replies from prospects can end up in junk the same way.",
				g.domain, pct(junked), pct(expected), provider),
			Remedy: "Have the domain's mail administrator review its inbound anti-spam policy. This is about mail you receive; it does not affect how your own mail lands.",
			Steps:  steps,
			Evidence: map[string]any{
				"domain":                  g.domain,
				"provider":                provider,
				"delivered_7d":            m.StrictDomainDelivered,
				"junked_7d":               m.StrictDomainSpam,
				"expected_junked_7d":      expectedSpam,
				"junked_percent":          band(junked),
				"expected_junked_percent": band(expected),
				"window_days":             7,
			},
		})
	}
	return out
}
