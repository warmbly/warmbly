package main

import (
	"net/http"

	"github.com/warmbly/warmbly/internal/cli/output"
)

// Every typed command in the CLI. One row per endpoint; the framework in
// resources.go turns each into a cobra command with its flags, help, request
// and table. Paths are /v1-relative and match internal/api/routes.go.

// Column helpers, so a table reads as a list of columns rather than a list of
// struct literals.
func col(header, path string) output.Column { return output.Column{Header: header, Path: path} }
func colf(header, path, format string) output.Column {
	return output.Column{Header: header, Path: path, Format: format}
}
func colt(header, path string, width int) output.Column {
	return output.Column{Header: header, Path: path, Truncate: width}
}

// Query flags every list endpoint shares.
var pageFlags = []flagSpec{
	{Name: "limit", Short: "L", Help: "How many to fetch (max 100)", Kind: flagInt, Query: true},
	{Name: "cursor", Help: "Opaque cursor from a previous page", Query: true},
}

func withPaging(extra ...flagSpec) []flagSpec {
	return append(append([]flagSpec{}, pageFlags...), extra...)
}

func resourceSpecs() []resource {
	out := []resource{}
	out = append(out, campaignSpec(), contactSpec(), suppressionSpec(), mailboxSpec(), inboxSpec(), storeSpec())
	out = append(out, segmentSpec(), templateSpec(), automationSpec(), formSpec())
	out = append(out, dealSpec(), pipelineSpec(), taskSpec())
	out = append(out, analyticsSpec(), placementSpec(), auditSpec(), advisorSpec())
	out = append(out, webhookSpec(), keySpec(), oauthAppSpec(), toolSpec())
	out = append(out, orgSpec(), teamSpec(), settingsSpec(), warmupRoutingSpec(), integrationSpec())
	out = append(out, migrationSpec(), agencySpec())
	return out
}

func campaignSpec() resource {
	campaignTable := output.Table{
		Root: "data",
		Columns: []output.Column{
			col("ID", "id"),
			colt("NAME", "name", 40),
			col("STATUS", "status"),
			col("DAILY", "daily_limit"),
			colf("CREATED", "created_at", "time"),
		},
		Empty: "No campaigns yet. Create one with `warmbly campaign create --name \"My campaign\"`.",
	}
	return resource{
		Name:    "campaign",
		Aliases: []string{"campaigns"},
		Short:   "Create, run and inspect campaigns",
		Group:   groupWork,
		Long: `Work with campaigns: the sequences, the audience, the senders, and
starting and stopping them.

Starting a campaign and sending a test both put real mail on the wire, so both
ask before they do it.`,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List campaigns",
				Method: http.MethodGet, Path: "/campaigns", Paginate: true,
				Example: "  $ warmbly campaign list\n  $ warmbly campaign list --status active --limit 50\n  $ warmbly campaign list --all --json",
				Flag: withPaging(
					flagSpec{Name: "query", Short: "q", Help: "Search campaign names", Query: true, Key: "q"},
					flagSpec{Name: "status", Help: "Filter by status: draft, active, paused, completed", Query: true},
					flagSpec{Name: "folder", Help: "Filter by folder", Query: true},
				),
				Table: campaignTable,
			},
			{
				Name: "view", Aliases: []string{"get", "show"}, Short: "Show one campaign",
				Method: http.MethodGet, Path: "/campaigns/{id}",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Table: output.Table{Columns: []output.Column{
					col("ID", "id"), colt("NAME", "name", 40), col("STATUS", "status"),
					col("DAILY", "daily_limit"), col("TIMEZONE", "timezone"), colf("CREATED", "created_at", "time"),
				}},
			},
			{
				Name: "overview", Short: "Status and folder counts across every campaign",
				Method: http.MethodGet, Path: "/campaigns-overview",
			},
			{
				Name: "create", Short: "Create a campaign",
				Method: http.MethodPost, Path: "/campaigns", Body: bodyRequired, Idempotent: true,
				Example: "  $ warmbly campaign create --name \"Q3 outbound\"\n  $ warmbly campaign create --name \"Q3\" --daily-limit 40 --stop-on-reply",
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Campaign name"},
					{Name: "description", Help: "What the campaign is for"},
					{Name: "daily-limit", Help: "Emails per day across the campaign", Kind: flagInt},
					{Name: "timezone", Help: "Sending timezone, for example Europe/London"},
					{Name: "stop-on-reply", Help: "Stop a contact's sequence when they reply", Kind: flagBool},
					{Name: "open-tracking", Help: "Track opens", Kind: flagBool},
					{Name: "link-tracking", Help: "Track link clicks", Kind: flagBool},
					{Name: "text-only", Help: "Send plain text only", Kind: flagBool},
				},
				Table: output.Table{Columns: []output.Column{col("ID", "id"), col("NAME", "name"), col("STATUS", "status")}},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a campaign",
				Method: http.MethodPatch, Path: "/campaigns/{id}", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Example: "  $ warmbly campaign edit CAMPAIGN_ID --daily-limit 30\n  $ warmbly campaign edit CAMPAIGN_ID --name \"Renamed\"",
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Campaign name"},
					{Name: "description", Help: "What the campaign is for"},
					{Name: "daily-limit", Help: "Emails per day across the campaign", Kind: flagInt},
					{Name: "timezone", Help: "Sending timezone"},
					{Name: "start-date", Help: "When sending may begin (RFC 3339)"},
					{Name: "end-date", Help: "When sending must stop (RFC 3339)"},
					{Name: "stop-on-reply", Help: "Stop a contact's sequence when they reply", Kind: flagBool},
				},
				Success: "Campaign updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a campaign",
				Method: http.MethodDelete, Path: "/campaigns/{id}",
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Success: "Campaign deleted.",
			},
			{
				Name: "duplicate", Short: "Copy a campaign, including its steps",
				Method: http.MethodPost, Path: "/campaigns/{id}/duplicate", Body: bodyOptional,
				Args:  []argSpec{{Name: "id", Help: "The campaign to copy"}},
				Table: output.Table{Columns: []output.Column{col("ID", "id"), col("NAME", "name"), col("STATUS", "status")}},
			},
			{
				Name: "steps", Short: "List the campaign's sequence steps",
				Method: http.MethodGet, Path: "/campaigns/{id}/steps",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), colt("SUBJECT", "subject", 40), col("WAIT", "wait_after"), col("POSITION", "position"), col("IN THREAD", "thread_reply"),
				}, Empty: "This campaign has no steps yet."},
			},
			{
				Name: "add-step", Short: "Append a step to a linear sequence",
				Method: http.MethodPost, Path: "/campaigns/{id}/steps", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Example: "  $ warmbly campaign add-step CAMPAIGN_ID --subject \"Quick question\" --body-html \"<p>Hi {{.FirstName}}</p>\"",
				Flag: []flagSpec{
					{Name: "link", Help: "Connect the previous step. Use --link=false to add a separate branch", Kind: flagBool, Query: true, DefaultOn: true},
					{Name: "subject", Help: "Subject line"},
					{Name: "body-html", Help: "HTML body"},
					{Name: "body-plain", Help: "Plain text body"},
					{Name: "wait-after", Help: "Days to wait before this step", Kind: flagInt},
				},
			},
			{
				Name: "edit-step", Short: "Change a sequence step",
				Method: http.MethodPatch, Path: "/campaigns/{id}/steps/{step}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}, {Name: "step", Help: "The step's id"}},
				Flag: []flagSpec{
					{Name: "subject", Help: "Subject line"},
					{Name: "body-html", Help: "HTML body"},
					{Name: "body-plain", Help: "Plain text body"},
					{Name: "wait-after", Help: "Days to wait before this step", Kind: flagInt},
					{Name: "thread-reply", Help: "Reply in the contact's existing thread (on by default; a threading step carries that conversation's subject)", Kind: flagBool},
				},
				Success: "Step updated.",
			},
			{
				Name: "delete-step", Short: "Delete a sequence step",
				Method: http.MethodDelete, Path: "/campaigns/{id}/steps/{step}",
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}, {Name: "step", Help: "The step's id"}},
				Success: "Step deleted.",
			},
			{
				Name: "senders", Short: "Show the campaign's sender pool",
				Method: http.MethodGet, Path: "/campaigns/{id}/senders",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("MAILBOX", "email"), col("WEIGHT", "weight"), col("STATUS", "status"),
				}, Empty: "No explicit sender pool; the campaign uses the workspace default."},
			},
			{
				Name: "set-senders", Short: "Replace the campaign's sender pool",
				Method: http.MethodPut, Path: "/campaigns/{id}/senders", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Example: "  $ warmbly campaign set-senders CAMPAIGN_ID --input '{\"senders\":[{\"email_account_id\":\"...\",\"weight\":1}]}'",
				Success: "Sender pool replaced.",
			},
			{
				Name: "segments", Short: "List the segments feeding the campaign",
				Method: http.MethodGet, Path: "/campaigns/{id}/segments",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("NAME", "name"), col("CONTACTS", "contact_count"),
				}, Empty: "No segments are linked to this campaign."},
			},
			{
				Name: "set-segments", Short: "Replace the segments feeding the campaign",
				Method: http.MethodPut, Path: "/campaigns/{id}/segments", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Success: "Segments replaced.",
			},
			{
				Name: "attachments", Short: "List the campaign's attachments",
				Method: http.MethodGet, Path: "/campaigns/{id}/attachments",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("FILE", "filename"), col("SIZE", "size_bytes"), colf("ADDED", "created_at", "time"),
				}, Empty: "This campaign carries no attachments."},
			},
			{
				Name: "delete-attachment", Short: "Remove an attachment",
				Method: http.MethodDelete, Path: "/campaigns/{id}/attachments/{attachment}",
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}, {Name: "attachment", Help: "The attachment's id"}},
				Success: "Attachment removed.",
			},
			{
				Name: "advanced", Short: "Show the campaign's advanced settings",
				Method: http.MethodGet, Path: "/campaigns/{id}/advanced",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
			},
			{
				Name: "set-advanced", Short: "Change the campaign's advanced settings",
				Method: http.MethodPatch, Path: "/campaigns/{id}/advanced", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Success: "Advanced settings updated.",
			},
			{
				Name: "variants", Short: "List the campaign's A/B variants",
				Method: http.MethodGet, Path: "/campaigns/{id}/ab-variants",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("NAME", "name"), colt("SUBJECT", "subject", 40), col("WEIGHT", "weight"),
				}, Empty: "This campaign has no A/B variants."},
			},
			{
				Name: "ab-analysis", Short: "Compare the campaign's A/B variants",
				Method: http.MethodGet, Path: "/campaigns/{id}/ab-analysis",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
			},
			{
				Name: "plan", Aliases: []string{"send-plan"}, Short: "Today's sending plan: what goes out and every limit that decided it",
				Method: http.MethodGet, Path: "/campaigns/{id}/send-plan",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Long: `Work out how many emails the campaign sends today through the
scheduler's own gates, and list every limit that took the number below what the
mailbox caps add up to. Nothing is sent or written.`,
			},
			{
				Name: "timezones", Aliases: []string{"lead-timezones"}, Short: "Where the campaign's leads are, by timezone",
				Method: http.MethodGet, Path: "/campaigns/{id}/lead-timezones",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Long: `Count the campaign's leads by the timezone their records resolve to, with
the leads nothing places, so a schedule read in each lead's own time can be
checked before launch. Nothing is sent or written.`,
			},
			{
				Name: "preflight", Short: "Run the pre-send checks without sending",
				Method: http.MethodPost, Path: "/campaigns/{id}/preflight", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Long: `Run every check the campaign has to pass before it can send, and
report what would stop it. Nothing is sent.`,
			},
			{
				Name: "test", Aliases: []string{"test-email"}, Short: "Send the campaign as a test to an address you name",
				Method: http.MethodPost, Path: "/campaigns/{id}/test-email", Body: bodyRequired, Sends: true,
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Example: "  $ warmbly campaign test CAMPAIGN_ID --mailbox MAILBOX_ID --to you@example.com",
				Flag: []flagSpec{
					{Name: "to", Help: "Where to send the test (required)", Key: "recipient"},
					{Name: "mailbox", Help: "The mailbox to send it from (required)", Key: "account_id"},
					{Name: "step", Help: "The step's id; the first step when omitted", Key: "step_id"},
					{Name: "contact", Help: "Render the copy for this contact's id instead of a placeholder", Key: "contact_id"},
				},
				Success: "Test email sent.",
			},
			{
				Name: "start", Short: "Start the campaign",
				Method: http.MethodPost, Path: "/campaigns/{id}/start", Body: bodyOptional, Sends: true,
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Success: "Campaign started.",
			},
			{
				Name: "stop", Aliases: []string{"pause"}, Short: "Stop the campaign",
				Method: http.MethodPost, Path: "/campaigns/{id}/stop", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Success: "Campaign stopped.",
			},
			{
				Name: "pause-lead", Short: "Hold one lead's flow in this campaign",
				Long: `Park ONE contact's flow inside ONE campaign, until a date or until you
resume them. The contact stays subscribed and stays a lead; the sequence picks
up where it stopped. This is not an unsubscribe and not a suppression.

Warmbly writes the same hold by itself when a recipient answers with an
out-of-office auto-reply.`,
				Example: "warmbly campaign pause-lead CAMPAIGN_ID CONTACT_ID --until 2026-09-21T17:00:00Z --reason \"On holiday\"",
				Method:  http.MethodPost, Path: "/campaigns/{id}/leads/{contact}/pause", Body: bodyOptional,
				Args: []argSpec{
					{Name: "id", Help: "The campaign's id"},
					{Name: "contact", Help: "The contact's id"},
				},
				Flag: []flagSpec{
					{Name: "until", Help: "When the hold lifts (RFC 3339). Omit for a hold only a resume lifts"},
					{Name: "reason", Help: "Note shown next to the hold in the dashboard"},
				},
				Success: "Lead paused.",
			},
			{
				Name: "resume-lead", Short: "Lift a lead's hold now",
				Long: `Lift the hold and let the sequence continue. The held time is dropped rather
than carried, so the next step returns to the schedule it would have had without
the hold. Resuming a lead that is not held succeeds and changes nothing.`,
				Method: http.MethodPost, Path: "/campaigns/{id}/leads/{contact}/resume", Body: bodyOptional,
				Args: []argSpec{
					{Name: "id", Help: "The campaign's id"},
					{Name: "contact", Help: "The contact's id"},
				},
				Success: "Lead resumed.",
			},
			{
				Name: "lead-hold", Short: "Whether one lead's flow is held",
				Method: http.MethodGet, Path: "/campaigns/{id}/leads/{contact}/hold",
				Args: []argSpec{
					{Name: "id", Help: "The campaign's id"},
					{Name: "contact", Help: "The contact's id"},
				},
			},
			{
				Name: "lead-cc", Short: "Contacts copied on one lead's emails",
				Method: http.MethodGet, Path: "/campaigns/{id}/leads/{contact}/cc",
				Args: []argSpec{
					{Name: "id", Help: "The campaign's id"},
					{Name: "contact", Help: "The lead's contact id"},
				},
				Table: output.Table{Root: "cc", Columns: []output.Column{
					col("CONTACT", "contact_id"), col("EMAIL", "email"), col("STATUS", "status"),
				}, Empty: "This lead copies nobody."},
			},
			{
				Name: "set-lead-cc", Short: "Replace the contacts copied on one lead's emails",
				Long: `Copy up to two contacts on every email this campaign sends one lead, follow-ups
included, so colleagues at one company share a single thread. The list replaces
the current one. A copied contact who is also a lead of the campaign has their
own sequence held while any lead copies them, so they never get two threads.`,
				Example: "  $ warmbly campaign set-lead-cc CAMPAIGN_ID CONTACT_ID --cc COLLEAGUE_ID\n" +
					"  $ warmbly campaign set-lead-cc CAMPAIGN_ID CONTACT_ID --input '{\"contact_ids\":[]}'   # copy nobody",
				Method: http.MethodPut, Path: "/campaigns/{id}/leads/{contact}/cc", Body: bodyRequired,
				Args: []argSpec{
					{Name: "id", Help: "The campaign's id"},
					{Name: "contact", Help: "The lead's contact id"},
				},
				Flag: []flagSpec{
					{Name: "cc", Help: "A contact id to copy (repeatable, at most 2)", Kind: flagStrings, Key: "contact_ids"},
				},
				Success: "Lead CC replaced.",
			},
			{
				Name: "lead-cc-suggestions", Short: "The lead's likely colleagues to copy",
				Method: http.MethodGet, Path: "/campaigns/{id}/leads/{contact}/cc/suggestions",
				Args: []argSpec{
					{Name: "id", Help: "The campaign's id"},
					{Name: "contact", Help: "The lead's contact id"},
				},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("CONTACT", "contact_id"), col("EMAIL", "email"), col("COMPANY", "company"), col("MATCH", "reason"),
				}, Empty: "No contacts share the lead's company or email domain."},
			},
			{
				Name: "logs", Short: "The campaign's send log",
				Method: http.MethodGet, Path: "/campaigns/{id}/logs", Paginate: true,
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					colf("WHEN", "created_at", "time"), col("EVENT", "type"), colt("CONTACT", "contact_email", 32), colt("DETAIL", "message", 50),
				}, Empty: "Nothing in this campaign's log yet."},
			},
			{
				Name: "forms", Short: "Form performance for this campaign's recipients",
				Method: http.MethodGet, Path: "/campaigns/{id}/forms",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
			},
			{
				Name: "verify-tracking-domain", Short: "Re-check the campaign's tracking domain",
				Method: http.MethodPost, Path: "/campaigns/{id}/tracking-domain/verify", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
			},
			{
				Name: "estimate", Short: "Estimate how long a campaign will take to send",
				Method: http.MethodPost, Path: "/campaigns-estimate", Body: bodyRequired,
			},
		},
	}
}

