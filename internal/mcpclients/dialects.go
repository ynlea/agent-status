package mcpclients

import (
	"bytes"
	"fmt"
	"net"
	"net/url"
	"sort"
	"strconv"
	"strings"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// MergeOptions 定义将轻芽网关条目合并进目标客户端配置的参数。
type MergeOptions struct {
	MCPURL           string
	Token            string
	ServerKey        string
	ArchiveUpstreams []string
}

// MergeResult 描述合并后的目标文件内容与归档信息。
type MergeResult struct {
	NextBytes         []byte
	Unchanged         bool
	ArchivedUpstreams []string
	ServerKey         string
}

func effectiveServerKey(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return apitypes.MCPDefaultServerKey
	}
	return trimmed
}

func defaultGatewayURL() string {
	return fmt.Sprintf("http://%s:%d/mcp", apitypes.MCPDefaultListenHost, apitypes.MCPDefaultListenPort)
}

// buildJSONDialectEntry 按 6 种 JSON 客户端方言构造保序的网关服务条目对象。
func buildJSONDialectEntry(dialect Dialect, mcpURL, token string) (*OrderedObject, error) {
	entry := NewOrderedObject()
	var headers *OrderedObject
	if strings.TrimSpace(token) != "" {
		headers = NewOrderedObject()
		headers.Set("Authorization", "Bearer "+token)
	}

	switch dialect {
	case DialectTypeHttpUrl:
		entry.Set("type", "http")
		entry.Set("url", mcpURL)
		if headers != nil {
			entry.Set("headers", headers)
		}
	case DialectBareUrl:
		entry.Set("url", mcpURL)
		if headers != nil {
			entry.Set("headers", headers)
		}
	case DialectServerUrl:
		entry.Set("serverUrl", mcpURL)
		if headers != nil {
			entry.Set("headers", headers)
		}
	case DialectHttpUrl:
		entry.Set("httpUrl", mcpURL)
		if headers != nil {
			entry.Set("headers", headers)
		}
	case DialectOpenCodeRemote:
		entry.Set("type", "remote")
		entry.Set("url", mcpURL)
		if headers != nil {
			entry.Set("headers", headers)
		}
		entry.Set("enabled", true)
	case DialectKimiHttp:
		entry.Set("url", mcpURL)
		entry.Set("transport", "http")
		if headers != nil {
			entry.Set("headers", headers)
		}
	default:
		return nil, fmt.Errorf("unsupported JSON dialect %q", dialect)
	}
	return entry, nil
}

// MergeClientConfig 将网关入口条目安全合并到客户端配置字节中（支持 JSON/JSONC 与 Codex TOML）。
func MergeClientConfig(spec ClientSpec, existing []byte, fileExists bool, opts MergeOptions) (MergeResult, error) {
	if !spec.Supported {
		return MergeResult{}, fmt.Errorf("client %q does not support automatic setup", spec.ID)
	}
	if strings.TrimSpace(opts.MCPURL) == "" {
		opts.MCPURL = defaultGatewayURL()
	}
	if spec.Dialect == DialectCodexToml || spec.Format == apitypes.MCPClientFormatTOML {
		return mergeCodexTOMLConfig(existing, fileExists, opts)
	}
	return mergeJSONClientConfig(spec, existing, fileExists, opts)
}

func mergeJSONClientConfig(spec ClientSpec, existing []byte, fileExists bool, opts MergeOptions) (MergeResult, error) {
	serverKey := effectiveServerKey(opts.ServerKey)

	val, err := ParseOrderedJSONC(existing)
	if err != nil {
		return MergeResult{}, fmt.Errorf("parse %s JSON config: %w", spec.ID, err)
	}
	root, ok := val.(*OrderedObject)
	if !ok {
		return MergeResult{}, fmt.Errorf("%s config root must be a JSON object", spec.ID)
	}

	container, err := ensureOrderedContainer(root, spec.ContainerPath)
	if err != nil {
		return MergeResult{}, err
	}

	// 归档旧条目（保护网关自身条目不被误删）
	var archived []string
	for _, rawKey := range dedupeTrimStrings(opts.ArchiveUpstreams) {
		entryVal, exists := container.Get(rawKey)
		if !exists {
			continue
		}
		entryURL := extractOrderedEntryURL(entryVal)
		if IsGatewayEntry(rawKey, entryURL, serverKey, opts.MCPURL) {
			continue
		}
		if container.Delete(rawKey) {
			archived = append(archived, rawKey)
		}
	}

	entryObj, err := buildJSONDialectEntry(spec.Dialect, opts.MCPURL, opts.Token)
	if err != nil {
		return MergeResult{}, err
	}
	container.Set(serverKey, entryObj)

	nextBytes, err := MarshalOrderedJSONIndent(root)
	if err != nil {
		return MergeResult{}, err
	}

	unchanged := fileExists && bytes.Equal(existing, nextBytes)
	return MergeResult{
		NextBytes:         nextBytes,
		Unchanged:         unchanged,
		ArchivedUpstreams: archived,
		ServerKey:         serverKey,
	}, nil
}

