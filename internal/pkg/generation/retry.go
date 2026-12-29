package generation

import (
	"bytes"
	"errors"
	"io"
	"net"
	"net/http"
	"strconv"
	"time"
)

const (
	// providerAttempts matches the OpenAI SDK behind GenerationClient: the first try and two retries.
	providerAttempts = 3
	// maxRetryWait is the longest Retry-After waited out; a provider asking for more gets its refusal back at once.
	maxRetryWait = 10 * time.Second
)

// providerTransport carries every model call; the client's Timeout still bounds the whole exchange, waits included.
var providerTransport http.RoundTripper = retryTransport{next: http.DefaultTransport, pause: time.Second}

// retryTransport repeats a call whose dial failed or that the provider answered with a retryable status; a response it returns is final.
type retryTransport struct {
	next  http.RoundTripper
	pause time.Duration
}

func (t retryTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	for attempt := 1; ; attempt++ {
		resp, err := t.next.RoundTrip(req)
		wait, retry := t.retryWait(attempt, resp, err)
		if dl, ok := req.Context().Deadline(); ok && time.Until(dl) <= wait {
			retry = false // the wait would outlast the caller; hand back what the provider said
		}
		if !retry || attempt == providerAttempts || req.Body != nil && req.Body != http.NoBody && req.GetBody == nil {
			return resp, err
		}
		if resp != nil {
			head, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
			if dl, ok := req.Context().Deadline(); ok && time.Until(dl) <= wait {
				// Reading the refusal used the time the wait needed: hand it back with what was read put back.
				resp.Body = readCloser{io.MultiReader(bytes.NewReader(head), resp.Body), resp.Body}
				return resp, nil
			}
			_ = resp.Body.Close()
		}
		timer := time.NewTimer(wait)
		select {
		case <-req.Context().Done():
			timer.Stop()
			return nil, req.Context().Err()
		case <-timer.C:
		}
		if req, err = rewound(req); err != nil {
			return nil, err
		}
	}
}

// readCloser reads from one place and closes another.
type readCloser struct {
	io.Reader
	io.Closer
}

// retryWait says whether an attempt may be repeated and after how long.
func (t retryTransport) retryWait(attempt int, resp *http.Response, err error) (time.Duration, bool) {
	backoff := t.pause * time.Duration(attempt)
	if err != nil {
		// Only a failed dial is certain to have sent nothing; any later error may have reached the model.
		var op *net.OpError
		return backoff, errors.As(err, &op) && op.Op == "dial"
	}
	switch resp.StatusCode {
	case http.StatusRequestTimeout, http.StatusTooManyRequests, http.StatusInternalServerError,
		http.StatusBadGateway, http.StatusServiceUnavailable, http.StatusGatewayTimeout, 529: // 529: Anthropic overloaded
	default:
		return 0, false
	}
	v := resp.Header.Get("Retry-After")
	if v == "" {
		return backoff, true
	}
	var wait time.Duration
	if secs, perr := strconv.Atoi(v); perr == nil {
		wait = time.Duration(min(secs, int(maxRetryWait/time.Second)+1)) * time.Second
	} else if errors.Is(perr, strconv.ErrRange) {
		wait = maxRetryWait + time.Second // more seconds than an int holds is longer than any wait
	} else if at, perr := http.ParseTime(v); perr == nil {
		wait = time.Until(at)
	} else {
		return backoff, true
	}
	return max(wait, 0), wait <= maxRetryWait
}

// rewound copies req with a fresh body, since the attempt before consumed it.
func rewound(req *http.Request) (*http.Request, error) {
	if req.GetBody == nil {
		return req, nil
	}
	body, err := req.GetBody()
	if err != nil {
		return nil, err
	}
	next := req.Clone(req.Context())
	next.Body = body
	return next, nil
}
