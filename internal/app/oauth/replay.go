package oauth

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

// replayPair is the token pair a rotation issued, kept for the reuse grace.
type replayPair struct {
	Access  string `json:"a"`
	Refresh string `json:"r"`
}

// replayKeyLabel separates the replay key from the stored SHA-256 hash of the same token.
const replayKeyLabel = "warmbly oauth refresh replay v1"

// replayAEAD derives the sealing key from the refresh token being replaced, which is stored only as a hash.
func replayAEAD(oldRefresh string) (cipher.AEAD, error) {
	mac := hmac.New(sha256.New, []byte(oldRefresh))
	mac.Write([]byte(replayKeyLabel))
	block, err := aes.NewCipher(mac.Sum(nil))
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

// sealReplay seals the new pair so only a holder of oldRefresh can open it, bound to the grant.
func sealReplay(grantID uuid.UUID, oldRefresh string, p replayPair) (string, error) {
	aead, err := replayAEAD(oldRefresh)
	if err != nil {
		return "", err
	}
	plain, err := json.Marshal(p)
	if err != nil {
		return "", err
	}
	nonce := make([]byte, aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	return base64.RawStdEncoding.EncodeToString(aead.Seal(nonce, nonce, plain, grantID[:])), nil
}

// openReplay opens a sealed pair with the presented token; any mismatch reads as no replay.
func openReplay(grantID uuid.UUID, oldRefresh, sealed string) (replayPair, bool) {
	var p replayPair
	raw, err := base64.RawStdEncoding.DecodeString(sealed)
	if err != nil {
		return p, false
	}
	aead, err := replayAEAD(oldRefresh)
	if err != nil || len(raw) < aead.NonceSize() {
		return p, false
	}
	plain, err := aead.Open(nil, raw[:aead.NonceSize()], raw[aead.NonceSize():], grantID[:])
	if err != nil || json.Unmarshal(plain, &p) != nil || p.Access == "" || p.Refresh == "" {
		return replayPair{}, false
	}
	return p, true
}

// replayRotation answers a just-replaced refresh token with the pair its rotation issued, or nil outside the grace.
func (s *Service) replayRotation(ctx context.Context, appID uuid.UUID, refreshToken string) (*TokenResponse, error) {
	g, err := s.repo.GetRotationReplay(ctx, appID, hashToken(refreshToken), models.OAuthRefreshReuseGrace)
	if err != nil {
		// A failed lookup must not read as reuse, or a legitimate retry would revoke the grant.
		return nil, errServer("refresh lookup failed")
	}
	if g == nil {
		return nil, nil
	}
	p, ok := openReplay(g.ID, refreshToken, g.ReplaySealed)
	if !ok || hashToken(p.Access) != g.AccessTokenHash || hashToken(p.Refresh) != g.RefreshTokenHash {
		return nil, nil
	}
	scopes := g.Scopes & models.APIPermissionsFor(g.Holder) & models.AppGrantableScopes
	if scopes == 0 {
		return nil, errInvalidGrant("the member who authorized this app no longer holds any of its permissions")
	}
	expiresIn := int(time.Until(g.AccessExpiresAt).Seconds())
	if expiresIn < 1 {
		return nil, nil
	}
	return &TokenResponse{
		AccessToken:  p.Access,
		TokenType:    "Bearer",
		ExpiresIn:    expiresIn,
		RefreshToken: p.Refresh,
		Scope:        ScopeString(scopes),
	}, nil
}