func ensureOrderedContainer(root *OrderedObject, pathSegs []string) (*OrderedObject, error) {
	cur := root
	for _, seg := range pathSegs {
		existing, ok := cur.Get(seg)
		if !ok || existing == nil {
			child := NewOrderedObject()
			cur.Set(seg, child)
			cur = child
			continue
		}
		child, ok := existing.(*OrderedObject)
		if !ok {
			return nil, fmt.Errorf("config container %q must be a JSON object", strings.Join(pathSegs, "."))
		}
		cur = child
	}
	return cur, nil
}

// RemoveGatewayEntry 从客户端配置字节中精准移除网关条目，并在父容器变空时逐级修剪。
// 当整个文档被清空时返回 emptyDoc=true，供回滚新建文件时删除空文件。
func RemoveGatewayEntry(spec ClientSpec, existing []byte, serverKey string) (nextBytes []byte, changed bool, emptyDoc bool, err error) {
	key := effectiveServerKey(serverKey)
	if spec.Dialect == DialectCodexToml || spec.Format == apitypes.MCPClientFormatTOML {
		return removeCodexTOMLEntry(existing, key)
	}

	val, err := ParseOrderedJSONC(existing)
	if err != nil {
		return nil, false, false, err
	}
	root, ok := val.(*OrderedObject)
	if !ok {
		return existing, false, false, nil
	}

	// 向下定位所有中间容器
	chain := make([]*OrderedObject, 0, len(spec.ContainerPath)+1)
	chain = append(chain, root)
	cur := root
	for _, seg := range spec.ContainerPath {
		v, exists := cur.Get(seg)
		if !exists {
			return existing, false, root.Len() == 0, nil
		}
		child, ok := v.(*OrderedObject)
		if !ok {
			return existing, false, false, nil
		}
		chain = append(chain, child)
		cur = child
	}

	if !cur.Delete(key) {
		return existing, false, root.Len() == 0, nil
	}

	// 自底向上修剪变空的容器（支持 1 级如 mcpServers 与 2 级如 mcp.servers）
	for i := len(spec.ContainerPath) - 1; i >= 0; i-- {
		parent := chain[i]
		child := chain[i+1]
		if child.Len() == 0 {
			parent.Delete(spec.ContainerPath[i])
		} else {
			break
		}
	}

	if root.Len() == 0 {
		return nil, true, true, nil
	}
	out, err := MarshalOrderedJSONIndent(root)
	if err != nil {
		return nil, false, false, err
	}
	return out, true, false, nil
}

