package twenty

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// MirrorWriteSet is the deterministic set of local mirror mutations produced
// from a verified Twenty page. Applied inside a single checkpoint transaction.
// ArchivedRelationEdge identifies a Twenty taskTarget or noteTarget edge to
// archive inside ApplyMirrorSet.
type ArchivedRelationEdge struct {
	Generation   int64
	Kind         string
	EdgeRemoteID uuid.UUID
}

type MirrorWriteSet struct {
	Contacts      []*models.CRMContactRecord
	CompanyLinks  []*models.CRMExternalLink
	Deals         []*repository.MirrorDeal
	Tasks         []*repository.MirrorTask
	Notes         []*repository.MirrorNote
	RelationLinks []*models.TwentyRelationLink
	ArchivedEdges []ArchivedRelationEdge
	Skipped       int64
	Conflicts     int64
	Deferred      int64
}

// VersionDigest produces a deterministic SHA-256 digest of a normalized record
// so equal-timestamp edits are still detected.
func VersionDigest(v any) string {
	raw, err := json.Marshal(v)
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])
}

// BuildPeopleMirrorSet projects a page of Twenty People into CRMContactRecord
// writes without creating new Warmbly contacts on passive pulls.
func BuildPeopleMirrorSet(ctx context.Context, repo repository.CRMProviderRepository, orgID uuid.UUID, people []Person) (*MirrorWriteSet, error) {
	set := &MirrorWriteSet{}
	if len(people) == 0 {
		return set, nil
	}
	emails := make([]string, 0, len(people))
	for _, person := range people {
		if person.ID == uuid.Nil {
			return nil, errors.New("Twenty People page contains a nil id")
		}
		if e := NormalizeEmail(person.Emails.PrimaryEmail); e != "" {
			emails = append(emails, e)
		}
	}
	localIDs, err := repo.ContactIDsByEmail(ctx, orgID, emails)
	if err != nil {
		return nil, err
	}
	settings, _ := repo.GetSettings(ctx, orgID)
	seenLocal := make(map[uuid.UUID]bool, len(people))
	for _, person := range people {
		link, _ := repo.GetLinkByExternal(ctx, orgID, models.CRMProviderTwenty, "contact", person.ID.String())
		var localID uuid.UUID
		if link != nil && link.LocalID != uuid.Nil {
			localID = link.LocalID
		} else {
			email := NormalizeEmail(person.Emails.PrimaryEmail)
			if email == "" {
				set.Skipped++
				continue
			}
			id, ok := localIDs[email]
			if !ok || id == uuid.Nil {
				set.Skipped++
				continue
			}
			localID = id
		}
		if seenLocal[localID] {
			set.Conflicts++
			continue
		}
		seenLocal[localID] = true
		rec := &models.CRMContactRecord{
			OrganizationID:    orgID,
			ContactID:         localID,
			Provider:          models.CRMProviderTwenty,
			ExternalID:        person.ID.String(),
			ExternalUpdatedAt: person.UpdatedAt,
			SyncedAt:          time.Now().UTC(),
		}
		if existing, gerr := repo.GetContactRecord(ctx, orgID, localID, models.CRMProviderTwenty); gerr == nil && existing != nil {
			rec.OwnerExternalID = existing.OwnerExternalID
			rec.LifecycleStage = existing.LifecycleStage
			rec.LeadStatus = existing.LeadStatus
		}
		applyMappedPersonFields(rec, settings, person)
		set.Contacts = append(set.Contacts, rec)
	}
	return set, nil
}

// BuildCompanyMirrorSet projects Twenty Companies into durable company links
// keyed by normalized hostname or existing external ID.
func BuildCompanyMirrorSet(orgID uuid.UUID, companies []Company) (*MirrorWriteSet, error) {
	set := &MirrorWriteSet{}
	for _, co := range companies {
		if co.ID == uuid.Nil {
			return nil, errors.New("Twenty Company page contains a nil id")
		}
		domain := ""
		if co.DomainName != nil {
			domain = normalizeHost(co.DomainName.PrimaryLinkURL)
		}
		set.CompanyLinks = append(set.CompanyLinks, &models.CRMExternalLink{
			OrganizationID: orgID,
			Provider:       models.CRMProviderTwenty,
			ObjectType:     "company",
			LocalID:        co.ID,
			ExternalID:     co.ID.String(),
			Meta: map[string]any{
				"name":   strings.TrimSpace(co.Name),
				"domain": domain,
				"digest": VersionDigest(co),
			},
			SyncedAt: time.Now().UTC(),
		})
	}
	return set, nil
}

