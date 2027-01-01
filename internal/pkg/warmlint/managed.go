package warmlint

import (
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/warmbly/warmbly/internal/pkg/displayname"
)

// Managed tests cross workspace boundaries. The reviewed plain text is the complete message.
var managedPrivateData = regexp.MustCompile(`[{}@]|(?:[+() .-]*[0-9]){7}|(?i:password|passcode|secret|api[_ -]?key|bearer)\s*[:= ]`)

// ManagedCopyIssue returns a correction the sender can make without echoing private text.
func ManagedCopyIssue(subject, body string) string {
	if strings.TrimSpace(subject) == "" || utf8.RuneCountInString(subject) > 120 || strings.ContainsAny(subject, "\r\n") {
		return "Write a single-line subject of up to 120 characters."
	}
	if strings.TrimSpace(body) == "" || utf8.RuneCountInString(body) > 1500 {
		return "Write a plain-text message of up to 1,500 characters."
	}
	if managedPrivateData.MatchString(subject + "\n" + body) {
		return "Remove contact details, long numbers, credentials and placeholders before sending to other customers."
	}
	if displayname.Displayable(subject) == "" {
		return "Remove links, markup and special formatting from the subject."
	}
	for _, line := range strings.Split(body, "\n") {
		if strings.TrimSpace(line) != "" && displayname.Displayable(line) == "" {
			return "Remove links, markup and special formatting from the message."
		}
	}
	if err := Check(subject, body, false); err != nil {
		return "Edit the managed message before sending (" + err.Error() + ")."
	}
	return ""
}