func contactSpec() resource {
	contactColumns := []output.Column{
		col("ID", "id"),
		colt("EMAIL", "email", 34),
		colt("NAME", "first_name", 16),
		colt("COMPANY", "company", 24),
		col("SUBSCRIBED", "subscribed"),
		colf("ADDED", "created_at", "time"),
	}
	return resource{
		Name:    "contact",
		Aliases: []string{"contacts"},
		Short:   "Add, find and update contacts",
		Group:   groupWork,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls", "search"}, Short: "List or search contacts",
				Method: http.MethodPost, Path: "/contacts/search", Body: bodyOptional, Paginate: true,
				Long: `List contacts, optionally filtered.

The filter is a JSON body, so anything the dashboard's search can express is
available here through --input.`,
				Example: "  $ warmbly contact list\n  $ warmbly contact list --limit 100 --all\n  $ warmbly contact list --input '{\"query\":\"acme.com\"}'",
				Flag:    withPaging(),
				Table:   output.Table{Root: "data", Columns: contactColumns, Empty: "No contacts yet. Add one with `warmbly contact create --email jane@example.com`."},
			},
			{
				Name: "view", Aliases: []string{"get", "show"}, Short: "Show one contact",
				Method: http.MethodGet, Path: "/contacts/{id}",
				Args:  []argSpec{{Name: "id", Help: "The contact's id"}},
				Table: output.Table{Columns: contactColumns},
			},
			{
				Name: "lookup", Short: "Find a contact by email address",
				Method: http.MethodGet, Path: "/contacts/lookup",
				Long: `Resolve an email address to a contact.

A display-name form works too, so a raw From header can be passed straight in.`,
				Example: "  $ warmbly contact lookup --email jane@example.com",
				Flag:    []flagSpec{{Name: "email", Short: "e", Help: "The address to look up", Query: true}},
				Table:   output.Table{Root: "contact", Columns: contactColumns, Empty: "No contact with that address."},
			},
			{
				Name: "create", Aliases: []string{"add"}, Short: "Create a contact",
				Method: http.MethodPost, Path: "/contacts", Body: bodyRequired, Idempotent: true,
				Example: "  $ warmbly contact create --email jane@example.com --first-name Jane --company Acme",
				Flag: []flagSpec{
					{Name: "email", Short: "e", Help: "Email address"},
					{Name: "first-name", Help: "First name"},
					{Name: "last-name", Help: "Last name"},
					{Name: "company", Help: "Company"},
					{Name: "phone", Help: "Phone number"},
				},
				Table: output.Table{Columns: contactColumns},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a contact",
				Method: http.MethodPatch, Path: "/contacts/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The contact's id"}},
				Flag: []flagSpec{
					{Name: "email", Short: "e", Help: "Email address"},
					{Name: "first-name", Help: "First name"},
					{Name: "last-name", Help: "Last name"},
					{Name: "company", Help: "Company"},
					{Name: "phone", Help: "Phone number"},
					{Name: "subscribed", Help: "Whether the contact may receive campaign mail", Kind: flagBool},
				},
				Success: "Contact updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a contact",
				Method: http.MethodDelete, Path: "/contacts/{id}",
				Args:    []argSpec{{Name: "id", Help: "The contact's id"}},
				Success: "Contact deleted.",
			},
			{
				Name: "timeline", Short: "Everything that happened to a contact, newest first",
				Method: http.MethodGet, Path: "/contacts/{id}/timeline", Paginate: true,
				Args: []argSpec{{Name: "id", Help: "The contact's id"}},
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					colf("WHEN", "created_at", "time"), col("EVENT", "type"), colt("DETAIL", "description", 60),
				}, Empty: "Nothing has happened to this contact yet."},
			},
			{
				Name: "emails", Short: "Emails sent to a contact",
				Method: http.MethodGet, Path: "/contacts/{id}/emails", Paginate: true,
				Args: []argSpec{{Name: "id", Help: "The contact's id"}},
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					colf("WHEN", "created_at", "time"), colt("SUBJECT", "subject", 46), col("STATUS", "status"),
				}, Empty: "No mail has gone to this contact."},
			},
			{
				Name: "campaigns", Short: "Campaigns a contact is in",
				Method: http.MethodGet, Path: "/contacts/{id}/campaigns",
				Args: []argSpec{{Name: "id", Help: "The contact's id"}},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "campaign_id"), colt("CAMPAIGN", "name", 40), col("STATUS", "status"), col("SENT", "sent"),
				}, Empty: "This contact is not in any campaign."},
			},
			{
				Name: "notes", Short: "List a contact's notes",
				Method: http.MethodGet, Path: "/contacts/{id}/notes",
				Args: []argSpec{{Name: "id", Help: "The contact's id"}},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), colt("NOTE", "content", 60), colf("ADDED", "created_at", "time"),
				}, Empty: "No notes on this contact."},
			},
			{
				Name: "add-note", Short: "Add a note to a contact",
				Method: http.MethodPost, Path: "/contacts/{id}/notes", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The contact's id"}},
				Flag:    []flagSpec{{Name: "content", Short: "m", Help: "The note"}},
				Success: "Note added.",
			},
			{
				Name: "activities", Short: "A contact's recorded activities",
				Method: http.MethodGet, Path: "/contacts/{id}/activities", Paginate: true,
				Args: []argSpec{{Name: "id", Help: "The contact's id"}},
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					colf("WHEN", "created_at", "time"), col("TYPE", "activity_type"),
				}, Empty: "No activities recorded."},
			},
			{
				Name: "custom-fields", Short: "The custom field keys in use",
				Method: http.MethodGet, Path: "/contacts/custom-fields",
			},
			{
				Name: "import-preview", Short: "Preview a bulk import without writing anything",
				Method: http.MethodPost, Path: "/contacts/import/preview", Body: bodyRequired,
			},
			{
				Name: "import", Short: "Commit a previewed bulk import",
				Method: http.MethodPost, Path: "/contacts/import/commit", Body: bodyRequired, Idempotent: true,
			},
			{
				Name: "imports", Short: "Background imports, newest first",
				Method: http.MethodGet, Path: "/contacts/imports", Paginate: true,
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("FILE", "filename"), col("STATUS", "status"),
					col("ROWS", "total"), col("DONE", "processed"), col("FAILED", "failed"),
				}, Empty: "No imports yet."},
			},
			{
				Name: "import-status", Short: "A background import's progress and result",
				Method: http.MethodGet, Path: "/contacts/imports/{id}",
				Args: []argSpec{{Name: "id", Help: "The import's id"}},
			},
			{
				Name: "import-analyze", Short: "What a draft import would do under a mapping",
				Method: http.MethodPost, Path: "/contacts/imports/{id}/analyze", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The import's id"}},
			},
			{
				Name: "import-start", Short: "Start a draft import with its mapping and options",
				Method: http.MethodPost, Path: "/contacts/imports/{id}/start", Body: bodyRequired, Idempotent: true,
				Args: []argSpec{{Name: "id", Help: "The import's id"}},
			},
			{
				Name: "import-cancel", Short: "Stop a background import; imported rows stay",
				Method: http.MethodPost, Path: "/contacts/imports/{id}/cancel",
				Args: []argSpec{{Name: "id", Help: "The import's id"}},
			},
			{
				Name: "export", Short: "Export contacts",
				Method: http.MethodPost, Path: "/contacts/export", Body: bodyOptional,
			},
			{
				Name: "verify", Short: "Queue address verification for contacts",
				Method: http.MethodPost, Path: "/contacts/verification", Body: bodyRequired,
			},
			{
				Name: "verification-status", Short: "How address verification is going",
				Method: http.MethodGet, Path: "/contacts/verification",
			},
			{
				Name: "research", Short: "Run AI research on a contact",
				Method: http.MethodPost, Path: "/contacts/{id}/research", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The contact's id"}},
			},
			{
				Name: "research-result", Short: "Show a contact's research",
				Method: http.MethodGet, Path: "/contacts/{id}/research",
				Args: []argSpec{{Name: "id", Help: "The contact's id"}},
			},
		},
	}
}

func suppressionSpec() resource {
	return resource{
		Name:    "suppression",
		Aliases: []string{"suppressions"},
		Short:   "Addresses and domains that get no campaign mail",
		Group:   groupData,
		Long: `The workspace suppression list.

Anything on it is skipped by every campaign, which is what keeps an
unsubscribe or a complaint from being undone by the next import.`,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List suppressed addresses and domains",
				Method: http.MethodGet, Path: "/suppressions", Paginate: true,
				Flag: withPaging(flagSpec{Name: "query", Short: "q", Help: "Search the list", Query: true, Key: "q"}),
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("VALUE", "value"), col("KIND", "kind"), col("REASON", "reason"), colf("ADDED", "created_at", "time"),
				}, Empty: "Nothing is suppressed."},
			},
			{
				Name: "add", Short: "Suppress an address or a domain",
				Method: http.MethodPost, Path: "/suppressions", Body: bodyRequired,
				Example: "  $ warmbly suppression add --input '{\"entries\":[{\"value\":\"jane@example.com\"},{\"value\":\"example.org\"}],\"reason\":\"manual\"}'",
			},
			{
				Name: "remove", Aliases: []string{"rm"}, Short: "Lift a suppression",
				Method: http.MethodDelete, Path: "/suppressions/{id}",
				Args:    []argSpec{{Name: "id", Help: "The suppression entry's id"}},
				Success: "Suppression lifted.",
			},
		},
	}
}

