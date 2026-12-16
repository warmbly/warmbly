package attachmenttype

import (
	"bytes"
	"compress/zlib"
	"io"
	"strconv"
)

func (c *pdfCursor) stream(length any) ([]byte, bool) {
	n, ok := pdfInt(length)
	if !ok || n < 0 || c.at >= len(c.data) {
		return nil, false
	}
	switch c.data[c.at] {
	case '\r':
		c.at++
		if c.at < len(c.data) && c.data[c.at] == '\n' {
			c.at++
		}
	case '\n':
		c.at++
	default:
		return nil, false
	}
	if n > len(c.data)-c.at {
		return nil, false
	}
	body := c.data[c.at : c.at+n]
	c.at += n
	return body, c.word() == "endstream"
}

// Only structural streams need decoding. Page content, images and fonts stay opaque.
func (p *pdfReader) decodeStream(d pdfDict, raw []byte, rowSize int) ([]byte, bool) {
	p.work += len(raw)
	if p.work > maxExpanded || d["F"] != nil {
		return nil, false
	}
	filter, params := d["Filter"], d["DecodeParms"]
	if filter == nil {
		return raw, params == nil
	}
	if filters, ok := filter.([]any); ok {
		if len(filters) != 1 {
			return nil, false
		}
		filter = filters[0]
	}
	if filter != pdfName("FlateDecode") && filter != pdfName("Fl") {
		return nil, false
	}
	if parameters, ok := params.([]any); ok {
		if len(parameters) != 1 {
			return nil, false
		}
		params = parameters[0]
	}
	predictor := 1
	if params != nil {
		options, ok := params.(pdfDict)
		if !ok {
			return nil, false
		}
		if v := options["Predictor"]; v != nil {
			predictor, ok = pdfInt(v)
			if !ok {
				return nil, false
			}
		}
		if predictor != 1 {
			columns := options["Columns"]
			if columns == nil {
				columns = 1
			}
			if rowSize == 0 || predictor < 10 || predictor > 15 || columns != rowSize ||
				(options["Colors"] != nil && options["Colors"] != 1) ||
				(options["BitsPerComponent"] != nil && options["BitsPerComponent"] != 8) {
				return nil, false
			}
		}
	}
	limit := min(maxPart, maxExpanded-p.work)
	if rowSize != 0 {
		limit = min(limit, maxPDFObjects*(rowSize+1))
	}
	source := bytes.NewReader(raw)
	r, err := zlib.NewReader(source)
	if err != nil {
		return nil, false
	}
	data, err := io.ReadAll(io.LimitReader(r, int64(limit)+1))
	closeErr := r.Close()
	if err != nil || closeErr != nil || len(data) > limit || source.Len() != 0 {
		return nil, false
	}
	p.work += len(data)
	if predictor == 1 {
		return data, true
	}
	return pdfPredictor(data, rowSize)
}

// The predictor byte precedes each row in the freshly inflated xref buffer.
func pdfPredictor(data []byte, width int) ([]byte, bool) {
	if len(data)%(width+1) != 0 {
		return nil, false
	}
	out := data[:0]
	for len(data) > 0 {
		op := data[0]
		for i, v := range data[1 : width+1] {
			var left, up, corner byte
			if i > 0 {
				left = out[len(out)-1]
			}
			if len(out) >= width {
				up = out[len(out)-width]
				if i > 0 {
					corner = out[len(out)-width-1]
				}
			}
			switch op {
			case 0:
			case 1:
				v += left
			case 2:
				v += up
			case 3:
				v += byte((int(left) + int(up)) / 2)
			case 4:
				v += pdfPaeth(left, up, corner)
			default:
				return nil, false
			}
			out = append(out, v)
		}
		data = data[width+1:]
	}
	return out, true
}

func pdfPaeth(left, up, corner byte) byte {
	estimate := int(left) + int(up) - int(corner)
	distance := func(v byte) int {
		d := estimate - int(v)
		return max(d, -d)
	}
	a, b, c := distance(left), distance(up), distance(corner)
	if a <= b && a <= c {
		return left
	}
	if b <= c {
		return up
	}
	return corner
}

func (p *pdfReader) objectStream(ref pdfRef, d pdfDict, raw []byte) bool {
	n, countOK := pdfInt(d["N"])
	first, firstOK := pdfInt(d["First"])
	if ref.gen != 0 || !countOK || !firstOK || n < 1 || n >= p.size || n > maxPDFValues-p.tokens || first < 1 {
		return false
	}
	data, ok := p.decodeStream(d, raw, 0)
	if !ok || first >= len(data) || n > (first+1)/4 || n > len(data)-first {
		return false
	}
	header := pdfCursor{p: p, data: data[:first]}
	body := data[first:]
	ids := make([]int, n)
	offsets := make([]int, n+1)
	seen := make(map[int]bool)
	for i := range n {
		id, e1 := strconv.Atoi(header.word())
		offset, e2 := strconv.Atoi(header.word())
		if e1 != nil || e2 != nil || id < 1 || id >= p.size || id == ref.id || seen[id] ||
			offset < 0 || offset >= len(body) || (i == 0 && offset != 0) || (i > 0 && offset <= offsets[i-1]) {
			return false
		}
		seen[id] = true
		ids[i], offsets[i] = id, offset
	}
	header.skip()
	if header.at != first {
		return false
	}
	offsets[n] = len(body)
	for i, id := range ids {
		c := pdfCursor{p: p, data: body[offsets[i]:offsets[i+1]]}
		v, ok := c.value(0)
		c.skip()
		if !ok || c.at != len(c.data) || p.work > maxExpanded {
			return false
		}
		// A later revision may have replaced or freed a member of this stream.
		if entry := p.entries[id]; entry.stream == ref.id {
			if entry.index != i {
				return false
			}
			p.objects[id] = v
		}
	}
	return true
}
