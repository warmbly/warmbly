// Package social is the social add-on: LinkedIn, Instagram, WhatsApp, Telegram
// and Facebook accounts run through GraphKit's social API on the store's
// connection, their seats billed with the store's mailboxes, their steps in
// campaigns, LinkedIn lead search, and the conversations those accounts hold.
package social

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/app/contact"
	"github.com/warmbly/warmbly/internal/app/graphkitworkspace"
	"github.com/warmbly/warmbly/internal/app/instancesettings"
	"github.com/warmbly/warmbly/internal/app/store"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/pubsub"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/repository"
)

// Store is the slice of the store the add-on runs on.
type Store interface {
	Enabled() bool
	API() graphkit.API
	EnsureAccount(ctx context.Context, orgID uuid.UUID) error
	Metered() bool
	StoreRetail(ctx context.Context) instancesettings.StoreRetail
	PartnerManaged(ctx context.Context, orgID uuid.UUID) bool
	PlanActive(ctx context.Context, orgID uuid.UUID) (bool, error)
	PaymentFor(ctx context.Context, orgID uuid.UUID, due, addMonthly int64) store.Payment
	Collect(ctx context.Context, orgID uuid.UUID, due int64, key, description string, offSession bool) error
	NotifyBilling(ctx context.Context, orgID uuid.UUID, title, body, link, group string)
	Upstream(ctx context.Context, op string, err error) *errx.Error
}

// Credits is the workspace balance: seats are store charges, the search builder an AI cost.
type Credits interface {
	ChargeAmount(ctx context.Context, orgID uuid.UUID, amount models.Micro, reason, idempotencyKey string) (models.Micro, error)
	ChargeOf(ctx context.Context, orgID uuid.UUID, key string) (*models.KeyedCharge, error)
	RefundStore(ctx context.Context, orgID uuid.UUID, capPrefix, spendKey, refundKey string, amount models.Micro, reason string) (models.Micro, error)
	Reserve(ctx context.Context, orgID uuid.UUID, estimate models.Micro) error
	ChargeAICost(ctx context.Context, orgID uuid.UUID, cost models.Micro, reason, idempotencyKey string) (models.Micro, error)
}

// Subscriptions resolves the plan a seat is priced at.
type Subscriptions interface {
	GetByOrganizationID(ctx context.Context, orgID uuid.UUID) (*models.Subscription, error)
}

// Publisher fans social changes out to the workspace's dashboards.
type Publisher interface {
	PublishSocialEvent(ctx context.Context, orgID uuid.UUID, ev pubsub.SocialEvent)
}

// Deps is what the service is built from.
type Deps struct {
	Workspace     *graphkitworkspace.Service
	Store         Store
	Repo          repository.SocialRepository
	Credits       Credits
	Subscriptions Subscriptions
	Plans         repository.PlanRepository
	Publisher     Publisher
	Contacts      contact.ContactService
	Cipher        cipher.CipherService
	// Replies, Campaigns and CampaignLogs carry social steps and replies into campaigns; each is optional.
	Replies      Replies
	Campaigns    Campaigns
	CampaignLogs CampaignLogs
	// Finder looks up work emails for a LinkedIn import; optional.
	Finder EmailFinder
	Now    func() time.Time
}

// Service is the social add-on.
type Service struct {
	Deps

	mu            sync.Mutex
	capacity      map[uuid.UUID]socialCapability
	stopAfter     models.StorePage
	profileAfter  repository.OpenProfileCheck
	sessionAfter  repository.SocialSessionCursor
	sessionBefore time.Time
	// ackVersion is GraphKit's acknowledgement version as last read.
	ackVersion string
	// hits keeps recent search hits per workspace, so an import needs no second search.
	hits map[uuid.UUID]*hitCache
	// pulled spaces out conversation pulls per workspace.
	pulled map[uuid.UUID]time.Time
	// finderRef is the finder WireFinder attached; it wins over Deps.Finder.
	finderRef atomic.Pointer[finderBox]
	// channels is GraphKit's channel catalog as last read, at channelsAt.
	channels   []graphkit.SocialChannel
	channelsAt time.Time
}

// New builds the service.
func New(d Deps) *Service {
	if d.Now == nil {
		d.Now = time.Now
	}
	return &Service{Deps: d, hits: map[uuid.UUID]*hitCache{}, pulled: map[uuid.UUID]time.Time{}}
}

var _ store.Social = (*Service)(nil)

func (s *Service) now() time.Time { return s.Now().UTC() }

