package goog

import (
	"cmp"
	"context"
	"encoding/base64"
	"strings"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
	"google.golang.org/api/gmail/v1"
)

// receivedFiles lists the files of a message as the IMAP reader does: text read
// as the body, report parts, attached emails and images the HTML shows by
// Content-ID are not files.
func receivedFiles(root *gmail.MessagePart) []models.ReceivedFile {
	var files []models.ReceivedFile
	var walk func(p *gmail.MessagePart)
	walk = func(p *gmail.MessagePart) {
		if p == nil || len(files) >= models.MaxReceivedFiles {
			return
		}
		mediaType := strings.ToLower(p.MimeType)
		if reportPartTypes[mediaType] {
			return
		}
		if len(p.Parts) > 0 {
			for _, child := range p.Parts {
				walk(child)
			}
			return
		}
		name := mailhdr.DecodeWords(p.Filename)
		name = strings.ToValidUTF8(name[:min(len(name), 255)], "")
		disposition := strings.ToLower(strings.TrimSpace(getSingleHeader(p.Headers, "Content-Disposition")))
		attached := strings.HasPrefix(disposition, "attachment")
		shown := name == "" || mediaType == "text/plain" || mediaType == "text/html" ||
			(getSingleHeader(p.Headers, "Content-ID") != "" && strings.HasPrefix(mediaType, "image/"))
		if p.Body == nil || (shown && !attached) {
			return
		}
		// A message that is only a file is its own part, with no part id.
		file := models.ReceivedFile{ID: cmp.Or(p.PartId, "0"), ProviderID: p.Body.AttachmentId, Filename: name, MimeType: mediaType, Size: p.Body.Size}
		if p.Body.AttachmentId == "" && p.Body.Data != "" {
			file.Content, _ = decodeFile(p.Body.Data)
		}
		files = append(files, file)
	}
	walk(root)
	return files
}

// ReadFile returns the content of one file of a message. Its id only holds for a while after the message was read.
func (c *Client) ReadFile(ctx context.Context, messageID, attachmentID string) ([]byte, error) {
	body, err := c.srv.Users.Messages.Attachments.Get("me", messageID, attachmentID).Context(ctx).Do()
	if err != nil {
		return nil, HandleError(err)
	}
	return decodeFile(body.Data)
}

// decodeFile reads Gmail's URL-safe base64, with or without padding, and gives nothing for data it cannot read whole.
func decodeFile(data string) ([]byte, error) {
	content, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(data, "="))
	if err != nil {
		return nil, err
	}
	return content, nil
}
