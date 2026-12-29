package tmplvars

import (
	"errors"
	"fmt"
	"html"
	"maps"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"unicode"

	"github.com/google/cel-go/cel"
	"github.com/google/cel-go/common/types"
	"github.com/google/cel-go/common/types/ref"
	"github.com/warmbly/warmbly/internal/pkg/tmplfuncs"
)

const maxExpressionValue = 32768

func unary(name string, fn func(string) string) cel.EnvOption {
	return cel.Function(name, cel.Overload("warmbly_"+name, []*cel.Type{cel.StringType}, cel.StringType, cel.UnaryBinding(func(a ref.Val) ref.Val {
		v := a.Value().(string)
		if len(v) > maxExpressionValue {
			return types.NewErr("argument too long")
		}
		return types.String(fn(v))
	})))
}

var expressionEnv = sync.OnceValues(func() (*cel.Env, error) {
	return cel.NewEnv(
		cel.ParserExpressionSizeLimit(2048), cel.ParserRecursionLimit(40), cel.ClearMacros(), cel.Macros(cel.HasMacro), cel.OptionalTypes(),
		cel.Variable("contact", cel.MapType(cel.StringType, cel.DynType)),
		cel.Variable("sender", cel.MapType(cel.StringType, cel.StringType)),
		cel.Variable("campaign", cel.MapType(cel.StringType, cel.StringType)),
		cel.Variable("step", cel.MapType(cel.StringType, cel.StringType)),
		unary("first", tmplfuncs.FirstWord), unary("lower", strings.ToLower), unary("upper", strings.ToUpper),
		unary("trim", strings.TrimSpace), unary("urlencode", url.QueryEscape),
		cel.Function("coalesce", cel.Overload("warmbly_coalesce", []*cel.Type{cel.StringType, cel.StringType}, cel.StringType, cel.BinaryBinding(func(a, b ref.Val) ref.Val {
			if strings.TrimSpace(a.Value().(string)) == "" {
				return b
			}
			return a
		}))),
		cel.Function("truncate", cel.Overload("warmbly_truncate", []*cel.Type{cel.StringType, cel.IntType}, cel.StringType, cel.BinaryBinding(func(a, b ref.Val) ref.Val {
			text := a.Value().(string)
			if len(text) > maxExpressionValue {
				return types.NewErr("argument too long")
			}
			runes := []rune(text)
			return types.String(runes[:min(max(b.Value().(int64), 0), int64(len(runes)))])
		}))),
		cel.Function("replace", cel.Overload("warmbly_replace", []*cel.Type{cel.StringType, cel.StringType, cel.StringType}, cel.StringType, cel.FunctionBinding(func(args ...ref.Val) ref.Val {
			s, old, next := args[0].Value().(string), args[1].Value().(string), args[2].Value().(string)
			if len(s) > maxExpressionValue || len(next) > maxExpressionValue || len(s)+strings.Count(s, old)*(len(next)-len(old)) > maxExpressionValue {
				return types.NewErr("replacement too long")
			}
			return types.String(strings.ReplaceAll(s, old, next))
		}))),
		cel.Function("split", cel.Overload("warmbly_split", []*cel.Type{cel.StringType, cel.StringType}, cel.ListType(cel.StringType), cel.BinaryBinding(func(a, b ref.Val) ref.Val {
			s, sep := a.Value().(string), b.Value().(string)
			if len(s) > maxExpressionValue || strings.Count(s, sep) > 255 {
				return types.NewErr("too many parts")
			}
			return types.NewStringList(types.DefaultTypeAdapter, strings.Split(s, sep))
		}))),
	)
})

func compileExpression(src string) (cel.Program, error) {
	env, err := expressionEnv()
	if err != nil {
		return nil, err
	}
	ast, issues := env.Compile(src)
	// Rich-text editors escape comparison and logical operators inside HTML.
	if issues.Err() != nil && strings.Contains(src, "&") {
		if decoded := html.UnescapeString(src); decoded != src {
			ast, issues = env.Compile(decoded)
		}
	}
	if issues.Err() != nil {
		return nil, fmt.Errorf("CEL: %w", issues.Err())
	}
	return env.Program(ast, cel.CostLimit(10000))
}

