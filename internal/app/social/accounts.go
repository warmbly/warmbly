package social

import (
	"context"
	"encoding/json"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/repository"
)

// Account is a social account as /v1/social shows it: GraphKit's view plus Warmbly's billing.
type Account struct {
	ID                       uuid.UUID                            `json:"id"`
	Channel                  string                               `json:"channel"`
	Status                   string                               `json:"status"`
	StatusReason             *string                              `json:"status_reason"`
	InvitePause              *string                              `json:"invite_pause,omitempty"`
	DisplayName              string                               `json:"display_name"`
	Headline                 string                               `json:"headline"`
	AvatarURL                string                               `json:"avatar_url"`
	ProfileURL               string                               `json:"profile_url"`
	PublicID                 string                               `json:"public_id"`
	Licences                 []string                             `json:"licences"`
	Limits                   graphkit.SocialLimits                `json:"limits"`
	WeeklyLimits             graphkit.SocialLimits                `json:"weekly_limits"`
	LimitCeilings            graphkit.SocialLimits                `json:"limit_ceilings"`
	WeeklyLimitCeilings      graphkit.SocialLimits                `json:"weekly_limit_ceilings"`
	Capabilities             map[string]graphkit.SocialCapability `json:"capabilities"`
	Voice                    graphkit.SocialVoiceState            `json:"voice"`
	WorkingHours             *graphkit.WorkingHours               `json:"working_hours"`
	Timezone                 string                               `json:"timezone"`
	Warmup                   *graphkit.SocialWarmup               `json:"warmup"`
	Usage                    []graphkit.SocialUsage               `json:"usage"`
	InmailCredits            *graphkit.InmailCredits              `json:"inmail_credits"`
	PendingInvites           *int                                 `json:"pending_invites"`
	AcceptanceRate           *float64                             `json:"acceptance_rate"`
	WithdrawInvitesAfterDays *int                                 `json:"withdraw_invites_after_days"`
	Billing                  Billing                              `json:"billing"`
	ConnectedBy              *uuid.UUID                           `json:"connected_by"`
	ConnectedAt              *time.Time                           `json:"connected_at"`
	UpdatedAt                time.Time                            `json:"updated_at"`
}

// Billing is how a seat is paid: by Warmbly's balance ("store") or the customer's GraphKit plan ("linked").
type Billing struct {
	Mode          string     `json:"mode"`
	MonthlyMicros *int64     `json:"monthly_micros"`
	Included      bool       `json:"included,omitempty"`
	PaidThrough   *time.Time `json:"paid_through"`
	UnpaidSince   *time.Time `json:"unpaid_since"`
}

func accountSnapshot(a *models.SocialAccount) graphkit.SocialAccount {
	var snap graphkit.SocialAccount
	if len(a.Snapshot) > 0 {
		_ = json.Unmarshal(a.Snapshot, &snap)
	}
	return snap
}

func toAccount(a *models.SocialAccount) *Account {
	if a == nil {
		return nil
	}
	snap := accountSnapshot(a)
	out := &Account{
		ID: a.ID, Channel: a.Channel, Status: a.Status, StatusReason: a.StatusReason, DisplayName: a.DisplayName, Headline: a.Headline,
		AvatarURL: a.AvatarURL, ProfileURL: a.ProfileURL, PublicID: a.PublicID, Licences: a.Licences,
		Limits: nonNilLimits(snap.Limits), WeeklyLimits: nonNilLimits(snap.WeeklyLimits), LimitCeilings: nonNilLimits(snap.LimitCeilings),
		WeeklyLimitCeilings: nonNilLimits(snap.WeeklyLimitCeilings), Capabilities: snap.Capabilities, Voice: snap.Voice, WorkingHours: snap.WorkingHours,
		Timezone: snap.Timezone, Warmup: snap.Warmup, Usage: snap.Usage, InmailCredits: snap.InmailCredits,
		PendingInvites: snap.PendingInvites, AcceptanceRate: snap.AcceptanceRate, InvitePause: snap.InvitePause, WithdrawInvitesAfterDays: snap.WithdrawInvitesAfterDays,
		Billing:     Billing{Mode: a.BillingMode, PaidThrough: a.PaidThrough, UnpaidSince: a.UnpaidSince},
		ConnectedBy: a.UserID, ConnectedAt: a.ConnectedAt, UpdatedAt: a.UpdatedAt,
	}
	if a.BillingMode == models.SocialBillingStore {
		m := int64(a.MonthlyRetailMicros)
		out.Billing.MonthlyMicros = &m
	}
	if out.Licences == nil {
		out.Licences = []string{}
	}
	if out.Usage == nil {
		out.Usage = []graphkit.SocialUsage{}
	}
	if out.Capabilities == nil {
		out.Capabilities = map[string]graphkit.SocialCapability{}
	}
	return out
}

