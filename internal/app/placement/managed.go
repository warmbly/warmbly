package placement

import (
	"context"
	"math/rand/v2"
	"slices"
	"strings"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/mailhost"
	"github.com/warmbly/warmbly/internal/pkg/warmlint"
	"github.com/warmbly/warmbly/internal/repository"
)

func managedUnavailable() *errx.Error {
	return placementErr(errx.Conflict, "placement_managed_unavailable", "This sender needs four new recipients per selected provider. Try one available provider, another sender or a dedicated panel.")
}

func (s *service) managedEnabled(ctx context.Context, org uuid.UUID) bool {
	return config.ManagedPlacementEnabled() && s.Warmup != nil && s.Gate != nil && s.policy(ctx).SeedsPerTest >= models.ManagedPlacementPerProvider && s.paidAllowance(ctx, org)
}

func validateManagedInput(in CreateInput) *errx.Error {
	if in.Origin != models.PlacementOriginManual || in.BatchID != nil || in.BatchSenderID != nil || in.MonitorID != nil ||
		in.ContactID != nil || in.Tracking != models.PlacementTrackingOff || len(in.SeedIDs) > 0 || in.BodyHTML != "" {
		return placementErr(errx.BadRequest, "placement_managed_copy", "Send one plain-text message with tracking off. Omit contacts, HTML and seed IDs.")
	}
	if in.Families != nil && len(in.Families) == 0 {
		return placementErr(errx.BadRequest, "placement_managed_copy", "Choose at least one provider or omit families to request both.")
	}
	for _, f := range in.Families {
		if !models.ManagedPlacementProvider(strings.ToLower(strings.TrimSpace(f))) {
			return placementErr(errx.BadRequest, "placement_managed_copy", "Choose Google Workspace, Microsoft 365 or both for a managed test.")
		}
	}
	if issue := warmlint.ManagedCopyIssue(in.Subject, in.BodyPlain); issue != "" {
		return placementErr(errx.BadRequest, "placement_managed_copy", issue)
	}
	return nil
}

// ManagedPanel exposes only the promised mix. A preview never reserves recipients.
func (s *service) ManagedPanel(ctx context.Context, org, senderID uuid.UUID) (*models.PlacementPanelInfo, *errx.Error) {
	if !s.managedEnabled(ctx, org) {
		return nil, nil
	}
	sender, xerr := s.Emails.Get(ctx, org.String(), senderID.String())
	if xerr != nil {
		return nil, xerr
	}
	panel := &models.PlacementPanelInfo{Panel: models.PlacementPanelManaged, Families: []models.PlacementPanelFamily{}}
	choices, xerr := s.managedChoices(ctx, org, sender, managedProviders)
	if xerr != nil {
		if xerr.Code != errx.Conflict {
			return nil, xerr
		}
		panel.Reason = xerr.Message
		return panel, nil
	}
	// The providers may each have four independent matches without having eight together.
	for _, family := range managedProviders {
		if n := len(choices.single[family]); n > 0 {
			panel.Families = append(panel.Families, models.PlacementPanelFamily{Family: family, Label: familyLabel(family), Seeds: n})
			panel.Seeds = max(panel.Seeds, n)
		}
	}
	panel.Seeds = max(panel.Seeds, len(choices.both))
	panel.Available = panel.Seeds > 0
	return panel, nil
}

var managedProviders = []string{string(mailhost.GoogleWorkspace), string(mailhost.Microsoft365)}

type managedChoices struct {
	single map[string][]models.PlacementSeed
	both   []models.PlacementSeed
}

func (s *service) managedSeeds(ctx context.Context, org uuid.UUID, sender *models.Email, families []string) ([]models.PlacementSeed, *errx.Error) {
	choices, xerr := s.managedChoices(ctx, org, sender, families)
	if xerr != nil {
		return nil, xerr
	}
	seeds := choices.both
	if len(families) == 1 {
		seeds = choices.single[families[0]]
	}
	if len(seeds) != len(families)*models.ManagedPlacementPerProvider {
		return nil, managedUnavailable()
	}
	return seeds, nil
}

