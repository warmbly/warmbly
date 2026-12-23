package twenty

import (
	"context"
	"errors"
	"strings"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// PeoplePusher is the narrow integration boundary for explicit Twenty person
// writes. The caller supplies a projected contact, never provider credentials.
type PeoplePusher struct {
	Repo                repository.CRMProviderRepository
	Connections         Connections
	Cache               *cache.Cache
	ClientFactory       func(ctx context.Context, orgID, connID uuid.UUID) (*Client, error)
	ClientFactoryTarget func(ctx context.Context, orgID, connID uuid.UUID, target *models.TwentyTargetBinding) (*Client, error)
}

// PushContact executes an explicit People write against a verified Twenty
// connection. If Twenty is not the active workspace CRM, it still allows
// explicit push against an active/verified target bound to that connection.
func (p PeoplePusher) PushContact(ctx context.Context, orgID, connectionID uuid.UUID, contact ContactProjection) (PeopleMutationResult, error) {
	if p.Repo == nil || p.Connections == nil || orgID == uuid.Nil || connectionID == uuid.Nil {
		return PeopleMutationResult{}, ErrScopeRequired
	}
	target, err := p.Repo.GetTwentyTarget(ctx, orgID)
	if err != nil {
		return PeopleMutationResult{}, err
	}
	if target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != connectionID {
		return PeopleMutationResult{}, ErrScopeRequired
	}
	var client *Client
	if p.ClientFactoryTarget != nil {
		client, err = p.ClientFactoryTarget(ctx, orgID, connectionID, target)
		if err != nil {
			return PeopleMutationResult{}, err
		}
	} else if p.ClientFactory != nil {
		client, err = p.ClientFactory(ctx, orgID, connectionID)
		if err != nil {
			return PeopleMutationResult{}, err
		}
	} else {
		config, conn, cerr := p.Connections.ConnectionConfig(ctx, orgID, connectionID)
		if cerr != nil || conn == nil || conn.OrganizationID != orgID || conn.Provider != models.IntegrationTwenty {
			return PeopleMutationResult{}, ErrScopeRequired
		}
		origin, _ := config["origin"].(string)
		apiKey, _ := config["api_key"].(string)
		client, err = NewClientForWorkspace(origin, apiKey, workspaceBudgetKey(target, connectionID), p.Cache)
		if err != nil {
			return PeopleMutationResult{}, err
		}
	}
	settings, serr := p.Repo.GetSettings(ctx, orgID)
	if serr != nil {
		return PeopleMutationResult{}, serr
	}
	if settings != nil && len(settings.Config.FieldDirection) > 0 {
		if settings.Config.FieldDirection["first_name"] == models.CRMFieldPull {
			contact.FirstName = nil
		}
		if settings.Config.FieldDirection["last_name"] == models.CRMFieldPull {
			contact.LastName = nil
		}
		if settings.Config.FieldDirection["phone"] == models.CRMFieldPull {
			contact.Phone = nil
		}
		if settings.Config.FieldDirection["job_title"] == models.CRMFieldPull {
			contact.JobTitle = nil
		}
	}
	revision := target.ConfigurationRevision
	if revision <= 0 {
		revision = 1
	}
	return (&PeopleService{Operations: p.Repo, Links: p.Repo}).UpsertPerson(ctx, orgID, target, client, contact, revision)
}

// ContactProjectionFromEvent builds the supported identity projection from an
// event payload. Missing optional fields remain omitted and are never cleared.
func ContactProjectionFromEvent(data map[string]any) (ContactProjection, error) {
	localID, err := uuid.Parse(stringValue(data, "contact_id", "contactId", "id"))
	if err != nil || localID == uuid.Nil {
		return ContactProjection{}, errors.New("contact id is required")
	}
	primary := strings.TrimSpace(stringValue(data, "email", "primary_email", "contact_email", "invitee_email"))
	if primary == "" {
		return ContactProjection{}, ErrContactEmail
	}
	out := ContactProjection{LocalID: localID, PrimaryEmail: primary}
	out.FirstName = optionalString(data, "first_name", "firstName")
	out.LastName = optionalString(data, "last_name", "lastName")
	out.Phone = optionalString(data, "phone")
	out.JobTitle = optionalString(data, "job_title", "jobTitle", "title")
	return out, nil
}

func stringValue(data map[string]any, keys ...string) string {
	for _, key := range keys {
		switch v := data[key].(type) {
		case string:
			if strings.TrimSpace(v) != "" {
				return v
			}
		case *uuid.UUID:
			if v != nil && *v != uuid.Nil {
				return v.String()
			}
		case uuid.UUID:
			if v != uuid.Nil {
				return v.String()
			}
		}
	}
	return ""
}

func optionalString(data map[string]any, keys ...string) *string {
	value := strings.TrimSpace(stringValue(data, keys...))
	if value == "" {
		return nil
	}
	return &value
}