func mailboxSpec() resource {
	mailboxColumns := []output.Column{
		col("ID", "id"),
		colt("MAILBOX", "email", 34),
		col("PROVIDER", "provider"),
		col("STATUS", "status"),
		col("DAILY", "campaign_limit"),
		colf("SYNCED", "last_synced_at", "time"),
	}
	return resource{
		Name:    "mailbox",
		Aliases: []string{"mailboxes", "email", "emails"},
		Short:   "Connected sending mailboxes, their health and their warmup",
		Group:   groupWork,
		Long: `Work with the mailboxes this workspace sends from.

Connecting a mailbox takes its owner and a browser (OAuth consent or a
credential form). ` + "`warmbly mailbox connect`" + ` makes a link for that which needs no
Warmbly sign-in, and ` + "`warmbly browse mailboxes`" + ` opens the dashboard instead.`,
		Commands: mailboxCommands,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List connected mailboxes",
				Method: http.MethodGet, Path: "/emails", Paginate: true,
				Flag:  withPaging(flagSpec{Name: "query", Short: "q", Help: "Search addresses", Query: true, Key: "q"}),
				Table: output.Table{Root: "data", Columns: mailboxColumns, Empty: "No mailboxes connected. Get a link to connect one with `warmbly mailbox connect`."},
			},
			{
				Name: "view", Aliases: []string{"get", "show"}, Short: "Show one mailbox",
				Method: http.MethodGet, Path: "/emails/{id}",
				Args:  []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Table: output.Table{Columns: mailboxColumns},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a mailbox's settings",
				Method: http.MethodPatch, Path: "/emails/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Long: `Change a mailbox's sending settings.

The daily cap is the safety control that matters most: 50 a day is the product
default and the top of the normal band for cold outreach. Above 100 the
dashboard warns, and it should.`,
				Example: "  $ warmbly mailbox edit MAILBOX_ID --daily-limit 40\n  $ warmbly mailbox edit MAILBOX_ID --min-wait 900",
				Flag: []flagSpec{
					{Name: "name", Help: "Display name on outgoing mail"},
					{Name: "daily-limit", Help: "Campaign emails per day from this mailbox", Kind: flagInt, Key: "campaign_limit"},
					{Name: "min-wait", Help: "Minimum seconds between sends", Kind: flagInt, Key: "min_wait_time"},
					{Name: "reply-to", Help: "Reply-To address"},
					{Name: "signature", Help: "Plain text signature", Key: "signature_plain"},
					{Name: "send-as", Help: "A verified provider alias to send from, empty for the mailbox's own address", Key: "send_as_email"},
					{Name: "timezone", Help: "The mailbox's timezone"},
				},
				Success: "Mailbox updated.",
			},
			{
				Name: "remove", Aliases: []string{"rm", "delete"}, Short: "Disconnect a mailbox and erase its data",
				Method: http.MethodDelete, Path: "/emails/{id}",
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Long: `Disconnect a mailbox and delete everything derived from it.

This is not reversible. The mailbox's imported mail, warmup history,
credentials and scheduled sends go with it, the stored message bodies are
deleted from object storage, and for a Gmail mailbox the OAuth grant is handed
back to Google so Warmbly disappears from the account's third-party access
list. Microsoft publishes no such endpoint, so an Outlook mailbox's tokens are
destroyed here and the app is removed by the account owner.

To stop a mailbox sending without losing anything, set it inactive instead:
` + "`warmbly mailbox edit MAILBOX_ID --input '{\"status\":\"inactive\"}'`" + `.`,
				Success: "Mailbox disconnected. Its stored mail is being erased and its stored credentials destroyed; a Gmail mailbox's access is also revoked with Google.",
			},
			{
				Name: "check", Aliases: []string{"auth-check"}, Short: "Show the mailbox's SPF, DKIM and DMARC",
				Method: http.MethodGet, Path: "/emails/{id}/auth-check",
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
				// The response is the live lookup (a dnsauth result), not the
				// mailbox row, so the paths are its fields. DKIM reads the
				// tri-state: a probe that found nothing is "undetermined",
				// because a selector is not something DNS can be asked for.
				Table: output.Table{Columns: []output.Column{
					col("DOMAIN", "domain"), col("SPF", "spf_found"), col("DKIM", "dkim_status"),
					col("DMARC", "dmarc_found"), col("POLICY", "dmarc_policy"), col("SUMMARY", "summary"),
				}},
			},
			{
				Name: "recheck", Short: "Re-run the authentication check now",
				Method: http.MethodPost, Path: "/emails/{id}/auth-check", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
			},
			{
				Name: "identity", Short: "The addresses this mailbox may send as",
				Method: http.MethodGet, Path: "/emails/{id}/identity",
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Long: `Show the addresses the mailbox's provider will let it send as.

Gmail only: no other provider publishes such a list. An address whose VERIFIED
is false is one the provider has not finished verifying, so it is listed but
cannot be selected.`,
				Table: output.Table{Root: "identities", Columns: []output.Column{
					colt("ADDRESS", "email", 34), colt("NAME", "name", 24),
					col("PRIMARY", "is_primary"), col("VERIFIED", "verified"),
				}, Empty: "No send-as addresses. Refresh with `warmbly mailbox refresh-identity`."},
			},
			{
				Name: "refresh-identity", Short: "Re-read the send-as addresses from the provider",
				Method: http.MethodPost, Path: "/emails/{id}/identity/refresh", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Long: `Re-read the mailbox's send-as addresses from its provider and store them.

With --signature it also replaces the mailbox's stored signature with the one
configured at the provider, for whichever address the mailbox sends as. An
empty signature at the provider changes nothing.

A send-as choice the provider no longer verifies is cleared by the same call,
so a removed alias stops being used instead of failing every send.`,
				Example: "  $ warmbly mailbox refresh-identity MAILBOX_ID\n  $ warmbly mailbox refresh-identity MAILBOX_ID --signature",
				Flag: []flagSpec{
					{Name: "signature", Help: "Also import the provider's signature", Kind: flagBool, Key: "import_signature"},
				},
				Success: "Sending identity refreshed.",
			},
			{
				Name: "sync", Short: "The mailbox's sync state, backfill progress and skipped folders",
				Method: http.MethodGet, Path: "/emails/{id}/sync",
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
			},
			{
				Name: "skip-folders", Short: "Choose the folders an IMAP mailbox's sync leaves alone",
				Long: `Replaces the list of folders the sync never opens, named as the mail
server lists them (see "mailbox sync" for the names). Each also covers its
subfolders. Mail already imported from a folder is removed from Warmbly
when it is skipped; the mail itself stays in the mailbox. Inbox, sent,
drafts, spam, trash and archive cannot be skipped. Sending an empty list
with --input follows every folder again from then on; the mail removed
while a folder was skipped is not brought back.`,
				Example: "  $ warmbly mailbox skip-folders MAILBOX_ID --folder Warmer\n  $ warmbly mailbox skip-folders MAILBOX_ID --folder Warmer --folder \"Clients/Acme\"\n  $ warmbly mailbox skip-folders MAILBOX_ID --input '{\"skip_folders\": []}'",
				Method:  http.MethodPut, Path: "/emails/{id}/sync", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Flag: []flagSpec{
					{Name: "folder", Help: "A folder to skip, as the server lists it (repeatable)", Kind: flagStrings, Key: "skip_folders"},
				},
				Success: "Skipped folders updated.",
			},
			{
				Name: "behavior", Short: "The mailbox's human-sending ranges",
				Method: http.MethodGet, Path: "/emails/{id}/behavior",
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
			},
			{
				Name: "set-behavior", Short: "Change the mailbox's sending behaviour",
				Method: http.MethodPut, Path: "/emails/{id}/behavior", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Success: "Sending behaviour updated.",
			},
			{
				Name: "behavior-plan", Short: "What the behaviour settings mean in practice",
				Method: http.MethodGet, Path: "/emails/{id}/behavior/plan",
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
			},
			{
				Name: "verify", Short: "Verify an email address without sending to it",
				Method: http.MethodPost, Path: "/emails/verify", Body: bodyRequired,
				Flag: []flagSpec{{Name: "email", Short: "e", Help: "The address to verify"}},
			},
			{
				Name: "send", Short: "Send one email from this mailbox",
				Method: http.MethodPost, Path: "/emails/{id}/send", Body: bodyRequired, Sends: true, Idempotent: true,
				Args:    []argSpec{{Name: "id", Help: "The mailbox to send from"}},
				Example: "  $ warmbly mailbox send MAILBOX_ID --to jane@example.com --subject Hello --body \"Hi Jane\"",
				Flag: []flagSpec{
					{Name: "to", Help: "Recipient addresses", Kind: flagStrings},
					{Name: "subject", Help: "Subject line"},
					{Name: "body", Help: "Message body", Key: "body_html"},
					{Name: "cc", Help: "CC addresses", Kind: flagStrings},
					{Name: "bcc", Help: "BCC addresses", Kind: flagStrings},
				},
				Success: "Email sent.",
			},
			{
				Name: "hold", Short: "Hold the mailbox out of campaign sending",
				Method: http.MethodPost, Path: "/emails/{id}/hold", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Success: "Mailbox held out of campaign sending.",
			},
			{
				Name: "release", Short: "Put a held mailbox back into campaign sending",
				Method: http.MethodPost, Path: "/emails/{id}/release", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Success: "Mailbox released back into campaign sending.",
			},
			{
				Name: "warmup-start", Short: "Start warming the mailbox",
				Method: http.MethodPost, Path: "/emails/{id}/warmup/start", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Long: `Start warmup for this mailbox.

Warmup ramps gradually from the product default of ten a day; it is not a
switch that produces volume today, and it should keep running once campaigns
begin rather than being stopped the moment the mailbox looks ready.`,
				Success: "Warmup started.",
			},
			{
				Name: "warmup-pause", Short: "Pause warmup",
				Method: http.MethodPost, Path: "/emails/{id}/warmup/pause", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Success: "Warmup paused.",
			},
			{
				Name: "warmup-resume", Short: "Resume warmup",
				Method: http.MethodPost, Path: "/emails/{id}/warmup/resume", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Success: "Warmup resumed.",
			},
			{
				Name: "warmup-stop", Short: "Stop warmup",
				Method: http.MethodPost, Path: "/emails/{id}/warmup/stop", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Success: "Warmup stopped.",
			},
			{
				Name: "warmup-status", Short: "The mailbox's warmup pool standing",
				Method: http.MethodGet, Path: "/emails/{id}/warmup/ban-status",
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
			},
			{
				Name: "warmup-appeal", Short: "Appeal a warmup pool block",
				Method: http.MethodPost, Path: "/emails/{id}/warmup/appeal", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Flag: []flagSpec{{Name: "reason", Help: "Why the block should be reviewed (required)"}},
			},
			{
				Name: "tracking", Short: "The mailbox's tracking domain",
				Method: http.MethodGet, Path: "/emails/{id}/track",
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
			},
			{
				Name: "set-tracking", Short: "Set the mailbox's tracking domain",
				Method: http.MethodPatch, Path: "/emails/{id}/track",
				Args:    []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Flag:    []flagSpec{{Name: "domain", Help: "The tracking domain; empty clears it", Query: true}},
				Success: "Tracking domain set.",
			},
			{
				Name: "verify-tracking", Short: "Check the tracking domain's DNS",
				Method: http.MethodPost, Path: "/emails/{id}/track/verify", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
			},
			{
				Name: "tags", Short: "Change tags across mailboxes",
				Method: http.MethodPatch, Path: "/emails/tags", Body: bodyRequired,
				Success: "Tags updated.",
			},
		},
	}
}

func inboxSpec() resource {
	messageColumns := []output.Column{
		col("ID", "id"),
		colt("FROM", "from_addr", 28),
		colt("SUBJECT", "subject", 44),
		col("SEEN", "seen"),
		colf("WHEN", "internal_date", "time"),
	}
	return resource{
		Name:    "inbox",
		Aliases: []string{"unibox"},
		Short:   "Read and reply to mail across every mailbox",
		Group:   groupWork,
		Long: `The unified inbox: every connected mailbox in one stream.

Replying and composing put real mail on the wire, so both ask before they do.`,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List inbox messages",
				Method: http.MethodGet, Path: "/unibox", Paginate: true,
				Example: "  $ warmbly inbox list\n  $ warmbly inbox list --unseen\n  $ warmbly inbox list --from acme.com --limit 50",
				Flag: withPaging(
					flagSpec{Name: "address", Help: "Conversations with this address, either direction", Query: true},
					flagSpec{Name: "direction", Help: "sent or received", Query: true},
					flagSpec{Name: "folder", Help: "inbox, sent, drafts, archive, spam or trash", Query: true},
					flagSpec{Name: "from", Help: "Filter by sender", Query: true},
					flagSpec{Name: "subject", Help: "Filter by subject", Query: true},
					flagSpec{Name: "unseen", Help: "Only unread messages", Kind: flagBool, Query: true},
					flagSpec{Name: "awaiting-reply", Help: "Threads waiting for the recipient to reply", Kind: flagBool, Query: true, Key: "awaiting_reply"},
					flagSpec{Name: "waiting-on-me", Help: "Only threads where the last message came from outside the workspace", Kind: flagBool, Query: true, Key: "waiting_on_me"},
					flagSpec{Name: "automated", Help: "true for only mail nobody wrote (alerts, bounces, auto-replies), false to leave it out", Query: true},
					flagSpec{Name: "campaign", Help: "Only conversations from this campaign's sends (campaign id)", Query: true, Key: "campaign_id"},
					flagSpec{Name: "campaigns", Help: "Only conversations from any of these campaigns (comma-separated campaign ids)", Query: true, Key: "campaign_ids"},
					flagSpec{Name: "no-campaign", Help: "Only conversations that do not come from a campaign send", Kind: flagBool, Query: true, Key: "no_campaign"},
					flagSpec{Name: "contact", Help: "Only conversations with this contact (contact id)", Query: true, Key: "contact_id"},
					flagSpec{Name: "since", Help: "Only messages from this date (YYYY-MM-DD, UTC) or time (RFC 3339) on", Query: true},
					flagSpec{Name: "until", Help: "Only messages through this date (YYYY-MM-DD, UTC) or before this time (RFC 3339)", Query: true},
				),
				Table: output.Table{Root: "data", Columns: messageColumns, Empty: "Nothing in the inbox."},
			},
			{
				Name: "view", Aliases: []string{"get", "show"}, Short: "Show one message",
				Method: http.MethodGet, Path: "/unibox/{id}",
				Args: []argSpec{{Name: "id", Help: "The message's id"}},
			},
			{
				Name: "count", Short: "The unread count",
				Method: http.MethodGet, Path: "/unibox/count",
			},
			{
				Name: "overview", Short: "Per-mailbox and per-tag inbox rollup",
				Method: http.MethodGet, Path: "/unibox/overview",
			},
			{
				Name: "thread", Short: "One conversation, oldest first",
				Method: http.MethodGet, Path: "/unibox/thread", Paginate: true,
				Long: `Read one conversation.

--thread-id is required and is the thread_id on any message from ` + "`warmbly inbox list`" + `.
Without --mailbox the thread is read across every mailbox in the workspace,
which is the unified view.`,
				Example: "  $ warmbly inbox thread --thread-id THREAD_ID",
				Flag: withPaging(
					flagSpec{Name: "thread-id", Help: "The thread's id (required)", Query: true, Key: "thread_id"},
					flagSpec{Name: "mailbox", Help: "Narrow to one mailbox", Query: true, Key: "email_id"},
				),
				Table: output.Table{Root: "data", Columns: messageColumns, Empty: "No messages in that thread."},
			},
			{
				Name: "read", Short: "Mark messages read",
				Method: http.MethodPatch, Path: "/unibox/seen", Body: bodyRequired,
				Example: "  $ warmbly inbox read --input '{\"email_ids\":[\"...\"],\"seen\":true}'",
				Success: "Marked.",
			},
			{
				Name: "reply", Short: "Reply in a thread",
				Method: http.MethodPost, Path: "/unibox/reply", Body: bodyRequired, Sends: true, Idempotent: true,
				Example: "  $ warmbly inbox reply --input '{\"email_account_id\":\"...\",\"to\":[\"jane@example.com\"],\"subject\":\"Re: Hello\",\"thread_id\":\"...\",\"body_html\":\"<p>Thanks</p>\"}'",
				Success: "Reply sent.",
			},
			{
				Name: "compose", Short: "Send a new email",
				Method: http.MethodPost, Path: "/unibox/compose", Body: bodyRequired, Sends: true, Idempotent: true,
				Flag: []flagSpec{
					{Name: "from", Help: "The mailbox to send from", Key: "email_account_id"},
					{Name: "to", Help: "Recipient addresses", Kind: flagStrings},
					{Name: "subject", Help: "Subject line"},
					{Name: "body", Help: "Message body", Key: "body_html"},
				},
				Success: "Email sent.",
			},
			{
				Name: "drafts", Short: "List your saved drafts",
				Method: http.MethodGet, Path: "/unibox/drafts",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), colt("SUBJECT", "subject", 44), colf("SAVED", "updated_at", "time"),
				}, Empty: "No drafts saved."},
			},
			{
				Name: "delete-draft", Short: "Delete a saved draft",
				Method: http.MethodDelete, Path: "/unibox/drafts/{id}",
				Args:    []argSpec{{Name: "id", Help: "The draft's id"}},
				Success: "Draft deleted.",
			},
			{
				Name: "agent-drafts", Short: "Replies the inbox agent drafted for review",
				Method: http.MethodGet, Path: "/unibox/agent-drafts",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), colt("SUBJECT", "subject", 40), colt("TO", "to_addr", 28), colf("DRAFTED", "created_at", "time"),
				}, Empty: "The inbox agent has nothing waiting."},
			},
			{
				Name: "approve-draft", Short: "Approve an agent draft, which sends it",
				Method: http.MethodPost, Path: "/unibox/agent-drafts/{id}/approve", Body: bodyOptional, Sends: true,
				Args:    []argSpec{{Name: "id", Help: "The draft's id"}},
				Success: "Draft approved and sent.",
			},
			{
				Name: "discard-draft", Short: "Discard an agent draft",
				Method: http.MethodPost, Path: "/unibox/agent-drafts/{id}/discard", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The draft's id"}},
				Success: "Draft discarded.",
			},
			{
				Name: "scheduled", Short: "List scheduled sends",
				Method: http.MethodGet, Path: "/unibox/scheduled",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("TASK", "task_id"), colt("SUBJECT", "subject", 40), colf("SENDS", "scheduled_for", "date"),
				}, Empty: "Nothing is scheduled."},
			},
			{
				Name: "cancel-scheduled", Short: "Cancel a scheduled send",
				Method: http.MethodDelete, Path: "/unibox/scheduled/{task}",
				Args:    []argSpec{{Name: "task", Help: "The scheduled task's id"}},
				Success: "Scheduled send cancelled.",
			},
			{
				Name: "snooze", Short: "Snooze a thread until later",
				Method: http.MethodPost, Path: "/unibox/snooze", Body: bodyRequired,
				Success: "Thread snoozed.",
			},
			{
				Name: "unsnooze", Short: "Bring a snoozed thread back now",
				Method: http.MethodDelete, Path: "/unibox/snooze", Body: bodyRequired,
				Success: "Thread unsnoozed.",
			},
			{
				Name: "snoozes", Short: "List snoozed threads",
				Method: http.MethodGet, Path: "/unibox/snoozes",
			},
			{
				Name: "labels", Short: "A thread's labels",
				Method: http.MethodGet, Path: "/unibox/thread/labels",
				Flag: []flagSpec{{Name: "thread-id", Help: "The thread to read labels for (required)", Query: true, Key: "thread_id"}},
			},
			{
				Name: "set-labels", Short: "Replace a thread's labels",
				Method: http.MethodPut, Path: "/unibox/thread/labels", Body: bodyRequired,
				Example: `  $ warmbly inbox set-labels --input '{"thread_id":"THREAD_ID","category_ids":[]}'`,
				Success: "Labels updated.",
			},
		},
	}
}

func segmentSpec() resource {
	segmentColumns := []output.Column{
		col("ID", "id"), colt("NAME", "name", 34), col("MATCH", "match"),
		col("CONTACTS", "contact_count"), colf("CREATED", "created_at", "time"),
	}
	return resource{
		Name:    "segment",
		Aliases: []string{"segments"},
		Short:   "Live contact audiences built from conditions",
		Group:   groupData,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List segments",
				Method: http.MethodGet, Path: "/segments",
				Table: output.Table{Root: "data", Columns: segmentColumns, Empty: "No segments yet."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one segment",
				Method: http.MethodGet, Path: "/segments/{id}",
				Args:  []argSpec{{Name: "id", Help: "The segment's id"}},
				Table: output.Table{Columns: segmentColumns},
			},
			{
				Name: "create", Short: "Create a segment",
				Method: http.MethodPost, Path: "/segments", Body: bodyRequired,
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Segment name"},
					{Name: "description", Help: "What the segment is for"},
					{Name: "match", Help: "all or any"},
				},
				Table: output.Table{Columns: segmentColumns},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a segment",
				Method: http.MethodPatch, Path: "/segments/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The segment's id"}},
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Segment name"},
					{Name: "description", Help: "What the segment is for"},
					{Name: "match", Help: "all or any"},
				},
				Success: "Segment updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a segment",
				Method: http.MethodDelete, Path: "/segments/{id}",
				Args:    []argSpec{{Name: "id", Help: "The segment's id"}},
				Success: "Segment deleted.",
			},
			{
				Name: "fields", Short: "Every field a condition can match on",
				Method: http.MethodGet, Path: "/segments/fields",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("FIELD", "field"), col("LABEL", "label"), col("GROUP", "group"), col("KIND", "kind"),
				}, Empty: "No segment fields reported."},
			},
			{
				Name: "preview", Short: "Count what a set of conditions would match",
				Method: http.MethodPost, Path: "/segments/preview", Body: bodyRequired,
			},
			{
				Name: "members", Short: "Add or remove explicit members",
				Method: http.MethodPost, Path: "/segments/{id}/members", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The segment's id"}},
				Success: "Membership updated.",
			},
			{
				Name: "overrides", Short: "Contacts forced in or out of the segment",
				Method: http.MethodGet, Path: "/segments/{id}/overrides",
				Args: []argSpec{{Name: "id", Help: "The segment's id"}},
			},
			{
				Name: "add-to-campaign", Short: "Enrol the segment's contacts in a campaign",
				Method: http.MethodPost, Path: "/segments/{id}/add-to-campaign", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The segment's id"}},
				Flag: []flagSpec{{Name: "campaign", Help: "The campaign to add them to", Key: "campaign_id"}},
			},
		},
	}
}

func templateSpec() resource {
	templateColumns := []output.Column{
		col("ID", "id"), colt("NAME", "name", 30), colt("SUBJECT", "subject", 40), colf("UPDATED", "updated_at", "time"),
	}
	return resource{
		Name:    "template",
		Aliases: []string{"templates"},
		Short:   "Reply templates",
		Group:   groupData,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List templates",
				Method: http.MethodGet, Path: "/templates",
				Table: output.Table{Root: "data", Columns: templateColumns, Empty: "No templates yet."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one template",
				Method: http.MethodGet, Path: "/templates/{id}",
				Args:  []argSpec{{Name: "id", Help: "The template's id"}},
				Table: output.Table{Columns: templateColumns},
			},
			{
				Name: "create", Short: "Create a template",
				Method: http.MethodPost, Path: "/templates", Body: bodyRequired,
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Template name"},
					{Name: "subject", Help: "Subject line"},
					{Name: "body-html", Help: "HTML body"},
					{Name: "body-plain", Help: "Plain text body"},
				},
				Table: output.Table{Columns: templateColumns},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a template",
				Method: http.MethodPatch, Path: "/templates/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The template's id"}},
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Template name"},
					{Name: "subject", Help: "Subject line"},
					{Name: "body-html", Help: "HTML body"},
					{Name: "body-plain", Help: "Plain text body"},
				},
				Success: "Template updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a template",
				Method: http.MethodDelete, Path: "/templates/{id}",
				Args:    []argSpec{{Name: "id", Help: "The template's id"}},
				Success: "Template deleted.",
			},
			{
				Name: "duplicate", Short: "Copy a template",
				Method: http.MethodPost, Path: "/templates/{id}/duplicate", Body: bodyOptional,
				Args:  []argSpec{{Name: "id", Help: "The template's id"}},
				Table: output.Table{Columns: templateColumns},
			},
			{
				Name: "render", Short: "Render a template with variables filled in",
				Method: http.MethodPost, Path: "/templates/{id}/render", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The template's id"}},
			},
			{
				Name: "score", Short: "Score a draft for deliverability and tone",
				Method: http.MethodPost, Path: "/templates/score", Body: bodyRequired,
			},
			{
				Name: "analyze", Short: "AI spam analysis of a draft, with the wording to fix",
				Method: http.MethodPost, Path: "/templates/analyze", Body: bodyRequired,
			},
			{
				Name: "reorder", Short: "Change the order templates appear in",
				Method: http.MethodPatch, Path: "/templates/reorder", Body: bodyRequired,
				Success: "Templates reordered.",
			},
		},
	}
}

func automationSpec() resource {
	automationColumns := []output.Column{
		col("ID", "id"), colt("NAME", "name", 34), col("STATUS", "status"), colf("UPDATED", "updated_at", "time"),
	}
	return resource{
		Name:    "automation",
		Aliases: []string{"automations"},
		Short:   "Event-driven automations",
		Group:   groupWork,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List automations",
				Method: http.MethodGet, Path: "/automations",
				Table: output.Table{Root: "data", Columns: automationColumns, Empty: "No automations yet."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one automation",
				Method: http.MethodGet, Path: "/automations/{id}",
				Args:  []argSpec{{Name: "id", Help: "The automation's id"}},
				Table: output.Table{Columns: automationColumns},
			},
			{
				Name: "create", Short: "Create an automation",
				Method: http.MethodPost, Path: "/automations", Body: bodyRequired,
				Long: `Create an automation from a JSON document: name, enabled, trigger_event
and graph (one trigger node plus its actions). Build it in the dashboard and
export it, or write it by hand; the API reference describes the graph.`,
				Example: "  $ warmbly automation create --input @automation.json",
				Table:   output.Table{Columns: automationColumns},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change an automation",
				Method: http.MethodPatch, Path: "/automations/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The automation's id"}},
				Long: `Replace an automation with a JSON document of the same shape create takes.
Every field is written, so start from ` + "`warmbly automation view <id> --json`" + `.`,
				Example: "  $ warmbly automation edit AUTOMATION_ID --input @automation.json",
				Success: "Automation updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete an automation",
				Method: http.MethodDelete, Path: "/automations/{id}",
				Args:    []argSpec{{Name: "id", Help: "The automation's id"}},
				Success: "Automation deleted.",
			},
			{
				Name: "test", Short: "Run an automation once against test input",
				Method: http.MethodPost, Path: "/automations/{id}/test", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The automation's id"}},
			},
			{
				Name: "runs", Short: "Recent runs of an automation",
				Method: http.MethodGet, Path: "/automations/{id}/runs", Paginate: true,
				Args: []argSpec{{Name: "id", Help: "The automation's id"}},
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("STATUS", "status"), colf("STARTED", "created_at", "time"), colt("DETAIL", "error", 40),
				}, Empty: "This automation has not run yet."},
			},
		},
	}
}

func formSpec() resource {
	formColumns := []output.Column{
		col("ID", "id"), colt("NAME", "name", 30), col("STATUS", "status"),
		col("VIEWS", "views_count"), col("SUBMISSIONS", "submissions_count"),
	}
	return resource{
		Name:    "form",
		Aliases: []string{"forms"},
		Short:   "Lead capture forms",
		Group:   groupWork,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List forms",
				Method: http.MethodGet, Path: "/forms",
				Table: output.Table{Root: "data", Columns: formColumns, Empty: "No forms yet."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one form",
				Method: http.MethodGet, Path: "/forms/{id}",
				Args:  []argSpec{{Name: "id", Help: "The form's id"}},
				Table: output.Table{Columns: formColumns},
			},
			{
				Name: "create", Short: "Create a form",
				Method: http.MethodPost, Path: "/forms", Body: bodyRequired,
				Flag:  []flagSpec{{Name: "name", Short: "n", Help: "Form name"}},
				Table: output.Table{Columns: formColumns},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a form",
				Method: http.MethodPatch, Path: "/forms/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The form's id"}},
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Form name"},
					{Name: "status", Help: "draft or published"},
					{Name: "redirect-url", Help: "Where to send a visitor after submitting"},
				},
				Success: "Form updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a form",
				Method: http.MethodDelete, Path: "/forms/{id}",
				Args:    []argSpec{{Name: "id", Help: "The form's id"}},
				Success: "Form deleted.",
			},
			{
				Name: "submissions", Short: "A form's submissions",
				Method: http.MethodGet, Path: "/forms/{id}/submissions", Paginate: true,
				Args: []argSpec{{Name: "id", Help: "The form's id"}},
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), colt("EMAIL", "email", 34), colf("WHEN", "created_at", "time"),
				}, Empty: "No submissions yet."},
			},
			{
				Name: "stats", Short: "A form's view and completion numbers",
				Method: http.MethodGet, Path: "/forms/{id}/stats",
				Args: []argSpec{{Name: "id", Help: "The form's id"}},
			},
			{
				Name: "config", Short: "The workspace's form configuration",
				Method: http.MethodGet, Path: "/forms/config",
			},
			{
				Name: "domain", Short: "The domain forms are served from",
				Method: http.MethodGet, Path: "/forms/domain",
			},
			{
				Name: "set-domain", Short: "Set the domain forms are served from",
				Method: http.MethodPut, Path: "/forms/domain", Body: bodyRequired,
				Flag:    []flagSpec{{Name: "domain", Help: "The custom forms domain", Key: "forms_domain"}},
				Success: "Forms domain set.",
			},
			{
				Name: "verify-domain", Short: "Check the forms domain's DNS",
				Method: http.MethodPost, Path: "/forms/domain/verify", Body: bodyOptional,
			},
		},
	}
}

func dealSpec() resource {
	dealColumns := []output.Column{
		col("ID", "id"), colt("NAME", "name", 32), col("STATUS", "status"),
		col("VALUE", "value"), col("CURRENCY", "currency"), colf("CLOSES", "expected_close_date", "date"),
	}
	return resource{
		Name:    "deal",
		Aliases: []string{"deals"},
		Short:   "CRM deals",
		Group:   groupData,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List deals",
				Method: http.MethodGet, Path: "/crm/deals", Paginate: true,
				Flag:  withPaging(),
				Table: output.Table{Root: "data", Columns: dealColumns, Empty: "No deals yet."},
			},
			{
				Name: "search", Short: "Search deals with a filter body",
				Method: http.MethodPost, Path: "/crm/deals/search", Body: bodyOptional, Paginate: true,
				Flag:  withPaging(),
				Table: output.Table{Root: "data", Columns: dealColumns, Empty: "Nothing matched."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one deal",
				Method: http.MethodGet, Path: "/crm/deals/{id}",
				Args:  []argSpec{{Name: "id", Help: "The deal's id"}},
				Table: output.Table{Columns: dealColumns},
			},
			{
				Name: "create", Short: "Create a deal",
				Method: http.MethodPost, Path: "/crm/deals", Body: bodyRequired,
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Deal name"},
					{Name: "pipeline", Help: "The pipeline it belongs to", Key: "pipeline_id"},
					{Name: "stage", Help: "The stage it starts in", Key: "stage_id"},
					{Name: "contact", Help: "The contact it is with", Key: "contact_id"},
					{Name: "value", Help: "Deal value", Kind: flagInt},
					{Name: "currency", Help: "Currency code"},
				},
				Table: output.Table{Columns: dealColumns},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a deal",
				Method: http.MethodPatch, Path: "/crm/deals/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The deal's id"}},
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Deal name"},
					{Name: "stage", Help: "Move it to this stage", Key: "stage_id"},
					{Name: "status", Help: "open, won or lost"},
					{Name: "value", Help: "Deal value", Kind: flagInt},
				},
				Success: "Deal updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a deal",
				Method: http.MethodDelete, Path: "/crm/deals/{id}",
				Args:    []argSpec{{Name: "id", Help: "The deal's id"}},
				Success: "Deal deleted.",
			},
			{
				Name: "summary", Short: "Deal totals by stage and status",
				Method: http.MethodPost, Path: "/crm/deals/summary", Body: bodyOptional,
			},
		},
	}
}

func pipelineSpec() resource {
	return resource{
		Name:    "pipeline",
		Aliases: []string{"pipelines"},
		Short:   "CRM pipelines and their stages",
		Group:   groupData,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List pipelines with their stages",
				Method: http.MethodGet, Path: "/crm/pipelines",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("NAME", "name"), col("POSITION", "position"),
				}, Empty: "No pipelines yet."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one pipeline",
				Method: http.MethodGet, Path: "/crm/pipelines/{id}",
				Args: []argSpec{{Name: "id", Help: "The pipeline's id"}},
			},
			{
				Name: "create", Short: "Create a pipeline",
				Method: http.MethodPost, Path: "/crm/pipelines", Body: bodyRequired,
				Flag: []flagSpec{{Name: "name", Short: "n", Help: "Pipeline name"}},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Rename a pipeline",
				Method: http.MethodPatch, Path: "/crm/pipelines/{id}", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The pipeline's id"}},
				Flag:    []flagSpec{{Name: "name", Short: "n", Help: "Pipeline name"}},
				Success: "Pipeline updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a pipeline",
				Method: http.MethodDelete, Path: "/crm/pipelines/{id}",
				Args:    []argSpec{{Name: "id", Help: "The pipeline's id"}},
				Success: "Pipeline deleted.",
			},
			{
				Name: "add-stage", Short: "Add a stage to a pipeline",
				Method: http.MethodPost, Path: "/crm/pipelines/{id}/stages", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The pipeline's id"}},
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Stage name (required)"},
					{Name: "color", Help: "Stage colour, such as #0ea5e9 (required)"},
				},
			},
			{
				Name: "edit-stage", Short: "Change a stage",
				Method: http.MethodPatch, Path: "/crm/pipelines/{id}/stages/{stage}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The pipeline's id"}, {Name: "stage", Help: "The stage's id"}},
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Stage name"},
					{Name: "color", Help: "Stage colour"},
				},
				Success: "Stage updated.",
			},
			{
				Name: "delete-stage", Short: "Delete a stage",
				Method: http.MethodDelete, Path: "/crm/pipelines/{id}/stages/{stage}",
				Args:    []argSpec{{Name: "id", Help: "The pipeline's id"}, {Name: "stage", Help: "The stage's id"}},
				Success: "Stage deleted.",
			},
		},
	}
}

func taskSpec() resource {
	taskColumns := []output.Column{
		col("ID", "id"), colt("TITLE", "title", 40), col("STATUS", "status"), colf("DUE", "due_at", "date"),
	}
	return resource{
		Name:    "task",
		Aliases: []string{"tasks"},
		Short:   "CRM tasks and follow-ups",
		Group:   groupData,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List tasks",
				Method: http.MethodGet, Path: "/crm/tasks", Paginate: true,
				Flag:  withPaging(),
				Table: output.Table{Root: "data", Columns: taskColumns, Empty: "No tasks."},
			},
			{
				Name: "search", Short: "Search tasks with a filter body",
				Method: http.MethodPost, Path: "/crm/tasks/search", Body: bodyOptional, Paginate: true,
				Flag:  withPaging(),
				Table: output.Table{Root: "data", Columns: taskColumns, Empty: "Nothing matched."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one task",
				Method: http.MethodGet, Path: "/crm/tasks/{id}",
				Args:  []argSpec{{Name: "id", Help: "The task's id"}},
				Table: output.Table{Columns: taskColumns},
			},
			{
				Name: "create", Short: "Create a task",
				Method: http.MethodPost, Path: "/crm/tasks", Body: bodyRequired,
				Flag: []flagSpec{
					{Name: "title", Short: "t", Help: "What needs doing"},
					{Name: "contact", Help: "The contact it is about", Key: "contact_id"},
					{Name: "due", Help: "When it is due (RFC 3339)", Key: "due_date"},
				},
				Table: output.Table{Columns: taskColumns},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a task",
				Method: http.MethodPatch, Path: "/crm/tasks/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The task's id"}},
				Flag: []flagSpec{
					{Name: "title", Short: "t", Help: "What needs doing"},
					{Name: "status", Help: "pending, in_progress, completed or cancelled"},
					{Name: "due", Help: "When it is due (RFC 3339)", Key: "due_date"},
				},
				Success: "Task updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a task",
				Method: http.MethodDelete, Path: "/crm/tasks/{id}",
				Args:    []argSpec{{Name: "id", Help: "The task's id"}},
				Success: "Task deleted.",
			},
			{
				Name: "summary", Short: "Task counts by status",
				Method: http.MethodPost, Path: "/crm/tasks/summary", Body: bodyOptional,
			},
			{
				Name: "types", Short: "The task types in use",
				Method: http.MethodGet, Path: "/crm/task-types",
			},
		},
	}
}

func placementSpec() resource {
	testTable := output.Table{
		Root: "data",
		Columns: []output.Column{
			col("ID", "id"),
			colt("SENDER", "sender_email", 30),
			colt("SUBJECT", "subject", 30),
			col("PANEL", "panel"),
			col("STATUS", "status"),
			col("INBOX", "summary.inbox"),
			col("TABS", "summary.promotions"),
			col("SPAM", "summary.spam"),
			col("MISSING", "summary.missing"),
			colf("CREATED", "created_at", "time"),
		},
		Empty: "No placement tests yet. Start one with `warmbly placement test --mailbox MAILBOX_ID --campaign CAMPAIGN_ID`.",
	}
	batchTable := output.Table{
		Root: "data",
		Columns: []output.Column{
			col("ID", "id"),
			colt("SUBJECT", "subject", 30),
			col("MAILBOXES", "sender_count"),
			col("STATUS", "status"),
			col("DONE", "progress.completed"),
			col("SKIPPED", "progress.skipped"),
			col("INBOX", "summary.inbox"),
			col("SPAM", "summary.spam"),
			colf("CREATED", "created_at", "time"),
		},
		Empty: "No placement batches yet. Start one with `warmbly placement batch-start --scope campaign --scope-campaign CAMPAIGN_ID --campaign CAMPAIGN_ID`.",
	}
	batchFlags := []flagSpec{
		{Name: "mailbox", Help: "Test from this mailbox's id (repeatable); instead of --scope", Kind: flagStrings, Key: "sender_account_ids"},
		{Name: "scope", Help: "campaign (a campaign's mailboxes) or workspace (every mailbox)", Key: "sender_scope[type]"},
		{Name: "scope-campaign", Help: "The campaign whose mailboxes to test, with --scope campaign", Key: "sender_scope[campaign_id]"},
		{Name: "only-provider", Help: "Only mailboxes hosted by this provider, e.g. google_workspace (repeatable)", Kind: flagStrings, Key: "sender_scope[providers]"},
		{Name: "only-domain", Help: "Only mailboxes sending from this domain (repeatable)", Kind: flagStrings, Key: "sender_scope[domains]"},
		{Name: "only-tag", Help: "Only mailboxes with this tag id (repeatable)", Kind: flagStrings, Key: "sender_scope[tag_ids]"},
		{Name: "include-inactive", Help: "Keep disconnected mailboxes", Kind: flagBool, Key: "sender_scope[include_inactive]"},
		{Name: "untested-days", Help: "Only mailboxes with no finished placement test in this many days", Kind: flagInt, Key: "sender_scope[untested_days]"},
		{Name: "sample", Help: "all, random, percent, per_domain or per_provider", Key: "sample[mode]"},
		{Name: "sample-count", Help: "Mailboxes for random, or per group for per_domain and per_provider", Kind: flagInt, Key: "sample[count]"},
		{Name: "sample-percent", Help: "Share of mailboxes for percent, 1 to 100", Kind: flagInt, Key: "sample[percent]"},
		{Name: "stratify", Help: "Spread a random or percent sample across provider or domain", Key: "sample[stratify]"},
		{Name: "campaign", Help: "Test this campaign's copy", Key: "campaign_id"},
		{Name: "step", Help: "The step to test; with --campaign", Key: "sequence_id"},
		{Name: "contact", Help: "Render the copy for this contact's id", Key: "contact_id"},
		{Name: "subject", Help: "Subject of an ad-hoc template", Key: "subject"},
		{Name: "text", Help: "Plain-text body of an ad-hoc template", Key: "body_plain"},
		{Name: "html", Help: "HTML body of an ad-hoc template", Key: "body_html"},
		{Name: "tracking", Help: "campaign, on, off or compare (sends twice, with and without)", Key: "tracking"},
		{Name: "panel", Help: "instance, workspace or cloud", Key: "panel"},
		{Name: "seed", Help: "Only this seed inbox's id, with --panel workspace (repeatable)", Kind: flagStrings, Key: "seed_ids"},
		{Name: "provider", Help: "Only seeds at this provider, e.g. gmail or outlook (repeatable)", Kind: flagStrings, Key: "families"},
		{Name: "on-unavailable", Help: "defer (retry a mailbox that cannot send yet, the default) or skip", Key: "on_unavailable"},
		{Name: "max-usd", Help: "Pay up to this many dollars in total for tests past this month's free ones", Kind: flagFloat, Key: "max_usd"},
		{Name: "max-credits", Help: "Older form of --max-usd, counted in credits", Kind: flagInt, Key: "max_credits"},
	}
	return resource{
		Name:    "placement",
		Aliases: []string{"placement-test", "placement-tests"},
		Short:   "Test where a template lands: inbox, a Gmail tab or spam",
		Group:   groupData,
		Long: `Send a campaign step or a template from one of your mailboxes to a panel of
seed inboxes and see where each copy landed.

Every copy is a real send from that mailbox, counted against its daily limit,
so starting a test asks before it does it. A batch runs the same test from many
mailboxes, a few at a time.`,
		Endpoints: []endpoint{
			{Name: "overview", Short: "Available placement panels and this month's allowance", Method: http.MethodGet, Path: "/placement/overview",
				Flag: []flagSpec{{Name: "mailbox", Help: "Check managed test availability for this sending mailbox", Query: true, Key: "sender_account_id"}}},
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List placement tests",
				Method: http.MethodGet, Path: "/placement/tests", Paginate: true,
				Flag:  withPaging(flagSpec{Name: "campaign", Help: "Only this campaign's tests", Query: true, Key: "campaign_id"}),
				Table: testTable,
			},
			{
				Name: "view", Aliases: []string{"get", "show"}, Short: "Show one placement test and its results",
				Method: http.MethodGet, Path: "/placement/tests/{id}",
				Args: []argSpec{{Name: "id", Help: "The test's id"}},
			},
			{
				Name: "test", Aliases: []string{"run", "start"}, Short: "Start a placement test",
				Method: http.MethodPost, Path: "/placement/tests", Body: bodyRequired, Sends: true, Idempotent: true,
				Example: "  $ warmbly placement test --mailbox MAILBOX_ID --campaign CAMPAIGN_ID --step STEP_ID\n" +
					"  $ warmbly placement test --mailbox MAILBOX_ID --subject \"Quick question\" --text \"Hi there\" --tracking compare",
				Flag: []flagSpec{
					{Name: "mailbox", Help: "The mailbox to send from (required)", Key: "sender_account_id"},
					{Name: "campaign", Help: "Test this campaign's copy", Key: "campaign_id"},
					{Name: "step", Help: "The step to test; with --campaign", Key: "sequence_id"},
					{Name: "contact", Help: "Render the copy for this contact's id; the campaign's first lead when omitted", Key: "contact_id"},
					{Name: "subject", Help: "Subject of an ad-hoc template", Key: "subject"},
					{Name: "text", Help: "Plain-text body of an ad-hoc template", Key: "body_plain"},
					{Name: "html", Help: "HTML body of an ad-hoc template", Key: "body_html"},
					{Name: "tracking", Help: "campaign, on, off or compare (sends twice, with and without)", Key: "tracking"},
					{Name: "panel", Help: "instance, workspace, cloud or managed (four real sends per selected provider using the reviewed --subject and --text)", Key: "panel"},
					{Name: "seed", Help: "Only this seed inbox's id, with --panel workspace (repeatable)", Kind: flagStrings, Key: "seed_ids"},
					{Name: "provider", Help: "Recipient provider (repeatable). Managed tests support google_workspace and microsoft365, default both", Kind: flagStrings, Key: "families"},
					{Name: "pace", Help: "spaced (10 minutes plus 20–60 seconds for managed tests) or quick (a few seconds apart)", Key: "pace"},
					{Name: "gap-minutes", Help: "Minutes between spaced managed copies before the 20–60 second delay (5 to 60, default 10)", Kind: flagInt, Key: "gap_minutes"},
					{Name: "max-usd", Help: "Pay up to this many dollars when this month's free tests are used up", Kind: flagFloat, Key: "max_usd"},
					{Name: "max-credits", Help: "Older form of --max-usd, counted in credits", Kind: flagInt, Key: "max_credits"},
				},
				Table: testTable,
			},
			{
				Name: "cancel", Short: "Stop the copies of a running test that have not been sent",
				Method: http.MethodPost, Path: "/placement/tests/{id}/cancel", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The test's id"}},
				Success: "Placement test cancelled.",
			},
			{
				Name: "seeds", Short: "List your mailboxes and which are seed inboxes",
				Method: http.MethodGet, Path: "/placement/seeds",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "email_account_id"), colt("MAILBOX", "email", 36), col("PROVIDER", "label"),
					colf("SEED", "seed", "bool"), colt("NOTE", "blocker", 40),
				}, Empty: "No mailboxes in this workspace."},
			},
			{
				Name: "set-seed", Short: "Make a mailbox a seed inbox, or an ordinary mailbox again",
				Method: http.MethodPut, Path: "/placement/seeds/{id}", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The mailbox's id"}},
				Example: "  $ warmbly placement set-seed MAILBOX_ID --seed\n  $ warmbly placement set-seed MAILBOX_ID --seed=false",
				Flag:    []flagSpec{{Name: "seed", Help: "true to make it a seed inbox, false to stop", Kind: flagBool, Key: "seed"}},
				Success: "Seed inbox updated.",
			},
			{
				Name: "monitor", Short: "Show a campaign's scheduled placement test",
				Method: http.MethodGet, Path: "/campaigns/{id}/placement-monitor",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
			},
			{
				Name: "set-monitor", Short: "Schedule or change a campaign's placement test",
				Method: http.MethodPut, Path: "/campaigns/{id}/placement-monitor", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Example: "  $ warmbly placement set-monitor CAMPAIGN_ID --enabled --interval-days 7 --alert-below 70",
				Flag: []flagSpec{
					{Name: "enabled", Help: "Run the scheduled test", Kind: flagBool, Key: "enabled"},
					{Name: "interval-days", Help: "Days between tests, 1 to 30", Kind: flagInt, Key: "interval_days"},
					{Name: "alert-below", Help: "Alert when the inbox rate falls below this percent", Kind: flagInt, Key: "alert_below"},
					{Name: "panel", Help: "instance, workspace or cloud", Key: "panel"},
					{Name: "pause-on-alert", Help: "Pause the campaign when it alerts", Kind: flagBool, Key: "pause_on_alert"},
				},
				Success: "Placement monitor saved.",
			},
			{
				Name: "delete-monitor", Short: "Stop a campaign's scheduled placement test",
				Method: http.MethodDelete, Path: "/campaigns/{id}/placement-monitor",
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Success: "Placement monitor removed.",
			},
			{
				Name: "batches", Short: "List placement batches: one test run from many mailboxes",
				Method: http.MethodGet, Path: "/placement/batches", Paginate: true,
				Flag:  withPaging(),
				Table: batchTable,
			},
			{
				Name: "batch", Aliases: []string{"batch-view"}, Short: "Show a batch with its placement by domain and provider",
				Method: http.MethodGet, Path: "/placement/batches/{id}",
				Args: []argSpec{{Name: "id", Help: "The batch's id"}},
			},
			{
				Name: "batch-preview", Short: "Count the mailboxes, tests, copies and credits a batch would take",
				Method: http.MethodPost, Path: "/placement/batches/preview", Body: bodyRequired,
				Example: "  $ warmbly placement batch-preview --scope campaign --scope-campaign CAMPAIGN_ID --sample percent --sample-percent 10 --stratify provider --campaign CAMPAIGN_ID --step STEP_ID",
				Flag:    batchFlags,
			},
			{
				Name: "batch-start", Aliases: []string{"batch-test"}, Short: "Run a placement test from many mailboxes, a few at a time",
				Method: http.MethodPost, Path: "/placement/batches", Body: bodyRequired, Sends: true, Idempotent: true,
				Example: "  $ warmbly placement batch-start --scope campaign --scope-campaign CAMPAIGN_ID --campaign CAMPAIGN_ID --step STEP_ID\n" +
					"  $ warmbly placement batch-start --scope workspace --untested-days 30 --sample per_domain --sample-count 2 --subject \"Quick question\" --text \"Hi there\"",
				Flag:  batchFlags,
				Table: batchTable,
			},
			{
				Name: "batch-senders", Short: "List a batch's mailboxes, worst inbox rate first",
				Method: http.MethodGet, Path: "/placement/batches/{id}/senders", Paginate: true,
				Args: []argSpec{{Name: "id", Help: "The batch's id"}},
				Flag: withPaging(
					flagSpec{Name: "sort", Help: "worst (default), best, email or status", Query: true},
					flagSpec{Name: "status", Help: "Only mailboxes in this status: queued, deferred, running, completed, skipped, failed or cancelled", Query: true},
					flagSpec{Name: "search", Help: "Only addresses containing this text", Query: true, Key: "q"},
				),
				Table: output.Table{Root: "data", Columns: []output.Column{
					colt("MAILBOX", "sender_email", 34), col("PROVIDER", "sender_family_label"), col("STATUS", "status"),
					col("INBOX", "summary.inbox"), col("SPAM", "summary.spam"), col("MISSING", "summary.missing"),
					colt("REASON", "detail", 40),
				}, Empty: "No mailboxes match."},
			},
			{
				Name: "batch-cancel", Short: "Stop a batch; copies already sent keep being classified",
				Method: http.MethodPost, Path: "/placement/batches/{id}/cancel", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The batch's id"}},
				Success: "Placement batch cancelled.",
			},
			{
				Name: "coverage", Short: "How many mailboxes finished a placement test in the last 7 and 30 days",
				Method: http.MethodGet, Path: "/placement/coverage",
			},
		},
	}
}

func analyticsSpec() resource {
	return resource{
		Name:    "analytics",
		Aliases: []string{"stats"},
		Short:   "The numbers: sends, opens, replies, deliverability, warmup",
		Group:   groupData,
		Endpoints: []endpoint{
			{
				Name: "dashboard", Short: "The headline numbers, for the workspace or chosen campaigns and folders",
				Method: http.MethodGet, Path: "/analytics/dashboard",
				Example: "  $ warmbly analytics dashboard --period 30d --folders <folder-id> --campaigns <id>,<id>",
				Flag: []flagSpec{
					{Name: "period", Help: "7d, 30d or 90d", Query: true},
					{Name: "campaigns", Help: "Only these campaigns, comma-separated ids", Query: true, Key: "campaign_ids"},
					{Name: "folders", Help: "Only the campaigns in these folders, comma-separated ids", Query: true, Key: "folder_ids"},
				},
			},
			{Name: "deliverability", Short: "Bounces, complaints and placement", Method: http.MethodGet, Path: "/analytics/deliverability"},
			{
				Name: "warmup", Short: "Warmup analytics over a date range",
				Method: http.MethodGet, Path: "/analytics/warmup",
				Example: "  $ warmbly analytics warmup --from 2026-01-01 --to 2026-01-31",
				Flag: []flagSpec{
					{Name: "from", Help: "Start of the range, YYYY-MM-DD", Query: true},
					{Name: "to", Help: "End of the range, YYYY-MM-DD", Query: true},
					{Name: "mailbox", Help: "Only this mailbox", Query: true, Key: "email_id"},
				},
			},
			{
				Name: "mailboxes", Aliases: []string{"accounts"}, Short: "Per-mailbox analytics",
				Method: http.MethodGet, Path: "/analytics/accounts",
				Table: output.Table{Root: "data", Columns: []output.Column{
					colt("MAILBOX", "email", 32), col("SENT", "sent"), col("OPENED", "opened"),
					col("REPLIED", "replied"), col("BOUNCED", "bounced"),
				}, Empty: "No mailbox analytics yet."},
			},
			{
				Name: "mailbox", Aliases: []string{"account"}, Short: "One mailbox's analytics",
				Method: http.MethodGet, Path: "/analytics/accounts/{id}",
				Args: []argSpec{{Name: "id", Help: "The mailbox's id"}},
			},
			{
				Name: "campaign", Short: "One campaign's analytics, all time or for the emails sent in a date range",
				Method: http.MethodGet, Path: "/analytics/campaigns/{id}",
				Example: "  $ warmbly analytics campaign ID --from 2026-09-01 --to 2026-09-07",
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Flag: []flagSpec{
					{Name: "from", Help: "First day of the range, YYYY-MM-DD (with --to; omit both for all time)", Query: true},
					{Name: "to", Help: "Last day of the range, YYYY-MM-DD, included (with --from)", Query: true},
				},
			},
			{
				Name: "campaign-daily", Short: "One campaign's daily series",
				Method: http.MethodGet, Path: "/analytics/campaigns/{id}/daily",
				Example: "  $ warmbly analytics campaign-daily ID --from 2026-09-01 --to 2026-09-30",
				Args:    []argSpec{{Name: "id", Help: "The campaign's id"}},
				Flag: []flagSpec{
					{Name: "from", Help: "First day of the range, YYYY-MM-DD (required)", Query: true},
					{Name: "to", Help: "Last day of the range, YYYY-MM-DD, included (required)", Query: true},
				},
			},
			{
				Name: "campaign-hourly", Short: "One campaign's hourly series",
				Method: http.MethodGet, Path: "/analytics/campaigns/{id}/hourly",
				Args: []argSpec{{Name: "id", Help: "The campaign's id"}},
			},
			{
				Name: "compare", Short: "Compare campaigns side by side over a date range",
				Method: http.MethodGet, Path: "/analytics/campaigns/compare",
				Example: "  $ warmbly analytics compare --ids ID_A,ID_B --from 2026-01-01 --to 2026-01-31",
				Flag: []flagSpec{
					{Name: "ids", Help: "Campaign ids to compare (required)", Kind: flagStrings, Query: true},
					{Name: "from", Help: "Start of the range, YYYY-MM-DD (required)", Query: true},
					{Name: "to", Help: "End of the range, YYYY-MM-DD (required)", Query: true},
				},
			},
			{Name: "usage", Short: "API and plan usage", Method: http.MethodGet, Path: "/analytics/usage"},
		},
	}
}

func auditSpec() resource {
	return resource{
		Name:  "audit",
		Short: "The workspace's audit trail",
		Group: groupData,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls", "log"}, Short: "List audit entries, newest first",
				Method: http.MethodGet, Path: "/audit-logs", Paginate: true,
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					colf("WHEN", "created_at", "time"), col("ACTION", "action"), col("ENTITY", "entity_type"),
					colt("ACTOR", "actor_email", 30), colt("IP", "ip_address", 18),
				}, Empty: "Nothing in the audit log yet."},
			},
		},
	}
}

func advisorSpec() resource {
	return resource{
		Name:  "advisor",
		Short: "Warmbly's recommendations for this workspace",
		Group: groupData,
		Endpoints: []endpoint{
			{Name: "summary", Short: "What the advisor thinks overall", Method: http.MethodGet, Path: "/advisor/summary"},
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List open recommendations",
				Method: http.MethodGet, Path: "/advisor/recommendations",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("SEVERITY", "severity"), colt("TITLE", "title", 50), col("STATUS", "status"),
				}, Empty: "Nothing to advise on. That is the good outcome."},
			},
			{Name: "settings", Short: "How the advisor is configured", Method: http.MethodGet, Path: "/advisor/settings"},
			{Name: "refresh", Short: "Recompute the recommendations now", Method: http.MethodPost, Path: "/advisor/refresh", Body: bodyOptional},
			{
				Name: "apply", Short: "Apply a recommendation",
				Method: http.MethodPost, Path: "/advisor/recommendations/{id}/apply", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The recommendation's id"}},
				Success: "Recommendation applied.",
			},
			{
				Name: "dismiss", Short: "Dismiss a recommendation",
				Method: http.MethodPost, Path: "/advisor/recommendations/{id}/dismiss", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The recommendation's id"}},
				Success: "Recommendation dismissed.",
			},
			{
				Name: "snooze", Short: "Snooze a recommendation",
				Method: http.MethodPost, Path: "/advisor/recommendations/{id}/snooze", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The recommendation's id"}},
				Flag:    []flagSpec{{Name: "days", Help: "How many days, 1 to 90 (required)", Kind: flagInt}},
				Success: "Recommendation snoozed.",
			},
			{
				Name: "undo", Short: "Undo an applied recommendation",
				Method: http.MethodPost, Path: "/advisor/recommendations/{id}/undo", Body: bodyOptional,
				Args:    []argSpec{{Name: "id", Help: "The recommendation's id"}},
				Success: "Recommendation undone.",
			},
		},
	}
}

func webhookSpec() resource {
	webhookColumns := []output.Column{
		col("ID", "id"), colt("URL", "url", 44), col("ENABLED", "enabled"),
		col("FAILURES", "consecutive_failures"), colf("LAST OK", "last_success_at", "time"),
	}
	return resource{
		Name:    "webhook",
		Aliases: []string{"webhooks"},
		Short:   "Webhook endpoints and their deliveries",
		Group:   groupDevelop,
		Long: `Manage the HTTPS endpoints Warmbly posts events to.

Every delivery is HMAC signed with the endpoint's secret, so rotating a secret
means updating the receiver at the same time.`,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List webhook endpoints",
				Method: http.MethodGet, Path: "/webhooks",
				Table: output.Table{Root: "data", Columns: webhookColumns, Empty: "No webhook endpoints yet."},
			},
			{
				Name: "create", Short: "Create a webhook endpoint",
				Method: http.MethodPost, Path: "/webhooks", Body: bodyRequired,
				Example: "  $ warmbly webhook create --url https://example.com/hooks/warmbly --events EMAIL_REPLIED,EMAIL_BOUNCED",
				Flag: []flagSpec{
					{Name: "url", Help: "Where to POST events"},
					{Name: "description", Help: "What this endpoint is for"},
					{Name: "events", Help: "Event types to subscribe to", Kind: flagStrings, Key: "event_types"},
				},
				Table: output.Table{Columns: webhookColumns},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a webhook endpoint",
				Method: http.MethodPatch, Path: "/webhooks/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The endpoint's id"}},
				Long: `Replace a webhook endpoint's settings. Every field is written: pass --url
and --events each time, a description left out is cleared, and the endpoint is
enabled unless --enabled=false is given.`,
				Flag: []flagSpec{
					{Name: "url", Help: "Where to POST events (required)"},
					{Name: "description", Help: "What this endpoint is for"},
					{Name: "events", Help: "Event types to subscribe to", Kind: flagStrings, Key: "event_types"},
					{Name: "enabled", Help: "Whether it receives events", Kind: flagBool},
				},
				Success: "Webhook updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a webhook endpoint",
				Method: http.MethodDelete, Path: "/webhooks/{id}",
				Args:    []argSpec{{Name: "id", Help: "The endpoint's id"}},
				Success: "Webhook deleted.",
			},
			{
				Name: "verify", Short: "Send a verification ping to the endpoint",
				Method: http.MethodPost, Path: "/webhooks/{id}/verify", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The endpoint's id"}},
			},
			{
				Name: "rotate-secret", Short: "Rotate the endpoint's signing secret",
				Method: http.MethodPost, Path: "/webhooks/{id}/rotate-secret", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The endpoint's id"}},
				Long: `Rotate the HMAC secret this endpoint's deliveries are signed with.

The new secret is in the response and nowhere else. Update the receiver before
the next event fires, or its signature check will fail.`,
			},
			{
				Name: "deliveries", Short: "Recent deliveries across endpoints",
				Method: http.MethodGet, Path: "/webhooks/deliveries", Paginate: true,
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					colf("WHEN", "created_at", "time"), col("EVENT", "event_type"), col("STATUS", "response_status"), colt("ERROR", "error", 40),
				}, Empty: "Nothing has been delivered yet."},
			},
			{
				Name: "redeliver", Short: "Send one delivery again",
				Method: http.MethodPost, Path: "/webhooks/deliveries/{delivery}/redeliver", Body: bodyOptional,
				Args:    []argSpec{{Name: "delivery", Help: "The delivery's id"}},
				Success: "Redelivery queued.",
			},
			{
				Name: "event-types", Short: "Every event type a webhook can subscribe to",
				Method: http.MethodGet, Path: "/webhooks/event-types",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("TYPE", "type"), col("CATEGORY", "category"), colt("DESCRIPTION", "description", 60),
				}, Empty: "No event types reported."},
			},
			{
				Name: "drops", Short: "Events dropped because the endpoint was throttled",
				Method: http.MethodGet, Path: "/webhooks/throttle-drops",
			},
		},
	}
}

func keySpec() resource {
	keyColumns := []output.Column{
		col("ID", "id"), colt("NAME", "name", 34), col("PREFIX", "key_prefix"),
		col("STATUS", "status"), colf("LAST USED", "last_used_at", "time"),
	}
	return resource{
		Name:    "key",
		Aliases: []string{"keys", "api-key", "api-keys"},
		Short:   "API keys for this workspace",
		Group:   groupDevelop,
		Long: `Manage the workspace's API keys.

The key this CLI is signed in with is one of these, named for the machine that
created it. A key's secret exists only in the create response.`,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List API keys",
				Method: http.MethodGet, Path: "/api-keys", Paginate: true,
				Flag:  withPaging(),
				Table: output.Table{Root: "data", Columns: keyColumns, Empty: "No API keys yet."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one API key",
				Method: http.MethodGet, Path: "/api-keys/{id}",
				Args:  []argSpec{{Name: "id", Help: "The key's id"}},
				Table: output.Table{Columns: keyColumns},
			},
			{
				Name: "create", Short: "Create an API key",
				Method: http.MethodPost, Path: "/api-keys", Body: bodyRequired,
				Long: `Create an API key.

The secret is in this response and is never retrievable again. Store it before
you close the terminal.`,
				Example: "  $ warmbly key create --name \"CI deploy\" --permissions 8388607",
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "What the key is for"},
					{Name: "description", Help: "Longer note"},
					{Name: "permissions", Help: "Scope bitmask; see `warmbly key permissions`", Kind: flagInt},
					{Name: "rate-limit", Help: "Requests per minute for this key", Kind: flagInt, Key: "rate_limit_per_minute"},
					{Name: "allowed-ips", Help: "Restrict the key to these IPs or CIDRs", Kind: flagStrings, Key: "allowed_ips"},
				},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a key's name, scopes or restrictions",
				Method: http.MethodPatch, Path: "/api-keys/{id}", Body: bodyRequired,
				Args: []argSpec{{Name: "id", Help: "The key's id"}},
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "What the key is for"},
					{Name: "description", Help: "Longer note"},
					{Name: "permissions", Help: "Scope bitmask", Kind: flagInt},
					{Name: "rate-limit", Help: "Requests per minute for this key", Kind: flagInt, Key: "rate_limit_per_minute"},
				},
				Success: "API key updated.",
			},
			{
				Name: "revoke", Aliases: []string{"rm", "delete"}, Short: "Revoke an API key",
				Method: http.MethodDelete, Path: "/api-keys/{id}",
				Args:    []argSpec{{Name: "id", Help: "The key's id"}},
				Success: "API key revoked.",
			},
			{
				Name: "purge", Aliases: []string{"destroy"}, Short: "Delete a revoked API key for good",
				Method: http.MethodDelete, Path: "/api-keys/{id}/permanent",
				Long: `Remove a revoked or expired key from the workspace, along with its
request log.

This is the step after ` + "`warmbly key revoke`" + `, not a shortcut past it: a key that
could still authenticate is refused. Note that ` + "`delete`" + ` is an alias of ` + "`revoke`" + `,
which ends a key but leaves it listed; ` + "`purge`" + ` is the one that removes the row.`,
				Args:    []argSpec{{Name: "id", Help: "The key's id"}},
				Success: "API key deleted.",
			},
			{
				Name: "permissions", Aliases: []string{"scopes"}, Short: "Every grantable scope and its bit value",
				Method: http.MethodGet, Path: "/api-keys/permissions",
			},
			{
				Name: "logs", Short: "One key's request log",
				Method: http.MethodGet, Path: "/api-keys/{id}/logs", Paginate: true,
				Args: []argSpec{{Name: "id", Help: "The key's id"}},
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					colf("WHEN", "created_at", "time"), col("METHOD", "method"), colt("ENDPOINT", "endpoint", 40),
					col("STATUS", "response_code"), col("MS", "response_time_ms"),
				}, Empty: "This key has not been used."},
			},
			{
				Name: "analytics", Short: "One key's usage over time",
				Method: http.MethodGet, Path: "/api-keys/{id}/analytics",
				Args: []argSpec{{Name: "id", Help: "The key's id"}},
				Flag: []flagSpec{{Name: "interval", Help: "hour or day", Query: true}},
			},
			{
				Name: "usage", Short: "API key usage across the workspace",
				Method: http.MethodGet, Path: "/api-keys/usage/summary",
			},
		},
	}
}

