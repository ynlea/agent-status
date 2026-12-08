package mcp

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func buildNestedObjectSchema(depth int) json.RawMessage {
	current := map[string]any{
		"type":        "string",
		"description": "leaf value",
	}
	for level := depth - 1; level >= 0; level-- {
		current = map[string]any{
			"type":                     "object",
			fmt.Sprintf("level_%d", level): current,
		}
	}
	b, _ := json.Marshal(current)
	return json.RawMessage(b)
}

// TestTokenEstimatorZevanGoldenVectors 验证 7 组 Zevan 黄金快照测试向量与期望值完全一致。
func TestTokenEstimatorZevanGoldenVectors(t *testing.T) {
	cases := []struct {
		name       string
		schema     json.RawMessage
		wantSchema int
		wantTool   int
	}{
		{
			name:       "empty_object",
			schema:     json.RawMessage(`{}`),
			wantSchema: 1,
			wantTool:   23,
		},
		{
			name: "simple_query",
			schema: json.RawMessage(`{
				"type": "object",
				"properties": {
					"query": { "type": "string", "description": "Search query keyword" }
				},
				"required": ["query"]
			}`),
			wantSchema: 43,
			wantTool:   65,
		},
		{
			name: "cjk_and_scalars",
			schema: json.RawMessage(`{
				"type": "object",
				"properties": {
					"keyword": { "type": "string", "description": "按关键词检索项目文档与配置" },
					"limit": { "type": "integer", "minimum": 1, "maximum": 100, "default": 20 },
					"offset": { "type": "integer", "minimum": -50, "default": 0 },
					"ratio": { "type": "number", "default": 0.75 },
					"includeArchived": { "type": "boolean", "default": false },
					"cursor": { "type": ["string", "null"], "default": null }
				},
				"required": ["keyword"]
			}`),
			wantSchema: 158,
			wantTool:   180,
		},
		{
			name: "nested_array_and_oneof",
			schema: json.RawMessage(`{
				"type": "object",
				"properties": {
					"filters": {
						"type": "array",
						"items": {
							"oneOf": [
								{
									"type": "object",
									"properties": {
										"field": { "type": "string" },
										"values": { "type": "array", "items": { "type": "string" } }
									},
									"required": ["field", "values"]
								},
								{
									"type": "object",
									"properties": {
										"since": { "type": "integer" },
										"until": { "type": "integer" }
									}
								}
							]
						}
					}
				}
			}`),
			wantSchema: 121,
			wantTool:   151,
		},
		{
			name: "git_pr_tool",
			schema: json.RawMessage(`{
				"type": "object",
				"properties": {
					"owner": { "type": "string", "description": "Repository owner" },
					"repo": { "type": "string", "description": "Repository name" },
					"title": { "type": "string", "description": "Pull request title" },
					"body": { "type": "string", "description": "Pull request markdown body" },
					"head": { "type": "string", "description": "Source branch name" },
					"base": { "type": "string", "description": "Target branch name" },
					"draft": { "type": "boolean", "default": false },
					"labels": { "type": "array", "items": { "type": "string" } }
				},
				"required": ["owner", "repo", "title", "head", "base"]
			}`),
			wantSchema: 194,
			wantTool:   214,
		},
		{
			name:       "depth_32_boundary",
			schema:     buildNestedObjectSchema(32),
			wantSchema: 389,
			wantTool:   413,
		},
		{
			name:       "depth_64_overflow",
			schema:     buildNestedObjectSchema(64),
			wantSchema: 389,
			wantTool:   413,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			gotSchema := EstimateSchemaTokens(tc.schema)
			if gotSchema != tc.wantSchema {
				t.Errorf("EstimateSchemaTokens(%s) = %d, want %d", tc.name, gotSchema, tc.wantSchema)
			}
			gotTool := EstimateToolTokens("srv__"+tc.name, "Tool for "+tc.name, tc.schema)
			if gotTool != tc.wantTool {
				t.Errorf("EstimateToolTokens(%s) = %d, want %d", tc.name, gotTool, tc.wantTool)
			}
		})
	}
}

func TestFormatExposedToolNameBudgetAndUTF8(t *testing.T) {
	// 未超预算保持原样
	if got := FormatExposedToolName("github", "list_issues", 52); got != "github__list_issues" {
		t.Fatalf("unexpected short name: %q", got)
	}

	// 超预算时确定性 SHA-256 截断且长度不超过预算
	longSuffix := "very_long_repository_pull_request_review_comment_list_tool_name"
	a := FormatExposedToolName("github", longSuffix, 40)
	b := FormatExposedToolName("github", longSuffix, 40)
	if a != b {
		t.Fatalf("truncation not deterministic: %q != %q", a, b)
	}
	if len(a) > 40 {
		t.Fatalf("len(%q) = %d > 40", a, len(a))
	}
	if !strings.HasPrefix(a, "github__") {
		t.Fatalf("expected prefix github__, got %q", a)
	}

	// 两个共同长前缀的工具截断后因全称哈希不同不会碰撞
	c := FormatExposedToolName("github", longSuffix+"_v2", 40)
	if a == c {
		t.Fatalf("expected distinct hashes for distinct long suffixes, both gave %q", a)
	}

	// 多字节 UTF-8 截断不能产生非法 UTF-8 序列
	utfName := FormatExposedToolName("srv", "查询项目文档配置清单列表接口名称超长测试", 32)
	if len(utfName) > 32 || !utf8.ValidString(utfName) {
		t.Fatalf("invalid utf8 truncation: len=%d valid=%v val=%q", len(utfName), utf8.ValidString(utfName), utfName)
	}
}

