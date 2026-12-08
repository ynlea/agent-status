package mcpclients

import (
	"strings"
	"testing"
)

func TestAll7EntryDialectsGoldenOutputs(t *testing.T) {
	const (
		url   = "http://127.0.0.1:18790/mcp?project=alpha&mode=auto"
		token = "qy_ent_0123456789abcdef0123456789abcdef"
	)

	golden := map[string]string{
		// Dialect 1: TypeHttpUrl (mcpServers / servers / mcp.servers)
		"claude-code": `{
  "mcpServers": {
    "qingya": {
      "type": "http",
      "url": "http://127.0.0.1:18790/mcp?project=alpha&mode=auto",
      "headers": {
        "Authorization": "Bearer qy_ent_0123456789abcdef0123456789abcdef"
      }
    }
  }
}
`,
		"vscode": `{
  "servers": {
    "qingya": {
      "type": "http",
      "url": "http://127.0.0.1:18790/mcp?project=alpha&mode=auto",
      "headers": {
        "Authorization": "Bearer qy_ent_0123456789abcdef0123456789abcdef"
      }
    }
  }
}
`,
		"zcode": `{
  "mcp": {
    "servers": {
      "qingya": {
        "type": "http",
        "url": "http://127.0.0.1:18790/mcp?project=alpha&mode=auto",
        "headers": {
          "Authorization": "Bearer qy_ent_0123456789abcdef0123456789abcdef"
        }
      }
    }
  }
}
`,
		// Dialect 2: BareUrl
		"cursor": `{
  "mcpServers": {
    "qingya": {
      "url": "http://127.0.0.1:18790/mcp?project=alpha&mode=auto",
      "headers": {
        "Authorization": "Bearer qy_ent_0123456789abcdef0123456789abcdef"
      }
    }
  }
}
`,
		// Dialect 3: ServerUrl
		"antigravity": `{
  "mcpServers": {
    "qingya": {
      "serverUrl": "http://127.0.0.1:18790/mcp?project=alpha&mode=auto",
      "headers": {
        "Authorization": "Bearer qy_ent_0123456789abcdef0123456789abcdef"
      }
    }
  }
}
`,
		"windsurf": `{
  "mcpServers": {
    "qingya": {
      "serverUrl": "http://127.0.0.1:18790/mcp?project=alpha&mode=auto",
      "headers": {
        "Authorization": "Bearer qy_ent_0123456789abcdef0123456789abcdef"
      }
    }
  }
}
`,
		// Dialect 4: HttpUrl
		"gemini-cli": `{
  "mcpServers": {
    "qingya": {
      "httpUrl": "http://127.0.0.1:18790/mcp?project=alpha&mode=auto",
      "headers": {
        "Authorization": "Bearer qy_ent_0123456789abcdef0123456789abcdef"
      }
    }
  }
}
`,
		// Dialect 5: OpenCodeRemote
		"opencode": `{
  "mcp": {
    "qingya": {
      "type": "remote",
      "url": "http://127.0.0.1:18790/mcp?project=alpha&mode=auto",
      "headers": {
        "Authorization": "Bearer qy_ent_0123456789abcdef0123456789abcdef"
      },
      "enabled": true
    }
  }
}
`,
		// Dialect 6: KimiHttp
		"kimi": `{
  "mcpServers": {
    "qingya": {
      "url": "http://127.0.0.1:18790/mcp?project=alpha&mode=auto",
      "transport": "http",
      "headers": {
        "Authorization": "Bearer qy_ent_0123456789abcdef0123456789abcdef"
      }
    }
  }
}
`,
		// Dialect 7: CodexToml
		"codex": `[mcp_servers.qingya]
url = "http://127.0.0.1:18790/mcp?project=alpha&mode=auto"
http_headers = { Authorization = "Bearer qy_ent_0123456789abcdef0123456789abcdef" }
`,
	}

	// 验证全部 16 个预设都能正确生成且关键黄金输出逐字节一致
	for _, spec := range SupportedPresets() {
		t.Run(spec.ID, func(t *testing.T) {
			res, err := MergeClientConfig(spec, nil, false, MergeOptions{
				MCPURL: url,
				Token:  token,
			})
			if err != nil {
				t.Fatalf("MergeClientConfig(%s) error: %v", spec.ID, err)
			}
			if res.ServerKey != "qingya" {
				t.Errorf("default ServerKey = %q, want qingya", res.ServerKey)
			}
			if res.Unchanged {
				t.Errorf("expected Unchanged=false for new file")
			}
			got := string(res.NextBytes)
			if strings.Contains(got, `\u0026`) {
				t.Fatalf("URL ampersand must not be HTML-escaped: %s", got)
			}
			if want, ok := golden[spec.ID]; ok {
				if got != want {
					t.Fatalf("golden mismatch for %s:\ngot:\n%s\nwant:\n%s", spec.ID, got, want)
				}
			}

			// 幂等性验证：二次合并相同参数必须 unchanged=true
			res2, err := MergeClientConfig(spec, res.NextBytes, true, MergeOptions{
				MCPURL: url,
				Token:  token,
			})
			if err != nil {
				t.Fatalf("second MergeClientConfig(%s) error: %v", spec.ID, err)
			}
			if !res2.Unchanged {
				t.Fatalf("expected second apply to be unchanged for %s:\nfirst:\n%s\nsecond:\n%s", spec.ID, got, string(res2.NextBytes))
			}
		})
	}
}

