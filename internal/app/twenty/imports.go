package twenty

import (
	"bytes"
	"context"
	"encoding/csv"
	"strings"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

const (
	allPeopleListID   = "all_people"
	allPeopleListName = "All People"
	maxImportRows     = 500
)

// Lists returns "All People" plus any saved Twenty People views.
func (s *Service) Lists(ctx context.Context, orgID uuid.UUID, query, _ string, _ int) (*models.CRMListsResult, *errx.Error) {
	client, _, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	q := strings.ToLower(strings.TrimSpace(query))
	out := make([]models.CRMList, 0, 8)
	if q == "" || strings.Contains(strings.ToLower(allPeopleListName), q) {
		out = append(out, models.CRMList{
			ExternalID: allPeopleListID,
			Name:       allPeopleListName,
			Size:       -1,
		})
	}
	var personMetaID uuid.UUID
	if meta, err := client.ListMetadata(ctx, 200, ""); err == nil {
		for _, obj := range meta.Data {
			if strings.EqualFold(obj.NameSingular, kindPerson) {
				personMetaID = obj.ID
				break
			}
		}
	}
	if personMetaID != uuid.Nil {
		if views, err := client.ListViews(ctx, personMetaID); err == nil {
			for _, v := range views {
				if v.ID == uuid.Nil || strings.TrimSpace(v.Name) == "" {
					continue
				}
				if q != "" && !strings.Contains(strings.ToLower(v.Name), q) {
					continue
				}
				out = append(out, models.CRMList{
					ExternalID: v.ID.String(),
					Name:       v.Name,
					Size:       -1,
				})
			}
		}
	}
	return &models.CRMListsResult{
		Data:       out,
		Pagination: models.Pagination{HasMore: false},
	}, nil
}

// PreviewImport reads a bounded page of Twenty People and evaluates local
// suppression and open-deal guards without creating an import draft.
func (s *Service) PreviewImport(ctx context.Context, orgID uuid.UUID, req *models.CRMImportRequest) (*models.CRMImportPreview, *errx.Error) {
	_, preview, xerr := s.collectPeopleImport(ctx, orgID, req)
	return preview, xerr
}

// Import creates a Warmbly contact import draft from the verified People page.
func (s *Service) Import(ctx context.Context, orgID, userID uuid.UUID, req *models.CRMImportRequest) (*models.CRMImportResult, *errx.Error) {
	if s.d.Importer == nil {
		return nil, errx.NewWithIdentifier(errx.NotImplemented, "twenty_import_unavailable", "Contact importer is not configured on this instance.")
	}
	rows, preview, xerr := s.collectPeopleImport(ctx, orgID, req)
	if xerr != nil {
		return nil, xerr
	}
	var buf bytes.Buffer
	w := csv.NewWriter(&buf)
	_ = w.Write([]string{"email", "first_name", "last_name", "phone", "job_title"})
	for _, r := range rows {
		_ = w.Write([]string{r.email, r.firstName, r.lastName, r.phone, r.jobTitle})
	}
	w.Flush()
	imp, xerr := s.d.Importer.Create(ctx, orgID, userID, &buf, "twenty-people.csv")
	if xerr != nil {
		return nil, xerr
	}
	return &models.CRMImportResult{ImportID: imp.ID, Preview: *preview}, nil
}

type importRow struct {
	id        uuid.UUID
	email     string
	firstName string
	lastName  string
	phone     string
	jobTitle  string
	ownerID   string
}

func (s *Service) collectPeopleImport(ctx context.Context, orgID uuid.UUID, req *models.CRMImportRequest) ([]importRow, *models.CRMImportPreview, *errx.Error) {
	if req == nil {
		return nil, nil, errx.New(errx.BadRequest, "import request is required")
	}
	viewID := ""
	listName := allPeopleListName
	if req.ListID != "" && req.ListID != allPeopleListID {
		parsed, err := uuid.Parse(req.ListID)
		if err != nil || parsed == uuid.Nil {
			return nil, nil, errx.New(errx.BadRequest, "invalid Twenty list or view id")
		}
		viewID = parsed.String()
		listName = "Saved Twenty view"
	}
	client, _, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, nil, xerr
	}
	if viewID != "" {
		var personMetaID uuid.UUID
		if meta, merr := client.ListMetadata(ctx, 200, ""); merr == nil {
			for _, obj := range meta.Data {
				if strings.EqualFold(obj.NameSingular, kindPerson) {
					personMetaID = obj.ID
					break
				}
			}
		}
		if personMetaID != uuid.Nil {
			if views, verr := client.ListViews(ctx, personMetaID); verr == nil {
				for _, v := range views {
					if v.ID.String() == viewID && strings.TrimSpace(v.Name) != "" {
						listName = strings.TrimSpace(v.Name)
						break
					}
				}
			}
		}
	}
	settings, serr := s.settingsRow(ctx, orgID)
	if serr != nil {
		return nil, nil, errx.InternalError()
	}
	var collected []importRow
	skipped := make([]models.CRMImportSkip, 0)
	skipCounts := map[string]int{}
	addSkip := func(reason string) { skipCounts[reason]++ }

	seenEmails := map[string]bool{}
	after := ""
	truncated := false
	total := 0
	for pageNo := 0; pageNo < 3; pageNo++ {
		page, err := client.QueryPeople(ctx, QueryOptions{Limit: 200, After: after, ViewID: viewID})
		if err != nil {
			return nil, nil, userError(err)
		}
		for _, person := range page.Data.People {
			if total >= maxImportRows {
				truncated = true
				break
			}
			total++
			email := NormalizeEmail(person.Emails.PrimaryEmail)
			if email == "" || !strings.Contains(email, "@") {
				addSkip("missing_email")
				continue
			}
			if seenEmails[email] {
				addSkip("duplicate")
				continue
			}
			seenEmails[email] = true
			if req.ApplyGuards && s.d.Suppress != nil {
				suppressed, serr := s.d.Suppress.IsRecipientSuppressed(ctx, orgID, email)
				if serr != nil {
					return nil, nil, errx.InternalError()
				}
				if suppressed != nil {
					addSkip("suppressed")
					continue
				}
			}
			if req.ApplyGuards && settings != nil {
				g := settings.Config.Guards
				if g.SkipOptedOut {
					if optField := settings.Config.FieldMap["opted_out"]; optField != "" && person.RawFields != nil {
						if parseOptedOutValue(person.RawFields[optField]) {
							addSkip("opted_out")
							continue
						}
					}
				}
				if len(g.SkipLifecycleStages) > 0 && person.RawFields != nil {
					if lcField := settings.Config.FieldMap["lifecycle_stage"]; lcField != "" {
						if rawStage, ok := person.RawFields[lcField].(string); ok && strings.TrimSpace(rawStage) != "" {
							matchedStage := false
							for _, st := range g.SkipLifecycleStages {
								if strings.EqualFold(strings.TrimSpace(st), strings.TrimSpace(rawStage)) {
									matchedStage = true
									break
								}
							}
							if matchedStage {
								addSkip("lifecycle")
								continue
							}
						}
					}
				}
			}
			var ownerID string
			if settings != nil && person.RawFields != nil {
				if ownerField := firstNonEmpty(strings.TrimSpace(settings.Config.FieldMap["owner"]), strings.TrimSpace(settings.Config.FieldMap["owner_id"])); ownerField != "" {
					if rawOwner, ok := person.RawFields[ownerField].(string); ok {
						ownerID = strings.TrimSpace(rawOwner)
					}
				}
			}
			collected = append(collected, importRow{
				id:        person.ID,
				email:     email,
				firstName: strings.TrimSpace(person.Name.FirstName),
				lastName:  strings.TrimSpace(person.Name.LastName),
				phone:     formatPersonPhone(person.Phones),
				jobTitle:  strings.TrimSpace(person.JobTitle),
				ownerID:   ownerID,
			})
		}
		if truncated || !page.PageInfo.HasNextPage || page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			if page.PageInfo.HasNextPage {
				truncated = true
			}
			break
		}
		if pageNo == 2 && page.PageInfo.HasNextPage {
			truncated = true
		}
		after = page.PageInfo.EndCursor
	}

	if req.ApplyGuards && settings != nil && settings.Config.Guards.SkipOtherOwners && len(collected) > 0 {
		if firstNonEmpty(strings.TrimSpace(settings.Config.FieldMap["owner"]), strings.TrimSpace(settings.Config.FieldMap["owner_id"])) == "" {
			return nil, nil, errx.New(errx.BadRequest, "owner field mapping is required when SkipOtherOwners is enabled for Twenty")
		}
		owners, oerr := s.d.Repo.ListOwners(ctx, orgID, provider)
		if oerr != nil {
			return nil, nil, errx.InternalError()
		}
		mapped := map[string]bool{}
		for _, ow := range owners {
			if ow.UserID != nil {
				mapped[ow.ExternalID] = true
			}
		}
		kept := collected[:0]
		for _, r := range collected {
			if r.ownerID != "" && !mapped[r.ownerID] {
				addSkip("other_owner")
				continue
			}
			kept = append(kept, r)
		}
		collected = kept
	}
	if req.ApplyGuards && settings != nil && settings.Config.Guards.SkipOpenDeals && len(collected) > 0 {
		emails := make([]string, len(collected))
		for i, r := range collected {
			emails[i] = r.email
		}
		existing, cerr := s.d.Repo.ContactIDsByEmail(ctx, orgID, emails)
		if cerr != nil {
			return nil, nil, errx.InternalError()
		}
		if len(existing) > 0 {
			ids := make([]uuid.UUID, 0, len(existing))
			for _, id := range existing {
				ids = append(ids, id)
			}
			openDeals, derr := s.d.Repo.OpenDealContactIDs(ctx, orgID, ids)
			if derr != nil {
				return nil, nil, errx.InternalError()
			}
			if len(openDeals) > 0 {
				kept := collected[:0]
				for _, r := range collected {
					if cid, ok := existing[r.email]; ok && openDeals[cid] {
						addSkip("open_deal")
						continue
					}
					kept = append(kept, r)
				}
				collected = kept
			}
		}
	}

	for reason, count := range skipCounts {
		skipped = append(skipped, models.CRMImportSkip{Reason: reason, Label: reason, Count: count})
	}
	sample := make([]models.CRMImportPerson, 0, min(len(collected), 5))
	for i := 0; i < len(collected) && i < 5; i++ {
		sample = append(sample, models.CRMImportPerson{
			Email:     collected[i].email,
			FirstName: collected[i].firstName,
			LastName:  collected[i].lastName,
		})
	}
	return collected, &models.CRMImportPreview{
		ListName:  listName,
		Total:     total,
		Included:  len(collected),
		Truncated: truncated,
		Skipped:   skipped,
		Sample:    sample,
	}, nil
}

