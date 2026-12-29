package tmplvars

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"

	"github.com/google/cel-go/cel"
	"github.com/warmbly/warmbly/internal/pkg/tmplfuncs"
)

// Compile author-supplied syntax before merging data. Only the original source can introduce actions.
type Copy struct {
	Source      string
	draws       []int
	expressions []cel.Program
}

var (
	copyCache         tmplfuncs.TypedCache[*Copy]
	extendedCopy      = regexp.MustCompile(`\{\{\s*(?:spin:|snippet:|use:|/snippet|=|(?:first|lower|upper|trim|urlencode)\(|(?:if\s+|with\s+|else\s+if\s+)?(?:contact|campaign|step|sender)\.)`)
	snippetDefinition = regexp.MustCompile(`(?s)\{\{snippet:([a-zA-Z][a-zA-Z0-9_]{0,47})\}\}(.*?)\{\{/snippet\}\}`)
	snippetUse        = regexp.MustCompile(`\{\{use:([a-zA-Z][a-zA-Z0-9_]{0,47})\}\}`)
	fieldAction       = regexp.MustCompile(`^(?:(first|lower|upper|trim|urlencode)\()?((?:contact|sender|campaign|step)\.[a-zA-Z0-9_]+(?:\.[a-zA-Z0-9_]+)*)(\))?\s*(?:\|\s*([\s\S]*))?$`)
)

func CompileCopy(src string) (*Copy, error) {
	if !strings.Contains(src, "{{") || !extendedCopy.MatchString(src) {
		return nil, nil
	}
	if plan, ok := copyCache.Load(src); ok {
		return plan, nil
	}
	expanded, err := snippets(src)
	if err != nil {
		return nil, err
	}
	var plan Copy
	plan.Source, _, err = plan.parse(expanded, 0, "")
	if err != nil {
		return nil, err
	}
	if len(plan.Source) > tmplfuncs.MaxOutput {
		return nil, tmplfuncs.ErrOutputLimit
	}
	if plan.Source == src {
		return nil, nil
	}
	copyCache.Store(src, &plan)
	return &plan, nil
}

func snippets(src string) (string, error) {
	if !strings.Contains(src, "{{snippet:") && !strings.Contains(src, "{{use:") {
		return src, nil
	}
	defs := map[string]string{}
	var invalid bool
	body := snippetDefinition.ReplaceAllStringFunc(src, func(s string) string {
		m := snippetDefinition.FindStringSubmatch(s)
		_, duplicate := defs[m[1]]
		invalid = invalid || duplicate || len(defs) >= 16 || strings.Contains(m[2], "{{use:") || strings.Contains(m[2], "{{snippet:")
		defs[m[1]] = m[2]
		return ""
	})
	if invalid {
		return "", errors.New("use up to 16 unique snippets without nesting")
	}
	var b strings.Builder
	last := 0
	uses := snippetUse.FindAllStringSubmatchIndex(body, 65)
	if len(uses) > 64 {
		return "", errors.New("use up to 64 snippet references per part")
	}
	for _, m := range uses {
		key := body[m[2]:m[3]]
		value, ok := defs[key]
		if !ok {
			return "", fmt.Errorf("undefined snippet %q", key)
		}
		if b.Len()+m[0]-last+len(value) > tmplfuncs.MaxOutput {
			return "", tmplfuncs.ErrOutputLimit
		}
		b.WriteString(body[last:m[0]])
		b.WriteString(value)
		last = m[1]
	}
	b.WriteString(body[last:])
	return b.String(), nil
}

// In mixed copy, handle single-brace choices before merging field values.
func legacyChoice(src string) bool {
	if src[0] != '{' || strings.HasPrefix(src, "{{") {
		return false
	}
	for i := 1; i < len(src); i++ {
		switch src[i] {
		case '|':
			return true
		case '}':
			return false
		case '{':
			if !strings.HasPrefix(src[i:], "{{") {
				return false
			}
			end := actionEnd(src[i:])
			if end < 0 {
				return false
			}
			i += end + 1
		}
	}
	return false
}