func TestJSONCRoundTripPreservesUserKeysOrderAndArchivesSafely(t *testing.T) {
	spec, _ := LookupPreset("vscode")
	rawJSONC := "\uFEFF" + `{
  // 用户自定义编辑器配置
  "theme": "qingya-mint",
  /* 块注释保留
     测试多行 */
  "servers": {
    "legacy-gh": {
      "url": "https://api.github.com/mcp", // 字符串里的 // 不能被误删
    },
    "keep-me": {
      "command": "npx",
      "args": ["-y", "my-tool",],
    },
    "zevan": {
      "type": "http",
      "url": "http://127.0.0.1:18765/gateway",
    },
  },
  "z_tail_key": 42,
}
`
	res, err := MergeClientConfig(spec, []byte(rawJSONC), true, MergeOptions{
		MCPURL:           "http://127.0.0.1:18790/mcp",
		Token:            "qy_ent_abcd1234",
		ServerKey:        "my-qingya",
		ArchiveUpstreams: []string{"legacy-gh", "zevan", "my-qingya"},
	})
	if err != nil {
		t.Fatalf("MergeClientConfig JSONC failed: %v", err)
	}

	// zevan 与自身键受保护不被归档，仅 legacy-gh 被归档
	if len(res.ArchivedUpstreams) != 1 || res.ArchivedUpstreams[0] != "legacy-gh" {
		t.Fatalf("ArchivedUpstreams = %v, want [legacy-gh]", res.ArchivedUpstreams)
	}

	got := string(res.NextBytes)
	if strings.Contains(got, `"legacy-gh"`) {
		t.Errorf("legacy-gh should have been archived:\n%s", got)
	}
	if !strings.Contains(got, `"keep-me"`) || !strings.Contains(got, `"zevan"`) || !strings.Contains(got, `"my-qingya"`) {
		t.Errorf("expected keep-me, zevan, my-qingya preserved:\n%s", got)
	}

	// 验证原键顺序：theme 在 servers 前，z_tail_key 在 servers 后
	idxTheme := strings.Index(got, `"theme"`)
	idxServers := strings.Index(got, `"servers"`)
	idxTail := strings.Index(got, `"z_tail_key"`)
	if !(idxTheme >= 0 && idxTheme < idxServers && idxServers < idxTail) {
		t.Errorf("key order was not preserved: theme=%d servers=%d tail=%d\n%s", idxTheme, idxServers, idxTail, got)
	}
}