func (s *Service) accountView(ctx context.Context, a *models.SocialAccount) *Account {
	out := toAccount(a)
	if out != nil {
		s.applySeatPrices(ctx, a.OrganizationID, []*Account{out})
	}
	return out
}

// Show the next renewal price after a plan change or removal without rewriting the previous payment.
func (s *Service) applySeatPrices(ctx context.Context, orgID uuid.UUID, accounts []*Account) {
	var price *Price
	var included []uuid.UUID
	for _, a := range accounts {
		if a.Billing.Mode != models.SocialBillingStore || a.Status == graphkit.SocialRemoved || a.Billing.PaidThrough == nil {
			continue
		}
		if !s.Store.Metered() {
			a.Billing.MonthlyMicros = new(int64)
			continue
		}
		if price == nil {
			var err error
			price, included, err = s.seatPricing(ctx, orgID)
			if err != nil {
				log.Warn().Err(err).Str("org_id", orgID.String()).Msg("social: showing recorded account prices")
				return
			}
		}
		monthly := price.MonthlyMicros
		if slices.Contains(included, a.ID) {
			monthly, a.Billing.Included = 0, true
		}
		a.Billing.MonthlyMicros = &monthly
	}
}

func nonNilLimits(l graphkit.SocialLimits) graphkit.SocialLimits {
	if l == nil {
		return graphkit.SocialLimits{}
	}
	return l
}

// accountChannel is the channel GraphKit names for an account, LinkedIn when it names none.
func accountChannel(sa *graphkit.SocialAccount) string {
	if models.IsSocialChannel(sa.Channel) {
		return sa.Channel
	}
	return models.SocialLinkedIn
}

func (s *Service) snapshot(orgID uuid.UUID, sa *graphkit.SocialAccount, userID *uuid.UUID) repository.SocialSnapshot {
	billing := models.SocialBillingStore
	if sa.Billing.Mode == graphkit.SocialModeLinked {
		billing = models.SocialBillingLinked
	}
	row := &models.SocialAccount{
		OrganizationID: orgID, UserID: userID, Channel: accountChannel(sa), GraphKitID: sa.ID, Status: sa.Status, StatusReason: sa.StatusReason,
		DisplayName: sa.DisplayName, Headline: sa.Headline, AvatarURL: sa.AvatarURL, ProfileURL: sa.ProfileURL,
		PublicID: sa.PublicID, Licences: sa.Licences, Snapshot: mustJSON(sa), BillingMode: billing, ConnectedAt: sa.ConnectedAt,
	}
	if sa.Status == graphkit.SocialRemoved {
		t := s.now()
		row.RemovedAt = &t
	}
	var snapshotAt *time.Time
	if !sa.UpdatedAt.IsZero() {
		t := sa.UpdatedAt.UTC()
		snapshotAt = &t
	}
	return repository.SocialSnapshot{Account: row, At: snapshotAt}
}

func (s *Service) record(ctx context.Context, orgID uuid.UUID, source repository.SocialSource, sa *graphkit.SocialAccount, userID *uuid.UUID, revive bool) (*models.SocialAccount, error) {
	write, err := s.saveAccount(ctx, orgID, source, sa, userID, revive)
	if write.Changed {
		s.publishAccount(ctx, write.Account)
	}
	return write.Account, err
}

func (s *Service) saveAccount(ctx context.Context, orgID uuid.UUID, source repository.SocialSource, sa *graphkit.SocialAccount, userID *uuid.UUID, revive bool) (repository.SocialAccountWrite, error) {
	if sa == nil || sa.ID == "" {
		return repository.SocialAccountWrite{}, nil
	}
	got, err := s.saveSnapshots(ctx, orgID, source, []repository.SocialSnapshot{s.snapshot(orgID, sa, userID)}, revive)
	if err != nil || len(got) == 0 {
		return repository.SocialAccountWrite{}, err
	}
	return got[0], nil
}

func (s *Service) saveSnapshots(ctx context.Context, orgID uuid.UUID, source repository.SocialSource, snaps []repository.SocialSnapshot, revive bool) ([]repository.SocialAccountWrite, error) {
	writes, err := s.Repo.UpsertSocialAccounts(ctx, orgID, source, snaps, revive)
	if err != nil {
		return nil, err
	}
	// Refresh the shared pool once before dashboards fetch the new split.
	for _, w := range writes {
		if w.EligibilityChanged {
			s.RefreshDemand(ctx, orgID)
			break
		}
	}
	return writes, nil
}

