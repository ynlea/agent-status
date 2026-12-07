package monitor

import (
	"math"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	// 单张内联图片或 base64 数据块的保守估算词元数，防止把原始编码字节误算成数十万词元。
	estimatedImageTokens = 1000
	// 默认只对近期活跃会话生成上下文快照，避免冷启动重扫大量历史归档正文。
	contextSnapshotActiveWindow = 7 * 24 * time.Hour
	// 单条会话文件跳过超大历史文件阈值，确保监测端低内存占用。
	maxContextScanBytes = 64 * 1024 * 1024
)

// estimateTextTokens 用轻量双语启发式估算文本词元数（纯本机计算，不保留原文）。
// ASCII 字符约 4 字符 ≈ 1 词元；CJK 及其他非 ASCII 字符约 1 字符 ≈ 1.5 词元。
func estimateTextTokens(s string) int64 {
	if s == "" {
		return 0
	}
	trimmed := strings.TrimSpace(s)
	if trimmed == "" {
		return 0
	}
	// 识别数据 URI 或超长连续 base64 编码图片，避免按纯文本暴涨。
	if strings.HasPrefix(trimmed, "data:image/") && len(trimmed) > 256 {
		return estimatedImageTokens
	}
	var ascii, nonASCII int64
	for i := 0; i < len(trimmed); {
		b := trimmed[i]
		if b < utf8.RuneSelf {
			ascii++
			i++
		} else {
			_, size := utf8.DecodeRuneInString(trimmed[i:])
			if size <= 0 {
				size = 1
			}
			nonASCII++
			i += size
		}
	}
	est := (ascii+3)/4 + (nonASCII*3+1)/2
	if est <= 0 {
		return 1
	}
	return est
}

// estimateAnyTokens 递归估算 JSON 结构（字符串、数组、对象）的词元数，自动折叠图片 base64 载荷。
func estimateAnyTokens(v interface{}) int64 {
	return estimateAnyTokensDepth(v, 0)
}

func estimateAnyTokensDepth(v interface{}, depth int) int64 {
	if v == nil || depth > 12 {
		return 0
	}
	switch x := v.(type) {
	case string:
		return estimateTextTokens(x)
	case []interface{}:
		var sum int64
		for _, item := range x {
			sum += estimateAnyTokensDepth(item, depth+1)
		}
		return sum
	case map[string]interface{}:
		// 图片块统一按固定保守词元估算，避免把 base64 数据算爆。
		typ := strings.ToLower(strField(x, "type"))
		if typ == "image" || typ == "image_url" || typ == "input_image" {
			return estimatedImageTokens
		}
		if _, hasInline := x["inlineData"]; hasInline {
			return estimatedImageTokens
		}
		if _, hasInlineSnake := x["inline_data"]; hasInlineSnake {
			return estimatedImageTokens
		}
		var sum int64
		for k, val := range x {
			lk := strings.ToLower(k)
			if lk == "data" && len(strField(x, k)) > 1024 && (strings.Contains(strings.ToLower(strField(x, "media_type")), "image") || strings.Contains(strings.ToLower(strField(x, "mimeType")), "image")) {
				sum += estimatedImageTokens
				continue
			}
			if lk == "signature" || lk == "encrypted_content" || lk == "thoughtsignature" {
				continue
			}
			sum += estimateAnyTokensDepth(val, depth+1)
		}
		return sum
	case float64, int64, int, bool:
		return 1
	default:
		return 0
	}
}

// isMCPToolName 判断工具名是否属于 MCP 外部工具。
func isMCPToolName(name string) bool {
	s := strings.ToLower(strings.TrimSpace(name))
	if s == "" {
		return false
	}
	return strings.HasPrefix(s, "mcp__") ||
		strings.HasPrefix(s, "mcp_") ||
		strings.HasPrefix(s, "mcp-") ||
		strings.HasPrefix(s, "mcp/") ||
		s == "call_mcp_tool" ||
		s == "list_resources" ||
		s == "read_resource"
}

// isSubagentToolName 判断工具名是否属于子代理调度或消息通信类工具。
func isSubagentToolName(name string) bool {
	s := strings.ToLower(strings.TrimSpace(name))
	switch s {
	case "agent", "task", "invoke_subagent", "spawn_agent", "subagent", "subagent_fork",
		"send_message", "wait_agent", "delegate", "delegate_task", "run_workflow", "swarm":
		return true
	default:
		return strings.Contains(s, "subagent")
	}
}

// isSkillToolName 判断工具名是否属于技能加载工具。
func isSkillToolName(name string) bool {
	s := strings.ToLower(strings.TrimSpace(name))
	return s == "skill" || s == "skills" || s == "load_skill" || s == "use_skill"
}

// contextBucketAcc 累积单会话最新有效窗口内各语义分类的估算词元数。
type contextBucketAcc struct {
	toolResults       int64
	assistantReplies  int64
	subagentNotices   int64
	systemTools       int64
	userRules         int64
	systemPrompt      int64
	compactionSummary int64
	skills            int64
	mcpTools          int64
	userMessages      int64
	systemOverhead    int64
}

// resetForCompaction 在遇到压缩边界时清空历史对话桶，保留常驻系统配置桶并写入新压缩摘要。
func (a *contextBucketAcc) resetForCompaction(summaryTokens int64) {
	a.toolResults = 0
	a.assistantReplies = 0
	a.subagentNotices = 0
	a.userMessages = 0
	a.compactionSummary = maxZero(summaryTokens)
}

