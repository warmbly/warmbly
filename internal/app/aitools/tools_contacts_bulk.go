package aitools

import (
	"context"
	"encoding/json"
	"fmt"
	"sort"
	"strconv"
	"strings"

	"github.com/warmbly/warmbly/internal/app/contact"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
)

// addContactsMax caps one add_contacts call, the same size as an import chunk.
const addContactsMax = 500

// addContactsColumns are the built-in fields an add_contacts row maps onto, in column order.
var addContactsColumns = []models.ContactImportColumnTarget{
	models.ContactImportTargetEmail, models.ContactImportTargetFirstName, models.ContactImportTargetLastName,
	models.ContactImportTargetCompany, models.ContactImportTargetPhone,
}

func (d Deps) registerBulkContactTools(r *Registry) {
	if d.Contacts == nil {
		return
	}
	r.Register(Tool{
		Name: "add_contacts",
		Description: fmt.Sprintf("Create or update up to %d contacts in one call through the contact importer. "+
			"Each row is answered on its own: imported (new), updated or skipped (an existing contact with that address) or failed with a reason, "+
			"with the contact id. One bad row never fails the others, and an empty field never clears a stored one. "+
			"Custom field keys are letters, numbers, underscores, spaces or dashes, stored as given and case-sensitive in templates ({{.key}}).", addContactsMax),
		InputSchema: objectSchema(map[string]any{
			"contacts": arrProp(fmt.Sprintf("The contacts, at most %d.", addContactsMax), objectSchema(map[string]any{
				"email":         strProp("Email address (required)."),
				"first_name":    strProp("First name only, such as Ana; put the surname in last_name."),
				"last_name":     strProp("Last name."),
				"company":       strProp("Company."),
				"phone":         strProp("Phone."),
				"custom_fields": objProp("Custom field key/value pairs."),
			}, "email")),
			"on_existing":  enumProp("What to do with an address the workspace already has: update fills in the fields sent (default), skip leaves it untouched.", "update", "skip"),
			"category_ids": arrProp("Label (category) UUIDs to attach to every row.", strProp("Label UUID.")),
			"segment_ids":  arrProp("Segment UUIDs to pin every row into.", strProp("Segment UUID.")),
		}, "contacts"),
		Risk:            generation.RiskWrite,
		RequiredOrgPerm: models.PermManageContacts,
		RequiredAPIPerm: models.APIPermWriteContacts,
		Handler:         d.addContacts,
	})
}

type addContactRow struct {
	Email        string            `json:"email"`
	FirstName    string            `json:"first_name"`
	LastName     string            `json:"last_name"`
	Company      string            `json:"company"`
	Phone        string            `json:"phone"`
	CustomFields map[string]string `json:"custom_fields"`
}

func (d Deps) addContacts(ctx context.Context, inv Invocation, args json.RawMessage) (string, error) {
	in, err := decodeArgs[struct {
		Contacts    []addContactRow `json:"contacts"`
		OnExisting  string          `json:"on_existing"`
		CategoryIDs []string        `json:"category_ids"`
		SegmentIDs  []string        `json:"segment_ids"`
	}](args)
	if err != nil {
		return "", err
	}
	if len(in.Contacts) == 0 {
		return "", ErrInvalidArgs
	}
	if len(in.Contacts) > addContactsMax {
		return "", fmt.Errorf("at most %d contacts a call; send the rest in another call", addContactsMax)
	}
	dedup := models.ContactImportDedupUpdate
	switch in.OnExisting {
	case "", "update":
	case "skip":
		dedup = models.ContactImportDedupSkip
	default:
		return "", ErrInvalidArgs
	}

	keys := customKeys(in.Contacts)
	mapping := make([]models.ContactImportColumnMapping, 0, len(addContactsColumns)+len(keys))
	for i, t := range addContactsColumns {
		mapping = append(mapping, models.ContactImportColumnMapping{Index: i, Target: t})
	}
	for i, k := range keys {
		mapping = append(mapping, models.ContactImportColumnMapping{Index: len(addContactsColumns) + i, Target: models.ContactImportTargetCustom, CustomKey: k})
	}
	rows := make([]contact.ImportRow, len(in.Contacts))
	for i, c := range in.Contacts {
		cells := []string{c.Email, c.FirstName, c.LastName, c.Company, c.Phone}
		for _, k := range keys {
			cells = append(cells, c.CustomFields[k])
		}
		rows[i] = contact.ImportRow{Line: i + 1, Cells: cells}
	}
	subscribed := true
	opts := &models.ContactImportCommit{
		Mapping:           mapping,
		Dedup:             dedup,
		CategoryIDs:       in.CategoryIDs,
		SegmentIDs:        in.SegmentIDs,
		SubscribedDefault: &subscribed,
		Source:            models.ContactSourceAIAssistant,
	}
	sink := &rowOutcomes{byLine: map[int]models.ContactImportRowOutcome{}}
	res, xerr := d.Contacts.RunImport(ctx, inv.UserID.String(), inv.OrgID, rows, opts, sink, nil)
	if xerr != nil {
		return "", fromErrx(xerr)
	}
	d.logAudit(ctx, inv, models.AuditActionImport, models.AuditEntityContact, nil, map[string]string{"count": strconv.Itoa(len(rows))})

	out := make([]map[string]any, len(in.Contacts))
	for i, c := range in.Contacts {
		row := map[string]any{"email": strings.TrimSpace(c.Email), "status": models.ContactImportRowFailed}
		if o, ok := sink.byLine[i+1]; ok {
			row["status"] = o.Status
			if o.ContactID != nil {
				row["contact_id"] = o.ContactID.String()
			}
			if o.Reason != "" {
				row["reason"] = o.Reason
			}
		}
		out[i] = row
	}
	return jsonResult(map[string]any{
		"total": res.Total, "imported": res.Imported, "updated": res.Updated, "skipped": res.Skipped, "failed": res.Failed,
		"rows": out, "quality": res.Quality,
	})
}

// customKeys is every custom field key the rows use, sorted so the column order is stable.
func customKeys(rows []addContactRow) []string {
	seen := map[string]bool{}
	var keys []string
	for _, r := range rows {
		for k := range r.CustomFields {
			if strings.TrimSpace(k) != "" && !seen[k] {
				seen[k] = true
				keys = append(keys, k)
			}
		}
	}
	sort.Strings(keys)
	return keys
}

// rowOutcomes keeps what became of each row of an import, by line.
type rowOutcomes struct {
	byLine map[int]models.ContactImportRowOutcome
}

func (s *rowOutcomes) Settle(_ context.Context, outcomes []models.ContactImportRowOutcome) error {
	for _, o := range outcomes {
		s.byLine[o.Line] = o
	}
	return nil
}

func (s *rowOutcomes) Cancelled(context.Context) bool { return false }
