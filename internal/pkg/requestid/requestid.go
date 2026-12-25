// Package requestid carries an API request's ID in its context, so services can log the ID the caller sees.
package requestid

import "context"

type key struct{}

// With returns ctx carrying id.
func With(ctx context.Context, id string) context.Context { return context.WithValue(ctx, key{}, id) }

// From is the ID ctx carries, or "" outside an API request.
func From(ctx context.Context) string {
	id, _ := ctx.Value(key{}).(string)
	return id
}
