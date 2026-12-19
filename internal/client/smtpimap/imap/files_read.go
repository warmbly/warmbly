package imap

import (
	"bytes"
	"cmp"
	"encoding/base64"
	"io"
	"mime"
	"mime/quotedprintable"
	"strings"

	"github.com/emersion/go-imap/v2"
	"github.com/emersion/go-imap/v2/imapclient"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
)

// maxFileParts bounds how many files one message lists.
const maxFileParts = 20

// fetchFiles lists the files of a message and reads those that fit in budget
// bytes together. Text read as the body, report parts and images the HTML shows
// by Content-ID are not files. One that cannot be read is listed without its
// content: it never costs the message.
func fetchFiles(c *imapclient.Client, uid imap.UID, bs imap.BodyStructure, budget int64) []models.ReceivedFile {
	var files []models.ReceivedFile
	if bs == nil {
		return nil
	}
	bs.Walk(func(path []int, part imap.BodyStructure) bool {
		single, ok := part.(*imap.BodyStructureSinglePart)
		if !ok || len(files) >= maxFileParts {
			return len(files) < maxFileParts
		}
		mediaType, name, disp := single.MediaType(), partFilename(single), single.Disposition()
		attached := disp != nil && strings.EqualFold(disp.Value, "attachment")
		shown := name == "" || mediaType == "text/plain" || mediaType == "text/html" ||
			(single.ID != "" && strings.HasPrefix(mediaType, "image/"))
		if reportPartTypes[mediaType] || (shown && !attached) {
			return true
		}
		file := models.ReceivedFile{ID: partKey(path), Filename: name, MimeType: mediaType, Size: int64(single.Size)}
		least := file.Size
		switch strings.ToLower(single.Encoding) {
		case "base64":
			// 57 bytes travel as a 76-character line and its CRLF.
			file.Size = file.Size * 57 / 78
			least = file.Size
		case "quoted-printable":
			// At worst, 25 bytes do.
			least = file.Size * 25 / 78
		}
		if budget > 0 && file.Size > 0 && least <= budget {
			// No encoding reaches four times the content, so a part cut here decodes past the budget.
			raw, err := fetchSections(c, uid, []*imap.FetchItemBodySection{{
				Peek:    true,
				Part:    append([]int(nil), path...),
				Partial: &imap.SectionPartial{Offset: 0, Size: 4 * budget},
			}})
			if err != nil {
				log.Warn().Err(err).Uint32("uid", uint32(uid)).Msg("imap: attached file could not be read; listing it without its content")
				budget = 0
			} else if content, derr := decodeFile(raw[file.ID], single.Encoding); derr != nil {
				log.Warn().Err(derr).Uint32("uid", uint32(uid)).Msg("imap: attached file could not be decoded; listing it without its content")
			} else if size := int64(len(content)); size > 0 && size <= budget {
				file.Content, file.Size = content, size
				budget -= size
			}
		}
		files = append(files, file)
		return true
	})
	return files
}

// decodeFile reverses a file's transfer encoding. Unlike a body, a file that
// only decodes in part is no use, so any error counts.
func decodeFile(raw []byte, encoding string) ([]byte, error) {
	switch strings.ToLower(strings.TrimSpace(encoding)) {
	case "quoted-printable":
		return io.ReadAll(quotedprintable.NewReader(bytes.NewReader(raw)))
	case "base64":
		// Some senders leave the padding out.
		return base64.RawStdEncoding.DecodeString(strings.TrimRight(string(stripWhitespace(raw)), "="))
	default:
		return raw, nil
	}
}

// partFilename is the sender's name for a part, bounded. Re-parsing the
// parameters joins RFC 2231 names, which servers hand back as they came.
func partFilename(part *imap.BodyStructureSinglePart) string {
	var params map[string]string
	if disp := part.Disposition(); disp != nil {
		params = disp.Params
	}
	_, decoded, _ := mime.ParseMediaType(mime.FormatMediaType("attachment", params))
	name := mailhdr.DecodeWords(cmp.Or(decoded["filename"], part.Params["name"]))
	return strings.ToValidUTF8(name[:min(len(name), 255)], "")
}
