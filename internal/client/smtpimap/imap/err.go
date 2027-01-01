package imap

import (
	"context"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/emersion/go-imap/v2"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/client/netbind"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

func connectionFailureReason(err error) string {
	if errors.Is(err, netbind.ErrPrivateMailHost) {
		return errx.MailConnectionReasonPrivateHost
	}
	var dns *net.DNSError
	if errors.As(err, &dns) {
		if dns.IsTimeout {
			return errx.MailConnectionReasonDNSTimeout
		}
		return errx.MailConnectionReasonDNSFailure
	}
	var unknownAuthority x509.UnknownAuthorityError
	var invalidCertificate x509.CertificateInvalidError
	var wrongHost x509.HostnameError
	if errors.As(err, &unknownAuthority) || errors.As(err, &invalidCertificate) || errors.As(err, &wrongHost) {
		return errx.MailConnectionReasonCertificate
	}
	if errors.Is(err, syscall.EADDRNOTAVAIL) {
		return errx.MailConnectionReasonWorkerAddress
	}
	if errors.Is(err, syscall.ECONNREFUSED) {
		return errx.MailConnectionReasonRefused
	}
	if errors.Is(err, syscall.ENETUNREACH) || errors.Is(err, syscall.EHOSTUNREACH) {
		return errx.MailConnectionReasonRoute
	}
	if errors.Is(err, io.EOF) || errors.Is(err, net.ErrClosed) {
		return errx.MailConnectionReasonClosed
	}
	var netErr net.Error
	if errors.Is(err, context.DeadlineExceeded) || errors.As(err, &netErr) && netErr.Timeout() {
		return errx.MailConnectionReasonTimeout
	}
	return errx.MailConnectionReasonFailed
}

func commandRejected(err error) bool {
	var reply *imap.Error
	return errors.As(err, &reply) && reply.Type == imap.StatusResponseTypeBad &&
		(reply.Code == "" || reply.Code == imap.ResponseCodeParse || reply.Code == imap.ResponseCodeClientBug)
}

var retryAfterPattern = regexp.MustCompile(`(?i)retry after (\d{1,5}) ?s`)

// retryAfterMax bounds a wait read from free text, so one odd reply never holds a mailbox's sync for longer.
const retryAfterMax = time.Hour

// withRetryAfter keeps the wait a server names when it refuses a command, such as "Rate limit exceeded; retry after 40s".
func withRetryAfter(base *errx.MailError, text string) *errx.MailError {
	match := retryAfterPattern.FindStringSubmatch(text)
	if match == nil {
		return base
	}
	seconds, _ := strconv.Atoi(match[1])
	result := *base
	result.RetryAfter = min(time.Duration(seconds)*time.Second, retryAfterMax)
	return &result
}

// Keep the command name when a server gives the same BAD reply to unrelated requests.
func (c *Client) commandError(stage string, err error) *errx.MailError {
	mailErr := c.handleError(err)
	if commandRejected(err) && mailErr.Code == errx.MailErrorCodeImapUnknown {
		mailErr.Message = stage + ": " + mailErr.Message
		mailErr.Failure = &errx.SendFailure{Protocol: "imap", Stage: stage, Cause: "BAD"}
	}
	return mailErr
}

func (c *Client) handleError(err error) *errx.MailError {
	if errors.Is(err, errSyncViewMoved) {
		// Handled like a folder gone mid-walk: the next pass re-baselines it.
		return errx.ErrMailResourceNotFound
	}
	var imapErr *imap.Error
	if errors.As(err, &imapErr) {
		if throttle := c.loginThrottle(imapErr); throttle != nil {
			return throttle
		}
		switch imapErr.Code {
		case imap.ResponseCodeAuthenticationFailed, imap.ResponseCodeExpired:
			// RFC 5530 EXPIRED: the owner has to supply a new passphrase.
			return c.credentialsRefused()
		case imap.ResponseCodeAuthorizationFailed:
			return errx.ErrMailAuthorizationFailed
		case imap.ResponseCodeUnavailable, imap.ResponseCodeInUse, imap.ResponseCodeServerBug:
			// RFC 5530's "try again later" pair: the server is up and the
			// credentials are fine, it just refused this command for a few
			// minutes. Falling through to the unknown-IMAP error told every
			// mailbox on the provider to reconnect (resolve method RELOAD) over
			// a blip the next pass clears on its own. SERVERBUG is the server's own fault.
			return withRetryAfter(errx.ErrMailServerUnreachable, imapErr.Text)
		case imap.ResponseCodeLimit:
			// A server limit (connections, commands per window) is a throttle to back off from.
			return withRetryAfter(errx.ErrMailSendingTooFast, imapErr.Text)
		case imap.ResponseCodeNonExistent, imap.ResponseCodeTryCreate:
			// The folder or message asked for is gone, which the folder walk
			// recovers from by re-listing. Not a reason to reconnect a mailbox.
			// Some servers say it with TRYCREATE, RFC 3501's word for a missing target.
			return errx.ErrMailResourceNotFound
		case imap.ResponseCodeAlert:
			if mailErr := c.classifyAlert(imapErr); mailErr != nil {
				return mailErr
			}
			return errx.ErrMailUnknownImapError(imapErrDetail(imapErr))
		case "":
			if imapErr.Type == imap.StatusResponseTypeNo && bareCommandFailure(imapErr.Text) {
				return errx.ErrMailServerUnreachable
			}
			if imapErr.Type == imap.StatusResponseTypeNo && missingMailboxText(imapErr.Text) {
				return errx.ErrMailResourceNotFound
			}
			return errx.ErrMailUnknownImapError(imapErrDetail(imapErr))
		default:
			return errx.ErrMailUnknownImapError(imapErrDetail(imapErr))
		}
	}

	if err == nil {
		return nil
	}

	if unreadableReply(err) {
		c.logUnreadable(err)
	}

	// Anything that is not a tagged IMAP response is the transport: a server
	// that dropped the session (net.ErrClosed once go-imap parks the client in
	// Logout), an EOF, a timeout. These used to map to nil, which turned a dead
	// connection into a "clean pass with no folders" — no log, no error record,
	// no new mail, forever. Retry-level, so the loop reconnects at the next
	// pass instead of deactivating the mailbox.
	return errx.ErrMailServerUnreachable
}

// unreadableReply is a server answer go-imap could not decode, which also
// closes the session. It is a dialect we do not read yet, not a dead network:
// an io failure keeps its own error and never reaches the grammar check.
func unreadableReply(err error) bool {
	var imapErr *imap.Error
	if err == nil || errors.As(err, &imapErr) {
		return false
	}
	msg := err.Error()
	return strings.Contains(msg, "imapwire: ") ||
		strings.Contains(msg, "in search-") ||
		strings.Contains(msg, "panic reading response")
}

// logUnreadable names the reply once per distinct message: it reads as
// SERVER_UNREACHABLE everywhere else, and this line is the only clue.
func (c *Client) logUnreadable(err error) {
	msg := err.Error()
	if prev := c.lastUnreadable.Swap(&msg); prev != nil && *prev == msg {
		return
	}
	log.Warn().Str("host", c.host()).Str("reply", msg).Msg("imap: server sent a reply that could not be read; the session was dropped")
}

func (c *Client) credentialsRefused() *errx.MailError {
	if c.AuthType == models.AuthOAuth2 {
		return errx.ErrMailAuthenticationFailed
	}
	return errx.ErrMailInvalidCredentials
}

// Gmail's [ALERT] texts for a throttle, and for a refused password or a sign-in the owner must complete.
var (
	// Zoho's, for an account signing in to another region's data centre (imap.zoho.com vs .eu, .in, .com.au).
	alertWrongServer = "the server details you are using seems incorrect"
	alertThrottles   = []string{
		"too many simultaneous connections",
		"exceeded command or bandwidth limits",
	}
	alertLoginRequired = []string{
		"invalid credentials",
		"application-specific password required",
		"log in via your web browser",
		"web login required",
	}
)

// classifyAlert returns nil for an [ALERT] text it does not recognise.
func (c *Client) classifyAlert(alert *imap.Error) *errx.MailError {
	lower := strings.ToLower(alert.Text)
	if strings.Contains(lower, alertWrongServer) {
		return errx.ErrMailWrongServer(imapErrDetail(alert))
	}
	for _, phrase := range alertThrottles {
		if strings.Contains(lower, phrase) {
			return errx.ErrMailSendingTooFast
		}
	}
	for _, phrase := range alertLoginRequired {
		if strings.Contains(lower, phrase) {
			return c.credentialsRefused()
		}
	}
	return nil
}

// loginError classifies a sign-in refusal; no folder is involved yet, so a missing-mailbox text there is not a missing folder.
func (c *Client) loginError(err error) *errx.MailError {
	mailErr := c.handleError(err)
	var imapErr *imap.Error
	if mailErr.Code != errx.MailErrorCodeNotFound && mailErr.Code != errx.MailErrorCodeImapUnknown ||
		!errors.As(err, &imapErr) || imapErr.Code != "" || imapErr.Type != imap.StatusResponseTypeNo {
		return mailErr
	}
	// RFC 3501 6.2.3: NO to LOGIN is a rejected user name or password, so retrying it only earns a fail2ban.
	if loginRefusedText(imapErr.Text) {
		if c.AuthType == models.AuthOAuth2 {
			return errx.ErrMailAuthenticationFailed
		}
		return errx.ErrMailCredentialsRefused(imapErrDetail(imapErr))
	}
	if mailErr.Code == errx.MailErrorCodeNotFound {
		return errx.ErrMailUnknownImapError(imapErrDetail(imapErr))
	}
	return mailErr
}

// Codeless sign-in refusals naming the account or its password (Courier, hMailServer, Zimbra, MDaemon, cPanel).
var loginRefusedPhrases = []string{
	"authentication failed", "authentication failure", "login failed", "logon failure", "login incorrect",
	"invalid credentials", "invalid login", "invalid user", "invalid password", "incorrect password",
	"incorrect username", "wrong password", "bad password", "password incorrect", "wrong authorization code", "unknown user",
	"user unknown", "no such user", "user not found", "user does not exist", "account not found",
	"account does not exist", "mailbox doesn't exist", "mailbox does not exist",
}

// A refusal worded as temporary is the server saying "not now", which the loop rides out.
var loginTemporaryPhrases = []string{"temporar", "try again", "later", "too many", "unavailable", "busy", "maintenance", "timed out", "timeout"}

func loginRefusedText(text string) bool {
	lower := strings.ToLower(strings.Join(strings.Fields(text), " "))
	for _, p := range loginTemporaryPhrases {
		if strings.Contains(lower, p) {
			return false
		}
	}
	for _, p := range loginRefusedPhrases {
		if strings.Contains(lower, p) {
			return true
		}
	}
	return false
}

// missingMailboxText is a codeless NO naming a missing folder, the way older Dovecot says [NONEXISTENT].
func missingMailboxText(text string) bool {
	lower := strings.ToLower(strings.TrimSpace(text))
	return strings.HasPrefix(lower, "mailbox doesn't exist") || strings.HasPrefix(lower, "mailbox does not exist")
}

// bareCommandFailure is a reasonless "LIST failed" / "UID FETCH failed" (OVH, Zoho); LOGIN stays out.
func bareCommandFailure(text string) bool {
	cmd, ok := strings.CutSuffix(strings.TrimSuffix(strings.TrimSpace(text), "."), " failed")
	if !ok {
		return false
	}
	_, ok = bareFailureCommands[strings.TrimPrefix(cmd, "UID ")]
	return ok
}

var bareFailureCommands = map[string]struct{}{
	"LIST": {}, "LSUB": {}, "STATUS": {}, "SELECT": {}, "EXAMINE": {},
	"FETCH": {}, "SEARCH": {},
}

// imapErrDetail is the part of the mailbox's error row that says what the
// server actually refused. The response code is optional in IMAP, and a
// codeless NO/BAD (IONOS, Gmail's "NO System Error") rendered as "Something
// went wrong: " with nothing after the colon, which is unactionable for the
// customer and undiagnosable from a bug report. Never returns "".
func imapErrDetail(err *imap.Error) string {
	if err.Code != "" {
		// Keep the text: an [ALERT] must be shown to a person (RFC 3501).
		if text := strings.TrimSpace(err.Text); text != "" {
			return fmt.Sprintf("[%s] %s", err.Code, text)
		}
		return string(err.Code)
	}
	// Keep the status: a BAD means we sent something the server does not
	// understand, a NO means it understood and declined.
	if detail := strings.TrimSpace(fmt.Sprintf("%s %s", err.Type, err.Text)); detail != "" {
		return detail
	}
	return "the mail server refused the command without saying why"
}