func ext(orgID uuid.UUID) string { return orgID.String() }

// opKey is a fresh GraphKit Idempotency-Key for one action; the route's own key replays a retried request.
func opKey(op string) string { return "social:" + op + ":" + uuid.NewString() }

func (s *Service) available() bool {
	return s != nil && s.Store != nil && s.Store.Enabled() && s.Store.API() != nil
}

func (s *Service) availableFor(ctx context.Context, orgID uuid.UUID) bool {
	api, err := s.Workspace.Social(ctx, orgID)
	return err == nil && (api != nil || s.available())
}

type socialAPI struct {
	graphkit.API
	source repository.SocialSource
}

func (s *Service) resolveAPI(ctx context.Context, orgID uuid.UUID) (socialAPI, error) {
	api, source, err := s.Workspace.SocialClient(ctx, orgID)
	if err != nil {
		return socialAPI{source: source}, err
	}
	if api == nil {
		if !s.available() {
			return socialAPI{}, errUnavailable
		}
		api = s.Store.API()
	}
	return socialAPI{API: api, source: source}, nil
}

func (s *Service) api(ctx context.Context, orgID uuid.UUID) socialAPI {
	api, err := s.resolveAPI(ctx, orgID)
	if err != nil {
		api.API = graphkit.BlockedClient()
	}
	return api
}

func (s *Service) ready(ctx context.Context, orgID uuid.UUID) error {
	api, err := s.Workspace.Social(ctx, orgID)
	if err != nil {
		return errUnavailable
	}
	if api != nil {
		return nil
	}
	if !s.available() {
		return errUnavailable
	}
	if err := s.Store.EnsureAccount(ctx, orgID); err != nil {
		return s.upstream(ctx, "account.ensure", err)
	}
	return nil
}

func (s *Service) publish(ctx context.Context, orgID uuid.UUID, ev pubsub.SocialEvent) {
	if s.Publisher != nil {
		s.Publisher.PublishSocialEvent(context.WithoutCancel(ctx), orgID, ev)
	}
}

func (s *Service) publishAccount(ctx context.Context, a *models.SocialAccount) {
	if a == nil {
		return
	}
	s.publish(ctx, a.OrganizationID, pubsub.SocialEvent{BaseEvent: pubsub.BaseEvent{EventType: pubsub.EventSocialAccountUpdated},
		Channel: a.Channel, AccountID: a.ID.String(), Status: a.Status})
}

// ---- pricing --------------------------------------------------------------

// Price tiers.
const (
	TierStandard  = "standard"
	TierAgency    = "agency"
	TierAgencyPro = "agency_pro"
)

// SeatPrice resolves the effective plan before the store locks the billing account.
func (s *Service) SeatPrice(ctx context.Context, orgID uuid.UUID) (*models.SocialSeatPrice, error) {
	r := s.Store.StoreRetail(ctx)
	var sub *models.Subscription
	if s.Subscriptions != nil {
		got, err := s.Subscriptions.GetByOrganizationID(ctx, orgID)
		if err != nil {
			return nil, err
		}
		sub = got
	}
	id := sub.EffectivePlanID()
	switch id {
	case models.AgencyProPlanID:
		return &models.SocialSeatPrice{MonthlyMicros: r.SocialSeatAgencyPro(), Tier: TierAgencyPro}, nil
	case models.AgencyPlanID:
		return &models.SocialSeatPrice{MonthlyMicros: r.SocialSeatAgency(), Tier: TierAgency}, nil
	}
	price := &models.SocialSeatPrice{MonthlyMicros: r.SocialSeatMonthly(), Tier: TierStandard}
	if !s.Store.Metered() || sub == nil || !sub.HasPaidSubscription() {
		return price, nil
	}
	plan := sub.Plan
	if id != models.BusinessPlanID && (plan == nil || plan.ID != id) {
		if s.Plans == nil {
			return nil, errors.New("social: missing plan lookup")
		}
		var err error
		plan, err = s.Plans.GetByID(ctx, id)
		if err != nil {
			return nil, err
		}
		if plan == nil {
			return nil, errors.New("social: effective plan not found")
		}
	}
	if id == models.BusinessPlanID || plan.IsBusiness() {
		price.IncludedAccounts = 1
	}
	return price, nil
}

