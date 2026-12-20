package twenty

import (
	"testing"

	"github.com/google/uuid"
)

func projectionBinding(name, local string, typ string, nullable bool, direction FieldDirection, clear string) CompiledBinding {
	return CompiledBinding{
		Rule:  BindingRule{ID: uuid.New(), LocalField: local, Direction: direction, ClearPolicy: clear, Revision: 1},
		Field: MetadataField{ID: uuid.New(), Name: name, Type: typ, IsActive: true, IsNullable: nullable},
	}
}

func TestProjectContactPreservesOmittedFields(t *testing.T) {
	first := "Ada"
	out, err := ProjectContact(uuid.New(), map[string]FieldValue{
		"email":      {Present: true, Value: "ada@example.test"},
		"first_name": {Present: true, Value: first},
	}, []CompiledBinding{projectionBinding("firstName", "first_name", "TEXT", false, FieldPush, "never")})
	if err != nil || out.PrimaryEmail != "ada@example.test" || out.FirstName == nil || *out.FirstName != first || out.LastName != nil || out.Phone != nil {
		t.Fatalf("projection = %+v, err=%v", out, err)
	}
}

func TestProjectContactRefusesImplicitClear(t *testing.T) {
	_, err := ProjectContact(uuid.New(), map[string]FieldValue{
		"email": {Present: true, Value: "ada@example.test"},
		"phone": {Present: true, Null: true},
	}, []CompiledBinding{projectionBinding("phone", "phone", "PHONE", true, FieldPush, "never")})
	if err == nil {
		t.Fatal("implicit clear was accepted")
	}
}

func TestProjectContactSkipsPullOnlyBinding(t *testing.T) {
	out, err := ProjectContact(uuid.New(), map[string]FieldValue{
		"email":      {Present: true, Value: "ada@example.test"},
		"first_name": {Present: true, Value: "Ada"},
	}, []CompiledBinding{projectionBinding("firstName", "first_name", "TEXT", false, FieldPull, "never")})
	if err != nil || out.FirstName != nil {
		t.Fatalf("pull-only binding projected: %+v, err=%v", out, err)
	}
}