// IsGatewayEntry 判断配置中的某条 MCP 服务是否为轻芽/Zevan 网关自身，防止自导入或误归档。
func IsGatewayEntry(key, rawURL, serverKey, gatewayURL string) bool {
	k := strings.ToLower(strings.TrimSpace(key))
	sk := strings.ToLower(strings.TrimSpace(serverKey))
	if sk == "" {
		sk = apitypes.MCPDefaultServerKey
	}

	// 规则 1：键名直接命中网关保留名称或自定义 serverKey
	if k != "" {
		if k == "qingya" || k == "qingya-gateway" || k == "zevan" || k == "zevan-gateway" ||
			k == sk || k == sk+"-gateway" {
			return true
		}
		// 规则 2：键名带有网关前缀且 URL 包含 /mcp 或 /gateway
		lowURL := strings.ToLower(strings.TrimSpace(rawURL))
		if (strings.HasPrefix(k, "qingya-") || strings.HasPrefix(k, "zevan-") || strings.HasPrefix(k, sk+"-")) &&
			(strings.Contains(lowURL, "/mcp") || strings.Contains(lowURL, "/gateway")) {
			return true
		}
	}

	// 规则 3：回环地址 + 网关路径匹配
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || u == nil || u.Host == "" {
		return false
	}
	if !isLoopbackHost(u.Hostname()) {
		return false
	}
	p := strings.ToLower(u.Path)
	if p == "/gateway" || strings.HasPrefix(p, "/gateway/") {
		return true
	}

	// 匹配当前网关监听端口 + 路径（或默认 18790 端口 + /mcp）
	gwPort, gwPath := parseGatewayPortAndPath(gatewayURL)
	reqPort := effectiveURLPort(u)
	if reqPort != "" && reqPort == gwPort && matchesPathPrefix(p, gwPath) {
		return true
	}
	if reqPort == strconv.Itoa(apitypes.MCPDefaultListenPort) && matchesPathPrefix(p, "/mcp") {
		return true
	}
	return false
}

func parseGatewayPortAndPath(gatewayURL string) (string, string) {
	if strings.TrimSpace(gatewayURL) == "" {
		return strconv.Itoa(apitypes.MCPDefaultListenPort), "/mcp"
	}
	u, err := url.Parse(strings.TrimSpace(gatewayURL))
	if err != nil || u == nil {
		return strconv.Itoa(apitypes.MCPDefaultListenPort), "/mcp"
	}
	port := effectiveURLPort(u)
	p := strings.ToLower(strings.TrimSpace(u.Path))
	if p == "" || p == "/" {
		p = "/mcp"
	}
	return port, p
}

func effectiveURLPort(u *url.URL) string {
	if p := u.Port(); p != "" {
		return p
	}
	switch strings.ToLower(u.Scheme) {
	case "http":
		return "80"
	case "https":
		return "443"
	default:
		return ""
	}
}

func matchesPathPrefix(path, prefix string) bool {
	p := strings.TrimRight(path, "/")
	pref := strings.TrimRight(prefix, "/")
	if pref == "" {
		return false
	}
	return p == pref || strings.HasPrefix(p, pref+"/")
}

func isLoopbackHost(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	if h == "" {
		return false
	}
	if h == "localhost" {
		return true
	}
	if ip := net.ParseIP(h); ip != nil {
		return ip.IsLoopback()
	}
	return false
}

func isLocalOrLoopbackHost(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	if h == "" {
		return true
	}
	if h == "localhost" || h == "0.0.0.0" {
		return true
	}
	if ip := net.ParseIP(h); ip != nil {
		return ip.IsLoopback() || ip.IsUnspecified()
	}
	return false
}

func extractOrderedEntryURL(v any) string {
	obj, ok := v.(*OrderedObject)
	if !ok || obj == nil {
		return ""
	}
	for _, k := range []string{"url", "httpUrl", "serverUrl"} {
		if raw, exists := obj.Get(k); exists {
			if s, ok := raw.(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	if tRaw, exists := obj.Get("transport"); exists {
		if tObj, ok := tRaw.(*OrderedObject); ok && tObj != nil {
			if raw, exists := tObj.Get("url"); exists {
				if s, ok := raw.(string); ok && strings.TrimSpace(s) != "" {
					return strings.TrimSpace(s)
				}
			}
		}
	}
	return ""
}

func extractMapURL(m map[string]any) string {
	if m == nil {
		return ""
	}
	for _, k := range []string{"url", "httpUrl", "serverUrl"} {
		if s, ok := m[k].(string); ok && strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s)
		}
	}
	if tObj, ok := m["transport"].(map[string]any); ok {
		if s, ok := tObj["url"].(string); ok && strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s)
		}
	}
	return ""
}

func dedupeTrimStrings(in []string) []string {
	if len(in) == 0 {
		return nil
	}
	seen := make(map[string]bool, len(in))
	out := make([]string, 0, len(in))
	for _, s := range in {
		trimmed := strings.TrimSpace(s)
		if trimmed == "" || seen[trimmed] {
			continue
		}
		seen[trimmed] = true
		out = append(out, trimmed)
	}
	return out
}

