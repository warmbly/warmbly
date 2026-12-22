package generation

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
)

// A model can refuse one parameter per 400, so a backend that dislikes all of
// them must still be walked to a shape that works. gpt-5.6-luna is the real
// case: it rejects max_tokens, then any non-default temperature, then refuses
// function tools unless reasoning is switched off. Before the retry budget
// covered every flag, the third refusal ended the call and the agent loop was
// unusable on that model.
func TestCompleteAdaptsEveryRejectedParam(t *testing.T) {
	var bodies []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var body map[string]any
		_ = json.Unmarshal(raw, &body)
		bodies = append(bodies, body)

		reject := func(param, msg string) {
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"error": map[string]any{"type": "invalid_request_error", "param": param, "message": msg},
			})
		}
		switch {
		case body["max_tokens"] != nil:
			reject("max_tokens", "Unsupported parameter: 'max_tokens' is not supported with this model. Use 'max_completion_tokens' instead.")
		case body["temperature"] != nil:
			reject("temperature", "Unsupported value: 'temperature' does not support 0.7 with this model.")
		case body["tools"] != nil && body["reasoning_effort"] == nil:
			reject("reasoning_effort", "Function tools with reasoning_effort are not supported for this model in /v1/chat/completions. To use function tools, use /v1/responses or set reasoning_effort to 'none'.")
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{
				"choices": []map[string]any{{"message": map[string]any{"role": "assistant", "content": "ok"}}},
			})
		}
	}))
	defer srv.Close()

	temp := 0.7
	p := &openAIProvider{apiKey: "k", baseURL: srv.URL, http: srv.Client()}
	tools := []oaiTool{{Type: "function"}}

	resp, err := p.complete(context.Background(), "gpt-5.6-luna", 64, []oaiMessage{{Role: "user", Content: "hi"}}, tools, &temp)
	if err != nil {
		t.Fatalf("complete after adaptation: %v", err)
	}
	if got := resp.Choices[0].Message.Content; got != "ok" {
		t.Fatalf("content = %q, want ok", got)
	}
	if len(bodies) != 4 {
		t.Fatalf("attempts = %d, want 4 (three rejections then success)", len(bodies))
	}
	final := bodies[len(bodies)-1]
	if final["max_tokens"] != nil {
		t.Error("final request still sent max_tokens")
	}
	if final["max_completion_tokens"] == nil {
		t.Error("final request did not send max_completion_tokens")
	}
	if final["temperature"] != nil {
		t.Error("final request still sent temperature")
	}
	if final["reasoning_effort"] != "none" {
		t.Errorf("final reasoning_effort = %v, want none", final["reasoning_effort"])
	}

	// The flags are sticky, so the next call starts in the working shape
	// rather than paying for the same three rejections again.
	before := len(bodies)
	if _, err := p.complete(context.Background(), "gpt-5.6-luna", 64, []oaiMessage{{Role: "user", Content: "hi"}}, tools, &temp); err != nil {
		t.Fatalf("second call: %v", err)
	}
	if got := len(bodies) - before; got != 1 {
		t.Fatalf("second call made %d requests, want 1", got)
	}
}

// A backend that keeps naming the same parameter must not be retried forever.
func TestAdaptParamsRefusesToRepeatAFlag(t *testing.T) {
	p := &openAIProvider{}
	e := &oaiError{Param: "reasoning_effort", Message: "set reasoning_effort to 'none'"}
	if !p.adaptParams(e) {
		t.Fatal("first reasoning_effort rejection should adapt")
	}
	if p.adaptParams(e) {
		t.Fatal("second identical rejection should not adapt again")
	}
}

// complete must send "stream": false and decode SSE if a proxy ignores it.
func TestCompleteSendsStreamFalseAndDecodesSSE(t *testing.T) {
	reqBodyCh := make(chan []byte, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		reqBodyCh <- raw

		w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
		_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"content\":\"hel\"}}]}\n\n")
		_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"content\":\"lo\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"save_research\",\"arguments\":\"{\\\"ok\\\":\"}}]}}]}\n\n")
		_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_2\",\"type\":\"function\",\"function\":{\"name\":\"fetch_url\",\"arguments\":\"{\\\"url\\\":\\\"https://example.com\\\"}\"}}]}}]}\n\n")
		_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"true}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":3,\"total_tokens\":8}}\n\n")
		_, _ = io.WriteString(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()

	p := &openAIProvider{apiKey: "k", baseURL: srv.URL, http: srv.Client()}
	resp, err := p.complete(context.Background(), "custom-model", 64, []oaiMessage{{Role: "user", Content: "hi"}}, nil, nil)
	if err != nil {
		t.Fatalf("complete with SSE response: %v", err)
	}
	var body map[string]any
	if err := json.Unmarshal(<-reqBodyCh, &body); err != nil {
		t.Fatalf("unmarshal request: %v", err)
	}
	if streamVal, hasStream := body["stream"]; !hasStream || streamVal != false {
		t.Fatalf("request stream = (%v, present=%v), want (false, true)", streamVal, hasStream)
	}
	if got := resp.Choices[0].Message.Content; got != "hello" {
		t.Fatalf("content = %q, want hello", got)
	}
	calls := resp.Choices[0].Message.ToolCalls
	if len(calls) != 2 || calls[0].Function.Name != "save_research" || calls[0].Function.Arguments != `{"ok":true}` || calls[1].Function.Name != "fetch_url" || calls[1].Function.Arguments != `{"url":"https://example.com"}` {
		t.Fatalf("tool_calls = %+v", calls)
	}
	if resp.Usage.TotalTokens != 8 {
		t.Fatalf("total_tokens = %d, want 8", resp.Usage.TotalTokens)
	}
}
