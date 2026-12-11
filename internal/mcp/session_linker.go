package mcp

import (
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// AgentSessionCandidate 描述监测引擎采集到的单条编程代理会话候选，供本地 MCP 网关做关联匹配。
type AgentSessionCandidate struct {
	SessionID       string
	Agent           string
	DisplayName     string
	State           apitypes.SessionState
	Cwd             string
	ParentSessionID string
	OwnerPID        int
	UpdatedAt       time.Time
	StartedAt       *time.Time
}

// SessionLinkRequest 汇总来自 MCP 网关握手或工具调用的关联线索。
type SessionLinkRequest struct {
	ExplicitSessionID string
	ClientKind        string
	ClientName        string
	ProjectRoot       string
	ToolArgPaths      []string
	PeerPID           int
	PeerAncestors     []int
}

// SessionLinkResult 描述单次分层保守关联匹配的结果；SessionID 为空表示无明确唯一命中。
type SessionLinkResult struct {
	SessionID  string
	Name       string
	State      string
	Agent      string
	Cwd        string
	Confidence string // exact | inferred
	Reason     string // explicit | pid | path | working | unique_active
}

// MatchAgentSession 执行分层保守关联匹配：
// 0. 显式传入 agent_session_id -> exact
// 1. 回环 TCP 端口反查 PID/父进程链匹配 OwnerPID -> 唯一命中返回 exact，多候选收窄
// 2. 工具参数路径 / 绑定项目根目录匹配 Session.Cwd（最长前缀优先）-> 唯一命中返回 exact，多候选收窄
// 3. 同客户端当前处于 working（或无 working 时 confirm）的会话 -> 唯一命中返回 inferred，多候选不硬猜
// 4. 同客户端当前唯一活跃会话 -> inferred，否则返回空避免误绑
func MatchAgentSession(req SessionLinkRequest, candidates []AgentSessionCandidate) SessionLinkResult {
	explicitID := strings.TrimSpace(req.ExplicitSessionID)
	if explicitID != "" {
		for _, c := range candidates {
			if strings.TrimSpace(c.SessionID) == explicitID {
				return resultFromCandidate(c, apitypes.MCPLinkConfidenceExact, "explicit")
			}
		}
		// 即使该显式会话尚未进入活跃快照，也保留调用方显式指定的归属 ID
		return SessionLinkResult{
			SessionID:  explicitID,
			Confidence: apitypes.MCPLinkConfidenceExact,
			Reason:     "explicit",
		}
	}

	if len(candidates) == 0 {
		return SessionLinkResult{}
	}

	// 仅在根会话集合中自动匹配，避免“1 个主会话 + 其折叠子代理”被误判为多候选歧义。
	roots := make([]AgentSessionCandidate, 0, len(candidates))
	for _, c := range candidates {
		if strings.TrimSpace(c.SessionID) == "" {
			continue
		}
		if strings.TrimSpace(c.ParentSessionID) != "" {
			continue
		}
		roots = append(roots, c)
	}
	if len(roots) == 0 {
		return SessionLinkResult{}
	}

	agentSlug := resolveRequestedMonitorAgentSlug(req.ClientKind, req.ClientName)
	pool := roots
	if agentSlug != "" {
		sameAgent := make([]AgentSessionCandidate, 0, len(roots))
		for _, c := range roots {
			if CanonicalMonitorAgentSlug(c.Agent) == agentSlug {
				sameAgent = append(sameAgent, c)
			}
		}
		pool = sameAgent
		if len(pool) == 0 {
			return SessionLinkResult{}
		}
	}

	// Tier 1: 本地回环端口反查 PID / 父进程链匹配宿主 OwnerPID。
	// 若已拿到连接进程链，则排除已知 OwnerPID 明确不匹配的候选，防止旧进程或其他窗口的连接落入兜底误绑。
	pidMismatchedAll := false
	if pidSet := buildPIDSet(req.PeerPID, req.PeerAncestors); len(pidSet) > 0 {
		pidHits := make([]AgentSessionCandidate, 0, len(pool))
		unknownPID := make([]AgentSessionCandidate, 0, len(pool))
		for _, c := range pool {
			if c.OwnerPID > 1 {
				if _, ok := pidSet[c.OwnerPID]; ok {
					pidHits = append(pidHits, c)
				}
			} else {
				unknownPID = append(unknownPID, c)
			}
		}
		if len(pidHits) == 1 {
			return resultFromCandidate(pidHits[0], apitypes.MCPLinkConfidenceExact, "pid")
		}
		if len(pidHits) > 1 {
			pool = pidHits
		} else if len(unknownPID) > 0 {
			pool = unknownPID
		} else {
			pidMismatchedAll = true
		}
	}

	// Tier 2a: 工具调用参数中携带的路径线索
	if len(req.ToolArgPaths) > 0 {
		if hits := matchCandidatesByPaths(pool, req.ToolArgPaths, false); len(hits) == 1 {
			return resultFromCandidate(hits[0], apitypes.MCPLinkConfidenceExact, "path")
		} else if len(hits) > 1 {
			pool = hits
			pidMismatchedAll = false
		}
	}

	// 若连接与全部候选均带有明确 PID 且完全无交集，不再落入项目根/唯一活跃等宽泛兜底。
	if pidMismatchedAll {
		return SessionLinkResult{}
	}

	// Tier 2b: 已绑定项目的本机工作区根目录
	if root := strings.TrimSpace(req.ProjectRoot); root != "" {
		if hits := matchCandidatesByPaths(pool, []string{root}, true); len(hits) == 1 {
			return resultFromCandidate(hits[0], apitypes.MCPLinkConfidenceExact, "path")
		} else if len(hits) > 1 {
			pool = hits
		}
	}

	// 未知客户端标识绝不跨代理做模糊状态猜测
	if agentSlug == "" {
		return SessionLinkResult{}
	}

	// Tier 3: 同客户端当前正在 working 的唯一会话（其次 confirm）；多候选并存时直接留空不硬猜
	working := filterByState(pool, apitypes.StateWorking)
	if len(working) == 1 {
		return resultFromCandidate(working[0], apitypes.MCPLinkConfidenceInferred, "working")
	}
	if len(working) > 1 {
		return SessionLinkResult{}
	}

	confirm := filterByState(pool, apitypes.StateConfirm)
	if len(confirm) == 1 {
		return resultFromCandidate(confirm[0], apitypes.MCPLinkConfidenceInferred, "working")
	}
	if len(confirm) > 1 {
		return SessionLinkResult{}
	}

	// Tier 4: 当前同客户端仅存在唯一一条活跃监控会话
	if len(pool) == 1 {
		return resultFromCandidate(pool[0], apitypes.MCPLinkConfidenceInferred, "unique_active")
	}

	return SessionLinkResult{}
}

func resolveRequestedMonitorAgentSlug(clientKind, clientName string) string {
	if s := CanonicalMonitorAgentSlug(clientKind); s != "" {
		return s
	}
	return CanonicalMonitorAgentSlug(clientName)
}

func resultFromCandidate(c AgentSessionCandidate, confidence, reason string) SessionLinkResult {
	name := strings.TrimSpace(c.DisplayName)
	if name == "" && strings.TrimSpace(c.Cwd) != "" {
		name = filepath.Base(strings.TrimRight(strings.TrimSpace(c.Cwd), `/\`))
	}
	return SessionLinkResult{
		SessionID:  strings.TrimSpace(c.SessionID),
		Name:       name,
		State:      string(c.State),
		Agent:      strings.TrimSpace(c.Agent),
		Cwd:        strings.TrimSpace(c.Cwd),
		Confidence: confidence,
		Reason:     reason,
	}
}

func buildPIDSet(peerPID int, ancestors []int) map[int]struct{} {
	if peerPID <= 1 && len(ancestors) == 0 {
		return nil
	}
	set := make(map[int]struct{}, len(ancestors)+1)
	if peerPID > 1 {
		set[peerPID] = struct{}{}
	}
	for _, p := range ancestors {
		if p > 1 {
			set[p] = struct{}{}
		}
	}
	if len(set) == 0 {
		return nil
	}
	return set
}

func filterByState(pool []AgentSessionCandidate, state apitypes.SessionState) []AgentSessionCandidate {
	var out []AgentSessionCandidate
	for _, c := range pool {
		if c.State == state {
			out = append(out, c)
		}
	}
	return out
}

// matchCandidatesByPaths 按最长目录前缀匹配候选会话的工作目录。
// allowReverse=true 时允许会话 cwd 位于传入项目根之下（适用于 ProjectRoot 匹配子目录会话）。
func matchCandidatesByPaths(pool []AgentSessionCandidate, rawPaths []string, allowReverse bool) []AgentSessionCandidate {
	normPaths := make([]string, 0, len(rawPaths))
	for _, rp := range rawPaths {
		if np := normalizeFSPathForMatch(rp); np != "" {
			normPaths = append(normPaths, np)
		}
	}
	if len(normPaths) == 0 {
		return nil
	}

	bestScore := 0
	var best []AgentSessionCandidate
	for _, c := range pool {
		cwd := normalizeFSPathForMatch(c.Cwd)
		if cwd == "" {
			continue
		}
		candScore := 0
		for _, p := range normPaths {
			score := pathMatchScore(p, cwd, allowReverse)
			if score > candScore {
				candScore = score
			}
		}
		if candScore <= 0 {
			continue
		}
		if candScore > bestScore {
			bestScore = candScore
			best = best[:0]
			best = append(best, c)
		} else if candScore == bestScore {
			best = append(best, c)
		}
	}
	return best
}

func pathMatchScore(targetPath, sessionCwd string, allowReverse bool) int {
	if targetPath == sessionCwd {
		return len(sessionCwd) + 10000
	}
	if isSubPathNormalized(targetPath, sessionCwd) {
		return len(sessionCwd)
	}
	if allowReverse && isSubPathNormalized(sessionCwd, targetPath) {
		return len(targetPath)
	}
	return 0
}

func isSubPathNormalized(child, parent string) bool {
	if parent == "/" {
		return strings.HasPrefix(child, "/")
	}
	if !strings.HasPrefix(child, parent) {
		return false
	}
	return len(child) > len(parent) && child[len(parent)] == '/'
}

func normalizeFSPathForMatch(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	lower := strings.ToLower(s)
	if strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "file://") {
		return ""
	}
	// 统一为正斜杠便于跨平台（含 Windows 盘符与 UNC 路径）一致比较
	isWinDrive := len(s) >= 2 && ((s[0] >= 'a' && s[0] <= 'z') || (s[0] >= 'A' && s[0] <= 'Z')) && s[1] == ':'
	isUnixAbs := strings.HasPrefix(s, "/")
	isUNC := strings.HasPrefix(s, `\\`)
	if !isUnixAbs && !isWinDrive && !isUNC {
		return ""
	}
	s = strings.ReplaceAll(s, `\`, "/")
	for strings.Contains(s, "//") && !isUNC {
		s = strings.ReplaceAll(s, "//", "/")
	}
	if len(s) > 1 {
		s = strings.TrimRight(s, "/")
	}
	if runtime.GOOS == "windows" || isWinDrive || isUNC {
		s = strings.ToLower(s)
	}
	return s
}

var pathArgKeys = map[string]struct{}{
	"cwd":            {},
	"workdir":        {},
	"working_dir":    {},
	"workingdir":     {},
	"project_path":   {},
	"projectpath":    {},
	"project_root":   {},
	"projectroot":    {},
	"workspace":      {},
	"workspace_path": {},
	"workspacepath":  {},
	"workspace_root": {},
	"workspaceroot":  {},
	"root":           {},
	"root_path":      {},
	"rootpath":       {},
	"repo":           {},
	"repo_path":      {},
	"repopath":       {},
	"path":           {},
	"file_path":      {},
	"filepath":       {},
	"target_file":    {},
	"targetfile":     {},
	"absolute_path":  {},
	"absolutepath":   {},
	"dir":            {},
	"directory":      {},
	"directory_path": {},
	"directorypath":  {},
	"search_path":    {},
	"searchpath":     {},
	"folder":         {},
}

// ExtractPathsFromToolArgs 从工具调用参数中提取顶层及一层嵌套的本机绝对路径线索，用于辅助关联监控会话。
func ExtractPathsFromToolArgs(args map[string]any) []string {
	if len(args) == 0 {
		return nil
	}
	var out []string
	seen := make(map[string]struct{}, 4)
	collect := func(m map[string]any) {
		for k, v := range m {
			key := strings.ToLower(strings.TrimSpace(k))
			if _, ok := pathArgKeys[key]; !ok {
				continue
			}
			switch val := v.(type) {
			case string:
				if np := normalizeFSPathForMatch(val); np != "" {
					if _, dup := seen[np]; !dup {
						seen[np] = struct{}{}
						out = append(out, val)
					}
				}
			case []any:
				for _, item := range val {
					if s, ok := item.(string); ok {
						if np := normalizeFSPathForMatch(s); np != "" {
							if _, dup := seen[np]; !dup {
								seen[np] = struct{}{}
								out = append(out, s)
							}
						}
					}
				}
			}
		}
	}
	collect(args)
	for _, v := range args {
		switch sub := v.(type) {
		case map[string]any:
			collect(sub)
		case []any:
			for _, item := range sub {
				if subMap, ok := item.(map[string]any); ok {
					collect(subMap)
				}
			}
		}
	}
	return out
}