// A separator inside a field fallback, CEL string or Go action belongs to the action.
func (p *Copy) parse(src string, depth int, closeWith string) (string, string, error) {
	var out strings.Builder
	for len(src) > 0 {
		switch {
		case depth > 0 && (src[0] == '|' || strings.HasPrefix(src, closeWith)):
			return out.String(), src, nil
		case depth > 0 && len(src) > 1 && src[0] == '\\' && strings.ContainsAny(src[1:2], "|{}"):
			out.WriteByte(src[1])
			src = src[2:]
		case strings.HasPrefix(src, "{{spin:") || legacyChoice(src):
			if depth >= 12 || len(p.draws) >= 128 {
				return "", "", errors.New("use up to 128 spintax groups nested at most 12 levels")
			}
			open, close := "{{spin:", "}}"
			if !strings.HasPrefix(src, open) {
				open, close = "{", "}"
			}
			src = src[len(open):]
			n := len(p.draws)
			p.draws = append(p.draws, 0)
			var options []string
			var totals []int
			for {
				if len(options) >= 32 {
					return "", "", errors.New("use up to 32 alternatives per spin")
				}
				weight := 1
				if open != "{" && strings.HasPrefix(src, "[") {
					if digits, rest, found := strings.Cut(src[1:], "]"); found && len(digits) <= 6 {
						if w, err := strconv.Atoi(digits); err == nil {
							if w < 1 || w > 10000 {
								return "", "", errors.New("spin weights must be between 1 and 10000")
							}
							weight, src = w, rest
						}
					}
				}
				branch, rest, err := p.parse(src, depth+1, close)
				if err != nil {
					return "", "", err
				}
				p.draws[n] += weight
				options = append(options, branch)
				totals = append(totals, p.draws[n])
				if strings.HasPrefix(rest, close) {
					src = rest[len(close):]
					break
				}
				if rest == "" {
					return "", "", errors.New("close the spin group with }}")
				}
				src = rest[1:]
			}
			if len(options) < 2 {
				return "", "", errors.New("spin needs at least two alternatives")
			}
			for i, opt := range options {
				if i > 0 {
					out.WriteString("{{else")
				} else {
					out.WriteString("{{")
				}
				if i < len(options)-1 {
					fmt.Fprintf(&out, ` if lt (index $ "\x00spin%d") %d`, n, totals[i])
				}
				out.WriteString("}}")
				out.WriteString(opt)
			}
			out.WriteString("{{end}}")
		case strings.HasPrefix(src, "{{"):
			end := actionEnd(src)
			if end < 0 {
				return "", "", errors.New("missing closing }}")
			}
			action, err := p.action(src[2:end])
			if err != nil {
				return "", "", err
			}
			out.WriteString("{{" + action + "}}")
			src = src[end+2:]
		default:
			out.WriteByte(src[0])
			src = src[1:]
		}
	}
	return out.String(), "", nil
}

func actionEnd(s string) int {
	var quote byte
	depth := 0
	for i := 2; i+1 < len(s); i++ {
		if quote != 0 {
			if s[i] == '\\' && quote != '`' {
				i++
			} else if s[i] == quote {
				quote = 0
			}
			continue
		}
		switch s[i] {
		case '"', '`', 39:
			if depth > 0 || i == 2 || strings.ContainsAny(s[i-1:i], " \t=(:,[") {
				quote = s[i]
			}
		case '{':
			depth++
		case '}':
			if depth == 0 && s[i+1] == '}' {
				return i
			}
			depth--
		}
	}
	return -1
}

func (p *Copy) action(body string) (string, error) {
	s := strings.TrimSpace(body)
	if strings.HasPrefix(s, "=") {
		if len(p.expressions) >= 32 {
			return "", errors.New("at most 32 CEL expressions per part")
		}
		program, err := compileExpression(strings.TrimSpace(s[1:]))
		if err != nil {
			return "", err
		}
		p.expressions = append(p.expressions, program)
		return fmt.Sprintf(`index $ "\x00expr%d"`, len(p.expressions)-1), nil
	}
	prefix := ""
	for _, keyword := range []string{"if ", "else if ", "with "} {
		if strings.HasPrefix(s, keyword) {
			s = strings.TrimSpace(s[len(keyword):])
			prefix = keyword
			break
		}
	}
	m := fieldAction.FindStringSubmatch(s)
	if m == nil || (m[1] == "") != (m[3] == "") {
		return body, nil
	}
	if strings.HasPrefix(m[2], "sender.") && m[1] == "" && !strings.Contains(s, "|") {
		return body, nil
	}
	operand, err := copyField(m[2])
	if err != nil {
		return "", err
	}
	if m[1] != "" {
		operand = "(" + m[1] + " " + operand + ")"
	}
	if strings.Contains(s, "|") {
		if pipeline := strings.Fields(m[4]); len(pipeline) > 0 && isFunc(pipeline[0]) {
			operand += " | " + m[4]
		} else {
			operand += " | default " + strconv.Quote(m[4])
		}
	}
	return prefix + operand, nil
}

func copyField(path string) (string, error) {
	switch path {
	case "contact.firstName", "contact.lastName", "contact.email", "contact.phone", "contact.company":
		return "$." + topNames[strings.TrimPrefix(path, "contact.")], nil
	case "contact.company.name":
		return "$.Company", nil
	case "contact.fullName":
		return `(trim (print $.FirstName " " $.LastName))`, nil
	case "contact.id", "step.id", "campaign.id":
		return `(index $ "\x00` + path + `")`, nil
	}
	if field, ok := strings.CutPrefix(path, "sender."); ok {
		if name, known := senderNames[field]; known {
			return "$.Sender." + name, nil
		}
		return "", fmt.Errorf("unknown sender field %q", field)
	}
	key := strings.TrimPrefix(path, "contact.custom.")
	if strings.HasPrefix(path, "contact.company.") || path == "contact.timezone" || path == "contact.aiOpener" {
		key = strings.TrimPrefix(path, "contact.")
	} else if key == path {
		return "", fmt.Errorf("unknown field %q, use contact.custom.KEY for a custom field", path)
	}
	return `(index $ "\x00custom" ` + strconv.Quote(key) + `)`, nil
}
