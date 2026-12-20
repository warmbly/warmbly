package twenty

import (
	"errors"
	"fmt"
	"strings"

	"github.com/google/uuid"
)

// ProjectContact converts a validated binding set and presence-aware local
// values into the one People input shared by manual, automation, and pull code.
// It never resolves a provider field by label and never treats omission as clear.
func ProjectContact(localID uuid.UUID, values map[string]FieldValue, bindings []CompiledBinding) (ContactProjection, error) {
	if localID == uuid.Nil {
		return ContactProjection{}, errors.New("local contact id is required")
	}
	out := ContactProjection{LocalID: localID, CustomFields: map[string]any{}}
	reserved := map[string]bool{"id": true, "name": true, "emails": true, "phones": true, "companyid": true, "jobtitle": true, "linkedinlink": true, "createdat": true, "updatedat": true, "deletedat": true}
	for _, binding := range bindings {
		if len(binding.Rule.Leaves) > 0 {
			for _, leaf := range binding.Rule.Leaves {
				if !leaf.Direction.allowsPush() {
					continue
				}
				value, ok := values[leaf.LocalKey]
				if !ok || !value.Present {
					continue
				}
				if value.Null {
					if leaf.ClearPolicy != "explicit" || !binding.Field.IsNullable {
						return ContactProjection{}, fmt.Errorf("field %s cannot be explicitly cleared", leaf.LocalKey)
					}
					return ContactProjection{}, fmt.Errorf("field %s clear is not supported by the People contract", leaf.LocalKey)
				}
				text, ok := value.Value.(string)
				if !ok {
					return ContactProjection{}, fmt.Errorf("field %s cannot be projected to People", leaf.LocalKey)
				}
				if err := assignPeopleSubfield(&out, leaf.RemoteSubfield, strings.TrimSpace(text)); err != nil {
					return ContactProjection{}, err
				}
			}
			continue
		}
		if !binding.Rule.Direction.allowsPush() {
			continue
		}
		value, ok := values[binding.Rule.LocalField]
		if !ok || !value.Present {
			continue
		}
		if value.Null {
			if binding.Rule.ClearPolicy != "explicit" || !binding.Field.IsNullable {
				return ContactProjection{}, fmt.Errorf("field %s cannot be explicitly cleared", binding.Rule.LocalField)
			}
			return ContactProjection{}, fmt.Errorf("field %s clear is not supported by the People contract", binding.Rule.LocalField)
		}
		encoded, err := EncodeFieldValue(binding.Field, value)
		if err != nil {
			return ContactProjection{}, err
		}
		if err := assignPeopleField(&out, binding.Field, value, encoded, reserved); err != nil {
			return ContactProjection{}, err
		}
	}
	if strings.TrimSpace(out.PrimaryEmail) == "" {
		if value, ok := values["email"]; ok && value.Present && !value.Null {
			if text, ok := value.Value.(string); ok {
				out.PrimaryEmail = strings.TrimSpace(text)
			}
		}
	}
	if NormalizeEmail(out.PrimaryEmail) == "" || !strings.Contains(NormalizeEmail(out.PrimaryEmail), "@") {
		return ContactProjection{}, errors.New("a valid primary email is required")
	}
	if len(out.CustomFields) == 0 {
		out.CustomFields = nil
	}
	return out, nil
}

func assignPeopleSubfield(out *ContactProjection, subfield, text string) error {
	switch strings.ToLower(strings.TrimSpace(subfield)) {
	case "firstname", "name.firstname", "first_name":
		out.FirstName = stringPtr(text)
	case "lastname", "name.lastname", "last_name":
		out.LastName = stringPtr(text)
	case "primaryphonenumber", "phones.primaryphonenumber", "primary_phone_number":
		out.Phone = stringPtr(text)
	case "primaryemail", "emails.primaryemail", "primary_email":
		out.PrimaryEmail = text
	case "primarylinkurl", "linkedinlink.primarylinkurl", "primary_link_url":
		out.LinkedInURL = stringPtr(text)
	default:
		return fmt.Errorf("provider subfield %s is not supported by the People contract", subfield)
	}
	return nil
}

func assignPeopleField(out *ContactProjection, field MetadataField, value FieldValue, encoded []byte, reserved map[string]bool) error {
	lower := strings.ToLower(field.Name)
	switch lower {
	case "firstname", "first_name", "lastname", "last_name", "primaryphonenumber", "primary_phone_number", "phone", "jobtitle", "job_title", "primaryemail", "primary_email", "email":
		text, ok := value.Value.(string)
		if !ok {
			return fmt.Errorf("field %s expects text", field.Name)
		}
		text = strings.TrimSpace(text)
		switch lower {
		case "firstname", "first_name":
			out.FirstName = stringPtr(text)
		case "lastname", "last_name":
			out.LastName = stringPtr(text)
		case "primaryphonenumber", "primary_phone_number", "phone":
			out.Phone = stringPtr(text)
		case "jobtitle", "job_title":
			out.JobTitle = stringPtr(text)
		case "primaryemail", "primary_email", "email":
			out.PrimaryEmail = text
		}
		return nil
	default:
		if field.IsSystem || reserved[lower] {
			return fmt.Errorf("provider field %s is not supported by the People contract", field.Name)
		}
		out.CustomFields[field.Name] = value.Value
		_ = encoded
		return nil
	}
}

func stringPtr(value string) *string { return &value }
