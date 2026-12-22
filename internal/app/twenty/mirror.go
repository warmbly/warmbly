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
	Contacts         []*models.CRMContactRecord
	DeletedContacts  []string
	CompanyLinks     []*models.CRMExternalLink
	DeletedCompanies []string
	Deals            []*repository.MirrorDeal
	DeletedDeals     []string
	Tasks            []*repository.MirrorTask
	DeletedTasks     []string
	Notes            []*repository.MirrorNote
	DeletedNotes     []string
	DeferredNotes    []uuid.UUID
	RelationLinks    []*models.TwentyRelationLink
	ArchivedEdges    []ArchivedRelationEdge
	Skipped          int64
	Conflicts        int64
	Deferred         int64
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
	extIDs := make([]string, 0, len(people))
	for _, person := range people {
		if person.ID == uuid.Nil {
			return nil, errors.New("Twenty People page contains a nil id")
		}
		if person.DeletedAt == nil {
			extIDs = append(extIDs, person.ID.String())
			if e := NormalizeEmail(person.Emails.PrimaryEmail); e != "" {
				emails = append(emails, e)
			}
		}
	}
	linksByExt, err := repo.LinksForExternal(ctx, orgID, provider, kindContact, extIDs)
	if err != nil {
		return nil, err
	}
	localIDs, err := repo.ContactIDsByEmail(ctx, orgID, emails)
	if err != nil {
		return nil, err
	}
	settings, err := repo.GetSettings(ctx, orgID)
	if err != nil {
		return nil, err
	}
	type resolvedPerson struct {
		person  Person
		localID uuid.UUID
	}
	resolved := make([]resolvedPerson, 0, len(people))
	matchedIDs := make([]uuid.UUID, 0, len(people))
	seenLocal := make(map[uuid.UUID]bool, len(people))
	for _, person := range people {
		if person.DeletedAt != nil {
			set.DeletedContacts = append(set.DeletedContacts, person.ID.String())
			continue
		}
		var localID uuid.UUID
		if link, ok := linksByExt[person.ID.String()]; ok && link.LocalID != uuid.Nil {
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
		resolved = append(resolved, resolvedPerson{person: person, localID: localID})
		matchedIDs = append(matchedIDs, localID)
	}
	existingByID, err := repo.GetContactRecordsByIDsTx(ctx, nil, orgID, provider, matchedIDs)
	if err != nil {
		return nil, err
	}
	for _, item := range resolved {
		rec := &models.CRMContactRecord{
			OrganizationID:    orgID,
			ContactID:         item.localID,
			Provider:          provider,
			ExternalID:        item.person.ID.String(),
			ExternalUpdatedAt: item.person.UpdatedAt,
			SyncedAt:          time.Now().UTC(),
		}
		if existing := existingByID[item.localID]; existing != nil {
			rec.OwnerExternalID = existing.OwnerExternalID
			rec.LifecycleStage = existing.LifecycleStage
			rec.LeadStatus = existing.LeadStatus
			rec.OptedOut = existing.OptedOut
		}
		applyMappedPersonFields(rec, settings, item.person)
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
			Provider:       provider,
			ObjectType:     kindCompany,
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
	contactExtIDs := make([]string, 0, len(opps))
	for _, opp := range opps {
		if opp.ID == uuid.Nil {
			return nil, errors.New("Twenty Opportunity page contains a nil id")
		}
		if opp.DeletedAt == nil && opp.PointOfContact != nil && *opp.PointOfContact != uuid.Nil {
			contactExtIDs = append(contactExtIDs, opp.PointOfContact.String())
		}
	}
	contactLinks, err := repo.LinksForExternal(ctx, orgID, provider, kindContact, contactExtIDs)
	if err != nil {
		return nil, err
	}
	for _, opp := range opps {
		if opp.DeletedAt != nil {
			set.DeletedDeals = append(set.DeletedDeals, opp.ID.String())
			continue
		}
		stageID, ok := stageMap[opp.Stage]
		if !ok || stageID == uuid.Nil {
			set.Skipped++
			continue
		}
		var contactID *uuid.UUID
		if opp.PointOfContact != nil && *opp.PointOfContact != uuid.Nil {
			if link, ok := contactLinks[opp.PointOfContact.String()]; ok && link.LocalID != uuid.Nil {
				cid := link.LocalID
				contactID = &cid
			}
		}
		var assignedTo *uuid.UUID
		if opp.OwnerID != nil && *opp.OwnerID != uuid.Nil {
			if uid, uerr := repo.UserForOwner(ctx, orgID, provider, opp.OwnerID.String()); uerr == nil {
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
		status := models.DealStatusOpen
		if strings.EqualFold(strings.TrimSpace(opp.Stage), "CUSTOMER") {
			status = models.DealStatusWon
		}
		set.Deals = append(set.Deals, &repository.MirrorDeal{
			OrganizationID: orgID,
			Provider:       provider,
			ExternalID:     opp.ID.String(),
			PipelineID:     pipelineID,
			StageID:        stageID,
			ContactID:      contactID,
			Name:           strings.TrimSpace(opp.Name),
			Value:          val,
			Currency:       currency,
			Status:         status,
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
		if task.DeletedAt != nil {
			set.DeletedTasks = append(set.DeletedTasks, task.ID.String())
			continue
		}
		var assignedTo *uuid.UUID
		if task.AssigneeID != nil && *task.AssigneeID != uuid.Nil {
			if uid, uerr := repo.UserForOwner(ctx, orgID, provider, task.AssigneeID.String()); uerr == nil {
				assignedTo = uid
			}
		}
		var contactID, dealID *uuid.UUID
		if twRepo != nil && generation > 0 {
			edges, err := twRepo.ListTwentyRelationLinks(ctx, orgID, generation, kindTaskTarget, task.ID)
			if err != nil {
				return nil, err
			}
			for _, edge := range edges {
				switch edge.TargetKind {
				case kindPerson:
					if contactID == nil {
						link, lerr := repo.GetLinkByExternal(ctx, orgID, provider, kindContact, edge.TargetRemoteID.String())
						if lerr != nil {
							return nil, lerr
						}
						if link != nil {
							id := link.LocalID
							contactID = &id
						}
					}
				case kindOpportunity:
					if dealID == nil {
						link, lerr := repo.GetLinkByExternal(ctx, orgID, provider, models.CRMObjectDeal, edge.TargetRemoteID.String())
						if lerr != nil {
							return nil, lerr
						}
						if link != nil {
							id := link.LocalID
							dealID = &id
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
			Provider:       provider,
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
		if note.DeletedAt != nil {
			set.DeletedNotes = append(set.DeletedNotes, note.ID.String())
			continue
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
			edges, err := twRepo.ListTwentyRelationLinks(ctx, orgID, generation, kindNoteTarget, note.ID)
			if err != nil {
				return nil, err
			}
			for _, edge := range edges {
				if edge.TargetKind == kindPerson {
					link, lerr := repo.GetLinkByExternal(ctx, orgID, provider, kindContact, edge.TargetRemoteID.String())
					if lerr != nil {
						return nil, lerr
					}
					if link != nil {
						contactID = link.LocalID
						break
					}
				}
			}
		}
		if contactID == uuid.Nil {
			set.Deferred++
			set.DeferredNotes = append(set.DeferredNotes, note.ID)
			continue
		}
		set.Notes = append(set.Notes, &repository.MirrorNote{
			OrganizationID: orgID,
			Provider:       provider,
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
				Provider:       provider,
				ObjectType:     kindContact,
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
				Provider:       provider,
				ObjectType:     kindContact,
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
	for _, extID := range set.DeletedContacts {
		if err := repo.DeleteContactRecordTx(ctx, tx, orgID, provider, extID); err != nil {
			return err
		}
	}
	for _, extID := range set.DeletedCompanies {
		if err := repo.DeleteMirroredTx(ctx, tx, orgID, provider, kindCompany, extID); err != nil {
			return err
		}
	}
	for _, extID := range set.DeletedDeals {
		if err := repo.DeleteMirroredTx(ctx, tx, orgID, provider, models.CRMObjectDeal, extID); err != nil {
			return err
		}
	}
	for _, extID := range set.DeletedTasks {
		if err := repo.DeleteMirroredTx(ctx, tx, orgID, provider, models.CRMObjectTask, extID); err != nil {
			return err
		}
	}
	for _, extID := range set.DeletedNotes {
		if err := repo.DeleteMirroredTx(ctx, tx, orgID, provider, models.CRMObjectNote, extID); err != nil {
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
