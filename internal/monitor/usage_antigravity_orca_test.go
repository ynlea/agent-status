package monitor

import (
	"database/sql"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
	_ "modernc.org/sqlite"
)

func createAntigravitySlotFixture(t *testing.T, slotDir, convID, cwd, title string, modTime time.Time) string {
	t.Helper()
	logDir := filepath.Join(slotDir, "brain", convID, ".system_generated", "logs")
	if err := os.MkdirAll(logDir, 0o755); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(logDir, "transcript.jsonl")
	body := strings.Join([]string{
		`{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"2026-12-09T03:05:10Z"}`,
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-12-09T03:05:18Z","model":"gemini-4-neon-high","input_tokens":1200,"cache_read_tokens":5000,"output_tokens":240}`,
	}, "\n") + "\n"
	if err := os.WriteFile(logPath, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	if !modTime.IsZero() {
		if err := os.Chtimes(logPath, modTime, modTime); err != nil {
			t.Fatal(err)
		}
	}

	if cwd != "" || title != "" {
		dbPath := filepath.Join(slotDir, "conversation_summaries.db")
		db, err := sql.Open("sqlite", dbPath)
		if err != nil {
			t.Fatal(err)
		}
		_, err = db.Exec(`
CREATE TABLE conversation_summaries (
  conversation_id TEXT PRIMARY KEY,
  workspace_uris TEXT,
  title TEXT,
  last_modified_time TEXT
);`)
		if err != nil {
			_ = db.Close()
			t.Fatal(err)
		}
		uri := ""
		if cwd != "" {
			uri = `["` + cwd + `"]`
		}
		ts := modTime.UTC().Format(time.RFC3339)
		if modTime.IsZero() {
			ts = "2026-12-09T03:05:18Z"
		}
		if _, err := db.Exec(
			`INSERT INTO conversation_summaries VALUES (?, ?, ?, ?)`,
			convID, uri, title, ts,
		); err != nil {
			_ = db.Close()
			t.Fatal(err)
		}
		_ = db.Close()
	}
	return logPath
}

func TestDefaultAntigravityRootsDiscoversOrcaSlotsAcrossPlatforms(t *testing.T) {
	t.Run("windows_appdata_and_cross_drive_fallback", func(t *testing.T) {
		home := t.TempDir()
		appData := filepath.Join(home, "AppData", "Roaming")
		slotA := filepath.Join(appData, "orca", "agy-sessions", "92055d5ed8a7c36cfd32ed895a456637")
		slotB := filepath.Join(home, ".gemini", "sessions", "cbd07e00bb392e8042a967d5df626536")
		hiddenSlot := filepath.Join(appData, "orca", "agy-sessions", ".migrating")
		emptySlot := filepath.Join(appData, "orca", "agy-sessions", "empty-junk")

		createAntigravitySlotFixture(t, slotA, "conv-a", "/work/proj-a", "Orca 对话 A", time.Time{})
		if err := os.MkdirAll(slotB, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(slotB, "conversation_summaries.db"), []byte{}, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(hiddenSlot, "brain"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(emptySlot, 0o755); err != nil {
			t.Fatal(err)
		}

		roots := defaultAntigravityRoots("windows", home, "", appData, "", "")
		if !slices.Contains(roots, filepath.Join(home, ".gemini", "antigravity-cli")) {
			t.Fatalf("missing default antigravity-cli root: %v", roots)
		}
		if !slices.Contains(roots, slotA) {
			t.Fatalf("missing windows orca agy-sessions slot %q in %v", slotA, roots)
		}
		if !slices.Contains(roots, slotB) {
			t.Fatalf("missing cross-drive fallback slot %q in %v", slotB, roots)
		}
		if slices.Contains(roots, hiddenSlot) || slices.Contains(roots, emptySlot) {
			t.Fatalf("hidden or empty dir must be filtered out: %v", roots)
		}
	})

	t.Run("darwin_application_support_and_managed_home", func(t *testing.T) {
		home := t.TempDir()
		slot := filepath.Join(home, "Library", "Application Support", "orca", "agy-sessions", "0cae9426de720213395e0313b108f968")
		managed := filepath.Join(home, "Library", "Application Support", "orca", "antigravity-agy-chat", "antigravity-acp")
		createAntigravitySlotFixture(t, slot, "conv-mac", "/work/mac", "macOS Orca", time.Time{})
		if err := os.MkdirAll(filepath.Join(managed, "brain"), 0o755); err != nil {
			t.Fatal(err)
		}

		roots := defaultAntigravityRoots("darwin", home, "", "", "", "")
		if !slices.Contains(roots, slot) {
			t.Fatalf("missing darwin orca slot %q in %v", slot, roots)
		}
		if !slices.Contains(roots, managed) {
			t.Fatalf("missing darwin orca managed home %q in %v", managed, roots)
		}
	})

	t.Run("linux_xdg_dot_orca_and_wsl_helper", func(t *testing.T) {
		home := t.TempDir()
		xdg := filepath.Join(home, "custom-xdg")
		xdgSlot := filepath.Join(xdg, "orca", "agy-sessions", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
		dotOrcaSlot := filepath.Join(home, ".orca", "agy-sessions", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
		cfgSlot := filepath.Join(home, ".config", "orca", "agy-sessions", "cccccccccccccccccccccccccccccccc")

		createAntigravitySlotFixture(t, xdgSlot, "conv-xdg", "/work/xdg", "XDG Orca", time.Time{})
		createAntigravitySlotFixture(t, dotOrcaSlot, "conv-dot", "/work/dot", "Dot Orca", time.Time{})
		createAntigravitySlotFixture(t, cfgSlot, "conv-cfg", "/work/cfg", "Cfg Orca", time.Time{})

		roots := defaultAntigravityRoots("linux", home, "", "", xdg, "")
		for _, want := range []string{xdgSlot, dotOrcaSlot, cfgSlot} {
			if !slices.Contains(roots, want) {
				t.Fatalf("missing linux orca slot %q in %v", want, roots)
			}
		}

		wslRoots := linuxDefaultUsageRootsForHome(home, "antigravity")
		for _, want := range []string{dotOrcaSlot, cfgSlot} {
			if !slices.Contains(wslRoots, want) {
				t.Fatalf("missing wsl orca slot %q in %v", want, wslRoots)
			}
		}
	})
}

func TestOrcaAntigravityUsageOverridePassiveAndMigrationDedupe(t *testing.T) {
	base := t.TempDir()
	legacyRoot := filepath.Join(base, ".gemini", "antigravity-cli")
	orcaContainer := filepath.Join(base, "orca", "agy-sessions")
	slotRoot := filepath.Join(orcaContainer, "92055d5ed8a7c36cfd32ed895a456637")

	now := time.Now().UTC().Truncate(time.Second)
	oldMod := now.Add(-15 * time.Minute)
	newMod := now.Add(-10 * time.Second)
	convID := "5ad8b41a-108a-4b51-84bf-6ef89de56f55"

	legacyLog := createAntigravitySlotFixture(t, legacyRoot, convID, "/work/old", "旧标题", oldMod)
	slotLog := createAntigravitySlotFixture(t, slotRoot, convID, "/work/orca-proj", "修复窗口扫描", newMod)

	// 1. 显式配置 orca/agy-sessions 父容器目录时，UsageRoots 与 StatusDataRoots 应自动展开槽位。
	cfg := &Config{
		UsageDirs: map[string]string{
			"antigravity": orcaContainer,
		},
	}
	resolved := cfg.UsageRoots("antigravity")
	if !slices.Contains(resolved, slotRoot) {
		t.Fatalf("expected UsageRoots override to expand slot %q, got %v", slotRoot, resolved)
	}
	files := CollectAntigravityUsageFiles(resolved)
	if !slices.Contains(files, slotLog) {
		t.Fatalf("expected CollectAntigravityUsageFiles to find %q, got %v", slotLog, files)
	}

	// 2. 旧目录与 Orca 槽位同时存在同一会话时：
	//    - 用量事件 DedupeKey 保持一致，避免迁移后重复统计；
	//    - loadAntigravityMeta 选取较新的元数据；
	//    - scanAntigravityPassive 保留修改时间更新的 working 状态。
	bothRoots := []string{legacyRoot, slotRoot}
	meta := loadAntigravityMeta(bothRoots)
	if meta[convID].Title != "修复窗口扫描" || meta[convID].Cwd != "/work/orca-proj" {
		t.Fatalf("expected newer slot metadata to win, got %+v", meta[convID])
	}
	// 反向顺序扫描也应保留更新后的槽位元数据，不因遍历顺序回退到旧数据。
	metaRev := loadAntigravityMeta([]string{slotRoot, legacyRoot})
	if metaRev[convID].Title != "修复窗口扫描" || metaRev[convID].Cwd != "/work/orca-proj" {
		t.Fatalf("expected newer slot metadata to win in reverse root order, got %+v", metaRev[convID])
	}

	legacyEvs, _, err := ParseAntigravityUsageFileWithMeta(legacyLog, 0, meta[convID])
	if err != nil || len(legacyEvs) != 1 {
		t.Fatalf("legacy parse failed: evs=%+v err=%v", legacyEvs, err)
	}
	slotEvs, _, err := ParseAntigravityUsageFileWithMeta(slotLog, 0, meta[convID])
	if err != nil || len(slotEvs) != 1 {
		t.Fatalf("slot parse failed: evs=%+v err=%v", slotEvs, err)
	}
	if legacyEvs[0].DedupeKey != slotEvs[0].DedupeKey {
		t.Fatalf("migrated conversation dedupe key mismatch: %q vs %q", legacyEvs[0].DedupeKey, slotEvs[0].DedupeKey)
	}

	passive := scanAntigravityPassive(bothRoots, now)
	if len(passive) != 1 {
		t.Fatalf("expected 1 deduplicated passive session, got %+v", passive)
	}
	if passive[0].SessionID != convID || passive[0].State != apitypes.StateWorking {
		t.Fatalf("expected newer Orca slot working state to win, got %+v", passive[0])
	}
}

func TestOrcaManagedAccountDiscoveryClaudeCodexOpenCodeAndWSL(t *testing.T) {
	t.Run("claude_profiles_accounts_and_symlink_dedupe", func(t *testing.T) {
		home := t.TempDir()
		appData := filepath.Join(home, "AppData", "Roaming")
		defaultClaude := filepath.Join(home, ".claude", "projects")
		if err := os.MkdirAll(defaultClaude, 0o755); err != nil {
			t.Fatal(err)
		}

		// 账号 1：符号链接回 ~/.claude/projects（应去重跳过）
		linkedAcctHome := filepath.Join(appData, "orca", "claude-profiles", "acct-linked", "home")
		if err := os.MkdirAll(linkedAcctHome, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(defaultClaude, filepath.Join(linkedAcctHome, "projects")); err != nil {
			t.Fatal(err)
		}

		// 账号 2：独立 projects 目录（应被发现）
		isolatedProfile := filepath.Join(appData, "orca", "claude-profiles", "acct-iso", "home", "projects")
		if err := os.MkdirAll(isolatedProfile, 0o755); err != nil {
			t.Fatal(err)
		}

		// 账号 3：旧版 claude-accounts/<id>/auth/projects（应被发现）
		legacyAuthProjects := filepath.Join(appData, "orca", "claude-accounts", "acct-auth", "auth", "projects")
		if err := os.MkdirAll(legacyAuthProjects, 0o755); err != nil {
			t.Fatal(err)
		}

		extra := orcaClaudeProjectRoots("windows", home, appData, "", "", []string{defaultClaude})
		if slices.Contains(extra, filepath.Join(linkedAcctHome, "projects")) {
			t.Fatalf("symlink pointing to default ~/.claude/projects must be deduplicated: %v", extra)
		}
		if !slices.Contains(extra, isolatedProfile) {
			t.Fatalf("missing isolated claude-profiles projects %q in %v", isolatedProfile, extra)
		}
		if !slices.Contains(extra, legacyAuthProjects) {
			t.Fatalf("missing claude-accounts auth projects %q in %v", legacyAuthProjects, extra)
		}
	})

	t.Run("codex_accounts_and_runtime_home", func(t *testing.T) {
		home := t.TempDir()
		appData := filepath.Join(home, "AppData", "Roaming")
		defaultCodex := filepath.Join(home, ".codex", "sessions")
		acctSessions := filepath.Join(appData, "orca", "codex-accounts", "acct-work", "home", "sessions")
		runtimeSessions := filepath.Join(appData, "orca", "codex-runtime-home", "home", "sessions")
		for _, d := range []string{defaultCodex, acctSessions, runtimeSessions} {
			if err := os.MkdirAll(d, 0o755); err != nil {
				t.Fatal(err)
			}
		}

		extra := orcaCodexSessionRoots("windows", home, appData, "", "", []string{defaultCodex})
		if !slices.Contains(extra, acctSessions) {
			t.Fatalf("missing codex-accounts sessions %q in %v", acctSessions, extra)
		}
		if !slices.Contains(extra, runtimeSessions) {
			t.Fatalf("missing codex-runtime-home sessions %q in %v", runtimeSessions, extra)
		}
	})

	t.Run("opencode_managed_data_accounts_and_custom_orca_env", func(t *testing.T) {
		home := t.TempDir()
		customOrca := filepath.Join(t.TempDir(), "custom-orca-data")
		ocAcctDir := filepath.Join(customOrca, "managed-data-accounts", "opencode", "acct-1", "data", "opencode")
		emptyAcctDir := filepath.Join(customOrca, "managed-data-accounts", "opencode", "acct-empty", "data", "opencode")
		if err := os.MkdirAll(ocAcctDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(emptyAcctDir, 0o755); err != nil {
			t.Fatal(err)
		}
		dbFile := filepath.Join(ocAcctDir, "opencode.db")
		if err := os.WriteFile(dbFile, []byte{}, 0o644); err != nil {
			t.Fatal(err)
		}

		extra := orcaOpenCodeDataRoots("linux", home, "", "", customOrca, nil)
		if !slices.Contains(extra, ocAcctDir) {
			t.Fatalf("missing managed opencode dir %q in %v", ocAcctDir, extra)
		}
		if slices.Contains(extra, emptyAcctDir) {
			t.Fatalf("empty managed opencode dir must be filtered out: %v", extra)
		}
		dbs, _ := CollectOpenCodeUsageFiles(extra)
		if !slices.Contains(dbs, dbFile) {
			t.Fatalf("CollectOpenCodeUsageFiles missed %q in %v", dbFile, dbs)
		}
	})

	t.Run("wsl_local_share_orca_for_all_four_agents", func(t *testing.T) {
		wslHome := t.TempDir()
		orcaBase := filepath.Join(wslHome, ".local", "share", "orca")

		claudeProj := filepath.Join(orcaBase, "claude-profiles", "w1", "home", "projects")
		codexSess := filepath.Join(orcaBase, "codex-accounts", "w2", "home", "sessions")
		codexRt := filepath.Join(orcaBase, "codex-runtime-home", "home", "sessions")
		ocDir := filepath.Join(orcaBase, "managed-data-accounts", "opencode", "w3", "data", "opencode")
		agySlot := filepath.Join(orcaBase, "agy-sessions", "11112222333344445555666677778888")

		for _, d := range []string{claudeProj, codexSess, codexRt, ocDir, filepath.Join(agySlot, "brain")} {
			if err := os.MkdirAll(d, 0o755); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.WriteFile(filepath.Join(ocDir, "opencode.db"), []byte{}, 0o644); err != nil {
			t.Fatal(err)
		}

		if got := linuxDefaultUsageRootsForHome(wslHome, "claude"); !slices.Contains(got, claudeProj) {
			t.Fatalf("wsl claude roots missing %q: %v", claudeProj, got)
		}
		codexRoots := linuxDefaultUsageRootsForHome(wslHome, "codex")
		if !slices.Contains(codexRoots, codexSess) || !slices.Contains(codexRoots, codexRt) {
			t.Fatalf("wsl codex roots missing orca dirs: %v", codexRoots)
		}
		if got := linuxDefaultUsageRootsForHome(wslHome, "opencode"); !slices.Contains(got, ocDir) {
			t.Fatalf("wsl opencode roots missing %q: %v", ocDir, got)
		}
		if got := linuxDefaultUsageRootsForHome(wslHome, "antigravity"); !slices.Contains(got, agySlot) {
			t.Fatalf("wsl antigravity roots missing %q: %v", agySlot, got)
		}
	})
}
