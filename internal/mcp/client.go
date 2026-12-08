package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ThinkInAIXYZ/go-mcp/protocol"
)

// CatalogTool 保留上游工具的无损 JSON Schema 与注解元数据，避免结构体反序列化丢失字段。
type CatalogTool struct {
	Name         string                    `json:"name"`
	Title        string                    `json:"title,omitempty"`
	Description  string                    `json:"description,omitempty"`
	InputSchema  json.RawMessage           `json:"inputSchema"`
	OutputSchema json.RawMessage           `json:"outputSchema,omitempty"`
	Annotations  *protocol.ToolAnnotations `json:"annotations,omitempty"`
}

// UpstreamCatalog 缓存单个上游服务的探测工具列表与元数据。
type UpstreamCatalog struct {
	ServiceID     string        `json:"service_id"`
	ServerName    string        `json:"server_name,omitempty"`
	ServerVersion string        `json:"server_version,omitempty"`
	Instructions  string        `json:"instructions,omitempty"`
	Tools         []CatalogTool `json:"tools,omitempty"`
	FetchedAt     time.Time     `json:"fetched_at,omitempty"`
	Fingerprint   string        `json:"fingerprint,omitempty"`
	LastError     string        `json:"-"`
}

// RawCallToolResult 保留上游 tools/call 的完整内容块与可选 structuredContent。
type RawCallToolResult struct {
	Content           []json.RawMessage `json:"content"`
	StructuredContent json.RawMessage   `json:"structuredContent,omitempty"`
	IsError           bool              `json:"isError,omitempty"`
}

// upstreamClient 是构建在 upstreamTransport 与 go-mcp/protocol 之上的无损 MCP 客户端。
type upstreamClient struct {
	transport upstreamTransport

	reqID atomic.Int64

	pendingMu sync.Mutex
	pending   map[string]chan *protocol.JSONRPCResponse

	progMu   sync.RWMutex
	progress map[string]func(*protocol.ProgressNotification)

	infoMu             sync.RWMutex
	serverInfo         protocol.Implementation
	serverCapabilities protocol.ServerCapabilities
	serverInstructions string

	onToolsChanged func()
	closed         atomic.Bool
	closeOnce      sync.Once
}

func newUpstreamClient(tr upstreamTransport, onToolsChanged func()) *upstreamClient {
	c := &upstreamClient{
		transport:      tr,
		pending:        make(map[string]chan *protocol.JSONRPCResponse),
		progress:       make(map[string]func(*protocol.ProgressNotification)),
		onToolsChanged: onToolsChanged,
	}
	tr.SetReceiver(c)
	return c
}

// Connect 启动传输并完成 MCP initialize -> notifications/initialized 握手。
func (c *upstreamClient) Connect(ctx context.Context) error {
	if err := c.transport.Start(ctx); err != nil {
		return err
	}
	initReq := protocol.NewInitializeRequest(
		&protocol.Implementation{Name: "qingya-mcp-gateway", Version: "1.0.0"},
		&protocol.ClientCapabilities{},
	)
	initReq.ProtocolVersion = protocol.Version
	raw, err := c.call(ctx, protocol.Initialize, initReq, 0, nil)
	if err != nil {
		_ = c.Close()
		return fmt.Errorf("mcp initialize failed: %w", err)
	}
	var res protocol.InitializeResult
	if err := json.Unmarshal(raw, &res); err != nil {
		_ = c.Close()
		return fmt.Errorf("unmarshal initialize result: %w", err)
	}
	c.infoMu.Lock()
	if res.ServerInfo != nil {
		c.serverInfo = *res.ServerInfo
	}
	if res.Capabilities != nil {
		c.serverCapabilities = *res.Capabilities
	}
	c.serverInstructions = res.Instructions
	c.infoMu.Unlock()

	if err := c.sendNotification(ctx, protocol.NotificationInitialized, protocol.NewInitializedNotification()); err != nil {
		_ = c.Close()
		return fmt.Errorf("send notifications/initialized: %w", err)
	}
	return nil
}

func (c *upstreamClient) ServerInfo() (name, version, instructions string) {
	c.infoMu.RLock()
	defer c.infoMu.RUnlock()
	return c.serverInfo.Name, c.serverInfo.Version, c.serverInstructions
}

