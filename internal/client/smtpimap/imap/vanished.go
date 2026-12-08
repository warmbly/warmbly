package imap

import "net"

// vanishedPrefix opens an untagged RFC 7162 VANISHED response.
const vanishedPrefix = "* VANISHED "

// vanishedFilter drops untagged VANISHED responses before go-imap reads them.
// iCloud sends one after an expunge although QRESYNC was never enabled, and
// go-imap has no parser for it, so it closes the session over a reply that
// only reports what the command already did. Every other byte passes through
// unchanged. Literals are tracked so a body line that looks like one is never
// taken for a response.
type vanishedFilter struct {
	net.Conn

	out     []byte
	err     error
	scratch []byte

	// head holds the start of a response while it could still be VANISHED.
	head      []byte
	lineStart bool
	dropping  bool
	literal   int64

	// The literal marker `{n}` or `{n+}` before CRLF: 1 after '{', 2 in
	// the digits, 3 after '}', 4 after its CR.
	mark     int
	markSize int64

	// A status or continuation line ends in free text, where `{n}` is not a
	// literal: tok holds its first two tokens, spaces counts the gaps seen.
	tok      [2][]byte
	spaces   int
	textLine bool
}

// statusWords open the free-text responses (RFC 9051 resp-cond-state and friends).
var statusWords = map[string]bool{"OK": true, "NO": true, "BAD": true, "BYE": true, "PREAUTH": true}

func newVanishedFilter(conn net.Conn) *vanishedFilter {
	return &vanishedFilter{Conn: conn, lineStart: true}
}

func (f *vanishedFilter) Read(p []byte) (int, error) {
	for len(f.out) == 0 && f.err == nil {
		if cap(f.scratch) < len(p) {
			f.scratch = make([]byte, len(p))
		}
		n, err := f.Conn.Read(f.scratch[:len(p)])
		for _, b := range f.scratch[:n] {
			f.feed(b)
		}
		if err != nil {
			// A response cut short is handed over as it came.
			f.release()
			f.err = err
		} else if n == 0 {
			return 0, nil
		}
	}
	n := copy(p, f.out)
	f.out = f.out[n:]
	if len(f.out) == 0 && f.err != nil {
		err := f.err
		f.err = nil
		return n, err
	}
	return n, nil
}

func (f *vanishedFilter) feed(b byte) {
	switch {
	case f.literal > 0:
		f.literal--
		f.out = append(f.out, b)
	case f.dropping:
		if b == '\n' {
			f.dropping, f.lineStart = false, true
		}
	case f.lineStart:
		f.head = append(f.head, b)
		i := len(f.head) - 1
		if upper(b) == vanishedPrefix[i] {
			if len(f.head) == len(vanishedPrefix) {
				f.head, f.lineStart, f.dropping = f.head[:0], false, true
			}
			return
		}
		f.release()
	default:
		f.scan(b)
	}
}

// release passes on a held response start that is not VANISHED.
func (f *vanishedFilter) release() {
	if len(f.head) == 0 {
		return
	}
	f.lineStart = false
	for _, h := range f.head {
		f.scan(h)
	}
	f.head = f.head[:0]
}

// scan passes one byte of a response through, noting where a literal starts
// and where the response ends.
func (f *vanishedFilter) scan(b byte) {
	f.out = append(f.out, b)
	if f.spaces < 2 && b != '\r' && b != '\n' {
		f.token(b)
	}
	switch {
	case b == '\n':
		if f.mark == 4 {
			f.literal = f.markSize
		} else {
			f.lineStart = true
			f.tok[0], f.tok[1], f.spaces, f.textLine = f.tok[0][:0], f.tok[1][:0], 0, false
		}
		f.mark = 0
	case b == '{' && !f.textLine:
		f.mark, f.markSize = 1, 0
	case b >= '0' && b <= '9' && (f.mark == 1 || f.mark == 2):
		f.mark = 2
		if f.markSize < 1<<40 {
			f.markSize = f.markSize*10 + int64(b-'0')
		}
	case b == '+' && f.mark == 2:
	case b == '}' && f.mark == 2:
		f.mark = 3
	case b == '\r' && f.mark == 3:
		f.mark = 4
	default:
		f.mark = 0
	}
}

// token reads a line's first two tokens to tell a free-text response from a data one.
func (f *vanishedFilter) token(b byte) {
	if b != ' ' {
		if len(f.tok[f.spaces]) <= len("PREAUTH") {
			f.tok[f.spaces] = append(f.tok[f.spaces], upper(b))
		}
		return
	}
	f.spaces++
	switch f.spaces {
	case 1:
		f.textLine = string(f.tok[0]) == "+"
	case 2:
		f.textLine = f.textLine || statusWords[string(f.tok[1])]
	}
}

func upper(b byte) byte {
	if b >= 'a' && b <= 'z' {
		return b - 'a' + 'A'
	}
	return b
}