func TestToolFiltersAndProjectDisable(t *testing.T) {
	rules := apitypes.MCPToolFilterRules{
		Allow: []string{"read_*", "list_*"},
		Deny:  []string{"read_secret*"},
	}
	if !IsToolAllowed(rules, "read_file") {
		t.Fatal("expected read_file allowed")
	}
	if IsToolAllowed(rules, "read_secret_key") {
		t.Fatal("expected deny to override allow")
	}
	if IsToolAllowed(rules, "write_file") {
		t.Fatal("expected write_file blocked by allow list")
	}

	proj := &apitypes.MCPProject{
		ID:            "demo",
		DisabledTools: []string{"db::drop_table", "db__truncate"},
	}
	// 全局上游不受项目 disabled_tools 影响
	if IsProjectToolDisabled(proj, apitypes.MCPScopeGlobal, "db", "drop_table", "db__drop_table", "db__drop_table") {
		t.Fatal("project disabled_tools must never disable global upstream tools")
	}
	if !IsProjectToolDisabled(proj, "demo", "db", "drop_table", "db__drop_table", "db__drop_table") {
		t.Fatal("expected project tool drop_table disabled via upstream::tool")
	}
	if !IsProjectToolDisabled(proj, "demo", "db", "truncate", "db__truncate", "db__trunc") {
		t.Fatal("expected project tool disabled via origExposedName")
	}
}

func TestToolOverridesPrecedenceAndConflicts(t *testing.T) {
	overrides := []apitypes.MCPToolOverride{
		{
			ServiceID:        "global/github",
			OriginalToolName: "create_pull_request",
			ScopeType:        apitypes.MCPOverrideScopeDefault,
			AliasSuffix:      "create_pr",
			Description:      "Default PR desc",
		},
		{
			ServiceID:        "global/github",
			OriginalToolName: "create_pull_request",
			ScopeType:        apitypes.MCPOverrideScopeClient,
			ScopeID:          "claude-code",
			Description:      "Claude specific PR desc",
		},
	}

	// 字段独立合并：client 只覆写 description，alias 仍回落 default
	res := ResolveToolOverride(
		"global/github", apitypes.MCPScopeGlobal, "github",
		"create_pull_request", "Upstream desc", "claude code",
		52, overrides, json.RawMessage(`{"type":"object"}`),
	)
	if res.EffectiveName != "github__create_pr" {
		t.Fatalf("EffectiveName = %q, want github__create_pr", res.EffectiveName)
	}
	if res.EffectiveDescription != "Claude specific PR desc" {
		t.Fatalf("EffectiveDescription = %q", res.EffectiveDescription)
	}
	if res.AliasSource != apitypes.MCPOverrideSourceDefault || res.DescriptionSource != apitypes.MCPOverrideSourceClient || res.OverrideSource != apitypes.MCPOverrideSourceClient {
		t.Fatalf("unexpected sources: alias=%s desc=%s overall=%s", res.AliasSource, res.DescriptionSource, res.OverrideSource)
	}

	// 别名冲突检测
	conflicting := []apitypes.MCPToolOverride{
		{
			ServiceID:        "global/github",
			OriginalToolName: "list_prs",
			ScopeType:        apitypes.MCPOverrideScopeDefault,
			AliasSuffix:      "search",
		},
		{
			ServiceID:        "global/github",
			OriginalToolName: "search_issues",
			ScopeType:        apitypes.MCPOverrideScopeDefault,
			AliasSuffix:      "search",
		},
	}
	if err := ValidateToolOverrideConflicts("global/github", apitypes.MCPScopeGlobal, "github", []string{"list_prs", "search_issues"}, conflicting, 52); err == nil {
		t.Fatal("expected conflict error for duplicate alias_suffix")
	}

	// 保留元工具碰撞检测
	metaCollide := []apitypes.MCPToolOverride{
		{
			ServiceID:        "global/qingya",
			OriginalToolName: "switch",
			ScopeType:        apitypes.MCPOverrideScopeDefault,
			AliasSuffix:      "use_project",
		},
	}
	if err := ValidateToolOverrideConflicts("global/qingya", apitypes.MCPScopeGlobal, "qingya", []string{"switch"}, metaCollide, 52); err == nil {
		t.Fatal("expected conflict error for colliding with qingya__use_project")
	}
}

func TestCanonicalizeJSONAndScopedParsers(t *testing.T) {
	raw := json.RawMessage(`{"z":1,"a":{"d":true,"b":[3,1,2]}}`)
	got := string(CanonicalizeJSON(raw))
	want := `{"a":{"b":[3,1,2],"d":true},"z":1}`
	if got != want {
		t.Fatalf("CanonicalizeJSON = %s, want %s", got, want)
	}

	if up, u, ok := ParseScopedResourceURI("qingya://docs/guide/intro.md"); !ok || up != "docs" || u != "guide/intro.md" {
		t.Fatalf("ParseScopedResourceURI failed: %v %q %q", ok, up, u)
	}
	if up, u, ok := ParseScopedResourceURI("fs::file:///etc/hosts"); !ok || up != "fs" || u != "file:///etc/hosts" {
		t.Fatalf("ParseScopedResourceURI :: failed: %v %q %q", ok, up, u)
	}
	if up, p, ok := ParseScopedPromptName("git__commit_msg"); !ok || up != "git" || p != "commit_msg" {
		t.Fatalf("ParseScopedPromptName failed: %v %q %q", ok, up, p)
	}
}