func oauthAppSpec() resource {
	appColumns := []output.Column{
		col("ID", "id"), colt("NAME", "name", 30), col("CLIENT", "client_id"), colf("CREATED", "created_at", "time"),
	}
	return resource{
		Name:    "oauth-app",
		Aliases: []string{"oauth-apps"},
		Short:   "OAuth applications you publish",
		Group:   groupDevelop,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List OAuth applications",
				Method: http.MethodGet, Path: "/oauth/applications",
				Table: output.Table{Root: "data", Columns: appColumns, Empty: "No OAuth applications yet."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one application",
				Method: http.MethodGet, Path: "/oauth/applications/{id}",
				Args:  []argSpec{{Name: "id", Help: "The application's id"}},
				Table: output.Table{Columns: appColumns},
			},
			{
				Name: "create", Short: "Create an OAuth application",
				Method: http.MethodPost, Path: "/oauth/applications", Body: bodyRequired,
				Flag: []flagSpec{
					{Name: "name", Short: "n", Help: "Application name"},
					{Name: "redirect-uris", Help: "Allowed redirect URIs", Kind: flagStrings, Key: "redirect_uris"},
					{Name: "scopes", Help: "API permission bitmask the app may request (required; see the permissions reference)", Kind: flagInt},
				},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change an application",
				Method: http.MethodPatch, Path: "/oauth/applications/{id}", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The application's id"}},
				Success: "Application updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete an application",
				Method: http.MethodDelete, Path: "/oauth/applications/{id}",
				Args:    []argSpec{{Name: "id", Help: "The application's id"}},
				Success: "Application deleted.",
			},
			{
				Name: "rotate-secret", Short: "Rotate the application's client secret",
				Method: http.MethodPost, Path: "/oauth/applications/{id}/rotate-secret", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The application's id"}},
			},
		},
	}
}