// BuildOpportunityMirrorSet projects Twenty Opportunities into MirrorDeal
// writes against the virtual Twenty pipeline and its stage options.
func BuildOpportunityMirrorSet(ctx context.Context, repo repository.CRMProviderRepository, orgID, pipelineID uuid.UUID, stageMap map[string]uuid.UUID, opps []Opportunity) (*MirrorWriteSet, error) {
	set := &MirrorWriteSet{}
	for _, opp := range opps {
		if opp.ID == uuid.Nil {
			return nil, errors.New("Twenty Opportunity page contains a nil id")
		}
		stageID, ok := stageMap[opp.Stage]
		if !ok || stageID == uuid.Nil {
			set.Skipped++
			continue
		}
		var contactID *uuid.UUID
		if opp.PointOfContact != nil && *opp.PointOfContact != uuid.Nil {
			if link, lerr := repo.GetLinkByExternal(ctx, orgID, models.CRMProviderTwenty, "contact", opp.PointOfContact.String()); lerr == nil && link != nil {
				cid := link.LocalID
				contactID = &cid
			}
		}
		var assignedTo *uuid.UUID
		if opp.OwnerID != nil && *opp.OwnerID != uuid.Nil {
			if uid, uerr := repo.UserForOwner(ctx, orgID, models.CRMProviderTwenty, opp.OwnerID.String()); uerr == nil {
				assignedTo = uid
			}
		}
		var val *float64
		currency := "USD"
		if opp.Amount != nil {
			v := MicrosToMajor(opp.Amount.AmountMicros)
			val = &v
			if strings.TrimSpace(opp.Amount.CurrencyCode) != "" {
				currency = strings.ToUpper(strings.TrimSpace(opp.Amount.CurrencyCode))
			}
		}
		var closeDate *time.Time
		if strings.TrimSpace(opp.CloseDate) != "" {
			if t, terr := parseTime(opp.CloseDate); terr == nil {
				utc := t.UTC()
				closeDate = &utc
			}
		}
		set.Deals = append(set.Deals, &repository.MirrorDeal{
			OrganizationID: orgID,
			Provider:       models.CRMProviderTwenty,
			ExternalID:     opp.ID.String(),
			PipelineID:     pipelineID,
			StageID:        stageID,
			ContactID:      contactID,
			Name:           strings.TrimSpace(opp.Name),
			Value:          val,
			Currency:       currency,
			Status:         models.DealStatusOpen,
			CloseDate:      closeDate,
			AssignedTo:     assignedTo,
			CreatedAt:      opp.CreatedAt,
			Meta: map[string]any{
				"stage":  opp.Stage,
				"digest": VersionDigest(opp),
			},
		})
	}
	return set, nil
}

// BuildTaskMirrorSet projects Twenty Tasks into MirrorTask writes.
func BuildTaskMirrorSet(ctx context.Context, repo repository.CRMProviderRepository, twRepo repository.TwentyRepository, orgID uuid.UUID, generation int64, fallbackActor uuid.UUID, tasks []Task) (*MirrorWriteSet, error) {
	set := &MirrorWriteSet{}
	for _, task := range tasks {
		if task.ID == uuid.Nil {
			return nil, errors.New("Twenty Task page contains a nil id")
		}
		var assignedTo *uuid.UUID
		if task.AssigneeID != nil && *task.AssigneeID != uuid.Nil {
			if uid, uerr := repo.UserForOwner(ctx, orgID, models.CRMProviderTwenty, task.AssigneeID.String()); uerr == nil {
				assignedTo = uid
			}
		}
		var contactID, dealID *uuid.UUID
		if twRepo != nil && generation > 0 {
			if edges, err := twRepo.ListTwentyRelationLinks(ctx, orgID, generation, "task_target", task.ID); err == nil {
				for _, edge := range edges {
					switch edge.TargetKind {
					case "person":
						if contactID == nil {
							if link, lerr := repo.GetLinkByExternal(ctx, orgID, models.CRMProviderTwenty, "contact", edge.TargetRemoteID.String()); lerr == nil && link != nil {
								id := link.LocalID
								contactID = &id
							}
						}
					case "opportunity":
						if dealID == nil {
							if link, lerr := repo.GetLinkByExternal(ctx, orgID, models.CRMProviderTwenty, models.CRMObjectDeal, edge.TargetRemoteID.String()); lerr == nil && link != nil {
								id := link.LocalID
								dealID = &id
							}
						}
					}
				}
			}
		}
		var desc *string
		if task.Body != nil && strings.TrimSpace(task.Body.Markdown) != "" {
			d := task.Body.Markdown
			desc = &d
		}
		var dueDate *time.Time
		if strings.TrimSpace(task.DueAt) != "" {
			if t, terr := parseTime(task.DueAt); terr == nil {
				utc := t.UTC()
				dueDate = &utc
			}
		}
		status := models.CRMTaskStatusPending
		switch strings.ToUpper(strings.TrimSpace(task.Status)) {
		case "IN_PROGRESS":
			status = models.CRMTaskStatusInProgress
		case "DONE":
			status = models.CRMTaskStatusCompleted
		}
		set.Tasks = append(set.Tasks, &repository.MirrorTask{
			OrganizationID: orgID,
			Provider:       models.CRMProviderTwenty,
			ExternalID:     task.ID.String(),
			ContactID:      contactID,
			DealID:         dealID,
			AssignedTo:     assignedTo,
			CreatedBy:      fallbackActor,
			Title:          strings.TrimSpace(task.Title),
			Description:    desc,
			DueDate:        dueDate,
			Priority:       models.CRMTaskPriorityMedium,
			Type:           "todo",
			Status:         status,
			CreatedAt:      task.CreatedAt,
			Meta:           map[string]any{"digest": VersionDigest(task), "raw_status": task.Status},
		})
	}
	return set, nil
}

