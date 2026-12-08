package dsn

import (
	"bytes"
	"io"
	"mime"
	"strings"

	"github.com/emersion/go-message"
)

const MaxMIMEBytes = 1 << 20

// IsDeliveryReport identifies a MIME delivery-status report by its content type.
func IsDeliveryReport(contentType string) bool {
	kind, params, err := mime.ParseMediaType(contentType)
	return err == nil && kind == "multipart/report" &&
		(strings.EqualFold(params["report-type"], "delivery-status") ||
			strings.EqualFold(params["report-type"], "global-delivery-status"))
}

// ParseMIME reads machine-readable status and returned headers from a raw DSN.
func ParseMIME(raw []byte) Report {
	if len(raw) > MaxMIMEBytes {
		return Report{}
	}
	ent, err := message.Read(bytes.NewReader(raw))
	if err != nil || !IsDeliveryReport(ent.Header.Get("Content-Type")) {
		return Report{}
	}
	parts := ent.MultipartReader()
	if parts == nil {
		return Report{}
	}
	var report Report
	var originalID string
	for range 32 {
		part, err := parts.NextPart()
		if err == io.EOF {
			report.OriginalMessageID = originalID
			return report
		}
		if err != nil && !(message.IsUnknownCharset(err) || message.IsUnknownEncoding(err)) {
			return Report{}
		}
		if part == nil {
			return Report{}
		}
		kind, _, _ := part.Header.ContentType()
		switch kind {
		case "message/delivery-status", "message/global-delivery-status":
			if report.Permanent {
				continue
			}
			body, err := io.ReadAll(io.LimitReader(part.Body, MaxMIMEBytes+1))
			if err != nil || len(body) > MaxMIMEBytes {
				return Report{}
			}
			for _, group := range reBlankLine.Split(string(body), -1) {
				result := Parse(group)
				// Within one recipient group an explicit 4.x.x Status stays transient, whatever its diagnostic says.
				if m := reStatus.FindStringSubmatch(group); m != nil && m[1] == "4" {
					continue
				}
				if result.Permanent {
					report = result
					break
				}
			}
		case "message/rfc822", "message/global", "text/rfc822-headers", "message/rfc822-headers", "message/global-headers":
			if originalID == "" {
				original, err := message.Read(part.Body)
				if err == nil || (original != nil && (message.IsUnknownCharset(err) || message.IsUnknownEncoding(err))) {
					originalID = strings.Trim(strings.TrimSpace(original.Header.Get("Message-ID")), "<>")
				}
			}
		}
	}
	return Report{}
}