func toolSpec() resource {
	return resource{
		Name:    "tool",
		Aliases: []string{"tools"},
		Short:   "The AI tool registry, callable over REST",
		Group:   groupDevelop,
		Long: `The same tool registry the dashboard agent and MCP use, exposed as
plain REST for function-calling agents that do not speak MCP.

The signed-in key needs the AI_AGENT scope, and everything a tool can do
is bounded by its scopes.`,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List the tools this key may call",
				Method: http.MethodGet, Path: "/ai/tools",
				Flag: []flagSpec{{Name: "format", Help: "openai emits function-calling manifests", Query: true}},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("NAME", "name"), colt("DESCRIPTION", "description", 60),
				}, Empty: "No tools available to this key."},
			},
			{
				Name: "call", Short: "Run one tool",
				Method: http.MethodPost, Path: "/ai/tools/{name}/call", Body: bodyOptional,
				Args:    []argSpec{{Name: "name", Help: "The tool's name, not a uuid"}},
				Example: "  $ warmbly tool call list_campaigns\n  $ warmbly tool call search_contacts -f query=acme.com",
			},
		},
	}
}

// orgSpec is deliberately one command. Every /organization/* route is JWT
// only: members, roles, invitations, exports and the danger zone all depend on
// a human-bound session and refuse an API key, which is the only credential
// this CLI holds. Shipping commands that can never succeed would be worse than
// not shipping them, so what is left is what GET /me answers, and the rest is
// a link to the dashboard.
func orgSpec() resource {
	return resource{
		Name:    "org",
		Aliases: []string{"organization", "workspace"},
		Short:   "Which workspace you are signed in to",
		Group:   groupData,
		Long: `Show the workspace this credential belongs to.

Members, roles, invitations, billing and workspace exports are session-only on
the API and cannot be driven with a key. ` + "`warmbly browse settings`" + ` opens
them in the dashboard.`,
		Endpoints: []endpoint{
			{
				Name: "view", Aliases: []string{"current", "me"}, Short: "Show the workspace and who you are in it",
				Method: http.MethodGet, Path: "/me",
				Table: output.Table{Columns: []output.Column{
					col("USER", "email"),
					col("WORKSPACE", "organization_name"),
					col("WORKSPACE ID", "organization_id"),
					col("AUTH", "auth_type"),
				}},
			},
		},
	}
}