func TestCodexTOMLRoundTripPreservesCommentsAndSections(t *testing.T) {
	spec, _ := LookupPreset("codex")
	initial := `# User Codex config
model = "o3"
approval_policy = "on-request"

[mcp_servers.legacy_fs]
command = "npx"
args = ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]

[mcp_servers.legacy_fs.env]
DEBUG = "1"

[mcp_servers.keep_remote]
url = "https://mcp.example.com/mcp"

[profiles.fast]
# Keep profile comment
model = "gpt-4.1-mini"
`

	res, err := MergeClientConfig(spec, []byte(initial), true, MergeOptions{
		MCPURL:           "http://127.0.0.1:18790/mcp",
		Token:            "qy_ent_secret9999",
		ServerKey:        "my.gateway",
		ArchiveUpstreams: []string{"legacy_fs"},
	})
	if err != nil {
		t.Fatalf("mergeCodexTOMLConfig failed: %v", err)
	}
	if len(res.ArchivedUpstreams) != 1 || res.ArchivedUpstreams[0] != "legacy_fs" {
		t.Fatalf("ArchivedUpstreams = %v, want [legacy_fs]", res.ArchivedUpstreams)
	}

	got := string(res.NextBytes)
	for _, mustKeep := range []string{
		"# User Codex config",
		`model = "o3"`,
		"[mcp_servers.keep_remote]",
		"[profiles.fast]",
		"# Keep profile comment",
		`[mcp_servers."my.gateway"]`,
		`url = "http://127.0.0.1:18790/mcp"`,
		`http_headers = { Authorization = "Bearer qy_ent_secret9999" }`,
	} {
		if !strings.Contains(got, mustKeep) {
			t.Errorf("missing expected TOML content %q in:\n%s", mustKeep, got)
		}
	}
	if strings.Contains(got, "legacy_fs") {
		t.Errorf("legacy_fs and its subtable should have been archived:\n%s", got)
	}
	if strings.Contains(got, "\n[mcp_servers]\n") || strings.HasPrefix(got, "[mcp_servers]\n") {
		t.Errorf("must not emit empty [mcp_servers] parent header:\n%s", got)
	}

	// 验证更新令牌时原地替换而不重复添加节
	res2, err := MergeClientConfig(spec, res.NextBytes, true, MergeOptions{
		MCPURL:    "http://127.0.0.1:18790/mcp",
		Token:     "qy_ent_rotated8888",
		ServerKey: "my.gateway",
	})
	if err != nil {
		t.Fatalf("second codex merge failed: %v", err)
	}
	got2 := string(res2.NextBytes)
	if strings.Count(got2, `[mcp_servers."my.gateway"]`) != 1 {
		t.Fatalf("expected exactly one gateway section, got:\n%s", got2)
	}
	if !strings.Contains(got2, "qy_ent_rotated8888") {
		t.Fatalf("expected rotated token in:\n%s", got2)
	}
}

func TestIsGatewayEntryDetection(t *testing.T) {
	positives := [][4]string{
		{"qingya", "http://127.0.0.1:18790/mcp", "qingya", "http://127.0.0.1:18790/mcp"},
		{"QingYa-Gateway", "", "qingya", ""},
		{"zevan", "http://127.0.0.1:18765/gateway", "qingya", ""},
		{"custom-gw", "http://127.0.0.1:19000/mcp", "custom-gw", "http://127.0.0.1:19000/mcp"},
		{"qingya-proj-a", "http://127.0.0.1:18790/mcp?project=a", "qingya", ""},
		{"my-alias", "http://localhost:18765/gateway", "qingya", ""},
		{"my-alias", "http://[::1]:18790/mcp?project=foo", "qingya", "http://127.0.0.1:18790/mcp"},
		{"my-alias", "http://127.0.0.1:19999/mcp", "qingya", "http://127.0.0.1:19999/mcp"},
	}
	for _, tc := range positives {
		if !IsGatewayEntry(tc[0], tc[1], tc[2], tc[3]) {
			t.Errorf("IsGatewayEntry(%q, %q, %q, %q) = false, want true", tc[0], tc[1], tc[2], tc[3])
		}
	}

	negatives := [][4]string{
		{"context7", "https://mcp.context7.com/mcp", "qingya", "http://127.0.0.1:18790/mcp"},
		{"local-rag", "http://127.0.0.1:9000/mcp", "qingya", "http://127.0.0.1:18790/mcp"},
		{"github", "https://api.githubcopilot.com/gateway", "qingya", "http://127.0.0.1:18790/mcp"},
		{"filesystem", "", "qingya", "http://127.0.0.1:18790/mcp"},
	}
	for _, tc := range negatives {
		if IsGatewayEntry(tc[0], tc[1], tc[2], tc[3]) {
			t.Errorf("IsGatewayEntry(%q, %q, %q, %q) = true, want false", tc[0], tc[1], tc[2], tc[3])
		}
	}
}
