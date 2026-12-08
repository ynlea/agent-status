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

type sseTransportConfig struct {
	URL            string
	Headers        map[string]string
	ConnectTimeout time.Duration
	HTTPClient     *http.Client
	ProxyFunc      func(*http.Request) (*url.URL, error)
}

type sseClientTransport struct {
	cfg    sseTransportConfig
	sseURL *url.URL
	client *http.Client

	mu          sync.RWMutex
	receiver    upstreamReceiver
	postURL     *url.URL
	endpointErr error

	endpointReady chan struct{}
	endpointOnce  sync.Once

	ctx       context.Context
	cancel    context.CancelFunc
	closed    atomic.Bool
	closeOnce sync.Once
	wg        sync.WaitGroup
}

func newSSEClientTransport(cfg sseTransportConfig) (*sseClientTransport, error) {
	u, err := url.Parse(strings.TrimSpace(cfg.URL))
	if err != nil || u.Scheme == "" || u.Host == "" {
		return nil, fmt.Errorf("invalid sse url %q", cfg.URL)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return nil, fmt.Errorf("unsupported sse scheme %q", u.Scheme)
	}
	ct := cfg.ConnectTimeout
	if ct <= 0 || ct > 15*time.Second {
		ct = 15 * time.Second
	}
	hc := cfg.HTTPClient
	if hc == nil {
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
	headers := make(map[string]string, len(cfg.Headers))
	for k, v := range cfg.Headers {
		headers[k] = v
	}
	cfg.Headers = headers
	cfg.ConnectTimeout = ct

	ctx, cancel := context.WithCancel(context.Background())
	return &sseClientTransport{
		cfg:           cfg,
		sseURL:        u,
		client:        hc,
		endpointReady: make(chan struct{}),
		ctx:           ctx,
		cancel:        cancel,
	}, nil
}

func (t *sseClientTransport) SetReceiver(r upstreamReceiver) {
	t.mu.Lock()
	t.receiver = r
	t.mu.Unlock()
}

// resolveSameOriginEndpoint 严格校验 SSE endpoint 事件地址与初始 SSE 地址同源（防止跨源 SSRF/重定向）。
func resolveSameOriginEndpoint(base *url.URL, rawEndpoint string) (*url.URL, error) {
	ep := strings.TrimSpace(rawEndpoint)
	if ep == "" {
		return nil, errors.New("empty sse endpoint event")
	}
	resolved, err := base.Parse(ep)
	if err != nil {
		return nil, fmt.Errorf("parse sse endpoint %q: %w", ep, err)
	}
	if resolved.Scheme != "http" && resolved.Scheme != "https" {
		return nil, fmt.Errorf("rejected non-http(s) sse endpoint scheme %q", resolved.Scheme)
	}
	if urlOrigin(resolved) != urlOrigin(base) {
		return nil, fmt.Errorf("rejected cross-origin sse endpoint %q (expected origin %s)", resolved.String(), urlOrigin(base))
	}
	return resolved, nil
}

func urlOrigin(u *url.URL) string {
	scheme := strings.ToLower(u.Scheme)
	host := strings.ToLower(u.Hostname())
	port := u.Port()
	if port == "" {
		if scheme == "https" {
			port = "443"
		} else {
			port = "80"
		}
	}
	return scheme + "://" + host + ":" + port
}

func (t *sseClientTransport) signalEndpoint(u *url.URL, err error) {
	t.endpointOnce.Do(func() {
		t.mu.Lock()
		t.postURL = u
		t.endpointErr = err
		t.mu.Unlock()
		close(t.endpointReady)
	})
}

func (t *sseClientTransport) Start(ctx context.Context) error {
	req, err := http.NewRequestWithContext(t.ctx, http.MethodGet, t.sseURL.String(), nil)
	if err != nil {
		return fmt.Errorf("create sse request: %w", err)
	}
	req.Header.Set("Accept", "text/event-stream")
	req.Header.Set("Cache-Control", "no-cache")
	for k, v := range t.cfg.Headers {
		req.Header.Set(k, v)
	}

	connectTimeout := t.cfg.ConnectTimeout
	if connectTimeout <= 0 {
		connectTimeout = 15 * time.Second
	}
	connectDone := make(chan struct{})
	var resp *http.Response
	var reqErr error

	go func() {
		resp, reqErr = t.client.Do(req)
		close(connectDone)
	}()

	timer := time.NewTimer(connectTimeout)
	defer timer.Stop()
	select {
	case <-connectDone:
	case <-ctx.Done():
		t.cancel()
		return ctx.Err()
	case <-timer.C:
		t.cancel()
		return fmt.Errorf("sse connect timeout after %s", connectTimeout)
	}

	if reqErr != nil {
		return fmt.Errorf("sse connect failed: %w", reqErr)
	}
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		_ = resp.Body.Close()
		return fmt.Errorf("sse connect status %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}

	t.wg.Add(1)
	go func() {
		defer t.wg.Done()
		defer resp.Body.Close()
		t.readStream(resp.Body)
	}()

	waitTimer := time.NewTimer(connectTimeout)
	defer waitTimer.Stop()
	select {
	case <-t.endpointReady:
		t.mu.RLock()
		epErr := t.endpointErr
		t.mu.RUnlock()
		if epErr != nil {
			_ = t.Close()
			return epErr
		}
		return nil
	case <-ctx.Done():
		_ = t.Close()
		return ctx.Err()
	case <-waitTimer.C:
		_ = t.Close()
		return fmt.Errorf("timeout waiting for sse endpoint event after %s", connectTimeout)
	}
}

func (t *sseClientTransport) readStream(body io.Reader) {
	br := bufio.NewReaderSize(body, 64*1024)
	eventName := ""
	var dataBuf strings.Builder

	dispatch := func() {
		data := strings.TrimSpace(dataBuf.String())
		ev := strings.TrimSpace(eventName)
		eventName = ""
		dataBuf.Reset()
		if data == "" {
			return
		}
		if ev == "endpoint" {
			resolved, err := resolveSameOriginEndpoint(t.sseURL, data)
			t.signalEndpoint(resolved, err)
			return
		}
		if ev == "" || ev == "message" {
			t.mu.RLock()
			rec := t.receiver
			t.mu.RUnlock()
			if rec != nil {
				_ = rec.Receive(t.ctx, []byte(data))
			}
		}
	}

	for {
		line, err := br.ReadString('\n')
		if len(line) > 0 {
			clean := strings.TrimRight(line, "\r\n")
			if clean == "" {
				dispatch()
			} else if strings.HasPrefix(clean, "event:") {
				eventName = strings.TrimSpace(strings.TrimPrefix(clean, "event:"))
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
			dispatch()
			t.signalEndpoint(nil, fmt.Errorf("sse stream ended before endpoint event: %w", err))
			t.closed.Store(true)
			t.mu.RLock()
			rec := t.receiver
			t.mu.RUnlock()
			if rec != nil {
				rec.Interrupt(fmt.Errorf("sse stream closed: %w", err))
			}
			return
		}
	}
}

func (t *sseClientTransport) Send(ctx context.Context, msg []byte) error {
	if t.closed.Load() {
		return errors.New("sse transport closed")
	}
	t.mu.RLock()
	postURL := t.postURL
	t.mu.RUnlock()
	if postURL == nil {
		return errors.New("sse post endpoint not ready")
	}
	reqCtx := ctx
	if reqCtx == nil {
		reqCtx = t.ctx
	}
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, postURL.String(), bytes.NewReader(msg))
	if err != nil {
		return fmt.Errorf("create sse post request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	for k, v := range t.cfg.Headers {
		req.Header.Set(k, v)
	}

	resp, err := t.client.Do(req)
	if err != nil {
		return fmt.Errorf("sse post failed: %w", err)
	}
	body, readErr := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("sse post status %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	// 部分 SSE 服务端会在 POST 响应体中直接返回 JSON-RPC 消息，需兼容转发
	if readErr == nil {
		trimmed := bytes.TrimSpace(body)
		if len(trimmed) > 0 && (trimmed[0] == '{' || trimmed[0] == '[') {
			t.mu.RLock()
			rec := t.receiver
			t.mu.RUnlock()
			if rec != nil {
				_ = rec.Receive(reqCtx, trimmed)
			}
		}
	}
	return nil
}

func (t *sseClientTransport) Close() error {
	t.closeOnce.Do(func() {
		t.closed.Store(true)
		t.cancel()
		t.wg.Wait()
	})
	return nil
}

func (t *sseClientTransport) IsClosed() bool {
	return t.closed.Load()
}

func (t *sseClientTransport) PID() int {
	return 0
}
