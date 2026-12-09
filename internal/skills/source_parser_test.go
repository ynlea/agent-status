package skills

import (
	"errors"
	"testing"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestParseSourceInputUniversalFormats(t *testing.T) {
	t.Run("owner_repo", func(t *testing.T) {
		p, err := ParseSourceInput("anthropics/skills")
		if err != nil {
			t.Fatal(err)
		}
		if p.Kind != apitypes.SkillSourceKindGitHub || p.Owner != "anthropics" || p.Repo != "skills" || p.RepoURL != "https://github.com/anthropics/skills.git" {
			t.Fatalf("unexpected parsed result: %+v", p)
		}
	})

	t.Run("owner_repo_at_skill", func(t *testing.T) {
		p, err := ParseSourceInput("vercel-labs/agent-skills@react-best-practices")
		if err != nil {
			t.Fatal(err)
		}
		if p.Kind != apitypes.SkillSourceKindGitHub || p.SkillSelector != "react-best-practices" || p.RepoURL != "https://github.com/vercel-labs/agent-skills.git" {
			t.Fatalf("unexpected parsed result: %+v", p)
		}
	})

	t.Run("github_tree_and_blob_urls", func(t *testing.T) {
		p, err := ParseSourceInput("https://github.com/anthropics/skills/tree/main/skills/pdf")
		if err != nil {
			t.Fatal(err)
		}
		if p.Ref != "main" || p.Subpath != "skills/pdf" || p.RepoURL != "https://github.com/anthropics/skills.git" {
			t.Fatalf("unexpected github tree url parse: %+v", p)
		}

		p2, err := ParseSourceInput("https://github.com/anthropics/skills/blob/v2/skills/docx/SKILL.md")
		if err != nil {
			t.Fatal(err)
		}
		if p2.Ref != "v2" || p2.Subpath != "skills/docx" {
			t.Fatalf("expected SKILL.md stripped from blob url, got %+v", p2)
		}
	})

	t.Run("gitlab_and_skills_sh_urls", func(t *testing.T) {
		p, err := ParseSourceInput("https://gitlab.com/team/sub/my-skills/-/tree/release/tools/lint")
		if err != nil {
			t.Fatal(err)
		}
		if p.Kind != apitypes.SkillSourceKindGit || p.Ref != "release" || p.Subpath != "tools/lint" || p.RepoURL != "https://gitlab.com/team/sub/my-skills.git" {
			t.Fatalf("unexpected gitlab url parse: %+v", p)
		}

		pm, err := ParseSourceInput("https://skills.sh/vercel-labs/agent-skills/react-best-practices")
		if err != nil {
			t.Fatal(err)
		}
		if pm.Kind != apitypes.SkillSourceKindMarket || pm.MarketName != apitypes.SkillMarketSkillsSh || pm.SkillSelector != "react-best-practices" {
			t.Fatalf("unexpected skills.sh parse: %+v", pm)
		}

		// ClawHub 各类市场链接解析（联合 skills-sh、原生页链接、官方下载接口）
		chFed, err := ParseSourceInput("https://clawhub.ai/skills-sh/mattpocock/skills/code-review")
		if err != nil {
			t.Fatal(err)
		}
		if chFed.Kind != apitypes.SkillSourceKindMarket || chFed.MarketName != apitypes.SkillMarketSkillsSh ||
			chFed.RepoURL != "https://github.com/mattpocock/skills.git" || chFed.SkillSelector != "code-review" {
			t.Fatalf("unexpected clawhub skills-sh parse: %+v", chFed)
		}

		for _, raw := range []string{
			"https://clawhub.ai/dennisrongo/skills/code-review",
			"https://clawhub.ai/dennisrongo/code-review",
			"https://clawhub.ai/api/v1/download?slug=code-review&ownerHandle=dennisrongo",
		} {
			chNative, err := ParseSourceInput(raw)
			if err != nil {
				t.Fatalf("ParseSourceInput(%q) failed: %v", raw, err)
			}
			if chNative.Kind != apitypes.SkillSourceKindMarket || chNative.MarketName != apitypes.SkillMarketClawHub ||
				!chNative.IsArchive || chNative.Owner != "dennisrongo" || chNative.SkillSelector != "code-review" ||
				chNative.RepoURL != "https://clawhub.ai/api/v1/download?ownerHandle=dennisrongo&slug=code-review" {
				t.Fatalf("unexpected clawhub native parse for %q: %+v", raw, chNative)
			}
		}

		chNoOwner, err := ParseSourceInput("https://clawhub.ai/skills/code-review")
		if err != nil {
			t.Fatal(err)
		}
		if chNoOwner.MarketName != apitypes.SkillMarketClawHub || !chNoOwner.IsArchive || chNoOwner.Owner != "" ||
			chNoOwner.SkillSelector != "code-review" || chNoOwner.RepoURL != "https://clawhub.ai/api/v1/download?slug=code-review" {
			t.Fatalf("unexpected clawhub ownerless parse: %+v", chNoOwner)
		}
	})

	t.Run("npx_skills_add_commands", func(t *testing.T) {
		p, err := ParseSourceInput(`npx -y skills@latest add vercel-labs/agent-skills --skill react-best-practices --ref main -g -a claude-code`)
		if err != nil {
			t.Fatal(err)
		}
		if !p.FromNPXCommand || p.Owner != "vercel-labs" || p.Repo != "agent-skills" || p.SkillSelector != "react-best-practices" || p.Ref != "main" {
			t.Fatalf("unexpected npx parse: %+v", p)
		}

		p2, err := ParseSourceInput(`bunx skills add https://github.com/anthropics/skills/tree/main/skills/pdf --yes`)
		if err != nil {
			t.Fatal(err)
		}
		if !p2.FromNPXCommand || p2.Subpath != "skills/pdf" || p2.Ref != "main" {
			t.Fatalf("unexpected bunx parse: %+v", p2)
		}
	})

	t.Run("local_paths_and_archives", func(t *testing.T) {
		for _, tc := range []struct {
			in        string
			isArchive bool
		}{
			{"/opt/skills/my-skill", false},
			{"~/downloads/team-skill.zip", true},
			{"./local-skill", false},
			{`C:\Users\dev\skills\pkg.tar.gz`, true},
			{"bundle.tgz", true},
		} {
			p, err := ParseSourceInput(tc.in)
			if err != nil {
				t.Fatalf("ParseSourceInput(%q) failed: %v", tc.in, err)
			}
			if !p.IsLocal || p.IsArchive != tc.isArchive {
				t.Fatalf("ParseSourceInput(%q) = %+v, want IsLocal=true IsArchive=%v", tc.in, p, tc.isArchive)
			}
			// 本地路径绝不允许走远端拉取通道
			if err := ValidateRemoteSource(p, true); !errors.Is(err, ErrUnsafeScheme) {
				t.Fatalf("expected ValidateRemoteSource to reject local input %q with ErrUnsafeScheme, got %v", tc.in, err)
			}
		}
	})
}

func TestParseSourceInputSecurityRejections(t *testing.T) {
	unsafeSchemeInputs := []string{
		"file:///etc/passwd",
		"FILE:///C:/Windows/win.ini",
		"ext::sh -c id",
		"git::https://github.com/a/b",
		"javascript:alert(1)",
		"ftp://example.com/skill.zip",
		"gopher://127.0.0.1:6379/_INFO",
		"npx skills add file:///tmp/evil",
	}
	for _, raw := range unsafeSchemeInputs {
		if _, err := ParseSourceInput(raw); !errors.Is(err, ErrUnsafeScheme) {
			t.Fatalf("input %q: expected ErrUnsafeScheme, got %v", raw, err)
		}
	}

	unsafeArgInputs := []string{
		"--upload-pack=touch /tmp/pwn",
		"owner/repo#--evil",
		"owner/repo\nmalicious",
		"npx skills add owner/repo --ref ../main",
	}
	for _, raw := range unsafeArgInputs {
		if _, err := ParseSourceInput(raw); err == nil {
			t.Fatalf("input %q: expected security rejection, got nil", raw)
		}
	}

	// SSRF 校验：默认禁止内网与回环，放行私有源时允许内网但永久拦截云元数据与 file://
	for _, blockedPublic := range []string{
		"https://127.0.0.1/repo.git",
		"https://localhost/repo.git",
		"https://10.0.0.5/team/skills.git",
		"https://192.168.1.10/skills.git",
		"http://169.254.169.254/latest/meta-data/",
		"http://metadata.google.internal/computeMetadata/v1/",
	} {
		if err := ValidateRemoteFetchURL(blockedPublic, false); !errors.Is(err, ErrSSRFBlocked) {
			t.Fatalf("public SSRF check for %q: expected ErrSSRFBlocked, got %v", blockedPublic, err)
		}
	}

	if err := ValidateRemoteFetchURL("https://10.0.0.5/team/skills.git", true); err != nil {
		t.Fatalf("expected explicit allowPrivateNet=true to permit private git IP, got %v", err)
	}
	if err := ValidateRemoteFetchURL("http://169.254.169.254/latest/meta-data/", true); !errors.Is(err, ErrSSRFBlocked) {
		t.Fatalf("expected cloud metadata to remain blocked even when allowPrivateNet=true, got %v", err)
	}
	for _, mappedMeta := range []string{
		"http://[::ffff:100.100.100.200]/latest/meta-data/",
		"http://[::ffff:169.254.169.254]/latest/meta-data/",
		"http://100.100.100.200/latest/meta-data/",
	} {
		if err := ValidateRemoteFetchURL(mappedMeta, true); !errors.Is(err, ErrSSRFBlocked) {
			t.Fatalf("expected metadata endpoint %q to remain blocked even when allowPrivateNet=true, got %v", mappedMeta, err)
		}
	}
	if err := ValidateRemoteFetchURL("file:///etc/passwd", true); !errors.Is(err, ErrUnsafeScheme) {
		t.Fatalf("expected file:// to remain blocked even when allowPrivateNet=true, got %v", err)
	}
	if err := ValidateRemoteFetchURL("https://github.com/anthropics/skills.git", false); err != nil {
		t.Fatalf("expected public github URL to pass, got %v", err)
	}
}
