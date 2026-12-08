package mcp

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const mcpSessionIDHeader = "Mcp-Session-Id"

var ErrUpstreamSessionExpired = errors.New("upstream mcp session expired (404)")

type httpTransportConfig struct {
	URL            string
	Headers        map[string]string
	ConnectTimeout time.Duration
	HTTPClient     *http.Client
	ProxyFunc      func(*http.Request) (*url.URL, error)
}

type streamableHTTPClientTransport struct {
	cfg      httpTransportConfig
	endpoint *url.URL
	client   *http.Client

	mu        sync.RWMutex
	receiver  upstreamReceiver
	sessionID string

	ctx        context.Context
	cancel     context.CancelFunc
	closed     atomic.Bool
	closeOnce  sync.Once
	sseStarted atomic.Bool
	wg         sync.WaitGroup
}

func newStreamableHTTPClientTransport(cfg httpTransportConfig) (*streamableHTTPClientTransport, error) {
	u, err := url.Parse(strings.TrimSpace(cfg.URL))
	if err != nil || u.Scheme == "" || u.Host == "" {
		return nil, fmt.Errorf("invalid streamable_http url %q", cfg.URL)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return nil, fmt.Errorf("unsupported streamable_http scheme %q", u.Scheme)
	}
	hc := cfg.HTTPClient
	if hc == nil {
		ct := cfg.ConnectTimeout
		if ct <= 0 || ct > 15*time.Second {
			ct = 15 * time.Second
		}
		proxyFn := cfg.ProxyFunc
		if proxyFn == nil {
			proxyFn = http.ProxyFromEnvironment
		}
		hc = &http.Client{
			Transport: &http.Transport{
				Proxy:               proxyFn,
				MaxIdleConnsPerHost: 4,
				IdleConnTimeout:     60 * time.Second,
				TLSHandshakeTimeout: ct,
			},
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	headers := make(map[string]string, len(cfg.Headers))
	for k, v := range cfg.Headers {
		headers[k] = v
	}
	cfg.Headers = headers
	return &streamableHTTPClientTransport{
		cfg:      cfg,
		endpoint: u,
		client:   hc,
		ctx:      ctx,
		cancel:   cancel,
	}, nil
}

func (t *streamableHTTPClientTransport) SetReceiver(r upstreamReceiver) {
	t.mu.Lock()
	t.receiver = r
	t.mu.Unlock()
}

func (t *streamableHTTPClientTransport) Start(_ context.Context) error {
	return nil
}

func (t *streamableHTTPClientTransport) Send(ctx context.Context, msg []byte) error {
	if t.closed.Load() {
		return errors.New("streamable_http transport closed")
	}
	reqCtx := ctx
	if reqCtx == nil {
		reqCtx = t.ctx
	}
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, t.endpoint.String(), bytes.NewReader(msg))
	if err != nil {
		return fmt.Errorf("create http mcp request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json, text/event-stream")
	for k, v := range t.cfg.Headers {
		req.Header.Set(k, v)
	}
	t.mu.RLock()
	sid := t.sessionID
	t.mu.RUnlock()
	if sid != "" {
		req.Header.Set(mcpSessionIDHeader, sid)
	}

	resp, err := t.client.Do(req)
	if err != nil {
		return fmt.Errorf("http mcp send: %w", err)
	}

	if resp.StatusCode == http.StatusNotFound && sid != "" {
		_, _ = io.Copy(io.Discard, resp.Body)
		_ = resp.Body.Close()
		t.mu.Lock()
		t.sessionID = ""
		t.mu.Unlock()
		return ErrUpstreamSessionExpired
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		_ = resp.Body.Close()
		return fmt.Errorf("http mcp status %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}

	if newSID := strings.TrimSpace(resp.Header.Get(mcpSessionIDHeader)); newSID != "" {
		t.mu.Lock()
		t.sessionID = newSID
		t.mu.Unlock()
		t.maybeStartBackgroundSSE(newSID)
	}

	if resp.StatusCode == http.StatusAccepted {
		_, _ = io.Copy(io.Discard, resp.Body)
		_ = resp.Body.Close()
		return nil
	}

	ct := strings.ToLower(resp.Header.Get("Content-Type"))
	switch {
	case strings.HasPrefix(ct, "text/event-stream"):
		t.wg.Add(1)
		go func() {
			defer t.wg.Done()
			defer resp.Body.Close()
			t.consumeSSEBody(reqCtx, resp.Body)
		}()
		return nil
	case strings.HasPrefix(ct, "application/json") || ct == "":
		body, err := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if err != nil {
			return fmt.Errorf("read http mcp body: %w", err)
		}
		trimmed := bytes.TrimSpace(body)
		if len(trimmed) > 0 {
			t.mu.RLock()
			rec := t.receiver
			t.mu.RUnlock()
			if rec != nil {
				if err := rec.Receive(reqCtx, trimmed); err != nil {
					return err
				}
			}
		}
		return nil
	default:
		_, _ = io.Copy(io.Discard, resp.Body)
		_ = resp.Body.Close()
		return fmt.Errorf("unexpected http mcp content-type %q", ct)
	}
}

func (t *streamableHTTPClientTransport) maybeStartBackgroundSSE(sessionID string) {
	if sessionID == "" || !t.sseStarted.CompareAndSwap(false, true) {
		return
	}
	t.wg.Add(1)
	go func() {
		defer t.wg.Done()
		req, err := http.NewRequestWithContext(t.ctx, http.MethodGet, t.endpoint.String(), nil)
		if err != nil {
			return
		}
		req.Header.Set("Accept", "text/event-stream")
		req.Header.Set(mcpSessionIDHeader, sessionID)
		for k, v := range t.cfg.Headers {
			req.Header.Set(k, v)
		}
		resp, err := t.client.Do(req)
		if err != nil {
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK || !strings.HasPrefix(strings.ToLower(resp.Header.Get("Content-Type")), "text/event-stream") {
			_, _ = io.Copy(io.Discard, resp.Body)
			return
		}
		t.consumeSSEBody(t.ctx, resp.Body)
	}()
}

func (t *streamableHTTPClientTransport) consumeSSEBody(ctx context.Context, body io.Reader) {
	br := bufio.NewReaderSize(body, 64*1024)
	var dataBuf strings.Builder
	flush := func() {
		raw := strings.TrimSpace(dataBuf.String())
		dataBuf.Reset()
		if raw == "" {
			return
		}
		t.mu.RLock()
		rec := t.receiver
		t.mu.RUnlock()
		if rec != nil {
			_ = rec.Receive(ctx, []byte(raw))
		}
	}

	for {
		line, err := br.ReadString('\n')
		if len(line) > 0 {
			clean := strings.TrimRight(line, "\r\n")
			if clean == "" {
				flush()
			} else if strings.HasPrefix(clean, "data:") {
				chunk := strings.TrimPrefix(clean, "data:")
				chunk = strings.TrimPrefix(chunk, " ")
				if dataBuf.Len() > 0 {
					dataBuf.WriteByte('\n')
				}
				dataBuf.WriteString(chunk)
			}
		}
		if err != nil {
			flush()
			return
		}
	}
}

func (t *streamableHTTPClientTransport) Close() error {
	t.closeOnce.Do(func() {
		t.closed.Store(true)
		t.mu.RLock()
		sid := t.sessionID
		t.mu.RUnlock()
		if sid != "" {
			delCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			if req, err := http.NewRequestWithContext(delCtx, http.MethodDelete, t.endpoint.String(), nil); err == nil {
				req.Header.Set(mcpSessionIDHeader, sid)
				for k, v := range t.cfg.Headers {
					req.Header.Set(k, v)
				}
				if resp, err := t.client.Do(req); err == nil {
					_, _ = io.Copy(io.Discard, resp.Body)
					_ = resp.Body.Close()
				}
			}
			cancel()
		}
		t.cancel()
		t.wg.Wait()
	})
	return nil
}

func (t *streamableHTTPClientTransport) IsClosed() bool {
	return t.closed.Load()
}

func (t *streamableHTTPClientTransport) PID() int {
	return 0
}