func (s *service) managedChoices(ctx context.Context, org uuid.UUID, sender *models.Email, families []string) (*managedChoices, *errx.Error) {
	if sender == nil || sender.OrganizationID == nil || *sender.OrganizationID != org || sender.Status != "active" || !sender.IsWarmingActive() ||
		sender.TestMode == nil || *sender.TestMode != models.TestParticipationDiagnostic || !sender.TestSendEnabled ||
		sender.WarmupPoolType != string(models.WarmupPoolPremium) || sender.WarmupTopAdmittedAt != nil ||
		sender.AuthState != models.AuthStatePassing || (sender.Provider != "gmail" && sender.Provider != "outlook") {
		return nil, placementErr(errx.Conflict, "placement_managed_unavailable", "Choose an authenticated Google or Microsoft mailbox with diagnostic sending and warmup active in the Regular pool.")
	}
	capacity, err := s.Repo.ManagedCapacity(ctx, org, sender.ID)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	capacity = min(capacity, s.policy(ctx).SeedsPerTest)
	if capacity < models.ManagedPlacementPerProvider {
		return nil, placementErr(errx.Conflict, "placement_managed_unavailable", "Choose an idle sender with at least four sends available. Each workspace can start one managed test every seven days.")
	}
	candidates, err := s.Warmup.WarmupPartnerCandidates(ctx, string(models.WarmupPoolPremium), sender.ID)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}

	idsByProvider := make(map[string][]uuid.UUID)
	for _, c := range candidates {
		if c.Origin != models.WarmupPartnerOwnTier || c.OrganizationID == nil || *c.OrganizationID == org || c.BouncedFrom(&org) {
			continue
		}
		host := mailhost.ForMailbox(c.MailHost, c.Provider, c.Email)
		if (host == mailhost.GoogleWorkspace && c.Provider == "gmail") || (host == mailhost.Microsoft365 && c.Provider == "outlook") {
			idsByProvider[string(host)] = append(idsByProvider[string(host)], c.ID)
		}
	}
	choices := &managedChoices{single: make(map[string][]models.PlacementSeed)}
	var sides []managedSide
	for _, family := range families {
		ids := idsByProvider[family]
		if len(ids) < models.ManagedPlacementPerProvider {
			continue
		}
		rand.Shuffle(len(ids), func(i, j int) { ids[i], ids[j] = ids[j], ids[i] })
		var side managedSide
		side.init()
		for len(ids) > 0 && !side.full() {
			n := min(128, len(ids))
			rows, err := s.Repo.ManagedRecipients(ctx, org, sender.ID, ids[:n])
			if err != nil {
				errs.CaptureException(err)
				return nil, errx.InternalError()
			}
			ids = ids[n:]
			rand.Shuffle(len(rows), func(i, j int) { rows[i], rows[j] = rows[j], rows[i] })
			for _, row := range rows {
				if row.MailHost == family {
					side.add(row)
				}
			}
		}
		if len(side.choices) < models.ManagedPlacementPerProvider || len(side.orgs)*2 < models.ManagedPlacementPerProvider {
			continue
		}
		if sample := independentPanel([]managedSide{side}); len(sample) > 0 {
			choices.single[family] = sample
			sides = append(sides, side)
		}
	}
	if len(sides) == 0 {
		return nil, managedUnavailable()
	}
	if len(sides) == 2 && capacity >= 2*models.ManagedPlacementPerProvider {
		choices.both = independentPanel(sides)
	}
	return choices, nil
}

type managedPair struct {
	org    uuid.UUID
	domain string
}

type managedSide struct {
	choices []repository.SeedAccount
	pairs   map[managedPair]bool
	orgs    map[uuid.UUID]bool
	domains map[string]bool
}

func (s *managedSide) init() {
	s.pairs = make(map[managedPair]bool)
	s.orgs = make(map[uuid.UUID]bool)
	s.domains = make(map[string]bool)
}

// Each pick on the other side can rule out at most two disjoint choices, one per key.
func (s *managedSide) full() bool {
	return len(s.orgs) >= 3*models.ManagedPlacementPerProvider
}

func (s *managedSide) add(row repository.SeedAccount) {
	if row.OrganizationID == nil || s.full() {
		return
	}
	pair := managedPair{*row.OrganizationID, strings.ToLower(models.EmailDomain(row.Email))}
	if pair.domain == "" || s.pairs[pair] {
		return
	}
	s.pairs[pair] = true
	s.choices = append(s.choices, row)
	if !s.orgs[pair.org] && !s.domains[pair.domain] {
		// Put disjoint choices first, so a diverse provider finishes in one pass.
		i := len(s.orgs)
		s.choices[i], s.choices[len(s.choices)-1] = row, s.choices[i]
		s.orgs[pair.org], s.domains[pair.domain] = true, true
	}
}

// Try the more constrained side first and backtrack when workspaces share a domain.
func independentPanel(sides []managedSide) []models.PlacementSeed {
	slices.SortFunc(sides, func(a, b managedSide) int { return len(a.orgs) - len(b.orgs) })
	orgs := map[uuid.UUID]bool{}
	domains := map[string]bool{}
	out := make([]models.PlacementSeed, len(sides)*models.ManagedPlacementPerProvider)
	// Bound work on a pool concentrated in a handful of overlapping domains.
	remaining := 10000
	for _, side := range sides {
		remaining += len(side.choices)
	}
	var pick func(int, int) bool
	pick = func(slot, start int) bool {
		if slot == len(out) {
			return true
		}
		side, pos := slot/models.ManagedPlacementPerProvider, slot%models.ManagedPlacementPerProvider
		if pos == 0 {
			start = 0
		}
		rows := sides[side].choices
		for i := start; i <= len(rows)-(models.ManagedPlacementPerProvider-pos) && remaining > 0; i++ {
			remaining--
			r := rows[i]
			org, domain := *r.OrganizationID, strings.ToLower(models.EmailDomain(r.Email))
			if orgs[org] || domains[domain] {
				continue
			}
			orgs[org], domains[domain] = true, true
			out[len(sides)*pos+side] = models.PlacementSeed{AccountID: &r.ID, Address: r.Email, Family: r.MailHost, OrganizationID: r.OrganizationID}
			if pick(slot+1, i+1) {
				return true
			}
			delete(orgs, org)
			delete(domains, domain)
		}
		return false
	}
	if !pick(0, 0) {
		return nil
	}
	return out
}