// probeConfigEntries 探测客户端配置文件中是否已接入网关，并找出可复用的旧 MCP 条目名。
func probeConfigEntries(spec ClientSpec, raw []byte, serverKey, gatewayURL string, enabledKeys map[string]bool) (configured bool, reusable []string) {
	if len(bytes.TrimSpace(raw)) == 0 {
		return false, nil
	}
	if spec.Dialect == DialectCodexToml || spec.Format == apitypes.MCPClientFormatTOML {
		servers, err := extractTOMLMCPServers(raw)
		if err != nil {
			return false, nil
		}
		seen := make(map[string]bool)
		for k, entry := range servers {
			entryURL := extractMapURL(entry)
			if IsGatewayEntry(k, entryURL, serverKey, gatewayURL) {
				configured = true
				continue
			}
			if matchesEnabledUpstreamKey(k, enabledKeys) && !seen[k] {
				seen[k] = true
				reusable = append(reusable, k)
			}
		}
		return configured, reusable
	}

	val, err := ParseOrderedJSONC(raw)
	if err != nil {
		return false, nil
	}
	root, ok := val.(*OrderedObject)
	if !ok {
		return false, nil
	}
	cur := root
	for _, seg := range spec.ContainerPath {
		v, exists := cur.Get(seg)
		if !exists {
			return false, nil
		}
		child, ok := v.(*OrderedObject)
		if !ok {
			return false, nil
		}
		cur = child
	}
	seen := make(map[string]bool)
	for _, entry := range cur.Entries() {
		entryURL := extractOrderedEntryURL(entry.Value)
		if IsGatewayEntry(entry.Key, entryURL, serverKey, gatewayURL) {
			configured = true
			continue
		}
		if matchesEnabledUpstreamKey(entry.Key, enabledKeys) && !seen[entry.Key] {
			seen[entry.Key] = true
			reusable = append(reusable, entry.Key)
		}
	}
	return configured, reusable
}

// findGatewayEntryKeys 返回客户端配置文件中命中轻芽网关特征的全部服务键名（含默认键名与自定义键名）。
func findGatewayEntryKeys(spec ClientSpec, raw []byte, serverKey, gatewayURL string) []string {
	if len(bytes.TrimSpace(raw)) == 0 {
		return nil
	}
	seen := make(map[string]bool)
	var keys []string
	addKey := func(k string) {
		trimmed := strings.TrimSpace(k)
		if trimmed != "" && !seen[trimmed] {
			seen[trimmed] = true
			keys = append(keys, trimmed)
		}
	}

	if spec.Dialect == DialectCodexToml || spec.Format == apitypes.MCPClientFormatTOML {
		servers, err := extractTOMLMCPServers(raw)
		if err != nil {
			return nil
		}
		for k, entry := range servers {
			if IsGatewayEntry(k, extractMapURL(entry), serverKey, gatewayURL) {
				addKey(k)
			}
		}
		sort.Strings(keys)
		return keys
	}

	val, err := ParseOrderedJSONC(raw)
	if err != nil {
		return nil
	}
	root, ok := val.(*OrderedObject)
	if !ok {
		return nil
	}
	cur := root
	for _, seg := range spec.ContainerPath {
		v, exists := cur.Get(seg)
		if !exists {
			return nil
		}
		child, ok := v.(*OrderedObject)
		if !ok {
			return nil
		}
		cur = child
	}
	for _, entry := range cur.Entries() {
		if IsGatewayEntry(entry.Key, extractOrderedEntryURL(entry.Value), serverKey, gatewayURL) {
			addKey(entry.Key)
		}
	}
	return keys
}

func buildEnabledKeySet(keys []string) map[string]bool {
	if len(keys) == 0 {
		return nil
	}
	out := make(map[string]bool, len(keys)*2)
	for _, k := range keys {
		low := strings.ToLower(strings.TrimSpace(k))
		if low != "" {
			out[low] = true
			slug, _ := SanitizeUpstreamID(low)
			if slug != "" {
				out[slug] = true
			}
		}
	}
	return out
}

func matchesEnabledUpstreamKey(rawKey string, enabledKeys map[string]bool) bool {
	if len(enabledKeys) == 0 {
		return false
	}
	low := strings.ToLower(strings.TrimSpace(rawKey))
	if enabledKeys[low] {
		return true
	}
	slug, _ := SanitizeUpstreamID(rawKey)
	return enabledKeys[slug]
}