// owned is the workspace's account by Warmbly id; nil with errNotFound otherwise.
func (s *Service) owned(ctx context.Context, orgID, id uuid.UUID) (*models.SocialAccount, error) {
	a, err := s.Repo.GetAccount(ctx, orgID, id)
	if err != nil {
		return nil, err
	}
	if a == nil {
		return nil, errNotFound
	}
	return a, nil
}

// live is an owned account that was not removed.
func (s *Service) live(ctx context.Context, orgID, id uuid.UUID) (*models.SocialAccount, error) {
	a, err := s.owned(ctx, orgID, id)
	if err != nil {
		return nil, err
	}
	if a.RemovedAt != nil {
		return nil, errRemoved
	}
	return a, nil
}

func (s *Service) RecordLinkedAccounts(ctx context.Context, orgID uuid.UUID, source repository.SocialSource, accounts []graphkit.SocialAccount) error {
	snaps := make([]repository.SocialSnapshot, 0, len(accounts))
	for i := range accounts {
		if accounts[i].ID == "" || accounts[i].Billing.Mode != graphkit.SocialModeLinked {
			return errUnavailable
		}
		snaps = append(snaps, s.snapshot(orgID, &accounts[i], nil))
	}
	got, err := s.saveSnapshots(ctx, orgID, source, snaps, true)
	if err != nil {
		return err
	}
	for _, w := range got {
		if w.Changed {
			s.publishAccount(ctx, w.Account)
		}
	}
	return nil
}

func (s *Service) ReconcileLinked(ctx context.Context) error {
	if s.available() {
		return nil
	}
	return s.ReconcileSocial(ctx)
}

// ListAccounts is the workspace's accounts, newest first.
func (s *Service) ListAccounts(ctx context.Context, orgID uuid.UUID, cursor string, limit int) (*List[*Account], error) {
	after, limit, err := pageArgs(cursor, limit)
	if err != nil {
		return nil, err
	}
	if after == nil && s.Workspace != nil {
		if err := s.Workspace.SyncAccounts(ctx, orgID, s); err != nil {
			log.Warn().Err(err).Str("org_id", orgID.String()).Msg("social: initial account refresh will retry")
		}
	}
	rows, err := s.Repo.ListAccounts(ctx, orgID, after, limit+1, false)
	if err != nil {
		return nil, err
	}
	more := len(rows) > limit
	if more {
		rows = rows[:limit]
	}
	out := &List[*Account]{Data: make([]*Account, 0, len(rows))}
	for i := range rows {
		out.Data = append(out.Data, toAccount(&rows[i]))
	}
	s.applySeatPrices(ctx, orgID, out.Data)
	if more {
		last := rows[len(rows)-1]
		out.Pagination = nextPage(true, last.CreatedAt, last.ID)
	}
	return out, nil
}

// GetAccount is one account, refreshed from GraphKit when it answers in time.
func (s *Service) GetAccount(ctx context.Context, orgID, id uuid.UUID) (*Account, error) {
	a, err := s.owned(ctx, orgID, id)
	if err != nil {
		return nil, err
	}
	if a.RemovedAt == nil && s.availableFor(ctx, orgID) {
		rctx, cancel := context.WithTimeout(ctx, 3*time.Second)
		api := s.api(rctx, orgID)
		sa, gerr := api.GetSocialAccount(rctx, ext(orgID), a.GraphKitID)
		cancel()
		if gerr == nil {
			if got, err := s.record(ctx, orgID, api.source, sa, nil, false); err == nil && got != nil {
				a = got
			}
		} else {
			log.Debug().Err(gerr).Str("account_id", a.ID.String()).Msg("social: account refresh failed; answering from the last copy")
		}
	}
	return s.accountView(ctx, a), nil
}

// AccountPatch is PATCH /v1/social/accounts/:id.
type AccountPatch = graphkit.SocialAccountPatch