// Pricing follows the oldest connected account even when a page or bill only shows newer ones.
func (s *Service) seatPricing(ctx context.Context, orgID uuid.UUID) (*models.SocialSeatPrice, uuid.UUID, error) {
	price, err := s.SeatPrice(ctx, orgID)
	if err != nil || price.IncludedAccounts == 0 {
		return price, uuid.Nil, err
	}
	first, _, err := s.Repo.FirstSeat(ctx, orgID)
	return price, first, err
}

// buyBlocked is why the workspace cannot take a managed seat, "" when it can.
func (s *Service) buyBlocked(ctx context.Context, orgID uuid.UUID) (string, error) {
	if s.Store.PartnerManaged(ctx, orgID) {
		return "partner_managed", nil
	}
	ok, err := s.Store.PlanActive(ctx, orgID)
	if err != nil {
		return "", err
	}
	if !ok {
		return "plan_required", nil
	}
	return "", nil
}

func (s *Service) requireBuyer(ctx context.Context, orgID uuid.UUID) error {
	why, err := s.buyBlocked(ctx, orgID)
	switch {
	case err != nil:
		return err
	case why == "partner_managed":
		return errPartnerManaged
	case why == "plan_required":
		return errPlanRequired
	}
	return nil
}

// ---- status ---------------------------------------------------------------

// Status is GET /v1/social/status.
type Status struct {
	Available              bool                    `json:"available"`
	Stale                  bool                    `json:"stale,omitempty"`
	Mode                   string                  `json:"mode"`
	LinkedWorkspace        *graphkit.WorkspaceName `json:"linked_workspace"`
	LinkedAt               *time.Time              `json:"linked_at"`
	CanBuy                 bool                    `json:"can_buy"`
	BuyBlockedReason       *string                 `json:"buy_blocked_reason"`
	Price                  models.SocialSeatPrice  `json:"price"`
	AcknowledgementVersion string                  `json:"acknowledgement_version"`
	Accounts               int                     `json:"accounts"`
	// Metered is false on an instance that charges nothing for seats.
	Metered bool `json:"metered"`
}

// Status is the workspace's social state, refreshed from GraphKit when it answers in time.
func (s *Service) Status(ctx context.Context, orgID uuid.UUID) (*Status, error) {
	st := &Status{Mode: models.SocialModeNone, Price: models.SocialSeatPrice{Tier: TierStandard}}
	if _, err := s.resolveAPI(ctx, orgID); err != nil {
		if !errors.Is(err, errUnavailable) && !errors.Is(err, graphkitworkspace.ErrInactive) {
			return nil, err
		}
		return st, nil
	}
	st.Available = true
	price, err := s.SeatPrice(ctx, orgID)
	if err != nil {
		return nil, err
	}
	st.Price, st.Metered = *price, s.Store.Metered()
	if ws, err := s.refreshWorkspace(ctx, orgID, 3*time.Second); err != nil {
		if ge, ok := graphkit.AsError(err); errors.Is(err, errUnavailable) || ok && (ge.Code == graphkit.CodeSocialUnavailable || ge.Status == http.StatusUnauthorized || ge.Status == http.StatusForbidden) {
			st.Available = false
			return st, nil
		}
		st.Stale = true
		log.Warn().Err(err).Str("org_id", orgID.String()).Msg("social: status refresh failed; answering from the last copy")
	} else if ws != nil {
		st.AcknowledgementVersion = ws.AcknowledgementVersion
	}
	row, err := s.Repo.GetWorkspace(ctx, orgID)
	if err != nil {
		return nil, err
	}
	if row != nil {
		st.Mode = row.Mode
		if row.Mode == models.SocialModeLinked {
			st.LinkedAt = row.LinkedAt
			if row.WorkspaceName != nil {
				st.LinkedWorkspace = &graphkit.WorkspaceName{Name: *row.WorkspaceName}
			}
		}
	}
	if st.AcknowledgementVersion == "" {
		s.mu.Lock()
		st.AcknowledgementVersion = s.ackVersion
		s.mu.Unlock()
	}
	if st.Mode == models.SocialModeLinked {
		st.Price.IncludedAccounts = 0
		st.CanBuy = true
	} else {
		why, err := s.buyBlocked(ctx, orgID)
		if err != nil {
			return nil, err
		}
		st.CanBuy = why == ""
		if why != "" {
			st.BuyBlockedReason = &why
		}
	}
	if st.Accounts, err = s.Repo.CountAccounts(ctx, orgID); err != nil {
		return nil, err
	}
	return st, nil
}