func (a *contextBucketAcc) addToolTokens(toolName string, tokens int64) {
	if tokens <= 0 {
		return
	}
	switch {
	case isMCPToolName(toolName):
		a.mcpTools += tokens
	case isSubagentToolName(toolName):
		a.subagentNotices += tokens
	case isSkillToolName(toolName):
		a.skills += tokens
	default:
		a.toolResults += tokens
	}
}

func (a *contextBucketAcc) total() int64 {
	return a.toolResults + a.assistantReplies + a.subagentNotices +
		a.systemTools + a.userRules + a.systemPrompt +
		a.compactionSummary + a.skills + a.mcpTools +
		a.userMessages + a.systemOverhead
}

// reconcileContextBreakdown 用接口实报总输入词元 anchor 校准本地估算桶。
// - 当估算总和 < anchor 且 residualToOverhead=true 时，差额诚实归入 SystemOverhead（不虚构细分项）；
// - 当估算总和 > anchor 时，按比例缩放所有估算桶以严格对齐实报总占用；
// - 当 anchor == 0（如 Hermes 缺少逐次实报基线）时，保留纯估算结果。
func reconcileContextBreakdown(
	acc contextBucketAcc,
	anchorPromptTokens int64,
	residualToOverhead bool,
	meta apitypes.SessionContextBreakdown,
) (apitypes.SessionContextBreakdown, bool) {
	out := meta
	out.ToolResults = maxZero(acc.toolResults)
	out.AssistantReplies = maxZero(acc.assistantReplies)
	out.SubagentNotices = maxZero(acc.subagentNotices)
	out.SystemTools = maxZero(acc.systemTools)
	out.UserRules = maxZero(acc.userRules)
	out.SystemPrompt = maxZero(acc.systemPrompt)
	out.CompactionSummary = maxZero(acc.compactionSummary)
	out.Skills = maxZero(acc.skills)
	out.MCPTools = maxZero(acc.mcpTools)
	out.UserMessages = maxZero(acc.userMessages)
	out.SystemOverhead = maxZero(acc.systemOverhead)

	rawSum := out.TotalBucketTokens()
	if anchorPromptTokens > 0 {
		out.ContextUsed = anchorPromptTokens
		if rawSum == 0 {
			out.SystemOverhead = anchorPromptTokens
		} else if rawSum < anchorPromptTokens {
			diff := anchorPromptTokens - rawSum
			if residualToOverhead {
				out.SystemOverhead += diff
			} else {
				scaleBucketsToTarget(&out, anchorPromptTokens)
			}
		} else if rawSum > anchorPromptTokens {
			scaleBucketsToTarget(&out, anchorPromptTokens)
		}
	} else {
		out.ContextUsed = rawSum
	}
	if out.ContextUsed <= 0 || out.TotalBucketTokens() <= 0 {
		return apitypes.SessionContextBreakdown{}, false
	}
	if out.Source == "" {
		out.Source = apitypes.ContextBreakdownEstimated
	}
	return out, true
}

func scaleBucketsToTarget(b *apitypes.SessionContextBreakdown, target int64) {
	if b == nil || target <= 0 {
		return
	}
	ptrs := []*int64{
		&b.ToolResults,
		&b.AssistantReplies,
		&b.SubagentNotices,
		&b.SystemTools,
		&b.UserRules,
		&b.SystemPrompt,
		&b.CompactionSummary,
		&b.Skills,
		&b.MCPTools,
		&b.UserMessages,
		&b.SystemOverhead,
	}
	var sum int64
	for _, p := range ptrs {
		sum += *p
	}
	if sum <= 0 {
		return
	}
	scale := float64(target) / float64(sum)
	var scaledSum int64
	maxIdx := -1
	var maxVal int64
	for i, p := range ptrs {
		if *p <= 0 {
			continue
		}
		v := int64(math.Round(float64(*p) * scale))
		if v == 0 {
			v = 1
		}
		*p = v
		scaledSum += v
		if v > maxVal {
			maxVal = v
			maxIdx = i
		}
	}
	if maxIdx >= 0 && scaledSum != target {
		diff := target - scaledSum
		if *ptrs[maxIdx]+diff >= 0 {
			*ptrs[maxIdx] += diff
		}
	}
}

// isSubagentNotificationText 识别注入到用户消息中的子代理通知或后台任务回执文本。
func isSubagentNotificationText(s string) bool {
	if len(s) == 0 {
		return false
	}
	head := s
	if len(head) > 240 {
		head = head[:240]
	}
	low := strings.ToLower(head)
	return strings.Contains(low, "<task-notification>") ||
		strings.Contains(low, "subagent") && (strings.Contains(low, "completed") || strings.Contains(low, "notification") || strings.Contains(low, "message from")) ||
		strings.Contains(low, "async_delegation_complete") ||
		strings.Contains(low, "background_notification")
}

// isInjectedRulesText 识别用户/开发者消息中注入的规则文件（AGENTS.md / CLAUDE.md / GEMINI.md / <user_rules>）。
func isInjectedRulesText(s string) bool {
	if len(s) == 0 {
		return false
	}
	head := s
	if len(head) > 300 {
		head = head[:300]
	}
	low := strings.ToLower(head)
	return strings.Contains(low, "<user_rules>") ||
		strings.Contains(low, "# agents.md") ||
		strings.Contains(low, "agents.md instructions") ||
		strings.Contains(low, "# claude.md") ||
		strings.Contains(low, "contents of ") && (strings.Contains(low, "claude.md") || strings.Contains(low, "agents.md") || strings.Contains(low, "gemini.md"))
}