func fieldAlias(key string) string {
	var out strings.Builder
	capitalize := false
	for _, r := range key {
		if !unicode.IsLetter(r) && !unicode.IsDigit(r) {
			capitalize = true
			continue
		}
		if out.Len() == 0 {
			r = unicode.ToLower(r)
		} else if capitalize {
			r = unicode.ToUpper(r)
		}
		out.WriteRune(r)
		capitalize = false
	}
	return out.String()
}

// Exact keys win. Omit an ambiguous alias rather than taking the first map entry.
func customAliases(fields map[string]string) map[string]string {
	out := make(map[string]string, len(fields))
	seen := map[string]bool{}
	for key, value := range fields {
		alias := fieldAlias(key)
		if _, ok := fields[alias]; ok || alias == "" {
			continue
		}
		if seen[alias] {
			delete(out, alias)
			continue
		}
		seen[alias] = true
		out[alias] = value
	}
	for key, value := range fields {
		out[key] = value
	}
	for key, value := range out {
		if after, ok := strings.CutPrefix(key, "company"); ok && len(after) > 0 && after[0] >= 'A' && after[0] <= 'Z' {
			path := "company." + strings.ToLower(after[:1]) + after[1:]
			if _, exists := out[path]; !exists {
				out[path] = value
			}
		}
	}
	return out
}

func nested(fields map[string]string) map[string]any {
	root := map[string]any{}
	keys := make([]string, 0, len(fields))
	for key := range fields {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	for _, key := range keys {
		value := fields[key]
		root[key] = value
		if !strings.Contains(key, ".") || strings.Count(key, ".") > 12 {
			continue
		}
		parts := strings.Split(key, ".")
		cur := root
		for _, key := range parts[:len(parts)-1] {
			child, ok := cur[key].(map[string]any)
			if !ok {
				if _, exists := cur[key]; exists {
					cur = nil
					break
				}
				child = map[string]any{}
				cur[key] = child
			}
			cur = child
		}
		if cur != nil {
			cur[parts[len(parts)-1]] = value
		}
	}
	return root
}

// The keys with a NUL cannot collide with stored custom-field names.
func (p *Copy) Bind(data map[string]any, fields map[string]string, contactID, campaignID, stepID string, draw func(int) int) error {
	if p == nil {
		return nil
	}
	for i, n := range p.draws {
		data["\x00spin"+strconv.Itoa(i)] = draw(n)
	}
	data["\x00contact.id"] = contactID
	data["\x00campaign.id"] = campaignID
	data["\x00step.id"] = stepID
	custom := customAliases(fields)
	data["\x00custom"] = custom
	if len(p.expressions) == 0 {
		return nil
	}
	sender, _ := data["Sender"].(Sender)
	profile := nested(custom)
	companyFields, _ := profile["company"].(map[string]any)
	company := maps.Clone(companyFields)
	if company == nil {
		company = map[string]any{}
	}
	company["name"] = data["Company"]
	vars := map[string]any{
		"contact": map[string]any{
			"id": contactID, "firstName": data["FirstName"], "lastName": data["LastName"],
			"fullName": strings.TrimSpace(fmt.Sprint(data["FirstName"], " ", data["LastName"])),
			"email":    data["Email"], "phone": data["Phone"], "company": company, "custom": profile,
			"timezone": custom["timezone"], "aiOpener": custom["aiOpener"],
		},
		"sender":   map[string]string{"firstName": sender.FirstName, "lastName": sender.LastName, "name": sender.Name, "email": sender.Email, "timezone": sender.Timezone},
		"campaign": map[string]string{"id": campaignID},
		"step":     map[string]string{"id": stepID},
	}
	for i, program := range p.expressions {
		v, _, err := program.Eval(vars)
		if err != nil {
			return fmt.Errorf("CEL expression %d could not be evaluated for this contact", i+1)
		}
		switch x := v.Value().(type) {
		case string:
			if len(x) > maxExpressionValue {
				return tmplfuncs.ErrOutputLimit
			}
		case bool, int64, uint64, float64:
		default:
			return errors.New("CEL must return text, a number or a boolean")
		}
		data["\x00expr"+strconv.Itoa(i)] = v.Value()
	}
	return nil
}
