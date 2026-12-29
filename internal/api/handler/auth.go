package handler

import (
	"context"
	"net/http"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/app/auth"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

const authRequestTimeout = 15 * time.Second

func (h *Handler) LoginStart(c *gin.Context) {
	var data auth.AuthData

	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	resp, err := h.AuthService.LoginStart(ctx, &data, c.ClientIP(), c.Request.UserAgent())
	if err != nil {
		errx.Handle(c, err)
		return
	}

	c.JSON(http.StatusOK, resp)
}

func (h *Handler) LoginConfirm(c *gin.Context) {
	var data auth.ConfirmData

	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	resp, err := h.AuthService.LoginConfirm(ctx, &data, data.Session, c.ClientIP(), c.Request.UserAgent())
	if err != nil {
		errx.Handle(c, err)
		return
	}

	c.JSON(http.StatusOK, resp)
}

// EmailSignInStart emails a sign-in link and code.
func (h *Handler) EmailSignInStart(c *gin.Context) {
	var data auth.EmailSignInStart
	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	resp, err := h.AuthService.EmailSignInStart(ctx, &data, c.ClientIP())
	if err != nil {
		errx.Handle(c, err)
		return
	}
	c.JSON(http.StatusOK, resp)
}

// EmailSignInVerify completes one. No captcha, like /login/confirm: the
// signed, single-use session from the start is the proof.
func (h *Handler) EmailSignInVerify(c *gin.Context) {
	var data auth.EmailSignInVerify
	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	resp, err := h.AuthService.EmailSignInVerify(ctx, &data, auth.SignupOrigin{IP: c.ClientIP(), UserAgent: c.Request.UserAgent()})
	if err != nil {
		errx.Handle(c, err)
		return
	}
	c.JSON(http.StatusOK, resp)
}

// AgentSignInStart emails a code to the person an AI agent is working for, and
// opens the browser approval that finishes the same sign-in.
func (h *Handler) AgentSignInStart(c *gin.Context) {
	var data auth.AgentSignInStart
	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	resp, err := h.AuthService.AgentSignInStart(ctx, &data)
	if err != nil {
		errx.Handle(c, err)
		return
	}
	c.JSON(http.StatusCreated, resp)
}

// AgentSignInVerify opens the account the emailed code proves and returns its key once.
func (h *Handler) AgentSignInVerify(c *gin.Context) {
	var data auth.AgentSignInVerify
	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	resp, err := h.AuthService.AgentSignInVerify(ctx, &data, auth.SignupOrigin{IP: c.ClientIP(), UserAgent: c.Request.UserAgent()})
	if err != nil {
		errx.Handle(c, err)
		return
	}
	if resp.OrganizationID != nil && resp.UserID != nil {
		h.AuditService.LogAction(c.Request.Context(), *resp.OrganizationID, *resp.UserID, models.AuditActionCreate, models.AuditEntityAPIKey, resp.APIKeyID,
			c.ClientIP(), c.Request.UserAgent(), nil, map[string]string{"source": "agent"})
	}
	c.JSON(http.StatusOK, resp)
}

// LoginInitialPassword answers a password_change_required sign-in. Public
// like /login/confirm: the single-use challenge from LoginStart is the proof.
func (h *Handler) LoginInitialPassword(c *gin.Context) {
	var data auth.InitialPasswordData
	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	resp, err := h.AuthService.CompleteInitialPassword(ctx, &data, c.ClientIP(), c.Request.UserAgent())
	if err != nil {
		errx.Handle(c, err)
		return
	}
	c.JSON(http.StatusOK, resp)
}

func (h *Handler) RegistrationStart(c *gin.Context) {
	var data auth.AuthData

	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	resp, err := h.AuthService.RegistrationStart(ctx, &data, auth.SignupOrigin{IP: c.ClientIP(), UserAgent: c.Request.UserAgent()})
	if err != nil {
		errx.Handle(c, err)
		return
	}

	c.JSON(http.StatusOK, resp)
}

func (h *Handler) RegistrationConfirm(c *gin.Context) {
	var data auth.ConfirmData

	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	resp, err := h.AuthService.RegistrationConfirm(ctx, &data, data.Session, auth.SignupOrigin{IP: c.ClientIP(), UserAgent: c.Request.UserAgent()})
	if err != nil {
		errx.Handle(c, err)
		return
	}

	c.JSON(http.StatusOK, resp)
}

func (h *Handler) RefreshToken(c *gin.Context) {
	var data struct {
		RefreshToken string `json:"refresh_token"`
	}

	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	token, err := h.TokenService.RefreshToken(c.Request.Context(), data.RefreshToken)
	if err != nil {
		errx.Handle(c, err)
		return
	}

	c.JSON(http.StatusOK, token)
}

// logoutRequest optionally names the remembered-device tokens this browser holds, so signing out forgets them.
type logoutRequest struct {
	DeviceTokens []string `json:"device_tokens"`
}

func (h *Handler) Logout(c *gin.Context) {
	accessToken := middleware.GetAccessToken(c)

	var req logoutRequest
	if c.Request.ContentLength != 0 {
		if err := c.ShouldBindJSON(&req); err != nil {
			errx.Handle(c, errx.InvalidBody(err))
			return
		}
		if len(req.DeviceTokens) > maxLogoutDeviceTokens {
			req.DeviceTokens = req.DeviceTokens[:maxLogoutDeviceTokens]
		}
	}

	if err := h.TokenService.RevokeSession(c.Request.Context(), accessToken); err != nil {
		errx.Handle(c, err)
		return
	}
	if uid, err := middleware.GetUserUUID(c); err == nil && len(req.DeviceTokens) > 0 {
		if ferr := h.AuthService.ForgetTrustedDevice(c.Request.Context(), uid, req.DeviceTokens); ferr != nil {
			errx.Handle(c, ferr)
			return
		}
	}

	c.Status(http.StatusNoContent)
}

const maxLogoutDeviceTokens = 16

func (h *Handler) LogoutAll(c *gin.Context) {
	accessToken := middleware.GetAccessToken(c)

	if err := h.TokenService.RevokeAllSession(c.Request.Context(), accessToken); err != nil {
		errx.Handle(c, err)
		return
	}
	if uid, err := middleware.GetUserUUID(c); err == nil {
		if ferr := h.AuthService.ForgetTrustedDevices(c.Request.Context(), uid); ferr != nil {
			errx.Handle(c, ferr)
			return
		}
	}

	c.Status(http.StatusNoContent)
}

func (h *Handler) GetUser(c *gin.Context) {
	userID := middleware.GetUserID(c)
	uid, err := uuid.Parse(userID)
	if err != nil {
		errx.Handle(c, errx.ErrUser)
		return
	}

	ctx := c.Request.Context()

	u, xerr := h.UserService.GetUser(ctx, uid)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}

	// Populate the workspace's label registries so the frontend can render
	// folder/tag pickers on initial page load without three extra
	// round-trips. Without this, anything created in a previous session
	// would disappear after a refresh: the cache would optimistic-update
	// from a Create response, but on reload the /auth/me payload had empty
	// folders/tags/categories.
	//
	// Scoped to the session's current organization, not the caller: labels
	// are workspace assets, so a teammate must see what the owner created
	// (issue #436). A session with no workspace selected gets empty lists.
	// Admin routes require a second factor, so the panel has to be able to say
	// so before it makes a call that 403s.
	if sess := middleware.GetSession(c); sess != nil {
		u.SessionMFAVerified = sess.MFAVerified
	}
	// The response is read by the person: a partner-bound account shows its contact email, never its sign-in address.
	u.ForDisplay()

	u.Folders, u.Tags, u.Categories = []models.Group{}, []models.Group{}, []models.Group{}
	if orgID := middleware.GetOrganizationID(c); orgID != nil {
		if folders, ferr := h.FolderService.List(ctx, *orgID); ferr == nil {
			u.Folders = folders
		}
		if tags, terr := h.TagService.List(ctx, *orgID); terr == nil {
			u.Tags = tags
		}
		// Restricted members see only registries around their grants.
		if m := middleware.GetAuthMember(c); m.IsRestricted() {
			scope, xerr := h.OrganizationService.ResolveMemberScope(ctx, *orgID, m.UserID)
			if xerr != nil {
				errx.Handle(c, xerr)
				return
			}
			u.Folders = keepGroups(u.Folders, scope.Folders)
			u.Tags = keepGroups(u.Tags, scope.MailboxTags)
			if cats, cerr := h.UniboxService.CategoriesForMailboxes(ctx, *orgID, scope.Mailboxes); cerr == nil {
				u.Categories = cats
			}
		} else if cats, cerr := h.CategoryService.List(ctx, *orgID); cerr == nil {
			u.Categories = cats
		}
	}

	c.JSON(http.StatusOK, u)
}

