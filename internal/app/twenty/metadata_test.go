package twenty

import (
	"fmt"
	"strings"
	"testing"

	"github.com/google/uuid"
)

func TestDecodeMetadataPage(t *testing.T) {
	workspace := uuid.New()
	object := uuid.New()
	field := uuid.New()
	raw := fmt.Sprintf(`{"data":[{"id":"%s","universalIdentifier":"%s","workspaceId":"%s","nameSingular":"person","namePlural":"people","fields":[{"id":"%s","universalIdentifier":"%s","objectMetadataId":"%s","workspaceId":"%s","type":"TEXT","name":"firstName","label":"First name","isNullable":true}]}],"pageInfo":{"hasNextPage":true,"endCursor":"next"}}`, object, object, workspace, field, field, object, workspace)
	page, err := DecodeMetadataPage([]byte(raw), "previous")
	if err != nil {
		t.Fatal(err)
	}
	if len(page.Data) != 1 || len(page.Data[0].Fields) != 1 || page.PageInfo.EndCursor != "next" {
		t.Fatalf("unexpected page: %+v", page)
	}
}

func TestDecodeMetadataPageRejectsUnsafeProgressAndIdentity(t *testing.T) {
	workspace := uuid.New()
	object := uuid.New()
	field := uuid.New()
	base := fmt.Sprintf(`{"data":[{"id":"%s","workspaceId":"%s","nameSingular":"person","namePlural":"people","fields":[{"id":"%s","objectMetadataId":"%s","workspaceId":"%s","type":"TEXT","name":"firstName"}]}],"pageInfo":{"hasNextPage":true,"endCursor":"same"}}`, object, workspace, field, object, workspace)
	if _, err := DecodeMetadataPage([]byte(base), "same"); err == nil {
		t.Fatal("repeated cursor accepted")
	}
	bad := strings.Replace(base, `"objectMetadataId":"`+object.String()+`"`, `"objectMetadataId":"`+uuid.NewString()+`"`, 1)
	bad = strings.Replace(bad, `"endCursor":"same"`, `"endCursor":"next"`, 1)
	if _, err := DecodeMetadataPage([]byte(bad), "previous"); err == nil {
		t.Fatal("field from another object accepted")
	}
}

func TestDecodeMetadataPageRejectsDuplicateFieldNames(t *testing.T) {
	workspace := uuid.New()
	object := uuid.New()
	fieldOne := uuid.New()
	fieldTwo := uuid.New()
	raw := fmt.Sprintf(`{"data":[{"id":"%s","workspaceId":"%s","nameSingular":"person","namePlural":"people","fields":[{"id":"%s","objectMetadataId":"%s","workspaceId":"%s","type":"TEXT","name":"firstName"},{"id":"%s","objectMetadataId":"%s","workspaceId":"%s","type":"TEXT","name":"firstName"}]}],"pageInfo":{}}`, object, workspace, fieldOne, object, workspace, fieldTwo, object, workspace)
	if _, err := DecodeMetadataPage([]byte(raw), ""); err == nil {
		t.Fatal("duplicate field names accepted")
	}
}
