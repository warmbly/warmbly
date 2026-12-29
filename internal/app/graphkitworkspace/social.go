package graphkitworkspace

import (
	"context"
	"errors"
	"net/url"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/repository"
)

const socialLinkTTL = 15 * time.Minute

func DashboardOrigin(ctx context.Context) string {
	origin := config.DashboardOrigin(config.DashboardBaseURL(ctx))
	u, err := url.Parse(origin)
	if err != nil || len(origin) > 512 || u.Hostname() == "" || u.Scheme != "https" && (u.Scheme != "http" || u.Hostname() != "localhost" && u.Hostname() != "127.0.0.1" && u.Hostname() != "::1") {
		return ""
	}
	return origin
}

type SocialStart struct {
	URL       string    `json:"url"`
	ExpiresAt time.Time `json:"expires_at"`
}

func socialKey(org, user uuid.UUID, challenge string) string {
	return "graphkit_social:" + org.String() + ":" + user.String() + ":" + challenge
}

func (s *Service) StartSocial(ctx context.Context, orgID, userID uuid.UUID) (*SocialStart, error) {
	origin := DashboardOrigin(ctx)
	if origin == "" || s.Cache == nil || orgID == uuid.Nil || userID == uuid.Nil {
		return nil, ErrBinding
	}
	plan, err := s.Repo.Plan(ctx, orgID)
	if err != nil {
		return nil, err
	}
	if !plan.Available || !plan.Social {
		return nil, repository.ErrGraphKitWorkspaceConflict
	}
	current, err := s.Repo.Social(ctx, orgID)
	if err != nil {
		return nil, err
	}
	if current != nil {
		return nil, repository.ErrGraphKitWorkspaceConflict
	}
	verifier, err := graphkit.NewCodeVerifier()
	if err != nil {
		return nil, err
	}
	challenge := graphkit.CodeChallenge(verifier)
	cacheKey := socialKey(orgID, userID, challenge)
	key, err := s.Cipher.Cipher(ctx, orgID)
	if err != nil {
		return nil, err
	}
	sealed, err := key.SealBytes([]byte(verifier), []byte(cacheKey+":"+origin))
	if err != nil {
		return nil, err
	}
	if err = s.Cache.Set(ctx, cacheKey, sealed, socialLinkTTL).Err(); err != nil {
		return nil, err
	}
	q := url.Values{"issuer": {origin}, "organizationId": {orgID.String()}, "codeChallenge": {challenge}}
	return &SocialStart{URL: "https://app.graphkit.com/connect/warmbly?" + q.Encode(), ExpiresAt: time.Now().Add(socialLinkTTL)}, nil
}

func (s *Service) CompleteSocial(ctx context.Context, orgID, userID uuid.UUID, challenge, code string) error {
	origin := DashboardOrigin(ctx)
	if origin == "" || len(challenge) != 43 || code == "" || len(code) > 4096 || s.Cache == nil {
		return ErrBinding
	}
	key, err := s.Cipher.Cipher(ctx, orgID)
	if err != nil {
		return err
	}
	cacheKey := socialKey(orgID, userID, challenge)
	sealed, err := s.Cache.Get(ctx, cacheKey).Bytes()
	if err != nil {
		return ErrBinding
	}
	raw, err := key.OpenBytes(sealed, []byte(cacheKey+":"+origin))
	if err != nil || graphkit.CodeChallenge(string(raw)) != challenge {
		return ErrBinding
	}
	in, err := graphKitClient("").ExchangeWarmblySocial(ctx, orgID, origin, code, string(raw))
	if err != nil {
		if ge, ok := graphkit.AsError(err); ok && ge.Code == graphkit.CodeInvalidGrant {
			return ErrBinding
		}
		return err
	}
	in.Name = strings.TrimSpace(in.Name)
	if in.OrgID != orgID || in.WorkspaceID == uuid.Nil || in.ConnectionID == uuid.Nil || in.Name == "" || len(in.Name) > 512 ||
		!strings.HasPrefix(in.AccountToken, "gkws_") || !credential.MatchString(in.AccountToken) {
		return ErrBinding
	}
	c := repository.GraphKitWorkspace{GraphKitPlan: repository.GraphKitPlan{OrgID: orgID, WorkspaceID: in.WorkspaceID, Social: true},
		SocialOnly: true, UserID: userID, ConnectionID: in.ConnectionID, Name: in.Name}
	c.AccountToken, err = key.SealBytes([]byte(in.AccountToken), tokenScope(&c, "account"))
	if err != nil {
		return err
	}
	if err = s.Repo.SaveSocial(ctx, c); err != nil {
		if !errors.Is(err, repository.ErrGraphKitWorkspaceConflict) {
			return err
		}
		current, readErr := s.Repo.Social(ctx, orgID)
		if readErr != nil {
			return readErr
		}
		if current == nil || current.ConnectionID != c.ConnectionID {
			// A concurrent connection won. Release this fresh link without disturbing the current one.
			_ = graphKitClient(in.AccountToken).Unlink(ctx, orgID.String(), "cancel:"+c.ConnectionID.String())
			return err
		}
	}
	// The link is committed. A leftover verifier expires and can only resolve the same active grant.
	_ = s.Cache.Del(ctx, cacheKey).Err()
	s.linkChanged(ctx, orgID)
	return nil
}
