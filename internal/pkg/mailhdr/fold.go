package mailhdr

import "strings"

// foldAt is RFC 5322's recommended line length (2.1.1).
const foldAt = 78

// addressHeaders are the fields whose quoted names and angle addresses stay on one line.
var addressHeaders = map[string]bool{"from": true, "to": true, "cc": true, "bcc": true, "reply-to": true, "sender": true}

// Fold renders "Name: value" with a CRLF in front of whitespace already there, so unfolding returns the value unchanged.
func Fold(name, value string) string {
	if len(name)+2+len(value) <= foldAt {
		return name + ": " + value
	}
	var out strings.Builder
	out.WriteString(name)
	out.WriteString(":")
	n := out.Len()
	for i, tok := range foldTokens(" "+value, addressHeaders[strings.ToLower(name)]) {
		if i > 0 && tok.word != "" && n+len(tok.gap)+len(tok.word) > foldAt {
			out.WriteString("\r\n")
			n = 0
		}
		out.WriteString(tok.gap)
		out.WriteString(tok.word)
		n += len(tok.gap) + len(tok.word)
	}
	return out.String()
}

type foldToken struct{ gap, word string }

// foldTokens splits a value into words, each with the run of spaces and tabs before it.
func foldTokens(value string, addresses bool) []foldToken {
	var toks []foldToken
	for i := 0; i < len(value); {
		j := i
		for j < len(value) && (value[j] == ' ' || value[j] == '\t') {
			j++
		}
		k := j
		quoted, angled := false, false
		for ; k < len(value); k++ {
			c := value[k]
			if (c == ' ' || c == '\t') && !quoted && !angled {
				break
			}
			if !addresses {
				continue
			}
			switch {
			case quoted && c == '\\':
				k++
			case c == '"':
				quoted = !quoted
			case !quoted && c == '<':
				angled = true
			case !quoted && c == '>':
				angled = false
			}
		}
		k = min(k, len(value))
		toks = append(toks, foldToken{gap: value[i:j], word: value[j:k]})
		i = k
	}
	return toks
}