// BuildNoteMirrorSet projects Twenty Notes into MirrorNote writes using
// persisted note_target edges to resolve the Warmbly contact.
func BuildNoteMirrorSet(ctx context.Context, repo repository.CRMProviderRepository, twRepo repository.TwentyRepository, orgID uuid.UUID, generation int64, fallbackActor uuid.UUID, notes []Note) (*MirrorWriteSet, error) {
	set := &MirrorWriteSet{}
	for _, note := range notes {
		if note.ID == uuid.Nil {
			return nil, errors.New("Twenty Note page contains a nil id")
		}
		content := strings.TrimSpace(note.Title)
		if note.Body != nil && strings.TrimSpace(note.Body.Markdown) != "" {
			if content != "" {
				content += "\n\n" + strings.TrimSpace(note.Body.Markdown)
			} else {
				content = strings.TrimSpace(note.Body.Markdown)
			}
		}
		if content == "" {
			set.Skipped++
			continue
		}
		var contactID uuid.UUID
		if twRepo != nil {
			if edges, err := twRepo.ListTwentyRelationLinks(ctx, orgID, generation, "note_target", note.ID); err == nil {
				for _, edge := range edges {
					if edge.TargetKind == "person" {
						if link, lerr := repo.GetLinkByExternal(ctx, orgID, models.CRMProviderTwenty, "contact", edge.TargetRemoteID.String()); lerr == nil && link != nil {
							contactID = link.LocalID
							break
						}
					}
				}
			}
		}
		if contactID == uuid.Nil {
			set.Deferred++
			continue
		}
		set.Notes = append(set.Notes, &repository.MirrorNote{
			OrganizationID: orgID,
			Provider:       models.CRMProviderTwenty,
			ExternalID:     note.ID.String(),
			ContactID:      contactID,
			UserID:         fallbackActor,
			Content:        content,
			CreatedAt:      note.CreatedAt,
			Meta:           map[string]any{"digest": VersionDigest(note)},
		})
	}
	return set, nil
}

// ApplyMirrorSet commits a MirrorWriteSet inside the active checkpoint transaction.
func ApplyMirrorSet(ctx context.Context, tx pgx.Tx, repo repository.CRMProviderRepository, orgID uuid.UUID, set *MirrorWriteSet) error {
	if set == nil {
		return nil
	}
	for _, c := range set.Contacts {
		if tx != nil {
			if err := repo.UpsertContactRecordTx(ctx, tx, c); err != nil {
				return err
			}
			if err := repo.UpsertLinkTx(ctx, tx, &models.CRMExternalLink{
				OrganizationID: orgID,
				Provider:       models.CRMProviderTwenty,
				ObjectType:     "contact",
				LocalID:        c.ContactID,
				ExternalID:     c.ExternalID,
				SyncedAt:       c.SyncedAt,
			}); err != nil {
				return err
			}
		} else {
			if err := repo.UpsertContactRecord(ctx, c); err != nil {
				return err
			}
			if err := repo.UpsertLink(ctx, &models.CRMExternalLink{
				OrganizationID: orgID,
				Provider:       models.CRMProviderTwenty,
				ObjectType:     "contact",
				LocalID:        c.ContactID,
				ExternalID:     c.ExternalID,
				SyncedAt:       c.SyncedAt,
			}); err != nil {
				return err
			}
		}
	}
	for _, cl := range set.CompanyLinks {
		if tx != nil {
			if err := repo.UpsertLinkTx(ctx, tx, cl); err != nil {
				return err
			}
		} else if err := repo.UpsertLink(ctx, cl); err != nil {
			return err
		}
	}
	for _, d := range set.Deals {
		if _, _, err := repo.MirrorDealTx(ctx, tx, d); err != nil {
			return err
		}
	}
	for _, t := range set.Tasks {
		if _, _, err := repo.MirrorTaskTx(ctx, tx, t); err != nil {
			return err
		}
	}
	for _, n := range set.Notes {
		if _, _, err := repo.MirrorNoteTx(ctx, tx, n); err != nil {
			return err
		}
	}
	for _, rl := range set.RelationLinks {
		if err := repo.UpsertTwentyRelationLinkTx(ctx, tx, rl); err != nil {
			return err
		}
	}
	for _, edge := range set.ArchivedEdges {
		if edge.Generation <= 0 || edge.Kind == "" || edge.EdgeRemoteID == uuid.Nil {
			continue
		}
		if err := repo.ArchiveTwentyRelationLinkTx(ctx, tx, orgID, edge.Generation, edge.Kind, edge.EdgeRemoteID); err != nil {
			return err
		}
	}
	return nil
}

func normalizeHost(raw string) string {
	raw = strings.ToLower(strings.TrimSpace(raw))
	raw = strings.TrimPrefix(raw, "https://")
	raw = strings.TrimPrefix(raw, "http://")
	if idx := strings.IndexByte(raw, '/'); idx >= 0 {
		raw = raw[:idx]
	}
	return strings.TrimPrefix(raw, "www.")
}
