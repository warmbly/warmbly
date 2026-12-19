package msgraph

import (
	"cmp"
	"context"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"

	"github.com/warmbly/warmbly/internal/models"
)

// filesPages bounds how many pages of attachments one message is read for.
const filesPages = 5

type graphAttachment struct {
	Type        string `json:"@odata.type"`
	ID          string `json:"id"`
	Name        string `json:"name"`
	ContentType string `json:"contentType"`
	Size        int64  `json:"size"`
	IsInline    bool   `json:"isInline"`
}

// ListFiles lists the files of a message as the IMAP reader does: attached
// emails, links to cloud files and images the HTML shows are not files. Graph's
// size counts the attachment's own fields too, so it is an estimate.
func (c *Client) ListFiles(ctx context.Context, messageID string) ([]models.ReceivedFile, error) {
	var files []models.ReceivedFile
	next := c.messageURL(messageID) + "/attachments?$select=id,name,contentType,size,isInline"
	for range filesPages {
		var page struct {
			Value    []graphAttachment `json:"value"`
			NextLink string            `json:"@odata.nextLink"`
		}
		if err := c.doJSON(ctx, http.MethodGet, next, nil, &page); err != nil {
			return nil, err
		}
		for _, a := range page.Value {
			kind := strings.ToLower(a.Type)
			mediaType := strings.ToLower(strings.TrimSpace(a.ContentType))
			if strings.HasSuffix(kind, "itemattachment") || strings.HasSuffix(kind, "referenceattachment") || (a.IsInline && strings.HasPrefix(mediaType, "image/")) {
				continue
			}
			if len(files) >= models.MaxReceivedFiles {
				return files, nil
			}
			name := strings.ToValidUTF8(a.Name[:min(len(a.Name), 255)], "")
			// Graph's ids are long and opaque; the position names the file instead.
			files = append(files, models.ReceivedFile{ID: strconv.Itoa(len(files) + 1), ProviderID: a.ID, Filename: name, MimeType: cmp.Or(mediaType, "application/octet-stream"), Size: a.Size})
		}
		if next = page.NextLink; next == "" {
			break
		}
	}
	return files, nil
}

// ReadFile returns the content of one file of a message, reading no further than limit bytes past it.
func (c *Client) ReadFile(ctx context.Context, messageID, fileID string, limit int64) ([]byte, error) {
	resp, err := c.do(ctx, http.MethodGet, c.messageURL(messageID)+"/attachments/"+url.PathEscape(fileID)+"/$value", "", nil)
	if err != nil {
		return nil, transportError(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, HandleError(resp)
	}
	content, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return nil, transportError(err)
	}
	return content, nil
}
