package twenty

import (
	"context"
	"errors"
	"strings"

	"github.com/google/uuid"
	twentyrest "github.com/warmbly/warmbly/internal/pkg/twentyrest"
)

// VerifyConnection performs the read-only probe used before an API key is
// sealed. It returns non-secret facts only.
func VerifyConnection(ctx context.Context, config map[string]any) (map[string]any, error) {
	origin, _ := config["origin"].(string)
	token, _ := config["api_key"].(string)
	if strings.TrimSpace(origin) == "" || strings.TrimSpace(token) == "" {
		return nil, errors.New("Twenty origin and API key are required")
	}
	canonical, err := twentyrest.ParseOrigin(origin)
	if err != nil {
		return nil, err
	}
	client, err := NewClient(canonical.String(), token)
	if err != nil {
		return nil, err
	}
	people, err := client.ListPeople(ctx, 1, "")
	if err != nil {
		return nil, err
	}
	metadata, err := client.ListMetadata(ctx, 1, "")
	if err != nil {
		return nil, err
	}
	if err := validateMetadataPage(metadata); err != nil {
		return nil, err
	}
	members, err := client.ListWorkspaceMembers(ctx, 1, "")
	if err != nil {
		return nil, err
	}
	if members.PageInfo.HasNextPage && members.PageInfo.EndCursor == "" {
		return nil, errors.New("workspace member response has no next cursor")
	}
	var workspaceID uuid.UUID
	for _, obj := range metadata.Data {
		if obj.WorkspaceID == uuid.Nil {
			continue
		}
		if workspaceID == uuid.Nil {
			workspaceID = obj.WorkspaceID
		} else if workspaceID != obj.WorkspaceID {
			return nil, errors.New("metadata returned inconsistent workspace identities")
		}
	}
	facts := map[string]any{
		"origin":                     canonical.String(),
		"route_profile":              verifiedRESTPrefix,
		"people_readable":            true,
		"people_count":               len(people.Data.People),
		"metadata_readable":          true,
		"metadata_object_count":      len(metadata.Data),
		"workspace_members_readable": true,
		"workspace_member_count":     len(members.Data.WorkspaceMembers),
		"workspace_identity_witness": workspaceID != uuid.Nil,
	}
	if workspaceID != uuid.Nil {
		facts["workspace_witness_id"] = workspaceID.String()
	}
	if people.TotalCount != nil {
		facts["people_total"] = *people.TotalCount
	}
	return facts, nil
}

func validateMetadataPage(page MetadataPage) error {
	if len(page.Data) > maxMetadataObjects {
		return errors.New("metadata page contains too many objects")
	}
	for i := range page.Data {
		if err := validateMetadataObject(&page.Data[i]); err != nil {
			return errors.New("metadata object is invalid: " + err.Error())
		}
	}
	if page.PageInfo.HasNextPage && page.PageInfo.EndCursor == "" {
		return errors.New("metadata response has no next cursor")
	}
	return nil
}
