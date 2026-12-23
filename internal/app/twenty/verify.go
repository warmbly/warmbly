package twenty

import (
	"context"
	"errors"
	"strings"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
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
	objects, workspaceID, err := collectReadyMetadata(ctx, client, uuid.Nil)
	if err != nil {
		return nil, err
	}
	if workspaceID == uuid.Nil {
		return nil, errors.New("metadata did not return a valid workspace identity")
	}
	members, err := client.ListWorkspaceMembers(ctx, 1, "")
	if err != nil {
		return nil, err
	}
	if members.PageInfo.HasNextPage && members.PageInfo.EndCursor == "" {
		return nil, errors.New("workspace member response has no next cursor")
	}
	facts := map[string]any{
		"origin":                     canonical.String(),
		"route_profile":              verifiedRESTPrefix,
		"people_readable":            true,
		"people_count":               len(people.Data.People),
		"metadata_readable":          true,
		"metadata_object_count":      len(objects),
		"workspace_members_readable": true,
		"workspace_member_count":     len(members.Data.WorkspaceMembers),
		"workspace_identity_witness": true,
	}
	if workspaceID != uuid.Nil {
		facts["workspace_witness_id"] = workspaceID.String()
	}
	if people.TotalCount != nil {
		facts["people_total"] = *people.TotalCount
	}
	return facts, nil
}

var requiredStandardObjects = []string{
	kindPerson,
	kindCompany,
	kindOpportunity,
	kindTask,
	kindNote,
}

func collectReadyMetadata(ctx context.Context, client *Client, expectedWorkspaceID uuid.UUID) ([]MetadataObject, uuid.UUID, error) {
	if client == nil {
		return nil, uuid.Nil, errors.New("twenty client is required")
	}
	const maxPages = 10
	var objects []MetadataObject
	workspaceID := expectedWorkspaceID
	after := ""
	completed := false
	for pageNo := 0; pageNo < maxPages; pageNo++ {
		page, err := client.ListMetadata(ctx, 200, after)
		if err != nil {
			return nil, uuid.Nil, err
		}
		if err := validateMetadataPage(page); err != nil {
			return nil, uuid.Nil, err
		}
		for _, obj := range page.Data {
			if obj.WorkspaceID != uuid.Nil {
				if workspaceID == uuid.Nil {
					workspaceID = obj.WorkspaceID
				} else if workspaceID != obj.WorkspaceID {
					return nil, uuid.Nil, errors.New("metadata returned inconsistent workspace identities")
				}
			}
			objects = append(objects, obj)
		}
		if !page.PageInfo.HasNextPage {
			completed = true
			break
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return nil, uuid.Nil, errors.New("metadata response has invalid pagination cursor")
		}
		after = page.PageInfo.EndCursor
	}
	if !completed {
		return nil, uuid.Nil, errors.New("metadata exceeded pagination limit")
	}
	active := make(map[string]bool, len(objects))
	for _, obj := range objects {
		if obj.IsActive {
			active[strings.ToLower(strings.TrimSpace(obj.NameSingular))] = true
		}
	}
	for _, req := range requiredStandardObjects {
		if !active[req] {
			return nil, uuid.Nil, errors.New("Twenty workspace is missing required active object schema: " + req)
		}
	}
	return objects, workspaceID, nil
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