func teamSpec() resource {
	return resource{
		Name:    "team",
		Aliases: []string{"teams"},
		Short:   "Named groups of members, for CRM ownership and routing",
		Group:   groupData,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List teams",
				Method: http.MethodGet, Path: "/teams",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("NAME", "name"), col("MEMBERS", "member_count"),
				}, Empty: "No teams yet."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one team",
				Method: http.MethodGet, Path: "/teams/{id}",
				Args: []argSpec{{Name: "id", Help: "The team's id"}},
			},
			{
				Name: "create", Short: "Create a team",
				Method: http.MethodPost, Path: "/teams", Body: bodyRequired,
				Flag: []flagSpec{{Name: "name", Short: "n", Help: "Team name"}},
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Rename a team",
				Method: http.MethodPatch, Path: "/teams/{id}", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The team's id"}},
				Flag:    []flagSpec{{Name: "name", Short: "n", Help: "Team name"}},
				Success: "Team updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a team",
				Method: http.MethodDelete, Path: "/teams/{id}",
				Args:    []argSpec{{Name: "id", Help: "The team's id"}},
				Success: "Team deleted.",
			},
			{
				Name: "add-member", Short: "Add a member to a team",
				Method: http.MethodPost, Path: "/teams/{id}/members", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The team's id"}},
				Flag:    []flagSpec{{Name: "user", Help: "The member's user id", Key: "user_id"}},
				Success: "Member added.",
			},
			{
				Name: "remove-member", Short: "Remove a member from a team",
				Method: http.MethodDelete, Path: "/teams/{id}/members/{user}",
				Args:    []argSpec{{Name: "id", Help: "The team's id"}, {Name: "user", Help: "The member's user id"}},
				Success: "Member removed.",
			},
		},
	}
}

