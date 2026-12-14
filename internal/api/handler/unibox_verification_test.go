package handler

import (
	"context"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/app/campaign"
	"github.com/warmbly/warmbly/internal/app/unibox"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

type verificationReader struct {
	unibox.UniboxService
	org, id, campaign uuid.UUID
	mailboxes         []uuid.UUID
	messageBoxes      []uuid.UUID
	cursor            string
	limit             int
}

func (r *verificationReader) PendingVerifications(_ context.Context, org uuid.UUID, boxes []uuid.UUID, cursor string, limit int) (*models.MailSearchResult, *errx.Error) {
	r.org, r.mailboxes, r.cursor, r.limit = org, boxes, cursor, limit
	return &models.MailSearchResult{Data: []models.EmailMessageStoreDataPreview{}}, nil
}

func (r *verificationReader) ResolveVerification(_ context.Context, org, id uuid.UUID) (*uuid.UUID, bool, *errx.Error) {
	r.org, r.id = org, id
	return &r.campaign, true, nil
}

func (r *verificationReader) MessageMailboxes(_ context.Context, _ uuid.UUID, _ []uuid.UUID, _ []string) ([]uuid.UUID, *errx.Error) {
	return r.messageBoxes, nil
}

type verificationCampaigns struct {
	campaign.CampaignService
	org uuid.UUID
	ids []string
}

func (c *verificationCampaigns) WakeCampaigns(_ context.Context, org uuid.UUID, ids []string) {
	c.org, c.ids = org, ids
}

func TestVerificationListAndResolution(t *testing.T) {
	org, box, id := uuid.New(), uuid.New(), uuid.New()
	inbox := &verificationReader{campaign: uuid.New()}
	campaigns := &verificationCampaigns{}
	h := &Handler{UniboxService: inbox, CampaignService: campaigns}
	router := gin.New()
	restricted := true
	router.Use(func(c *gin.Context) {
		c.Set(middleware.OrganizationIDKey, org)
		if restricted {
			c.Set(middleware.ResourceScopeKey, &models.ResourceScope{Mailboxes: []uuid.UUID{box}})
		}
	})
	router.GET("/verifications", h.PendingSenderVerifications)
	router.POST("/verifications/:id/resolve", h.ResolveSenderVerification)
	request := func(method, path string, want int) {
		t.Helper()
		rec := httptest.NewRecorder()
		router.ServeHTTP(rec, httptest.NewRequest(method, path, nil))
		if rec.Code != want {
			t.Fatalf("%s %s: %d %s", method, path, rec.Code, rec.Body.String())
		}
	}
	request(http.MethodGet, "/verifications?limit=0", http.StatusBadRequest)
	request(http.MethodGet, "/verifications?limit=2&cursor=next", http.StatusOK)
	if inbox.org != org || !slices.Equal(inbox.mailboxes, []uuid.UUID{box}) || inbox.cursor != "next" || inbox.limit != 2 {
		t.Fatal("lost scope or page parameters")
	}
	path := "/verifications/" + id.String() + "/resolve"
	request(http.MethodPost, path, http.StatusForbidden)
	if inbox.id != uuid.Nil || len(campaigns.ids) != 0 {
		t.Fatal("restricted member changed a request")
	}
	restricted = false
	request(http.MethodPost, path, http.StatusNoContent)
	if inbox.org != org || inbox.id != id || campaigns.org != org || !slices.Equal(campaigns.ids, []string{inbox.campaign.String()}) {
		t.Fatal("wrong message or campaign")
	}
}

func TestResolveSenderVerificationAPIKeyMailboxAllowlist(t *testing.T) {
	org, allowedBox, otherBox, id := uuid.New(), uuid.New(), uuid.New(), uuid.New()
	inbox := &verificationReader{campaign: uuid.New(), messageBoxes: []uuid.UUID{otherBox}}
	campaigns := &verificationCampaigns{}
	h := &Handler{UniboxService: inbox, CampaignService: campaigns}

	router := gin.New()
	router.Use(func(c *gin.Context) {
		c.Set(middleware.OrganizationIDKey, org)
		c.Set(middleware.AuthTypeKey, middleware.AuthTypeAPIKey)
		c.Set(middleware.APIKeyAllowedEmailAccountsKey, []uuid.UUID{allowedBox})
	})
	router.POST("/verifications/:id/resolve", h.ResolveSenderVerification)

	path := "/verifications/" + id.String() + "/resolve"
	rec := httptest.NewRecorder()
	router.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, path, nil))
	if rec.Code != http.StatusForbidden {
		t.Fatalf("disallowed mailbox status = %d %s, want %d", rec.Code, rec.Body.String(), http.StatusForbidden)
	}
	if inbox.id != uuid.Nil || len(campaigns.ids) != 0 {
		t.Fatalf("disallowed mailbox still mutated state: id=%s campaigns=%v", inbox.id, campaigns.ids)
	}

	inbox.messageBoxes = []uuid.UUID{allowedBox}
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, path, nil))
	if rec.Code != http.StatusNoContent {
		t.Fatalf("allowed mailbox status = %d %s, want %d", rec.Code, rec.Body.String(), http.StatusNoContent)
	}
	if inbox.org != org || inbox.id != id || !slices.Equal(campaigns.ids, []string{inbox.campaign.String()}) {
		t.Fatalf("allowed mailbox did not resolve or wake campaign: id=%s campaigns=%v", inbox.id, campaigns.ids)
	}
}
