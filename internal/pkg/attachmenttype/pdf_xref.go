package attachmenttype

import (
	"math"
	"strconv"
)

func (p *pdfReader) xref(offset int) (pdfDict, map[int]pdfEntry, bool) {
	c := pdfCursor{p: p, data: p.data, at: offset}
	entries := make(map[int]pdfEntry)
	if c.word() != "xref" {
		trailer, ok := p.xrefStream(offset, entries)
		return trailer, entries, ok
	}
	for {
		w := c.word()
		if w == "trailer" {
			break
		}
		first, e1 := strconv.Atoi(w)
		count, e2 := strconv.Atoi(c.word())
		if e1 != nil || e2 != nil || first < 0 || count < 0 || count > maxPDFObjects || first > maxPDFObjects-count {
			return nil, nil, false
		}
		for i := range count {
			off, e1 := strconv.Atoi(c.word())
			gen, e2 := strconv.Atoi(c.word())
			state := c.word()
			if e1 != nil || e2 != nil || off < 0 || gen < 0 || gen > 65535 || (state != "n" && state != "f") {
				return nil, nil, false
			}
			// Quartz leaves zero-offset placeholders for unused object numbers.
			if state == "f" || (off == 0 && gen == 0) {
				off = 0
			} else if off == 0 || off >= len(p.data) {
				return nil, nil, false
			}
			if _, duplicate := entries[first+i]; duplicate {
				return nil, nil, false
			}
			entries[first+i] = pdfEntry{offset: off, gen: gen}
		}
	}
	value, ok := c.value(0)
	trailer, dict := value.(pdfDict)
	if !ok || !dict {
		return nil, nil, false
	}
	if supplement := trailer["XRefStm"]; supplement != nil {
		at, ok := pdfInt(supplement)
		if !ok || at <= 0 || at >= offset {
			return nil, nil, false
		}
		if p.supplements[at] {
			return trailer, entries, true
		}
		// A copied XRefStm must be read with its original table, after newer entries win.
		if prev, ok := pdfInt(trailer["Prev"]); ok && at < prev && prev < offset {
			p.supplements[at] = false
			return trailer, entries, true
		}
		// In a hybrid revision only the classic trailer's Prev links the tables.
		d, ok := p.xrefStream(at, entries)
		if !ok || d["Size"] != trailer["Size"] {
			return nil, nil, false
		}
		if root := d["Root"]; root != nil {
			r, ok := root.(pdfRef)
			if !ok || r != trailer["Root"] {
				return nil, nil, false
			}
		}
		p.supplements[at] = true
	}
	return trailer, entries, true
}

func (p *pdfReader) xrefStream(offset int, entries map[int]pdfEntry) (pdfDict, bool) {
	c := pdfCursor{p: p, data: p.data, at: offset}
	id, e1 := strconv.Atoi(c.word())
	gen, e2 := strconv.Atoi(c.word())
	if e1 != nil || e2 != nil || id < 1 || gen < 0 || gen > 65535 || c.word() != "obj" {
		return nil, false
	}
	v, ok := c.value(0)
	d, dict := v.(pdfDict)
	size, sized := pdfInt(d["Size"])
	if !ok || !dict || !sized || id >= size || size > maxPDFObjects || d["Type"] != pdfName("XRef") || d["Encrypt"] != nil || d["XRefStm"] != nil || c.word() != "stream" {
		return nil, false
	}
	raw, ok := c.stream(d["Length"])
	if !ok || c.word() != "endobj" {
		return nil, false
	}
	w, ok := d["W"].([]any)
	if !ok || len(w) != 3 {
		return nil, false
	}
	var widths [3]int
	for i, value := range w {
		width, ok := pdfInt(value)
		if !ok || width < 0 || width > 8 {
			return nil, false
		}
		widths[i] = width
	}
	rowSize := widths[0] + widths[1] + widths[2]
	if rowSize == 0 {
		return nil, false
	}
	index := []any{0, size}
	if ranges := d["Index"]; ranges != nil {
		index, ok = ranges.([]any)
		if !ok || len(index) == 0 || len(index)%2 != 0 {
			return nil, false
		}
	}
	data, ok := p.decodeStream(d, raw, rowSize)
	if !ok {
		return nil, false
	}
	end := 0
	for i := 0; i < len(index); i += 2 {
		first, startOK := pdfInt(index[i])
		count, countOK := pdfInt(index[i+1])
		if !startOK || !countOK || first < end || count < 1 || count > size || first > size-count || count > len(data)/rowSize {
			return nil, false
		}
		end = first + count
		for number := first; number < end; number++ {
			entry, ok := p.xrefEntry(data[:rowSize], widths, size)
			if !ok || (entries[number].inUse() && entries[number] != entry) {
				return nil, false
			}
			entries[number] = entry
			data = data[rowSize:]
		}
	}
	if self, exists := entries[id]; exists && (self.offset != offset || self.gen != gen) {
		return nil, false
	}
	return d, len(data) == 0
}

func (p *pdfReader) xrefEntry(row []byte, widths [3]int, size int) (pdfEntry, bool) {
	fields := [3]int{1, 0, 0}
	for i, width := range widths {
		if width == 0 {
			continue
		}
		var v uint64
		for _, b := range row[:width] {
			v = v<<8 | uint64(b)
		}
		if v > math.MaxInt {
			return pdfEntry{}, false
		}
		fields[i] = int(v)
		row = row[width:]
	}
	a, b := fields[1], fields[2]
	switch fields[0] {
	case 0:
		return pdfEntry{gen: b}, b <= 65535
	case 1:
		return pdfEntry{offset: a, gen: b}, a > 0 && a < len(p.data) && b <= 65535
	case 2:
		return pdfEntry{stream: a, index: b}, a > 0 && a < size && b < size
	default:
		return pdfEntry{}, false
	}
}