func settingsSpec() resource {
	return resource{
		Name:  "settings",
		Short: "Workspace-wide sending and suppression settings",
		Group: groupData,
		Endpoints: []endpoint{
			{
				Name: "view", Aliases: []string{"get", "outreach"}, Short: "Show the outreach settings",
				Method: http.MethodGet, Path: "/outreach/settings",
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change the outreach settings",
				Method: http.MethodPatch, Path: "/outreach/settings/merge", Body: bodyRequired,
				Long: `Change the workspace's outreach settings.

Wrap the fields to change in {"settings":{...}}. Omitted fields keep their saved
values. An array replaces that list in full.

These apply across every campaign, so they are the right place for a policy
decision (auto-suppress on bounce, honour unsubscribes globally) and the wrong
place for a per-campaign one.`,
				Success: "Outreach settings updated.",
			},
		},
	}
}

func warmupRoutingSpec() resource {
	return resource{
		Name:    "warmup-routing",
		Aliases: []string{"routing"},
		Short:   "Rules deciding which mailboxes warm with which",
		Group:   groupData,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List routing rules",
				Method: http.MethodGet, Path: "/warmup/routing",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("NAME", "name"), col("ENABLED", "enabled"),
				}, Empty: "No warmup routing rules; the default pool policy applies."},
			},
			{
				Name: "create", Short: "Create a routing rule",
				Method: http.MethodPost, Path: "/warmup/routing", Body: bodyRequired,
			},
			{
				Name: "edit", Aliases: []string{"update"}, Short: "Change a routing rule",
				Method: http.MethodPatch, Path: "/warmup/routing/{id}", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The rule's id"}},
				Success: "Routing rule updated.",
			},
			{
				Name: "delete", Aliases: []string{"rm"}, Short: "Delete a routing rule",
				Method: http.MethodDelete, Path: "/warmup/routing/{id}",
				Args:    []argSpec{{Name: "id", Help: "The rule's id"}},
				Success: "Routing rule deleted.",
			},
		},
	}
}

func integrationSpec() resource {
	return resource{
		Name:    "integration",
		Aliases: []string{"integrations"},
		Short:   "Third-party connections",
		Group:   groupDevelop,
		Long: `Manage connections to third-party tools.

Connecting one usually needs a browser (OAuth consent), so creating a
connection stays in the dashboard. Everything after that is here.`,
		Endpoints: []endpoint{
			{
				Name: "catalog", Short: "Every integration this instance offers",
				Method: http.MethodGet, Path: "/integrations/catalog",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("KEY", "key"), col("NAME", "name"), col("CATEGORY", "category"),
				}, Empty: "No integrations available."},
			},
			{
				Name: "list", Aliases: []string{"ls", "connections"}, Short: "List this workspace's connections",
				Method: http.MethodGet, Path: "/integrations/connections",
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("ID", "id"), col("PROVIDER", "provider"), col("STATUS", "status"), colf("CONNECTED", "created_at", "time"),
				}, Empty: "Nothing connected."},
			},
			{
				Name: "view", Aliases: []string{"get"}, Short: "Show one connection",
				Method: http.MethodGet, Path: "/integrations/connections/{id}",
				Args: []argSpec{{Name: "id", Help: "The connection's id"}},
			},
			{
				Name: "test", Short: "Check a connection still works",
				Method: http.MethodPost, Path: "/integrations/connections/{id}/test", Body: bodyOptional,
				Args: []argSpec{{Name: "id", Help: "The connection's id"}},
			},
			{
				Name: "runs", Short: "A connection's recent runs",
				Method: http.MethodGet, Path: "/integrations/connections/{id}/runs", Paginate: true,
				Args: []argSpec{{Name: "id", Help: "The connection's id"}},
				Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: []output.Column{
					colf("WHEN", "created_at", "time"), col("STATUS", "status"), colt("DETAIL", "error", 44),
				}, Empty: "This connection has not run yet."},
			},
			{
				Name: "push", Short: "Push data through a connection now",
				Method: http.MethodPost, Path: "/integrations/connections/{id}/push", Body: bodyRequired,
				Args:    []argSpec{{Name: "id", Help: "The connection's id"}},
				Example: "  $ warmbly integration push CONNECTION_ID --contacts CONTACT_ID,CONTACT_ID",
				Flag:    []flagSpec{{Name: "contacts", Help: "Contact ids to push", Kind: flagStrings}},
			},
			{
				Name: "disconnect", Aliases: []string{"rm"}, Short: "Disconnect an integration",
				Method: http.MethodDelete, Path: "/integrations/connections/{id}",
				Args:    []argSpec{{Name: "id", Help: "The connection's id"}},
				Success: "Integration disconnected.",
			},
		},
	}
}

// migrationEndpoints is the migration command set; base is /migrations or an
// agency's, and lead is the positional arguments the base needs.
func migrationEndpoints(base string, lead []argSpec, agency bool) []endpoint {
	withLead := func(extra ...argSpec) []argSpec { return append(append([]argSpec{}, lead...), extra...) }
	id := argSpec{Name: "id", Help: "The migration's id"}
	show := output.Table{Columns: []output.Column{
		col("ID", "id"), col("PROVIDER", "provider"), colt("LABEL", "label", 30), col("STATUS", "status"),
		colf("STARTED", "started_at", "time"), colf("FINISHED", "finished_at", "time"),
	}}
	createExample := "  $ printf '{\"provider\":\"smartlead\",\"credentials\":[{\"api_key\":\"%s\"}]}' \"$SMARTLEAD_API_KEY\" \\\n      | warmbly migration create --input -\n  $ warmbly migration create --input @smartlead.json"
	startExample := "  $ warmbly migration start MIG --kinds blocklist,campaigns,leads --in-flight continue"
	startLong := `Start a scanned migration (status ready). Choose what to bring over and how
leads part way through a sequence are treated.

Imported campaigns arrive as drafts and are never launched.`
	if agency {
		createExample = "  $ warmbly agency migration create AGENCY --input @smartlead.json"
		startExample = "  $ warmbly agency migration start AGENCY MIG --input @targets.json"
		startLong += `

An agency maps every scanned source workspace onto a client in "targets":
{"options":{...},"targets":[{"workspace_id":"...","key":0,"organization_id":"..."},
{"workspace_id":"...","key":0,"create_name":"Acme"},{"workspace_id":"...","skip":true}]}.
Creating a client needs AGENCY_MANAGE_CLIENTS as well as AGENCY_MIGRATE.`
	}
	return []endpoint{
		{
			Name: "providers", Short: "List the tools Warmbly migrates from and the credentials each needs",
			Method: http.MethodGet, Path: base + "/providers", Args: withLead(),
			Table: output.Table{Root: "data", Columns: []output.Column{
				col("ID", "id"), col("NAME", "label"), col("WORKSPACES", "workspaces"), col("KEY PER WORKSPACE", "multi_key"), col("MAILBOX PASSWORDS", "mailbox_secrets"),
			}},
		},
		{
			Name: "list", Aliases: []string{"ls"}, Short: "List migrations, newest first",
			Method: http.MethodGet, Path: base, Args: withLead(), Paginate: true, Flag: withPaging(),
			Table: output.Table{Root: "data", Columns: []output.Column{
				col("ID", "id"), col("PROVIDER", "provider"), colt("LABEL", "label", 30), col("STATUS", "status"), colf("CREATED", "created_at", "time"),
			}, Empty: "No migrations yet."},
		},
		{
			Name: "view", Aliases: []string{"get", "show"}, Short: "Show a migration: inventory, progress and follow-up",
			Method: http.MethodGet, Path: base + "/{id}", Args: withLead(id), Table: show,
		},
		{
			Name: "create", Short: "Connect another tool by its API key and scan what it holds",
			Long: `Check the key and scan the source account. Nothing is imported until
` + "`start`" + `.

The body is {"provider":"smartlead","label":"...","credentials":[{"api_key":"..."}]},
one credentials object per key, keyed by the fields ` + "`providers`" + ` lists. Pipe
it in or read it from a file so the key stays out of your shell history. The
server seals it and never returns it.`,
			Method: http.MethodPost, Path: base, Args: withLead(), Body: bodyRequired, Idempotent: true,
			Example: createExample,
			Table:   show,
		},
		{
			Name: "start", Short: "Start a scanned migration",
			Long:   startLong,
			Method: http.MethodPost, Path: base + "/{id}/start", Args: withLead(id), Body: bodyOptional,
			Example: startExample,
			Flag: []flagSpec{
				{Name: "kinds", Help: "What to bring over: blocklist, mailboxes, campaigns, leads", Kind: flagStrings, Key: "options[kinds]"},
				{Name: "campaign-ids", Help: "Only these source campaign ids", Kind: flagStrings, Key: "options[campaign_ids]"},
				{Name: "in-flight", Help: "Leads mid-sequence: skip (default) or restart", Key: "options[in_flight]"},
				{Name: "skip-finished", Help: "Leave out completed or archived campaigns", Kind: flagBool, Key: "options[skip_finished]"},
				{Name: "warmup", Help: "Start warmup on mailboxes that connect", Kind: flagBool, Key: "options[warmup]"},
			},
			Table: show,
		},
		{
			Name: "cancel", Short: "Cancel a migration and wipe its stored keys",
			Method: http.MethodPost, Path: base + "/{id}/cancel", Args: withLead(id), Table: show,
		},
		{
			Name: "link-senders", Short: "Link draft campaigns to sender mailboxes connected since",
			Method: http.MethodPost, Path: base + "/{id}/link-senders", Args: withLead(id), Table: show,
		},
		{
			Name: "delete", Aliases: []string{"rm", "dismiss"}, Short: "Remove a finished migration from the list",
			Method: http.MethodDelete, Path: base + "/{id}", Args: withLead(id),
			Success: "Migration removed.",
		},
	}
}

func migrationSpec() resource {
	return resource{
		Name:    "migration",
		Aliases: []string{"migrations", "migrate"},
		Short:   "Migrate in from another outreach tool",
		Group:   groupData,
		Long: `Bring a workspace over from Smartlead, Instantly, lemlist and other tools:
the blocklist, mailboxes, campaigns and leads.

Create a migration with the tool's API key, look at what the scan found, then
start it. Imported campaigns arrive as drafts and are never launched.`,
		Endpoints: migrationEndpoints("/migrations", nil, false),
	}
}

func agencySpec() resource {
	agencyArg := []argSpec{{Name: "agency", Help: "The agency's id, from `warmbly agency list`"}}
	return resource{
		Name:    "agency",
		Aliases: []string{"agencies"},
		Short:   "Agencies: clients, the agency home and migrations into clients",
		Group:   groupData,
		Long: `Work across an agency's client workspaces with an agency API key
(wmagency_...) in WARMBLY_TOKEN, or a signed-in session.

To run any other command inside one client, add --organization <client id>
(or set WARMBLY_ORGANIZATION).`,
		Endpoints: []endpoint{
			{
				Name: "list", Aliases: []string{"ls"}, Short: "List your agencies",
				Method: http.MethodGet, Path: "/agency",
				Table: output.Table{Root: "data", Columns: []output.Column{col("ID", "id"), colt("NAME", "name", 40), col("STATUS", "status")}, Empty: "You are not part of an agency."},
			},
			{
				Name: "view", Aliases: []string{"get", "show"}, Short: "Show one agency",
				Method: http.MethodGet, Path: "/agency/{agency}", Args: agencyArg,
			},
			{
				Name: "overview", Short: "Every client at a glance, problems first",
				Method: http.MethodGet, Path: "/agency/{agency}/overview", Args: agencyArg,
			},
			{
				Name: "usage", Short: "The shared send pool and what each client used",
				Method: http.MethodGet, Path: "/agency/{agency}/usage", Args: agencyArg,
			},
			{
				Name: "mailboxes", Short: "Mailboxes across client workspaces",
				Method: http.MethodGet, Path: "/agency/{agency}/mailboxes", Args: agencyArg,
				Flag: withPaging(
					flagSpec{Name: "client", Help: "Only these client workspace ids", Kind: flagStrings, Query: true},
					flagSpec{Name: "query", Short: "q", Help: "Search addresses", Query: true, Key: "q"},
					flagSpec{Name: "attention", Help: "Only mailboxes that need attention", Kind: flagBool, Query: true},
				),
			},
		},
		Children: []resource{
			{
				Name:    "clients",
				Aliases: []string{"client"},
				Short:   "The agency's client workspaces",
				Endpoints: []endpoint{
					{
						Name: "list", Aliases: []string{"ls"}, Short: "List client workspaces",
						Method: http.MethodGet, Path: "/agency/{agency}/clients", Args: agencyArg,
						Table: output.Table{Root: "data", Columns: []output.Column{
							col("ID", "organization_id"), colt("NAME", "name", 40), colf("ADDED", "added_at", "time"),
						}, Empty: "No client workspaces yet."},
					},
					{
						Name: "create", Short: "Create a client workspace",
						Method: http.MethodPost, Path: "/agency/{agency}/clients", Args: agencyArg, Body: bodyRequired, Idempotent: true,
						Example: "  $ warmbly agency clients create AGENCY --name \"Acme\" --timezone Europe/London",
						Flag: []flagSpec{
							{Name: "name", Help: "The client workspace's name"},
							{Name: "timezone", Help: "IANA timezone, e.g. Europe/London"},
						},
					},
				},
			},
			{
				Name:    "migration",
				Aliases: []string{"migrations", "migrate"},
				Short:   "Migrate client accounts in from another outreach tool",
				Long: `One source account, its workspaces mapped onto client workspaces.
An agency key needs AGENCY_MIGRATE.`,
				Endpoints: migrationEndpoints("/agency/{agency}/migrations", agencyArg, true),
			},
		},
	}
}

