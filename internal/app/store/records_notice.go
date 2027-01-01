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

// recordsNotice asks the workspace to let Warmbly manage the DNS of a domain whose records are missing, or says
// they are all in place. GraphKit decides when: after the records have been missing a while, then reminders, and
// "complete" only after a notice.
func (s *Service) recordsNotice(ctx context.Context, typ string, row *models.StoreDomain, dr *graphkit.DomainRecords) error {
	if row.Source != models.StoreDomainConnected {
		return nil
	}
	// A subdomain's DNS is its parent's, so that is the domain to change and the page to open.
	zone, target, cloudflare := row.Name, row.ID, dr.Domain.DNSProvider.CanConnectCloudflare()
	if p := dr.Domain.ParentDomain; p != nil && *p != "" {
		zone = *p
		parent, err := s.Repo.GetDomainByName(ctx, row.OrganizationID, *p)
		if err != nil {
			return err
		}
		if parent != nil {
			target = parent.ID
			if c := domainView(parent).Connection; c != nil && c.DNSProvider != nil {
				cloudflare = c.DNSProvider.Connect != nil && *c.DNSProvider.Connect == graphkit.ConnectionCloudflare
			}
		}
	}
	title, body := recordsNoticeText(typ, row.Name, zone, cloudflare, dr)
	if title == "" {
		return nil
	}
	connect := cloudflare && typ != graphkit.EventDomainRecordsComplete
	s.notifyMailboxes(ctx, row.OrganizationID, models.NotifDomainAuth, title, body, domainLink(target, connect), recordsGroup(typ, row.ID, dr))
	return nil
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

// recordsNoticeText never lists records to type in: Warmbly writes them once it manages the zone's DNS.
func recordsNoticeText(typ, name, zone string, cloudflare bool, dr *graphkit.DomainRecords) (title, body string) {
	if typ == graphkit.EventDomainRecordsComplete {
		return "The records for " + name + " are in place", "Every record " + name + " needs is in its DNS now. Mailboxes on it can be set up."
	}
	missing := 0
	for _, r := range dr.Records {
		if r.Status == "missing" {
			missing++
		}
	}
	if missing == 0 {
		return "", ""
	}
	if cloudflare {
		title = "Connect Cloudflare to finish setting up " + name
		if dr.Reminder > 0 {
			title = "Reminder: connect Cloudflare to finish setting up " + name
		}
		return title, "The DNS for " + zone + " is in Cloudflare. Connect your Cloudflare account in Warmbly, by signing in with Cloudflare or pasting an API token, " +
			"and Warmbly adds the records mailboxes on " + name + " need. It takes about a minute, and nothing else in your Cloudflare account changes."
	}
	title = "Change the nameservers of " + zone + " to finish setting up " + name
	if zone == name {
		title = "Change the nameservers of " + name + " to finish setting it up"
	}
	if dr.Reminder > 0 {
		title = "Reminder: c" + strings.TrimPrefix(title, "C")
	}
	return title, "Mailboxes on " + name + " need Warmbly to manage the DNS of " + zone + ". There are no records to add yourself.\n\n" +
		"1. Open " + zone + " in Warmbly and choose Change nameservers. The records it serves today are copied over.\n" +
		"2. Check that the copied records include the ones for your website and current mail.\n" +
		"3. Where you registered " + zone + ", replace its nameservers with the two Warmbly shows, within 48 hours.\n\n" +
		"Setup carries on by itself once the change is live."
}
