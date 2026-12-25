package replyclassify

import (
	"context"
	"strings"
	"sync"
	"time"
)

// modelTimeout bounds the single Layer-3 completion.
const modelTimeout = 8 * time.Second

const modelSystemPrompt = "You classify a reply to a cold sales email. " +
	"Reply with exactly one lowercase word and nothing else: positive (interested, wants to talk, " +
	"or asks about price or for more information), negative (rejection / not interested), " +
	"or neutral (a deferral, or anything unclear). " +
	"Do not explain."

const verificationPrompt = "First decide if an anti-spam gateway is holding the sender’s email until the sender verifies their identity. " +
	"Only for such a notice, answer sender_verification. Otherwise classify the reply as positive, negative, or neutral. Output just one label."

// ModelClassifyFunc runs one platform LLM completion for Layer 3: given the
// system + user prompt it returns the model's raw text. The app mains adapt
// generation.Provider.Complete to this shape and wire it with SetModelClassifier,
// keeping this low-level package free of a direct provider dependency. nil means
// Layer 3 is disabled (the ambiguous middle resolves to "unknown" offline).
type ModelClassifyFunc func(ctx context.Context, system, user string) (string, error)

var (
	modelMu       sync.RWMutex
	modelClassify ModelClassifyFunc
	typedClassify TypedClassifyFunc
)

// TypedClassifyFunc is the preferred model layer: a classifier that returns a
// class with a calibrated confidence, or false when it has no answer. A
// verdict it already holds is free; mayAsk gates only a paid question. Wired
// from the app mains with SetTypedClassifier when a TypeSafe key is
// configured; the inbox tagger supplies it.
type TypedClassifyFunc func(ctx context.Context, in Input, mayAsk func() bool) (Result, bool)

// SetTypedClassifier wires (or clears, with nil) the typed model layer.
func SetTypedClassifier(fn TypedClassifyFunc) {
	modelMu.Lock()
	typedClassify = fn
	modelMu.Unlock()
}

// classifyTyped runs the typed layer when one is wired.
func classifyTyped(ctx context.Context, in Input, mayAsk func() bool) (Result, bool) {
	modelMu.RLock()
	fn := typedClassify
	modelMu.RUnlock()
	if fn == nil {
		return Result{}, false
	}
	cctx, cancel := context.WithTimeout(ctx, modelTimeout)
	defer cancel()
	r, ok := fn(cctx, in, mayAsk)
	if !ok || r.Class == "" {
		return Result{}, false
	}
	return r, true
}

// SetModelClassifier wires (or clears, with nil) the platform provider that
// backs Layer 3. Safe to call once at startup; guarded for concurrent reads.
func SetModelClassifier(fn ModelClassifyFunc) {
	modelMu.Lock()
	modelClassify = fn
	modelMu.Unlock()
}

// classifyModel runs Layer 3 when a provider is wired. Returns (zero, false)
// when unconfigured or on any error, so the caller falls back to "unknown" and
// NEVER hard-errors on a classification miss.
func classifyModel(ctx context.Context, in Input) (Result, bool) {
	modelMu.RLock()
	fn := modelClassify
	modelMu.RUnlock()
	if fn == nil {
		return Result{}, false
	}

	user := strings.TrimSpace("Subject: " + in.Subject + "\n\n" + modelBody(in))
	if user == "" {
		return Result{}, false
	}
	cctx, cancel := context.WithTimeout(ctx, modelTimeout)
	defer cancel()

	prompt := modelSystemPrompt
	if in.Verification.At {
		prompt = verificationPrompt
	}
	out, err := fn(cctx, prompt, user)
	if err != nil {
		return Result{}, false
	}
	if in.Verification.At && strings.EqualFold(strings.TrimSpace(out), ClassSenderVerification) {
		return Result{Class: ClassSenderVerification, Source: SourceModel, Confidence: 0.85, VerificationURL: in.Verification.URL, VerificationProvider: in.Verification.Provider}, true
	}
	switch normalizeModelLabel(out) {
	case ClassPositive:
		return Result{Class: ClassPositive, Confidence: 0.7, Source: SourceModel}, true
	case ClassNegative:
		return Result{Class: ClassNegative, Confidence: 0.7, Source: SourceModel}, true
	case ClassNeutral:
		return Result{Class: ClassNeutral, Confidence: 0.6, Source: SourceModel}, true
	default:
		return Result{}, false
	}
}

// modelBodyRunes caps the reply text one completion reads.
const modelBodyRunes = 4000

// modelBody is the reply without its quoted history, capped. A reply written
// below the quote strips to nothing, so it is read whole instead.
func modelBody(in Input) string {
	var stripped string
	if in.Verification.At {
		stripped = in.VerificationWording()
	} else {
		stripped = StripQuoted(in.BodyText, in.Languages...)
		if strings.TrimSpace(stripped) == "" {
			stripped = in.BodyText
		}
	}
	body := []rune(stripped)
	if len(body) > modelBodyRunes {
		body = body[:modelBodyRunes]
	}
	return string(body)
}

// normalizeModelLabel reduces the model's free text to one of the three allowed
// labels, tolerating stray punctuation/whitespace. Anything else is rejected so
// the caller falls back to "unknown".
func normalizeModelLabel(s string) string {
	s = strings.ToLower(strings.TrimSpace(s))
	s = strings.Trim(s, ".\"' \n\t")
	switch {
	case strings.HasPrefix(s, ClassPositive):
		return ClassPositive
	case strings.HasPrefix(s, ClassNegative):
		return ClassNegative
	case strings.HasPrefix(s, ClassNeutral):
		return ClassNeutral
	default:
		return ""
	}
}