func storeSpec() resource {
	idArg := func(what string) []argSpec { return []argSpec{{Name: "id", Help: "The " + what + "'s id"}} }
	orderColumns := []output.Column{
		col("ID", "id"), col("STATUS", "status"), colf("DUE", "due_now_micros", "micros"),
		colf("CHARGED", "charged_micros", "micros"), colf("REFUNDED", "refunded_micros", "micros"),
		colf("CREATED", "created_at", "time"), colf("COMPLETED", "completed_at", "time"),
	}
	domainColumns := []output.Column{
		col("ID", "id"), colt("DOMAIN", "name", 34), col("SOURCE", "source"), col("STATUS", "status"),
		colf("EXPIRES", "expires_at", "date"), colf("AUTO-RENEW", "auto_renew", "bool"),
		colf("RENEWS AT", "renew_micros", "micros"), col("MAILBOXES", "mailbox_count"),
	}
	dnsColumns := []output.Column{
		col("ID", "id"), col("TYPE", "type"), colt("NAME", "name", 30), colt("CONTENT", "content", 44),
		col("TTL", "ttl"), col("PRIORITY", "priority"), colf("MANAGED", "managed", "bool"), col("PURPOSE", "purpose"),
	}
	mailboxColumns := []output.Column{
		col("ID", "id"), colt("MAILBOX", "email", 34), col("PROVIDER", "provider"), col("STATUS", "status"),
		col("CONNECTED", "connect_state"), colf("MONTHLY", "monthly_micros", "micros"),
		colf("PAID THROUGH", "paid_through", "date"), colf("CANCELS", "cancels_at", "date"),
	}
	return resource{
		Name:    "store",
		Aliases: []string{"shop"},
		Short:   "Buy domains and mailboxes, and manage what you bought",
		Group:   groupWork,
		Long: `Buy sending domains and mailboxes for this workspace, and look after them:
orders, renewals, DNS records, forwarding and mailbox sign-ins.

Reading needs a key with READ_STORE; changing anything needs MANAGE_STORE.
Buying, renewing, auto-renew, cancelling or resuming a mailbox, a transfer
code and the registrant also need the member behind the key to hold
manage_billing. Buying spends the workspace balance, so ` + "`store buy`" + ` and every
other command that charges ask first; --yes skips the question.`,
		Commands: storeCommands,
		Endpoints: []endpoint{
			{
				Name: "status", Short: "Whether the store is open here, prices, limits and the balance",
				Method: http.MethodGet, Path: "/store/status",
				Table: output.Table{Columns: []output.Column{
					colf("ENABLED", "enabled", "bool"), colf("PLAN", "plan_active", "bool"),
					colf("BALANCE", "balance.balance_micros", "micros"), colf("MAILBOX / MONTH", "mailbox_monthly_micros", "micros"),
					col("PROVIDERS", "providers"), col("PER DOMAIN", "limits.mailboxes_per_domain_recommended"),
				}},
			},
			{
				Name: "search", Short: "Search for domains to register, with prices",
				Method: http.MethodGet, Path: "/store/domains/search",
				Args:    []argSpec{{Name: "query", Help: "A name or keyword, such as getacme", Field: "q"}},
				Example: "  $ warmbly store search getacme\n  $ warmbly store search getacme --tlds com,io",
				Flag:    []flagSpec{{Name: "tlds", Help: "Only these endings, comma separated (com,io)", Kind: flagStrings, Query: true}},
				Table: output.Table{Root: "data", Columns: []output.Column{
					col("DOMAIN", "domain"), colf("AVAILABLE", "available", "bool"), col("YEARS", "years"),
					colf("PRICE", "price_micros", "micros"), colf("RENEWS / YEAR", "renew_micros", "micros"), col("WHY NOT", "reason"),
				}, Empty: "Nothing matched. Try another name."},
			},
			{
				Name: "orders", Short: "List orders, newest first",
				Method: http.MethodGet, Path: "/store/orders", Paginate: true, Flag: withPaging(),
				Table: output.Table{Root: "data", Columns: orderColumns, Empty: "No orders yet. `warmbly store buy --help` shows how to place one."},
			},
		},
		Children: []resource{
			{
				Name:     "order",
				Short:    "One order and its progress",
				Commands: storeOrderCommands,
				Endpoints: []endpoint{
					{
						Name: "view", Aliases: []string{"get", "show"}, Short: "Show one order, its steps, domains and mailboxes",
						Method: http.MethodGet, Path: "/store/orders/{id}", Args: idArg("order"),
						Table: output.Table{Columns: orderColumns},
					},
				},
			},
			{
				Name:    "domains",
				Aliases: []string{"domain"},
				Short:   "Domains bought here or connected from another registrar",
				Endpoints: []endpoint{
					{
						Name: "list", Aliases: []string{"ls"}, Short: "List the workspace's domains",
						Method: http.MethodGet, Path: "/store/domains", Paginate: true, Flag: withPaging(),
						Table: output.Table{Root: "data", Columns: domainColumns, Empty: "No domains yet."},
					},
					{
						Name: "view", Aliases: []string{"get", "show"}, Short: "Show one domain, its mail records and DNS",
						Method: http.MethodGet, Path: "/store/domains/{id}", Args: idArg("domain"),
						Table: output.Table{Columns: domainColumns},
					},
					{
						Name: "renew", Short: "Renew a purchased domain for another year now",
						Method: http.MethodPost, Path: "/store/domains/{id}/renew", Args: idArg("domain"), Idempotent: true,
						Confirm: "charges the workspace balance for a year of the domain",
						Table:   output.Table{Columns: domainColumns},
					},
					{
						Name: "auto-renew", Short: "Turn a purchased domain's automatic renewal on or off",
						Method: http.MethodPatch, Path: "/store/domains/{id}", Idempotent: true,
						Args: []argSpec{
							{Name: "id", Help: "The domain's id"},
							{Name: "state", Help: "on or off", Field: "auto_renew", Toggle: true},
						},
						Example: "  $ warmbly store domains auto-renew DOMAIN_ID on",
						Success: "Auto-renew updated.",
					},
					{
						Name: "forwarding", Short: "Send the domain's website visitors to a URL",
						Long: `Forward visitors of the domain's website to an https URL.
An empty URL ("") turns forwarding off.`,
						Method: http.MethodPatch, Path: "/store/domains/{id}", Idempotent: true,
						Args: []argSpec{
							{Name: "id", Help: "The domain's id"},
							{Name: "url", Help: "An https URL, or \"\" to stop forwarding", Field: "forwarding_url"},
						},
						Example: "  $ warmbly store domains forwarding DOMAIN_ID https://acme.com",
						Success: "Forwarding updated.",
					},
					{
						Name: "transfer-out", Short: "Get the transfer code to move a purchased domain to another registrar",
						Method: http.MethodPost, Path: "/store/domains/{id}/transfer-out", Args: idArg("domain"), Idempotent: true,
						Confirm: "unlocks the domain for transfer and prints its transfer code",
						Table:   output.Table{Columns: []output.Column{col("TRANSFER CODE", "auth_code")}},
					},
					{
						Name: "lookup", Short: "Show who hosts a domain's DNS and how to connect it",
						Method: http.MethodGet, Path: "/store/domains/lookup",
						Args:  []argSpec{{Name: "domain", Help: "The domain name, such as acme.com", Field: "domain"}},
						Table: output.Table{Columns: []output.Column{col("DOMAIN", "domain"), col("DNS PROVIDER", "dns_provider.name"), col("RECOMMENDED", "recommended_method")}},
					},
					{
						Name: "connect", Short: "Connect a domain registered elsewhere",
						Long: `Connect a domain the workspace already owns at another registrar, so
mailboxes can be bought on it. --method cloudflare has Warmbly write the
records in a connected Cloudflare account (--cloudflare-account-id);
--method nameservers moves its DNS here. Adding records by hand at another
DNS provider is no longer offered.`,
						Method: http.MethodPost, Path: "/store/domains/connect", Idempotent: true,
						Args:    []argSpec{{Name: "domain", Help: "The domain name, such as acme.com", Field: "domain"}},
						Flag:    []flagSpec{{Name: "method", Help: "cloudflare or nameservers"}, {Name: "cloudflare-account-id", Help: "For cloudflare: the Cloudflare account to use"}},
						Example: "  $ warmbly store domains connect acme.com --method nameservers",
						Table:   output.Table{Columns: domainColumns},
					},
					{
						Name: "change-connection", Short: "Move a connected domain to Cloudflare or to nameservers",
						Method: http.MethodPost, Path: "/store/domains/{id}/connection", Args: idArg("domain"), Idempotent: true,
						Flag:  []flagSpec{{Name: "method", Help: "cloudflare or nameservers"}, {Name: "cloudflare-account-id", Help: "For cloudflare: the Cloudflare account to use"}},
						Table: output.Table{Columns: domainColumns},
					},
					{
						Name: "check-connection", Short: "Check a connected domain's nameservers or records now",
						Method: http.MethodPost, Path: "/store/domains/{id}/connection/check", Args: idArg("domain"), Idempotent: true,
						Table: output.Table{Columns: domainColumns},
					},
					{
						Name: "regenerate-connection", Short: "Start a lapsed domain connection again",
						Method: http.MethodPost, Path: "/store/domains/{id}/connection/regenerate", Args: idArg("domain"), Idempotent: true,
						Table: output.Table{Columns: domainColumns},
					},
					{
						Name: "remove", Aliases: []string{"rm"}, Short: "Remove a connected domain from the workspace",
						Method: http.MethodDelete, Path: "/store/domains/{id}", Args: idArg("domain"), Idempotent: true,
						Success: "Domain removed.",
					},
				},
				Children: []resource{
					{
						Name:  "dns",
						Short: "DNS records on a store domain",
						Endpoints: []endpoint{
							{
								Name: "list", Aliases: []string{"ls"}, Short: "List the domain's DNS records",
								Long:   "List the domain's DNS records. With --json this prints the whole domain, its records under dns.",
								Method: http.MethodGet, Path: "/store/domains/{id}", Args: idArg("domain"),
								Table: output.Table{Root: "dns", Columns: dnsColumns, Empty: "No DNS records on this domain."},
							},
							{
								Name: "add", Short: "Add a DNS record",
								Method: http.MethodPost, Path: "/store/domains/{id}/dns", Args: idArg("domain"), Body: bodyRequired, Idempotent: true,
								Example: "  $ warmbly store domains dns add DOMAIN_ID --type TXT --name @ --content \"v=spf1 -all\"\n  $ warmbly store domains dns add DOMAIN_ID --type MX --name @ --content mx.acme.com --priority 10",
								Flag: []flagSpec{
									{Name: "type", Help: "Record type: A, AAAA, CNAME, MX, TXT, ..."},
									{Name: "name", Help: "Host name, @ for the domain itself"},
									{Name: "content", Help: "The record's value"},
									{Name: "ttl", Help: "Time to live in seconds", Kind: flagInt},
									{Name: "priority", Help: "Priority, for MX and SRV", Kind: flagInt},
								},
								Table: output.Table{Columns: dnsColumns},
							},
							{
								Name: "edit", Aliases: []string{"update"}, Short: "Change a DNS record",
								Method: http.MethodPatch, Path: "/store/domains/{id}/dns/{record}", Body: bodyRequired, Idempotent: true,
								Args: []argSpec{{Name: "id", Help: "The domain's id"}, {Name: "record", Help: "The record's id"}},
								Flag: []flagSpec{
									{Name: "name", Help: "Host name, @ for the domain itself"},
									{Name: "content", Help: "The record's value"},
									{Name: "ttl", Help: "Time to live in seconds", Kind: flagInt},
									{Name: "priority", Help: "Priority, for MX and SRV", Kind: flagInt},
								},
								Table: output.Table{Columns: dnsColumns},
							},
							{
								Name: "delete", Aliases: []string{"rm"}, Short: "Delete a DNS record",
								Method: http.MethodDelete, Path: "/store/domains/{id}/dns/{record}", Idempotent: true,
								Args:    []argSpec{{Name: "id", Help: "The domain's id"}, {Name: "record", Help: "The record's id"}},
								Success: "DNS record deleted.",
							},
							{
								Name: "check", Short: "Look the domain's records up in public DNS",
								Method: http.MethodPost, Path: "/store/domains/{id}/dns/check", Args: idArg("domain"),
								Table: output.Table{Root: "records", Columns: []output.Column{
									col("TYPE", "type"), colt("NAME", "name", 30), colt("CONTENT", "content", 44), col("STATUS", "status"),
								}, Empty: "No records to check."},
							},
						},
					},
				},
			},
			{
				Name:    "mailboxes",
				Aliases: []string{"mailbox"},
				Short:   "Mailboxes bought here, billed monthly",
				Endpoints: []endpoint{
					{
						Name: "list", Aliases: []string{"ls"}, Short: "List purchased mailboxes",
						Method: http.MethodGet, Path: "/store/mailboxes", Paginate: true, Flag: withPaging(),
						Table: output.Table{Root: "data", Columns: mailboxColumns, Empty: "No purchased mailboxes yet."},
					},
					{
						Name: "rename", Short: "Change the name a purchased mailbox sends as",
						Method: http.MethodPatch, Path: "/store/mailboxes/{id}", Args: idArg("mailbox"), Body: bodyRequired, Idempotent: true,
						Example: "  $ warmbly store mailboxes rename MAILBOX_ID --first Ada --last Lovelace",
						Flag: []flagSpec{
							{Name: "first", Help: "First name", Key: "first_name"},
							{Name: "last", Help: "Last name", Key: "last_name"},
						},
						Table: output.Table{Columns: mailboxColumns},
					},
					{
						Name: "cancel", Short: "Cancel a mailbox at the end of the month it is paid for",
						Method: http.MethodDelete, Path: "/store/mailboxes/{id}", Args: idArg("mailbox"), Idempotent: true,
						Confirm: "cancels the mailbox, which stops working when its paid month ends",
						Table:   output.Table{Columns: mailboxColumns},
					},
					{
						Name: "resume", Short: "Keep a cancelled mailbox, billing it monthly again",
						Method: http.MethodPost, Path: "/store/mailboxes/{id}/resume", Args: idArg("mailbox"), Idempotent: true,
						Confirm: "bills the mailbox every month again",
						Table:   output.Table{Columns: mailboxColumns},
					},
					{
						Name: "sign-in", Short: "Show a purchased mailbox's username and password",
						Method: http.MethodPost, Path: "/store/mailboxes/{id}/sign-in", Args: idArg("mailbox"),
						Confirm: "prints the mailbox's password",
						Table: output.Table{Columns: []output.Column{
							col("EMAIL", "email"), col("USERNAME", "username"), col("PASSWORD", "password"), col("SIGN IN AT", "login_url"),
						}},
					},
				},
			},
			{
				Name:  "registrant",
				Short: "The domain owner's contact details, which registering a domain needs",
				Endpoints: []endpoint{
					{
						Name: "view", Aliases: []string{"get", "show"}, Short: "Show the saved registrant",
						Method: http.MethodGet, Path: "/store/status",
						Table: output.Table{Root: "registrant", Columns: registrantColumns(), Empty: "No registrant saved. Set one with `warmbly store registrant set`."},
					},
					{
						Name: "set", Short: "Save the registrant for domains bought from now on",
						Long: `Save the domain owner's contact details. The whole record is replaced, so
pass every field (or a JSON body with --input). --phone is +<country code>.<number>,
such as +44.2071234567, and --country is a two-letter code.`,
						Method: http.MethodPut, Path: "/store/registrant", Body: bodyRequired, Idempotent: true,
						Example: "  $ warmbly store registrant set --first-name Ada --last-name Lovelace --email ada@acme.com \\\n      --phone +44.2071234567 --address1 \"1 Main St\" --city London --postal-code N1 --country GB",
						Flag: []flagSpec{
							{Name: "first-name", Help: "First name"},
							{Name: "last-name", Help: "Last name"},
							{Name: "organization", Help: "Company, if the domain belongs to one"},
							{Name: "email", Help: "Email address"},
							{Name: "phone", Help: "Phone as +<country code>.<number>"},
							{Name: "address1", Help: "Street address"},
							{Name: "address2", Help: "Second address line"},
							{Name: "city", Help: "City"},
							{Name: "state", Help: "State or region"},
							{Name: "postal-code", Help: "Postal code"},
							{Name: "country", Help: "Two-letter country code, such as GB"},
						},
						Table: output.Table{Columns: registrantColumns()},
					},
				},
			},
		},
	}
}

func registrantColumns() []output.Column {
	return []output.Column{
		col("FIRST", "first_name"), col("LAST", "last_name"), col("ORGANIZATION", "organization"),
		col("EMAIL", "email"), col("PHONE", "phone"), col("CITY", "city"), col("COUNTRY", "country"),
	}
}