// UpdateAccount changes an account's limits, hours, time zone, warm-up or invite withdrawal at GraphKit.
func (s *Service) UpdateAccount(ctx context.Context, orgID, id uuid.UUID, patch AccountPatch) (*Account, error) {
	if err := s.ready(ctx, orgID); err != nil {
		return nil, err
	}
	a, err := s.live(ctx, orgID, id)
	if err != nil {
		return nil, err
	}
	if patch.Timezone != nil {
		if _, err := time.LoadLocation(*patch.Timezone); err != nil || *patch.Timezone == "" {
			return nil, invalid("timezone must be an IANA time zone such as Europe/London.")
		}
	}
	api := s.api(ctx, orgID)
	sa, err := api.UpdateSocialAccount(ctx, ext(orgID), a.GraphKitID, patch, opKey("account.update"))
	if err != nil {
		return nil, s.upstream(ctx, "social.account.update", err)
	}
	got, err := s.record(ctx, orgID, api.source, sa, nil, false)
	if err != nil {
		return nil, err
	}
	return s.accountView(ctx, got), nil
}

// Account actions.
const (
	ActionPause         = "pause"
	ActionResume        = "resume"
	ActionResumeInvites = "resume-invites"
	ActionResync        = "resync"
)

// AccountAction pauses, resumes or resyncs an account at GraphKit.
func (s *Service) AccountAction(ctx context.Context, orgID, id uuid.UUID, action string) (*Account, error) {
	if err := s.ready(ctx, orgID); err != nil {
		return nil, err
	}
	a, err := s.live(ctx, orgID, id)
	if err != nil {
		return nil, err
	}
	api := s.api(ctx, orgID)
	var sa *graphkit.SocialAccount
	switch action {
	case ActionPause:
		sa, err = api.PauseSocialAccount(ctx, ext(orgID), a.GraphKitID, opKey("account.pause"))
	case ActionResume, ActionResumeInvites:
		if a.UnpaidPaused {
			return nil, errUnpaid
		}
		if action == ActionResumeInvites {
			sa, err = api.ResumeSocialInvites(ctx, ext(orgID), a.GraphKitID, opKey("account.resume-invites"))
		} else {
			sa, err = api.ResumeSocialAccount(ctx, ext(orgID), a.GraphKitID, opKey("account.resume"))
		}
	case ActionResync:
		sa, err = api.ResyncSocialAccount(ctx, ext(orgID), a.GraphKitID, opKey("account.resync"))
	default:
		return nil, errNotFound
	}
	if err != nil {
		return nil, s.upstream(ctx, "social.account."+action, err)
	}
	got, err := s.record(ctx, orgID, api.source, sa, nil, false)
	if err != nil {
		return nil, err
	}
	return s.accountView(ctx, got), nil
}

// RemoveAccount removes an account at GraphKit. Its seat stops there; a month paid ahead that had not started is
// refunded, the month in progress is not.
func (s *Service) RemoveAccount(ctx context.Context, orgID, id uuid.UUID) (*models.SocialAccount, error) {
	if err := s.ready(ctx, orgID); err != nil {
		return nil, err
	}
	a, err := s.owned(ctx, orgID, id)
	if err != nil {
		return nil, err
	}
	if a.RemovedAt != nil {
		return a, nil
	}
	api := s.api(ctx, orgID)
	sa, err := api.RemoveSocialAccount(ctx, ext(orgID), a.GraphKitID, opKey("account.remove"))
	if ge, ok := graphkit.AsError(err); ok && ge.Code == graphkit.CodeNotFound {
		err = nil
		sa = nil
	}
	if err != nil {
		return nil, s.upstream(ctx, "social.account.remove", err)
	}
	if sa != nil {
		if got, err := s.record(ctx, orgID, api.source, sa, nil, false); err == nil && got != nil {
			a = got
		}
	}
	if a.RemovedAt == nil {
		if err := s.Repo.MarkRemoved(ctx, orgID, a.ID, s.now()); err != nil {
			return nil, err
		}
		a.Status = graphkit.SocialRemoved
		s.publishAccount(ctx, a)
	}
	if got, err := s.Repo.GetAccount(ctx, orgID, a.ID); err == nil && got != nil {
		a = got
	}
	if a.RemovedAt != nil && a.PaidThrough != nil && shiftMonth(*a.PaidThrough, -1).After(*a.RemovedAt) {
		s.refundUnstartedMonth(ctx, a)
	}
	return a, nil
}

// graphkitAccount resolves an optional Warmbly account id to the GraphKit one, checking it is the workspace's.
func (s *Service) graphkitAccount(ctx context.Context, orgID uuid.UUID, id *uuid.UUID) (*string, error) {
	if id == nil {
		return nil, nil
	}
	a, err := s.live(ctx, orgID, *id)
	if err != nil {
		return nil, err
	}
	return &a.GraphKitID, nil
}
