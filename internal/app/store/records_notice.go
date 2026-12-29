package store

import (
	"context"
	"fmt"
	"strings"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
)

// domainLink opens one domain on the domains page; connect opens its Cloudflare connection.
func domainLink(id uuid.UUID, connect bool) string {
	link := domainsLink + "&store_domain=" + id.String()
	if connect {
		link += "&connect=cloudflare"
	}
	return link
}

// recordsNotice tells the workspace which records its DNS provider still lacks, or that they are all in place.
// GraphKit decides when: after the records have been missing a while, a reminder at 24 and 72 hours, and
// "complete" only after a notice.
func (s *Service) recordsNotice(ctx context.Context, typ string, row *models.StoreDomain, dr *graphkit.DomainRecords) {
	if row.Source != models.StoreDomainConnected {
		return
	}
	title, body, connect := recordsNoticeText(typ, row.Name, dr)
	if title == "" {
		return
	}
	s.notifyMailboxes(ctx, row.OrganizationID, models.NotifDomainAuth, title, body, domainLink(row.ID, connect), recordsGroup(typ, row.ID, dr))
}

// recordsGroup is one notice's email group: shared by its recipients, never by a later reminder or the
// "complete" notice, so a digest window cannot fold them together and send only the first.
func recordsGroup(typ string, id uuid.UUID, dr *graphkit.DomainRecords) string {
	g := "store_domain_" + id.String() + "_records_complete"
	if typ != graphkit.EventDomainRecordsComplete {
		reminder := 0
		if dr != nil {
			reminder = dr.Reminder
		}
		g = fmt.Sprintf("store_domain_%s_records_needed_%d", id, reminder)
	}
	return g
}

func recordsNoticeText(typ, name string, dr *graphkit.DomainRecords) (title, body string, connect bool) {
	if typ == graphkit.EventDomainRecordsComplete {
		return "The records for " + name + " are in place", "Every record " + name + " needs is in its DNS now. Mailboxes on it can be set up.", false
	}
	var missing []graphkit.DNSRecord
	for _, r := range dr.Records {
		if r.Status == "missing" {
			missing = append(missing, r)
		}
	}
	if len(missing) == 0 {
		return "", "", false
	}
	n := fmt.Sprintf("%d DNS record", len(missing))
	if len(missing) != 1 {
		n += "s"
	}
	p := dr.Domain.DNSProvider
	if p.CanConnectCloudflare() {
		// Cloudflare: the workspace connects the account and Warmbly writes the records, so the notice asks
		// for that and lists nothing to type in. The records stay on the domain's page for anyone who wants them.
		title = "Connect Cloudflare to finish setting up " + name
		if dr.Reminder > 0 {
			title = "Reminder: connect Cloudflare to finish setting up " + name
		}
		return title, "The DNS for " + name + " is in Cloudflare. Connect your Cloudflare account in Warmbly, by signing in with Cloudflare or pasting an API token, " +
			"and Warmbly adds the " + n + " its mailboxes need. It takes about a minute, and nothing else in your Cloudflare account changes.", true
	}
	title = "Add " + n + " to finish setting up " + name
	if dr.Reminder > 0 {
		title = "Reminder: " + name + " still needs " + n
	}
	// A subdomain's records are typed into its parent's zone, so they are named as that zone names them.
	zone, label := name, ""
	if parent := dr.Domain.ParentDomain; parent != nil && strings.HasSuffix(name, "."+*parent) {
		zone, label = *parent, strings.TrimSuffix(name, "."+*parent)
	}
	var b strings.Builder
	switch {
	case label != "":
		b.WriteString("Add these records for " + name + " in the DNS for " + zone + ":")
	case p != nil:
		b.WriteString("Add these records for " + name + " at " + p.Name + ", where its DNS is hosted:")
	default:
		b.WriteString("Add these records at the DNS provider for " + name + ":")
	}
	b.WriteString("\n")
	for _, r := range missing {
		b.WriteString("\n" + r.Type + "  " + zoneRecordName(r.Name, label))
		if r.Priority != nil {
			fmt.Fprintf(&b, "  (priority %d)", *r.Priority)
		}
		b.WriteString("\n" + r.Content + "\n")
	}
	if label != "" {
		b.WriteString("\nNames are within " + zone + ", so " + label + " means " + name + ".")
	} else {
		b.WriteString("\n@ means " + name + " itself.")
	}
	if p != nil && p.HelpURL != nil {
		b.WriteString(" " + p.Name + "'s guide: " + *p.HelpURL)
	}
	return title, b.String(), connect
}

// zoneRecordName is a record name as the parent's zone has it: "@" is the subdomain's label, anything else
// sits under it. With no label the name is already the zone's.
func zoneRecordName(name, label string) string {
	switch {
	case label == "":
		return name
	case name == "" || name == "@":
		return label
	default:
		return name + "." + label
	}
}
