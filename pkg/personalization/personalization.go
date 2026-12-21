// Package personalization shares Warmbly's campaign fields, Go template
// helpers and rendering limits with clients that supply their own copy syntax.
package personalization

import (
	"text/template"

	"github.com/warmbly/warmbly/internal/pkg/tmplfuncs"
	"github.com/warmbly/warmbly/internal/pkg/tmplvars"
)

// Contact contains the scalar fields shared by campaign senders.
type Contact struct {
	FirstName, LastName, Email, Company, Phone, UnsubscribeLink string
	Custom                                                      map[string]string
}

// Fields creates fresh render data. Pass only the sender fields visible to the
// author. Custom keys keep their spelling and cannot overwrite a standard field.
func (c Contact) Fields(sender any) map[string]any {
	data := make(map[string]any, len(c.Custom)+7+tmplvars.AliasCount())
	for k, v := range c.Custom {
		data[k] = v
	}
	data["FirstName"] = c.FirstName
	data["LastName"] = c.LastName
	data["Email"] = c.Email
	data["Company"] = c.Company
	data["Phone"] = c.Phone
	data["Sender"] = sender
	data[tmplvars.UnsubscribeLink] = c.UnsubscribeLink
	tmplvars.AddAliases(data, c.Custom)
	return data
}

// Compile parses Go template source after the caller has expanded its own
// spintax and expression syntax. Contact values must never be part of src.
func Compile(name, src string) (*template.Template, error) {
	normalized, err := tmplvars.NormalizeFields(src)
	if err != nil {
		return nil, err
	}
	return tmplfuncs.Compile(name, normalized)
}

// Execute applies Warmbly's output and evaluation limits to one render.
func Execute(t *template.Template, data map[string]any) (string, error) {
	return tmplfuncs.Execute(t, data)
}