// refreshWorkspace reads the workspace's social mode from GraphKit and mirrors it.
func (s *Service) refreshWorkspace(ctx context.Context, orgID uuid.UUID, timeout time.Duration) (*graphkit.SocialWorkspace, error) {
	if timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, timeout)
		defer cancel()
	}
	api, source, err := s.Workspace.SocialClient(ctx, orgID)
	if errors.Is(err, graphkitworkspace.ErrInactive) {
		return nil, errUnavailable
	}
	if err != nil {
		return nil, err
	}
	bound := api != nil
	if !bound {
		if !s.available() {
			return nil, errUnavailable
		}
		api = s.Store.API()
	}
	ws, err := api.SocialWorkspace(ctx, ext(orgID))
	if ge, ok := graphkit.AsError(err); !bound && ok && ge.Code == graphkit.CodeAccountNotFound {
		if err := s.Store.EnsureAccount(ctx, orgID); err != nil {
			return nil, err
		}
		ws, err = api.SocialWorkspace(ctx, ext(orgID))
	}
	if err != nil {
		return nil, err
	}
	if bound && ws.Mode != graphkit.SocialModeLinked {
		return nil, errUnavailable
	}
	if err := s.applyWorkspace(ctx, orgID, source, ws); err != nil {
		return nil, err
	}
	return ws, nil
}

// applyWorkspace mirrors GraphKit's mode; a link that ended takes its accounts with it.
func (s *Service) applyWorkspace(ctx context.Context, orgID uuid.UUID, source repository.SocialSource, ws *graphkit.SocialWorkspace) error {
	if ws == nil {
		return nil
	}
	mode := ws.Mode
	switch mode {
	case models.SocialModeManaged, models.SocialModeLinked:
	default:
		mode = models.SocialModeNone
	}
	var name *string
	if ws.Workspace != nil && ws.Workspace.Name != "" {
		name = &ws.Workspace.Name
	}
	changed, err := s.Repo.SetWorkspace(ctx, orgID, source, mode, name, ws.LinkedAt)
	if err != nil {
		return err
	}
	if ws.AcknowledgementVersion != "" {
		s.mu.Lock()
		s.ackVersion = ws.AcknowledgementVersion
		s.mu.Unlock()
	}
	if changed {
		s.publish(ctx, orgID, pubsub.SocialEvent{BaseEvent: pubsub.BaseEvent{EventType: pubsub.EventSocialLinkUpdated}, Status: mode})
	}
	return nil
}

func (s *Service) mode(ctx context.Context, orgID uuid.UUID) (string, error) {
	row, err := s.Repo.GetWorkspace(ctx, orgID)
	if err != nil || row == nil {
		return models.SocialModeNone, err
	}
	return row.Mode, nil
}

// ---- pages ----------------------------------------------------------------

const (
	defaultLimit = 25
	maxLimit     = 100
)

func invalidCursor() *errx.Error {
	return errx.NewWithIdentifier(errx.BadRequest, "invalid_cursor", "The cursor is not valid.")
}

// pageArgs reads a keyset cursor: a time and an id.
func pageArgs(cursor string, limit int) (*models.StorePage, int, error) {
	if limit == 0 {
		limit = defaultLimit
	}
	if limit < 1 || limit > maxLimit {
		return nil, 0, errx.NewWithIdentifier(errx.BadRequest, "invalid_limit", "limit must be between 1 and 100.")
	}
	if cursor == "" {
		return nil, limit, nil
	}
	raw, err := base64.RawURLEncoding.DecodeString(cursor)
	if err != nil {
		return nil, 0, invalidCursor()
	}
	ts, id, ok := strings.Cut(string(raw), "|")
	nanos, err := strconv.ParseInt(ts, 10, 64)
	if !ok || err != nil {
		return nil, 0, invalidCursor()
	}
	uid, err := uuid.Parse(id)
	if err != nil {
		return nil, 0, invalidCursor()
	}
	return &models.StorePage{CreatedAt: time.Unix(0, nanos).UTC(), ID: uid}, limit, nil
}

func nextPage(more bool, at time.Time, id uuid.UUID) store.Pagination {
	if !more {
		return store.Pagination{}
	}
	c := base64.RawURLEncoding.EncodeToString([]byte(strconv.FormatInt(at.UnixNano(), 10) + "|" + id.String()))
	return store.Pagination{NextCursor: &c, HasMore: true}
}

// List is a page of a /v1/social list.
type List[T any] struct {
	Data       []T              `json:"data"`
	Pagination store.Pagination `json:"pagination"`
}

func mustJSON(v any) json.RawMessage {
	b, _ := json.Marshal(v)
	return b
}
