// Package aichoice carries a person's choice to keep a request away from AI
// services. What the request does without AI still runs.
package aichoice

import "context"

// Header is sent as "off" by a client whose member has not allowed AI.
const Header = "X-Warmbly-AI"

type declinedKey struct{}

// Decline marks ctx so optional AI steps under it are skipped.
func Decline(ctx context.Context) context.Context {
	return context.WithValue(ctx, declinedKey{}, true)
}

// Declined reports whether AI steps under ctx must be skipped.
func Declined(ctx context.Context) bool {
	declined, _ := ctx.Value(declinedKey{}).(bool)
	return declined
}
