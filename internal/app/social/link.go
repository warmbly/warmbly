package social

import (
	"context"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/repository"
)

// LinkStart is POST /v1/social/link: GraphKit's approval page.
type LinkStart struct {
	URL string `json:"url"`
	// SessionID lets a client that cannot receive GraphKit's return complete the link it started.
	SessionID string    `json:"session_id"`
	ExpiresAt time.Time `json:"expires_at"`
}

// StartLink opens GraphKit's page where the customer links a GraphKit workspace they administer.
func (s *Service) StartLink(ctx context.Context, orgID uuid.UUID) (*LinkStart, error) {
	if err := s.ready(ctx, orgID); err != nil {
		return nil, err
	}
	// GraphKit appends link_session and status to the return address.
	back := strings.TrimRight(config.DashboardBaseURL(ctx), "/") + "/app/settings/social"
	ls, err := s.api(ctx, orgID).CreateLinkSession(ctx, ext(orgID), back, opKey("link"))
	if err != nil {
		return nil, s.upstream(ctx, "social.link.start", err)
	}
	if err := s.Repo.SetLinkSession(ctx, orgID, &ls.ID); err != nil {
		return nil, err
	}
	return &LinkStart{URL: ls.URL, SessionID: ls.ID, ExpiresAt: ls.ExpiresAt}, nil
}

// CompleteLink reads the link session back from GraphKit and records the mode it left; repeating it changes nothing.
func (s *Service) CompleteLink(ctx context.Context, orgID uuid.UUID, sessionID string) (*Status, error) {
	if err := s.ready(ctx, orgID); err != nil {
		return nil, err
	}
	if !strings.HasPrefix(sessionID, "sls_") || len(sessionID) > 100 {
		return nil, errNotFound
	}
	// The session is read under the workspace's own GraphKit account, so another workspace's id is not found.
	if _, err := s.api(ctx, orgID).GetLinkSession(ctx, ext(orgID), sessionID); err != nil {
		return nil, s.upstream(ctx, "social.link.get", err)
	}
	if _, err := s.refreshWorkspace(ctx, orgID, 0); err != nil {
		return nil, s.upstream(ctx, "social.workspace", err)
	}
	if err := s.Repo.SetLinkSession(ctx, orgID, nil); err != nil {
		return nil, err
	}
	return s.Status(ctx, orgID)
}

// Unlink ends the link to the customer's GraphKit workspace; its accounts stay there and leave Warmbly.
func (s *Service) Unlink(ctx context.Context, orgID uuid.UUID) error {
	if handled, err := s.Workspace.Unlink(ctx, orgID, repository.GraphKitSocial, opKey("unlink")); handled {
		if err != nil {
			return s.upstream(ctx, "social.unlink", err)
		}
		return nil
	}
	if err := s.ready(ctx, orgID); err != nil {
		return err
	}
	if !s.available() {
		return errUnavailable
	}
	if err := s.Store.API().Unlink(ctx, ext(orgID), opKey("unlink")); err != nil {
		if ge, ok := graphkit.AsError(err); !ok || ge.Code != graphkit.CodeNotFound {
			return s.upstream(ctx, "social.unlink", err)
		}
	}
	return s.applyWorkspace(ctx, orgID, repository.SocialSource{}, &graphkit.SocialWorkspace{Mode: models.SocialModeNone})
}

// Sandbox is the simulated GraphKit on a development instance, whose link page the backend stands in for; nil otherwise.
func (s *Service) Sandbox() *graphkit.Fake {
	if !config.DevEnv() || !s.available() {
		return nil
	}
	f, _ := s.Store.API().(*graphkit.Fake)
	return f
}
