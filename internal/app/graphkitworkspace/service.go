// Package graphkitworkspace binds a personal GraphKit grant to one Warmbly workspace.
package graphkitworkspace

import (
	"context"
	"errors"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/repository"
)

type Service struct {
	Repo   repository.GraphKitWorkspaces
	Cipher cipher.CipherService
	Cache  *cache.Cache
}

var ErrInactive = errors.New("connect both workspaces under Settings → Social accounts as the member who will use GraphKit tools")
var ErrBinding = errors.New("invalid GraphKit workspace connection")

type Binding struct {
	repository.GraphKitPlan
	ConnectionID uuid.UUID `json:"connection_id"`
	Name         string    `json:"workspace_name"`
	AccountToken string    `json:"account_token"`
	AgentToken   string    `json:"agent_token"`
}

var credential = regexp.MustCompile(`^gkw[acs]_[a-zA-Z0-9_-]{43}$`)

func (s *Service) Bind(ctx context.Context, orgID, userID, grantID uuid.UUID, in Binding) error {
	in.Name = strings.TrimSpace(in.Name)
	if in.OrgID != orgID || in.WorkspaceID == uuid.Nil || in.ConnectionID == uuid.Nil || userID == uuid.Nil || grantID == uuid.Nil ||
		in.Name == "" || len(in.Name) > 512 || !strings.HasPrefix(in.AgentToken, "gkwa_") || !strings.HasPrefix(in.AccountToken, "gkwc_") ||
		!credential.MatchString(in.AgentToken) || !credential.MatchString(in.AccountToken) {
		return ErrBinding
	}
	key, err := s.Cipher.Cipher(ctx, orgID)
	if err != nil {
		return err
	}
	row := repository.GraphKitWorkspace{GraphKitPlan: in.GraphKitPlan, UserID: userID, GrantID: grantID, ConnectionID: in.ConnectionID, Name: in.Name}
	row.AccountToken, err = key.SealBytes([]byte(in.AccountToken), tokenScope(&row, "account"))
	if err != nil {
		return err
	}
	row.AgentToken, err = key.SealBytes([]byte(in.AgentToken), tokenScope(&row, "agent"))
	if err != nil {
		return err
	}
	return s.Repo.Save(ctx, row)
}

func tokenScope(c *repository.GraphKitWorkspace, purpose string) []byte {
	return []byte("graphkit:" + c.OrgID.String() + ":" + c.ConnectionID.String() + ":" + purpose)
}

func (s *Service) open(ctx context.Context, c *repository.GraphKitWorkspace, purpose string, sealed []byte) (string, error) {
	key, err := s.Cipher.Cipher(ctx, c.OrgID)
	if err != nil {
		return "", err
	}
	raw, err := key.OpenBytes(sealed, tokenScope(c, purpose))
	return string(raw), err
}

func (s *Service) AgentToken(ctx context.Context, orgID, userID uuid.UUID) (string, error) {
	c, err := s.Repo.Get(ctx, orgID)
	if err != nil || c == nil || !c.Active || c.UserID != userID {
		return "", ErrInactive
	}
	token, err := s.open(ctx, c, "agent", c.AgentToken)
	if err != nil {
		return "", ErrInactive
	}
	return token, nil
}

func graphKitClient(token string) *graphkit.Client {
	h := &http.Client{Timeout: 20 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	return graphkit.New(graphkit.DefaultBaseURL, token, graphkit.WithHTTPClient(h))
}

func (s *Service) client(ctx context.Context, c *repository.GraphKitWorkspace) (*graphkit.Client, error) {
	token, err := s.open(ctx, c, "account", c.AccountToken)
	if err != nil {
		return nil, err
	}
	return graphKitClient(token), nil
}

func (s *Service) connection(ctx context.Context, orgID uuid.UUID, area repository.GraphKitAccess) (*repository.GraphKitWorkspace, error) {
	if area == repository.GraphKitSocial {
		return s.Repo.Social(ctx, orgID)
	}
	c, err := s.Repo.Get(ctx, orgID)
	if err != nil || c == nil || !c.Mailboxes {
		return nil, err
	}
	return c, nil
}

// A bound workspace never falls through to the instance's partner when access is suspended.
func (s *Service) api(ctx context.Context, orgID uuid.UUID, area repository.GraphKitAccess) (graphkit.API, error) {
	if s == nil {
		return nil, nil
	}
	c, err := s.connection(ctx, orgID, area)
	if err != nil || c == nil {
		return nil, err
	}
	if !c.Active {
		return nil, ErrInactive
	}
	return s.client(ctx, c)
}

func (s *Service) Social(ctx context.Context, orgID uuid.UUID) (graphkit.API, error) {
	return s.api(ctx, orgID, repository.GraphKitSocial)
}

func (s *Service) Mailboxes(ctx context.Context, orgID uuid.UUID) (graphkit.API, error) {
	return s.api(ctx, orgID, repository.GraphKitMailboxes)
}

// MailboxLink permits a directed link to the same pair, including after a partial unlink.
func (s *Service) MailboxLink(ctx context.Context, orgID uuid.UUID) (graphkit.API, *repository.GraphKitWorkspace, error) {
	if s == nil {
		return nil, nil, nil
	}
	c, err := s.Repo.Get(ctx, orgID)
	if err != nil || c == nil {
		return nil, nil, err
	}
	if !c.Mailboxes {
		plan, err := s.Repo.Plan(ctx, orgID)
		if err != nil || !plan.Mailboxes {
			return nil, nil, err
		}
	}
	if !c.Active {
		return nil, nil, ErrInactive
	}
	api, err := s.client(ctx, c)
	return api, c, err
}

// Unlink ends one service without revoking campaign sync or the member's tools.
func (s *Service) Unlink(ctx context.Context, orgID uuid.UUID, area repository.GraphKitAccess, key string) (bool, error) {
	if s == nil {
		return false, nil
	}
	c, err := s.connection(ctx, orgID, area)
	if err != nil {
		return true, err
	}
	if c == nil {
		return false, nil
	}
	if !c.Active && !c.SocialOnly {
		return true, ErrInactive
	}
	client, err := s.client(ctx, c)
	if err != nil {
		return true, err
	}
	switch area {
	case repository.GraphKitSocial:
		err = client.Unlink(ctx, orgID.String(), key)
		if ge, ok := graphkit.AsError(err); err != nil && (!ok || ge.Code != graphkit.CodeNotFound && ge.Code != "warmbly_disconnected") {
			return true, err
		}
	case repository.GraphKitMailboxes:
		err = client.DeleteMailboxLink(ctx, orgID.String(), key)
		if ge, ok := graphkit.AsError(err); err != nil && (!ok || ge.Status != http.StatusNotFound && ge.Code != graphkit.CodeMailboxLinkMissing) {
			return true, err
		}
	default:
		return true, ErrBinding
	}
	return true, s.Repo.Release(ctx, c, area)
}