// ListTools 分页拉取完整上游工具目录并规范化每条工具的 JSON Schema 键序。
func (c *upstreamClient) ListTools(ctx context.Context) ([]CatalogTool, error) {
	var all []CatalogTool
	cursor := ""
	for page := 0; page < 32; page++ {
		params := map[string]any{}
		if cursor != "" {
			params["cursor"] = cursor
		}
		raw, err := c.call(ctx, protocol.ToolsList, params, 0, nil)
		if err != nil {
			return nil, err
		}
		var pageRes struct {
			Tools      []CatalogTool `json:"tools"`
			NextCursor string        `json:"nextCursor,omitempty"`
		}
		if err := json.Unmarshal(raw, &pageRes); err != nil {
			return nil, fmt.Errorf("unmarshal tools/list: %w", err)
		}
		for _, t := range pageRes.Tools {
			t.InputSchema = CanonicalizeJSON(t.InputSchema)
			if len(bytes.TrimSpace(t.OutputSchema)) > 0 {
				t.OutputSchema = CanonicalizeJSON(t.OutputSchema)
			}
			all = append(all, t)
		}
		if strings.TrimSpace(pageRes.NextCursor) == "" {
			break
		}
		cursor = pageRes.NextCursor
	}
	// 按 (name, title, description) 稳定排序，确保目录缓存确定性
	sort.Slice(all, func(i, j int) bool {
		if all[i].Name != all[j].Name {
			return all[i].Name < all[j].Name
		}
		if all[i].Title != all[j].Title {
			return all[i].Title < all[j].Title
		}
		return all[i].Description < all[j].Description
	})
	return all, nil
}

// CallTool 调用上游工具，支持基于 notifications/progress 的可重置空闲超时与取消通知转发。
func (c *upstreamClient) CallTool(
	ctx context.Context,
	toolName string,
	args map[string]any,
	idleTimeout time.Duration,
	onProgress func(*protocol.ProgressNotification),
) (*RawCallToolResult, json.RawMessage, error) {
	if args == nil {
		args = map[string]any{}
	}
	params := map[string]any{
		"name":      toolName,
		"arguments": args,
	}
	var progToken string
	if idleTimeout > 0 || onProgress != nil {
		progToken = fmt.Sprintf("qy-prog-%d", c.reqID.Add(1))
		params["_meta"] = map[string]any{
			protocol.ProgressTokenKey: progToken,
		}
	}

	raw, err := c.callWithProgress(ctx, protocol.ToolsCall, params, idleTimeout, progToken, onProgress)
	if err != nil {
		return nil, nil, err
	}
	var res RawCallToolResult
	if err := json.Unmarshal(raw, &res); err != nil {
		return nil, raw, fmt.Errorf("unmarshal tools/call result: %w", err)
	}
	return &res, raw, nil
}

func (c *upstreamClient) ListResources(ctx context.Context) (json.RawMessage, error) {
	return c.call(ctx, protocol.ResourcesList, map[string]any{}, 0, nil)
}

func (c *upstreamClient) ReadResource(ctx context.Context, uri string) (json.RawMessage, error) {
	return c.call(ctx, protocol.ResourcesRead, map[string]any{"uri": uri}, 0, nil)
}

func (c *upstreamClient) ListPrompts(ctx context.Context) (json.RawMessage, error) {
	return c.call(ctx, protocol.PromptsList, map[string]any{}, 0, nil)
}

func (c *upstreamClient) GetPrompt(ctx context.Context, name string, args map[string]string) (json.RawMessage, error) {
	params := map[string]any{"name": name}
	if len(args) > 0 {
		params["arguments"] = args
	}
	return c.call(ctx, protocol.PromptsGet, params, 0, nil)
}

func (c *upstreamClient) call(ctx context.Context, method protocol.Method, params any, idleTimeout time.Duration, onProgress func(*protocol.ProgressNotification)) (json.RawMessage, error) {
	return c.callWithProgress(ctx, method, params, idleTimeout, "", onProgress)
}

func (c *upstreamClient) callWithProgress(
	ctx context.Context,
	method protocol.Method,
	params any,
	idleTimeout time.Duration,
	progToken string,
	onProgress func(*protocol.ProgressNotification),
) (json.RawMessage, error) {
	if c.closed.Load() || c.transport.IsClosed() {
		return nil, errors.New("upstream client closed")
	}

	reqID := strconv.FormatInt(c.reqID.Add(1), 10)
	respCh := make(chan *protocol.JSONRPCResponse, 1)
	c.pendingMu.Lock()
	c.pending[reqID] = respCh
	c.pendingMu.Unlock()
	defer func() {
		c.pendingMu.Lock()
		delete(c.pending, reqID)
		c.pendingMu.Unlock()
	}()

	var resetCh chan struct{}
	if progToken != "" {
		resetCh = make(chan struct{}, 1)
		c.progMu.Lock()
		c.progress[progToken] = func(n *protocol.ProgressNotification) {
			select {
			case resetCh <- struct{}{}:
			default:
			}
			if onProgress != nil {
				onProgress(n)
			}
		}
		c.progMu.Unlock()
		defer func() {
			c.progMu.Lock()
			delete(c.progress, progToken)
			c.progMu.Unlock()
		}()
	}

	req := protocol.NewJSONRPCRequest(reqID, method, params)
	payload, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	if err := c.transport.Send(ctx, payload); err != nil {
		return nil, err
	}

	var idleTimer *time.Timer
	var idleC <-chan time.Time
	if idleTimeout > 0 {
		idleTimer = time.NewTimer(idleTimeout)
		defer idleTimer.Stop()
		idleC = idleTimer.C
	}

	for {
		select {
		case resp := <-respCh:
			if resp == nil {
				return nil, errors.New("upstream connection closed")
			}
			if resp.Error != nil {
				return nil, fmt.Errorf("upstream rpc error (%d): %s", resp.Error.Code, resp.Error.Message)
			}
			return resp.RawResult, nil
		case <-resetCh:
			if idleTimer != nil {
				if !idleTimer.Stop() {
					select {
					case <-idleTimer.C:
					default:
					}
				}
				idleTimer.Reset(idleTimeout)
			}
		case <-idleC:
			_ = c.sendCancel(reqID, "idle timeout")
			return nil, fmt.Errorf("upstream call %s timed out after %s without progress: %w", method, idleTimeout, context.DeadlineExceeded)
		case <-ctx.Done():
			_ = c.sendCancel(reqID, ctx.Err().Error())
			return nil, ctx.Err()
		}
	}
}