// BackfillPreview reports unlinked native records that could be backfilled.
func (s *Service) BackfillPreview(ctx context.Context, orgID uuid.UUID) (*models.CRMBackfillPreview, *errx.Error) {
	if _, _, xerr := s.selectedClient(ctx, orgID); xerr != nil {
		return nil, xerr
	}
	preview, err := s.d.Repo.CountUnlinkedNative(ctx, orgID)
	if err != nil {
		return nil, errx.InternalError()
	}
	return preview, nil
}

// StartBackfill enqueues a bounded backfill job for the Twenty drainer.
func (s *Service) StartBackfill(ctx context.Context, orgID uuid.UUID, req *models.CRMBackfillRequest) *errx.Error {
	if req == nil {
		return errx.New(errx.BadRequest, "backfill options are required")
	}
	if _, _, xerr := s.selectedClient(ctx, orgID); xerr != nil {
		return xerr
	}
	if !req.Deals && !req.Tasks && !req.Notes {
		return nil
	}
	if err := s.d.Repo.EnqueueJob(ctx, &models.CRMSyncJob{
		OrganizationID: orgID,
		Provider:       provider,
		Kind:           models.CRMJobBackfill,
		DedupeKey:      "twenty:backfill:" + orgID.String(),
		Subject:        "Backfill",
		Payload:        map[string]any{"deals": req.Deals, "tasks": req.Tasks, "notes": req.Notes},
	}); err != nil {
		return errx.InternalError()
	}
	return nil
}