// keepGroups is the labels whose ids are in keep.
func keepGroups(groups []models.Group, keep []uuid.UUID) []models.Group {
	out := make([]models.Group, 0, len(keep))
	for _, g := range groups {
		for _, id := range keep {
			if g.ID == id {
				out = append(out, g)
				break
			}
		}
	}
	return out
}

func (h *Handler) ResetPasswordStart(c *gin.Context) {
	var data auth.ResetPasswordStart

	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	if err := h.AuthService.ResetPasswordStart(ctx, &data, c.ClientIP()); err != nil {
		errx.Handle(c, err)
		return
	}

	c.Status(http.StatusOK)
}

// ResetPasswordSession exchanges the emailed link token, sent in the body, for
// the reset session the confirm step takes.
func (h *Handler) ResetPasswordSession(c *gin.Context) {
	var data auth.ResetPasswordExchange
	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}
	if data.Token == "" {
		errx.Handle(c, errx.ErrToken)
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	sess, err := h.AuthService.ResetPasswordSession(ctx, data.Token)
	if err != nil {
		errx.Handle(c, err)
		return
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusOK, sess)
}

func (h *Handler) ResetPasswordConfirm(c *gin.Context) {
	var data auth.ResetPasswordConfirm

	if err := c.ShouldBindJSON(&data); err != nil {
		errx.Handle(c, errx.InvalidBody(err))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	if err := h.AuthService.ResetPasswordConfirm(ctx, &data, data.Session, c.ClientIP()); err != nil {
		errx.Handle(c, err)
		return
	}

	c.Status(http.StatusOK)
}

// SendPasswordLink emails the signed-in user a link to set a password.
func (h *Handler) SendPasswordLink(c *gin.Context) {
	uid, err := uuid.Parse(middleware.GetUserID(c))
	if err != nil {
		errx.Handle(c, errx.ErrUnauthorized)
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	if xerr := h.AuthService.SendPasswordLink(ctx, uid); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.Status(http.StatusOK)
}

// LinkedIdentities lists the providers the signed-in user can sign in with.
func (h *Handler) LinkedIdentities(c *gin.Context) {
	uid, err := uuid.Parse(middleware.GetUserID(c))
	if err != nil {
		errx.Handle(c, errx.ErrUnauthorized)
		return
	}
	ids, xerr := h.AuthService.LinkedIdentities(c.Request.Context(), uid)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": ids})
}

// UnlinkIdentity removes one provider from the signed-in user's sign-in methods.
func (h *Handler) UnlinkIdentity(c *gin.Context) {
	uid, err := uuid.Parse(middleware.GetUserID(c))
	if err != nil {
		errx.Handle(c, errx.ErrUnauthorized)
		return
	}
	session := middleware.GetSession(c)
	if session == nil || session.UserID != uid {
		errx.Handle(c, errx.ErrUnauthorized)
		return
	}
	if xerr := h.AuthService.UnlinkIdentity(c.Request.Context(), uid, session.ID, c.Param("provider")); xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	c.Status(http.StatusNoContent)
}

// ChangePassword updates the signed-in user's password (current + new). Every
// session ends with it; the response carries the token pair of a new session
// for this device, and the client must use it from here on.
func (h *Handler) ChangePassword(c *gin.Context) {
	uid, err := uuid.Parse(middleware.GetUserID(c))
	if err != nil {
		errx.Handle(c, errx.ErrUnauthorized)
		return
	}

	var data auth.ChangePassword
	if berr := c.ShouldBindJSON(&data); berr != nil {
		errx.Handle(c, errx.InvalidBody(berr))
		return
	}

	ctx, cancel := context.WithTimeout(c.Request.Context(), authRequestTimeout)
	defer cancel()

	tok, xerr := h.AuthService.ChangePassword(ctx, uid, middleware.GetSession(c), c.ClientIP(), c.Request.UserAgent(), &data)
	if xerr != nil {
		errx.Handle(c, xerr)
		return
	}
	if tok == nil {
		c.Status(http.StatusOK)
		return
	}

	c.JSON(http.StatusOK, tok)
}
