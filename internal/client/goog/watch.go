package goog

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/pkg/mailauth"
	"google.golang.org/api/gmail/v1"
	"google.golang.org/api/googleapi"
)

const WatchTopicMismatch = "topicProjectMismatch"

// Watch asks Gmail to publish this mailbox's changes to a Pub/Sub topic and
// returns when the watch lapses. Calling it again renews the same watch.
func (c *Client) Watch(ctx context.Context, topic string) (time.Time, error) {
	// No label filter: the sync follows every label, so every change is worth a wake.
	resp, err := c.srv.Users.Watch("me", &gmail.WatchRequest{TopicName: topic}).Context(ctx).Do()
	if err != nil {
		return time.Time{}, pushError("gmail users.watch", err)
	}
	if resp.Expiration <= 0 {
		return time.Time{}, errors.New("goog: users.watch returned no expiration")
	}
	return time.UnixMilli(resp.Expiration), nil
}

func pushError(op string, err error) error {
	mailErr := HandleError(err)
	var gerr *googleapi.Error
	if errors.As(err, &gerr) {
		if gerr.Code == 400 && strings.Contains(strings.ToLower(gerr.Message), "topicname does not match") {
			mailErr.Failure.Cause = WatchTopicMismatch
		}
		return errx.ProviderCall(op, gerr.Message, mailErr)
	}
	// Token and transport errors can include credentials or URLs in their text.
	failure := errx.SendFailure{Provider: "google", Protocol: "http", Disposition: errx.SendRetry, Scope: "mailbox", ObservedAt: time.Now().UTC()}
	var dns *net.DNSError
	var cert *tls.CertificateVerificationError
	var network net.Error
	switch f := mailauth.ClassifyTokenError(err); {
	case f.Refused():
		failure.Status, failure.Cause = f.Status, "token_refresh"
		if code := errx.SafeProviderCode(f.ErrorCode); code != "" {
			failure.Cause += "_" + code
		}
		if f.Revoked() || f.NeedsAdminApproval() {
			failure.Disposition = errx.SendAuth
		}
	case errors.As(err, &dns):
		failure.Cause = "dns_failure"
	case errors.As(err, &cert):
		failure.Cause = "tls_verification"
	case errors.As(err, &network) && network.Timeout():
		failure.Cause = "timeout"
	default:
		failure.Cause = "transport_or_token_source"
	}
	return errx.ProviderCall(op, failure.Cause, errx.WithSendFailure(mailErr, failure))
}

// StopWatch ends the mailbox's watch.
func (c *Client) StopWatch(ctx context.Context) error {
	if err := c.srv.Users.Stop("me").Context(ctx).Do(); err != nil {
		return pushError("gmail users.stop", err)
	}
	return nil
}
