package skills

import (
	"errors"
	"strings"
	"testing"
)

func TestParseSkillMarkdownStandardAndExtensions(t *testing.T) {
	input := "\uFEFF---\r\n" +
		"name: code-review\r\n" +
		"description: |-\r\n" +
		"  Review pull requests carefully.\r\n" +
		"  Focus on correctness and security.\r\n" +
		"license: MIT\r\n" +
		"compatibility: Requires git >= 2.30 # inline comment\r\n" +
		"allowed-tools: Bash(git diff) Bash(git status) Read Grep\r\n" +
		"metadata:\r\n" +
		"  author: qingya-team\r\n" +
		"  version: 1.2\r\n" +
		"# Vendor extensions preserved without failing:\r\n" +
		"disabled: true\r\n" +
		"model: sonnet\r\n" +
		"user-invocable: false\r\n" +
		"custom-tags: [review, security]\r\n" +
		"nested-ext:\r\n" +
		"  mode: strict\r\n" +
		"  retries: 3\r\n" +
		"---\r\n" +
		"# Code Review\r\n\r\nCheck edge cases.\r\n"

	parsed, err := ParseSkillMarkdown([]byte(input))
	if err != nil {
		t.Fatalf("ParseSkillMarkdown failed: %v", err)
	}
	if !parsed.HasFrontmatter {
		t.Fatalf("expected HasFrontmatter=true")
	}
	fm := parsed.Frontmatter
	if fm.Name != "code-review" {
		t.Fatalf("unexpected name: %q", fm.Name)
	}
	wantDesc := "Review pull requests carefully.\nFocus on correctness and security."
	if fm.Description != wantDesc {
		t.Fatalf("unexpected description:\ngot:  %q\nwant: %q", fm.Description, wantDesc)
	}
	if fm.License != "MIT" {
		t.Fatalf("unexpected license: %q", fm.License)
	}
	if fm.Compatibility != "Requires git >= 2.30" {
		t.Fatalf("unexpected compatibility: %q", fm.Compatibility)
	}
	wantTools := []string{"Bash(git diff)", "Bash(git status)", "Read", "Grep"}
	if len(fm.AllowedTools) != len(wantTools) {
		t.Fatalf("unexpected allowed-tools: %#v", fm.AllowedTools)
	}
	for i := range wantTools {
		if fm.AllowedTools[i] != wantTools[i] {
			t.Fatalf("allowed-tools[%d] = %q, want %q", i, fm.AllowedTools[i], wantTools[i])
		}
	}
	if fm.Metadata["author"] != "qingya-team" || fm.Metadata["version"] != "1.2" {
		t.Fatalf("unexpected metadata: %#v", fm.Metadata)
	}
	if fm.Extensions["disabled"] != true {
		t.Fatalf("expected vendor extension disabled=true, got %#v", fm.Extensions["disabled"])
	}
	if fm.Extensions["model"] != "sonnet" {
		t.Fatalf("expected vendor extension model=sonnet, got %#v", fm.Extensions["model"])
	}
	if fm.Extensions["user-invocable"] != false {
		t.Fatalf("expected vendor extension user-invocable=false, got %#v", fm.Extensions["user-invocable"])
	}
	nested, ok := fm.Extensions["nested-ext"].(map[string]any)
	if !ok || nested["mode"] != "strict" || nested["retries"] != int64(3) {
		t.Fatalf("unexpected nested extension: %#v", fm.Extensions["nested-ext"])
	}
	if len(parsed.Warnings) != 0 {
		t.Fatalf("expected zero warnings for valid SKILL.md, got %#v", parsed.Warnings)
	}
	if !strings.HasPrefix(parsed.Body, "# Code Review\n") {
		t.Fatalf("unexpected body: %q", parsed.Body)
	}
}

func TestParseSkillMarkdownAllowedToolsYAMLListAndFoldedDesc(t *testing.T) {
	input := `---
name: pdf-helper
description: >-
  Extract tables and text
  from PDF documents.
allowed-tools:
  - Read
  - Bash(pdftotext:*)
---
Body here.
`
	parsed, err := ParseSkillMarkdown([]byte(input))
	if err != nil {
		t.Fatalf("ParseSkillMarkdown failed: %v", err)
	}
	if parsed.Frontmatter.Description != "Extract tables and text from PDF documents." {
		t.Fatalf("unexpected folded description: %q", parsed.Frontmatter.Description)
	}
	if len(parsed.Frontmatter.AllowedTools) != 2 || parsed.Frontmatter.AllowedTools[1] != "Bash(pdftotext:*)" {
		t.Fatalf("unexpected allowed-tools list: %#v", parsed.Frontmatter.AllowedTools)
	}
}

func TestParseSkillMarkdownTolerantEdgeCases(t *testing.T) {
	// 无 frontmatter 时宽容返回正文与告警
	noFM, err := ParseSkillMarkdown([]byte("# Plain Skill\nJust markdown."))
	if err != nil {
		t.Fatalf("expected tolerant parse without frontmatter, got err: %v", err)
	}
	if noFM.HasFrontmatter || len(noFM.Warnings) == 0 {
		t.Fatalf("expected HasFrontmatter=false and warnings, got %+v", noFM)
	}

	// 未闭合 frontmatter 应报错
	_, err = ParseSkillMarkdown([]byte("---\nname: broken\ndescription: oops\n"))
	if !errors.Is(err, ErrUnclosedFrontmatter) {
		t.Fatalf("expected ErrUnclosedFrontmatter, got %v", err)
	}

	// 宽容校验检查名称规范、目录名匹配和字段长度
	warnings := ValidateFrontmatter(SkillFrontmatter{
		Name:          "Bad--Name",
		Description:   strings.Repeat("x", 1025),
		Compatibility: strings.Repeat("y", 501),
	}, "other-dir")
	if len(warnings) < 4 {
		t.Fatalf("expected multiple validation warnings, got %#v", warnings)
	}
}