func (c *upstreamClient) sendNotification(ctx context.Context, method protocol.Method, params any) error {
	notif := protocol.NewJSONRPCNotification(method, params)
	b, err := json.Marshal(notif)
	if err != nil {
		return err
	}
	return c.transport.Send(ctx, b)
}

func (c *upstreamClient) sendCancel(requestID, reason string) error {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	return c.sendNotification(ctx, protocol.NotificationCancelled, protocol.NewCancelledNotification(requestID, reason))
}

// Receive 处理来自上游的 JSON-RPC 响应、通知或反向 ping 请求。
func (c *upstreamClient) Receive(ctx context.Context, msg []byte) error {
	var envelope struct {
		ID     json.RawMessage `json:"id,omitempty"`
		Method string          `json:"method,omitempty"`
	}
	if err := json.Unmarshal(msg, &envelope); err != nil {
		return nil
	}

	// 1. 通知（无 id）
	if len(bytes.TrimSpace(envelope.ID)) == 0 {
		var notif protocol.JSONRPCNotification
		if err := json.Unmarshal(msg, &notif); err != nil {
			return nil
		}
		switch notif.Method {
		case protocol.NotificationProgress:
			var pn protocol.ProgressNotification
			if len(notif.RawParams) > 0 && json.Unmarshal(notif.RawParams, &pn) == nil {
				tok := fmt.Sprint(pn.ProgressToken)
				c.progMu.RLock()
				cb := c.progress[tok]
				c.progMu.RUnlock()
				if cb != nil {
					cb(&pn)
				}
			}
		case protocol.NotificationToolsListChanged:
			if c.onToolsChanged != nil {
				go c.onToolsChanged()
			}
		}
		return nil
	}

	// 2. 上游响应（有 id，无 method）
	if envelope.Method == "" {
		var resp protocol.JSONRPCResponse
		if err := json.Unmarshal(msg, &resp); err != nil {
			return err
		}
		key := normalizeJSONRPCID(resp.ID)
		c.pendingMu.Lock()
		ch := c.pending[key]
		c.pendingMu.Unlock()
		if ch != nil {
			select {
			case ch <- &resp:
			default:
			}
		}
		return nil
	}

	// 3. 上游发起的请求（响应 ping）
	if envelope.Method == string(protocol.Ping) {
		var req protocol.JSONRPCRequest
		if err := json.Unmarshal(msg, &req); err == nil {
			resp := protocol.NewJSONRPCSuccessResponse(req.ID, protocol.NewPingResult())
			if b, err := json.Marshal(resp); err == nil {
				_ = c.transport.Send(ctx, b)
			}
		}
	}
	return nil
}

// Interrupt 在底层连接断开时唤醒所有挂起的调用。
func (c *upstreamClient) Interrupt(err error) {
	msg := "upstream connection interrupted"
	if err != nil {
		msg = err.Error()
	}
	c.pendingMu.Lock()
	for id, ch := range c.pending {
		select {
		case ch <- protocol.NewJSONRPCErrorResponse(id, protocol.ConnectionError, msg):
		default:
		}
	}
	c.pendingMu.Unlock()
}

func (c *upstreamClient) Close() error {
	var err error
	c.closeOnce.Do(func() {
		c.closed.Store(true)
		err = c.transport.Close()
		c.Interrupt(errors.New("upstream client closed"))
	})
	return err
}

func (c *upstreamClient) IsClosed() bool {
	return c.closed.Load() || c.transport.IsClosed()
}

func (c *upstreamClient) PID() int {
	return c.transport.PID()
}

func normalizeJSONRPCID(id any) string {
	switch v := id.(type) {
	case string:
		return v
	case float64:
		return strconv.FormatInt(int64(v), 10)
	case int64:
		return strconv.FormatInt(v, 10)
	case int:
		return strconv.Itoa(v)
	case json.Number:
		return v.String()
	default:
		return fmt.Sprint(v)
	}
}
