package skills

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"regexp"
	"strings"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

var (
	// ErrEmptySource 表示来源输入为空。
	ErrEmptySource = errors.New("empty skill source input")
	// ErrUnsafeScheme 表示来源使用了被禁用的协议（如 file://、ext::、javascript:、ftp:// 等）。
	ErrUnsafeScheme = errors.New("unsafe or unsupported skill source scheme")
	// ErrUnsafeArgument 表示来源参数包含控制字符、路径穿越或 Git 选项注入（如以 '-' 开头）。
	ErrUnsafeArgument = errors.New("unsafe skill source argument")
	// ErrSSRFBlocked 表示远端拉取地址命中回环、内网私有网段或云元数据 SSRF 拦截规则。
	ErrSSRFBlocked = errors.New("remote fetch URL blocked by SSRF policy")
	// ErrInvalidSource 表示无法解析来源格式。
	ErrInvalidSource = errors.New("invalid skill source format")
)

// ParsedSource 表示万能来源粘贴解析器输出的结构化安装来源。
type ParsedSource struct {
	Kind           string   `json:"kind"` // github | git | market | local | archive
	RawInput       string   `json:"raw_input"`
	RepoURL        string   `json:"repo_url,omitempty"`
	Owner          string   `json:"owner,omitempty"`
	Repo           string   `json:"repo,omitempty"`
	Ref            string   `json:"ref,omitempty"`
	Subpath        string   `json:"subpath,omitempty"`
	SkillSelector  string   `json:"skill_selector,omitempty"`
	SkillSelectors []string `json:"skill_selectors,omitempty"`
	MarketName     string   `json:"market_name,omitempty"`
	LocalPath      string   `json:"local_path,omitempty"`
	IsLocal        bool     `json:"is_local,omitempty"`
	IsArchive      bool     `json:"is_archive,omitempty"`
	IsSSH          bool     `json:"is_ssh,omitempty"`
	FromNPXCommand bool     `json:"from_npx_command,omitempty"`
}

// ToSkillOrigin 将解析结果转换为可持久化的 SkillOrigin。
func (p *ParsedSource) ToSkillOrigin() apitypes.SkillOrigin {
	if p == nil {
		return apitypes.SkillOrigin{}
	}
	sub := p.Subpath
	if sub == "" && p.SkillSelector != "" {
		sub = p.SkillSelector
	}
	return apitypes.SkillOrigin{
		Kind:       p.Kind,
		RawInput:   p.RawInput,
		RepoURL:    p.RepoURL,
		Owner:      p.Owner,
		Repo:       p.Repo,
		Ref:        p.Ref,
		Subpath:    sub,
		MarketName: p.MarketName,
		MarketSlug: p.SkillSelector,
	}
}

var (
	reOwnerRepoSeg = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$`)
	reSCPGitURL    = regexp.MustCompile(`^([A-Za-z0-9._-]+)@([A-Za-z0-9.-]+):([^\s]+)$`)
	reSchemePrefix = regexp.MustCompile(`^([A-Za-z][A-Za-z0-9+.-]*):`)
)

// ParseSourceInput 解析万能粘贴输入，支持：
// - `npx skills add ...`（含 pnpx / bunx / yarn dlx）
// - `owner/repo`、`owner/repo@skill`、`owner/repo#branch`、`owner/repo/subpath`
// - GitHub / GitLab / Gitee / skills.sh / 通用 Git HTTPS 与 SSH 地址（含 branch 与 subpath）
// - 本地路径与 `.zip` / `.tar.gz` / `.tgz` 归档路径
// 同时严格阻断 `file://`、`ext::`、`git::` 及非法参数注入。
func ParseSourceInput(raw string) (*ParsedSource, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, ErrEmptySource
	}
	if hasControlChars(trimmed) {
		return nil, fmt.Errorf("%w: control characters not allowed", ErrUnsafeArgument)
	}

	// 1. 优先识别 `npx skills add ...` 类命令行粘贴。
	if looksLikeNPXSkillsCommand(trimmed) {
		return parseNPXSkillsCommand(trimmed)
	}

	return parseSingleSourceTarget(trimmed, trimmed)
}

func parseSingleSourceTarget(target, rawOriginal string) (*ParsedSource, error) {
	target = strings.TrimSpace(target)
	if target == "" {
		return nil, ErrEmptySource
	}
	if hasControlChars(target) {
		return nil, fmt.Errorf("%w: control characters not allowed", ErrUnsafeArgument)
	}

	// 硬拦截 Git remote helper 注入（ext:: / git::）与 file:// 等危险协议。
	lower := strings.ToLower(target)
	if strings.HasPrefix(lower, "ext::") || strings.HasPrefix(lower, "git::") || strings.HasPrefix(lower, "fd::") {
		return nil, fmt.Errorf("%w: git remote helper %q is blocked", ErrUnsafeScheme, target)
	}
	if strings.HasPrefix(lower, "file:") {
		return nil, fmt.Errorf("%w: file:// scheme is not allowed", ErrUnsafeScheme)
	}

	// 2. Windows 盘符路径（必须在 scheme 检查前识别，避免把 C:\ 当作 scheme）。
	if isWindowsDrivePath(target) {
		return buildLocalSource(target, rawOriginal)
	}

	// 3. 本地绝对/相对/家目录路径。
	if isExplicitLocalPath(target) {
		return buildLocalSource(target, rawOriginal)
	}

	// 4. 含协议前缀的 URL（http://、https://、ssh://、file://、ftp:// 等）。
	if m := reSchemePrefix.FindStringSubmatch(target); m != nil {
		// 排除 SCP 风格 git@host:path（其中冒号前含 '@'）。
		colonIdx := strings.IndexByte(target, ':')
		if !strings.Contains(target[:colonIdx], "@") {
			return parseURLSource(target, rawOriginal)
		}
	}

	// 5. SCP 风格 SSH Git 地址（如 git@github.com:owner/repo.git）。
	if m := reSCPGitURL.FindStringSubmatch(target); m != nil {
		return parseSCPGitSource(m[1], m[2], m[3], rawOriginal)
	}

	// 6. 裸本地归档文件名（如 my-skill.zip、bundle.tar.gz）。
	if isArchiveFilename(target) {
		return buildLocalSource(target, rawOriginal)
	}

	// 7. 拦截以 '-' 开头的可疑参数，防止 Git option injection。
	if strings.HasPrefix(target, "-") {
		return nil, fmt.Errorf("%w: target must not start with '-'", ErrUnsafeArgument)
	}

	// 8. GitHub 速记：`owner/repo`、`owner/repo@skill`、`owner/repo#ref`、`owner/repo/subpath`。
	return parseGitHubShorthand(target, rawOriginal)
}

func looksLikeNPXSkillsCommand(input string) bool {
	fields, err := splitShellArgs(input)
	if err != nil || len(fields) < 3 {
		return false
	}
	first := strings.ToLower(fields[0])
	switch first {
	case "npx", "pnpx", "bunx":
		return true
	case "yarn":
		return len(fields) >= 4 && strings.ToLower(fields[1]) == "dlx"
	case "pnpm":
		return len(fields) >= 4 && strings.ToLower(fields[1]) == "dlx"
	case "skills":
		return strings.ToLower(fields[1]) == "add" || strings.ToLower(fields[1]) == "install"
	default:
		return false
	}
}

func parseNPXSkillsCommand(raw string) (*ParsedSource, error) {
	args, err := splitShellArgs(raw)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidSource, err)
	}
	i := 0
	first := strings.ToLower(args[0])
	switch first {
	case "npx", "pnpx", "bunx":
		i = 1
	case "yarn", "pnpm":
		if len(args) < 2 || strings.ToLower(args[1]) != "dlx" {
			return nil, fmt.Errorf("%w: expected dlx subcommand", ErrInvalidSource)
		}
		i = 2
	case "skills":
		i = 0
	default:
		return nil, fmt.Errorf("%w: unsupported command runner %q", ErrInvalidSource, args[0])
	}

	// 跳过 runner 标志（如 npx -y / --yes）。
	for i < len(args) && strings.HasPrefix(args[i], "-") {
		flag := args[i]
		if flag == "-p" || flag == "--package" {
			i += 2
			continue
		}
		i++
	}
	if i >= len(args) {
		return nil, fmt.Errorf("%w: missing skills CLI package in command", ErrInvalidSource)
	}

	// 验证包名为 skills / skills@<ver> / vercel-labs/skills。
	pkg := strings.ToLower(args[i])
	if pkg != "skills" && !strings.HasPrefix(pkg, "skills@") && pkg != "vercel-labs/skills" && !strings.HasPrefix(pkg, "vercel-labs/skills@") {
		return nil, fmt.Errorf("%w: expected skills CLI package, got %q", ErrInvalidSource, args[i])
	}
	i++

	if i >= len(args) {
		return nil, fmt.Errorf("%w: missing add subcommand", ErrInvalidSource)
	}
	subcmd := strings.ToLower(args[i])
	if subcmd != "add" && subcmd != "install" && subcmd != "i" {
		return nil, fmt.Errorf("%w: expected add/install subcommand, got %q", ErrInvalidSource, args[i])
	}
	i++

	var (
		target         string
		skillSelectors []string
		refOverride    string
		pathOverride   string
	)

	for i < len(args) {
		tok := args[i]
		switch {
		case tok == "--skill" || tok == "-s":
			if i+1 >= len(args) {
				return nil, fmt.Errorf("%w: %s requires a value", ErrInvalidSource, tok)
			}
			i++
			skillSelectors = append(skillSelectors, args[i])
		case strings.HasPrefix(tok, "--skill="):
			skillSelectors = append(skillSelectors, strings.TrimPrefix(tok, "--skill="))
		case tok == "--ref" || tok == "--branch" || tok == "-b":
			if i+1 >= len(args) {
				return nil, fmt.Errorf("%w: %s requires a value", ErrInvalidSource, tok)
			}
			i++
			refOverride = args[i]
		case strings.HasPrefix(tok, "--ref="):
			refOverride = strings.TrimPrefix(tok, "--ref=")
		case strings.HasPrefix(tok, "--branch="):
			refOverride = strings.TrimPrefix(tok, "--branch=")
		case tok == "--path" || tok == "--subpath":
			if i+1 >= len(args) {
				return nil, fmt.Errorf("%w: %s requires a value", ErrInvalidSource, tok)
			}
			i++
			pathOverride = args[i]
		case strings.HasPrefix(tok, "--path="):
			pathOverride = strings.TrimPrefix(tok, "--path=")
		case strings.HasPrefix(tok, "--subpath="):
			pathOverride = strings.TrimPrefix(tok, "--subpath=")
		case tok == "-a" || tok == "--agent" || tok == "--agents":
			// 跳过与目标代理相关的参数值。
			if i+1 < len(args) && !strings.HasPrefix(args[i+1], "-") {
				i++
			}
		case strings.HasPrefix(tok, "-"):
			// 忽略 -g / --global / -y / --yes / --copy / --symlink / --all 等常见无害开关。
		default:
			if target == "" {
				target = tok
			}
		}
		i++
	}

	if target == "" {
		return nil, fmt.Errorf("%w: missing source target in skills add command", ErrInvalidSource)
	}

	parsed, err := parseSingleSourceTarget(target, raw)
	if err != nil {
		return nil, err
	}
	parsed.FromNPXCommand = true

	if refOverride != "" {
		if err := validateSafeGitRef(refOverride); err != nil {
			return nil, err
		}
		parsed.Ref = refOverride
	}
	if pathOverride != "" {
		cleanSub, err := validateSafeSubpath(pathOverride)
		if err != nil {
			return nil, err
		}
		parsed.Subpath = cleanSub
	}
	if len(skillSelectors) > 0 {
		for _, sel := range skillSelectors {
			if err := validateSafeSelector(sel); err != nil {
				return nil, err
			}
		}
		parsed.SkillSelectors = skillSelectors
		parsed.SkillSelector = skillSelectors[0]
	}

	return parsed, nil
}

func parseURLSource(rawURL, rawOriginal string) (*ParsedSource, error) {
	u, err := url.Parse(rawURL)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidSource, err)
	}
	scheme := strings.ToLower(u.Scheme)
	switch scheme {
	case "https", "http":
		// 允许继续解析；ValidateRemoteFetchURL 会进一步执行 SSRF 与协议检查。
	case "file":
		return nil, fmt.Errorf("%w: file:// URLs are forbidden", ErrUnsafeScheme)
	default:
		return nil, fmt.Errorf("%w: unsupported URL scheme %q", ErrUnsafeScheme, scheme)
	}
	if strings.TrimSpace(u.Hostname()) == "" {
		return nil, fmt.Errorf("%w: missing hostname in URL", ErrInvalidSource)
	}

	host := strings.ToLower(u.Hostname())
	pathStr := strings.Trim(u.Path, "/")
	segs := splitNonEmpty(pathStr, "/")
	fragRef := strings.TrimSpace(u.Fragment)
	if fragRef != "" {
		if err := validateSafeGitRef(fragRef); err != nil {
			return nil, err
		}
	}

	// skills.sh 市场链接：https://skills.sh/<owner>/<repo>[/<skill>]
	if host == "skills.sh" || host == "www.skills.sh" {
		if len(segs) < 2 {
			return nil, fmt.Errorf("%w: invalid skills.sh URL", ErrInvalidSource)
		}
		owner, repo := segs[0], strings.TrimSuffix(segs[1], ".git")
		if !isSafeOwnerRepo(owner) || !isSafeOwnerRepo(repo) {
			return nil, fmt.Errorf("%w: invalid owner/repo in skills.sh URL", ErrInvalidSource)
		}
		p := &ParsedSource{
			Kind:       apitypes.SkillSourceKindMarket,
			RawInput:   rawOriginal,
			MarketName: apitypes.SkillMarketSkillsSh,
			Owner:      owner,
			Repo:       repo,
			RepoURL:    fmt.Sprintf("https://github.com/%s/%s.git", owner, repo),
		}
		if len(segs) >= 3 {
			sel := strings.Join(segs[2:], "/")
			if err := validateSafeSelector(sel); err != nil {
				return nil, err
			}
			p.SkillSelector = sel
			p.SkillSelectors = []string{sel}
		}
		return p, nil
	}

	// ClawHub 市场链接：
	// - 联合索引的 skills.sh 条目：https://clawhub.ai/skills-sh/<owner>/<repo>[/<skill>]
	// - 原生下载接口：https://clawhub.ai/api/v1/download?slug=<slug>[&ownerHandle=<owner>]
	// - 原生页面链接：https://clawhub.ai/<owner>/skills/<slug>、/<owner>/<slug>、/skills/<slug>
	if host == "clawhub.ai" || host == "www.clawhub.ai" {
		if len(segs) >= 3 && strings.EqualFold(segs[0], "skills-sh") {
			owner, repo := segs[1], strings.TrimSuffix(segs[2], ".git")
			if !isSafeOwnerRepo(owner) || !isSafeOwnerRepo(repo) {
				return nil, fmt.Errorf("%w: invalid owner/repo in clawhub skills-sh URL", ErrInvalidSource)
			}
			p := &ParsedSource{
				Kind:       apitypes.SkillSourceKindMarket,
				RawInput:   rawOriginal,
				MarketName: apitypes.SkillMarketSkillsSh,
				Owner:      owner,
				Repo:       repo,
				RepoURL:    fmt.Sprintf("https://github.com/%s/%s.git", owner, repo),
			}
			if len(segs) >= 4 {
				sel := strings.Join(segs[3:], "/")
				if err := validateSafeSelector(sel); err != nil {
					return nil, err
				}
				p.SkillSelector = sel
				p.SkillSelectors = []string{sel}
			}
			return p, nil
		}
		if strings.EqualFold(pathStr, "api/v1/download") {
			slug := strings.TrimSpace(u.Query().Get("slug"))
			owner := strings.TrimSpace(u.Query().Get("ownerHandle"))
			if owner == "" {
				owner = strings.TrimSpace(u.Query().Get("owner"))
			}
			if slug == "" {
				return nil, fmt.Errorf("%w: missing slug in clawhub download URL", ErrInvalidSource)
			}
			if err := validateSafeSelector(slug); err != nil {
				return nil, err
			}
			if owner != "" && !isSafeOwnerRepo(owner) {
				return nil, fmt.Errorf("%w: invalid owner in clawhub download URL", ErrInvalidSource)
			}
			return &ParsedSource{
				Kind:           apitypes.SkillSourceKindMarket,
				RawInput:       rawOriginal,
				MarketName:     apitypes.SkillMarketClawHub,
				Owner:          owner,
				SkillSelector:  slug,
				SkillSelectors: []string{slug},
				IsArchive:      true,
				RepoURL:        buildClawHubDownloadURL(owner, slug),
			}, nil
		}
		var owner, slug string
		switch {
		case len(segs) == 3 && strings.EqualFold(segs[1], "skills"):
			owner, slug = segs[0], segs[2]
		case len(segs) == 2 && strings.EqualFold(segs[0], "skills"):
			slug = segs[1]
		case len(segs) == 2:
			owner, slug = segs[0], segs[1]
		default:
			return nil, fmt.Errorf("%w: invalid clawhub.ai URL", ErrInvalidSource)
		}
		if owner != "" && !isSafeOwnerRepo(owner) {
			return nil, fmt.Errorf("%w: invalid owner in clawhub.ai URL", ErrInvalidSource)
		}
		if err := validateSafeSelector(slug); err != nil {
			return nil, err
		}
		return &ParsedSource{
			Kind:           apitypes.SkillSourceKindMarket,
			RawInput:       rawOriginal,
			MarketName:     apitypes.SkillMarketClawHub,
			Owner:          owner,
			SkillSelector:  slug,
			SkillSelectors: []string{slug},
			IsArchive:      true,
			RepoURL:        buildClawHubDownloadURL(owner, slug),
		}, nil
	}

	// GitHub URL：支持 /owner/repo、/owner/repo.git、/owner/repo/tree/<ref>/<subpath>、/owner/repo/blob/<ref>/<subpath>/SKILL.md
	if host == "github.com" || host == "www.github.com" {
		if len(segs) < 2 {
			return nil, fmt.Errorf("%w: GitHub URL must contain owner/repo", ErrInvalidSource)
		}
		owner := segs[0]
		repo := strings.TrimSuffix(segs[1], ".git")
		if !isSafeOwnerRepo(owner) || !isSafeOwnerRepo(repo) {
			return nil, fmt.Errorf("%w: invalid GitHub owner/repo", ErrInvalidSource)
		}
		p := &ParsedSource{
			Kind:     apitypes.SkillSourceKindGitHub,
			RawInput: rawOriginal,
			Owner:    owner,
			Repo:     repo,
			RepoURL:  fmt.Sprintf("https://github.com/%s/%s.git", owner, repo),
			Ref:      fragRef,
		}
		if len(segs) >= 4 && (segs[2] == "tree" || segs[2] == "blob") {
			ref := segs[3]
			if err := validateSafeGitRef(ref); err != nil {
				return nil, err
			}
			p.Ref = ref
			if len(segs) > 4 {
				subSegs := segs[4:]
				if segs[2] == "blob" && strings.EqualFold(subSegs[len(subSegs)-1], "SKILL.md") {
					subSegs = subSegs[:len(subSegs)-1]
				}
				if len(subSegs) > 0 {
					sub, err := validateSafeSubpath(strings.Join(subSegs, "/"))
					if err != nil {
						return nil, err
					}
					p.Subpath = sub
				}
			}
		}
		return p, nil
	}

	// Gitee URL：支持 /owner/repo/tree/<ref>/<subpath> 与 /blob/
	if host == "gitee.com" || host == "www.gitee.com" {
		if len(segs) < 2 {
			return nil, fmt.Errorf("%w: Gitee URL must contain owner/repo", ErrInvalidSource)
		}
		owner := segs[0]
		repo := strings.TrimSuffix(segs[1], ".git")
		p := &ParsedSource{
			Kind:     apitypes.SkillSourceKindGit,
			RawInput: rawOriginal,
			Owner:    owner,
			Repo:     repo,
			RepoURL:  fmt.Sprintf("%s://%s/%s/%s.git", scheme, u.Host, owner, repo),
			Ref:      fragRef,
		}
		if len(segs) >= 4 && (segs[2] == "tree" || segs[2] == "blob") {
			if err := validateSafeGitRef(segs[3]); err != nil {
				return nil, err
			}
			p.Ref = segs[3]
			if len(segs) > 4 {
				subSegs := segs[4:]
				if segs[2] == "blob" && strings.EqualFold(subSegs[len(subSegs)-1], "SKILL.md") {
					subSegs = subSegs[:len(subSegs)-1]
				}
				if len(subSegs) > 0 {
					sub, err := validateSafeSubpath(strings.Join(subSegs, "/"))
					if err != nil {
						return nil, err
					}
					p.Subpath = sub
				}
			}
		}
		return p, nil
	}

	// GitLab 风格 `/-/tree/<ref>/<subpath>` 或 `/-/blob/<ref>/<subpath>/SKILL.md`
	if dashIdx := indexOfSegment(segs, "-"); dashIdx >= 2 && dashIdx+2 < len(segs) && (segs[dashIdx+1] == "tree" || segs[dashIdx+1] == "blob") {
		repoSegs := segs[:dashIdx]
		ref := segs[dashIdx+2]
		if err := validateSafeGitRef(ref); err != nil {
			return nil, err
		}
		repoPath := strings.Join(repoSegs, "/")
		p := &ParsedSource{
			Kind:     apitypes.SkillSourceKindGit,
			RawInput: rawOriginal,
			Owner:    strings.Join(repoSegs[:len(repoSegs)-1], "/"),
			Repo:     strings.TrimSuffix(repoSegs[len(repoSegs)-1], ".git"),
			RepoURL:  fmt.Sprintf("%s://%s/%s.git", scheme, u.Host, strings.TrimSuffix(repoPath, ".git")),
			Ref:      ref,
		}
		if dashIdx+3 < len(segs) {
			subSegs := segs[dashIdx+3:]
			if segs[dashIdx+1] == "blob" && strings.EqualFold(subSegs[len(subSegs)-1], "SKILL.md") {
				subSegs = subSegs[:len(subSegs)-1]
			}
			if len(subSegs) > 0 {
				sub, err := validateSafeSubpath(strings.Join(subSegs, "/"))
				if err != nil {
					return nil, err
				}
				p.Subpath = sub
			}
		}
		return p, nil
	}

	// 通用 Git HTTPS/HTTP URL
	if len(segs) == 0 {
		return nil, fmt.Errorf("%w: URL missing repository path", ErrInvalidSource)
	}
	cleanURL := *u
	cleanURL.Fragment = ""
	repoName := strings.TrimSuffix(segs[len(segs)-1], ".git")
	ownerName := ""
	if len(segs) >= 2 {
		ownerName = strings.Join(segs[:len(segs)-1], "/")
	}
	return &ParsedSource{
		Kind:     apitypes.SkillSourceKindGit,
		RawInput: rawOriginal,
		Owner:    ownerName,
		Repo:     repoName,
		RepoURL:  cleanURL.String(),
		Ref:      fragRef,
	}, nil
}

func parseSCPGitSource(user, host, repoPath, rawOriginal string) (*ParsedSource, error) {
	if strings.HasPrefix(host, "-") || strings.HasPrefix(repoPath, "-") || strings.Contains(repoPath, "..") {
		return nil, fmt.Errorf("%w: unsafe SSH git path", ErrUnsafeArgument)
	}
	trimmedPath := strings.Trim(repoPath, "/")
	segs := splitNonEmpty(trimmedPath, "/")
	if len(segs) < 2 {
		return nil, fmt.Errorf("%w: invalid SSH git repository path", ErrInvalidSource)
	}
	kind := apitypes.SkillSourceKindGit
	if strings.EqualFold(host, "github.com") {
		kind = apitypes.SkillSourceKindGitHub
	}
	return &ParsedSource{
		Kind:     kind,
		RawInput: rawOriginal,
		Owner:    strings.Join(segs[:len(segs)-1], "/"),
		Repo:     strings.TrimSuffix(segs[len(segs)-1], ".git"),
		RepoURL:  fmt.Sprintf("%s@%s:%s", user, host, trimmedPath),
		IsSSH:    true,
	}, nil
}

func parseGitHubShorthand(target, rawOriginal string) (*ParsedSource, error) {
	// 拆分可选 `#ref` 与 `@skill` 选择器。
	work := target
	var ref string
	if base, frag, hasFrag := strings.Cut(work, "#"); hasFrag {
		work = base
		ref = strings.TrimSpace(frag)
		if ref == "" {
			return nil, fmt.Errorf("%w: empty ref after '#'", ErrInvalidSource)
		}
		if err := validateSafeGitRef(ref); err != nil {
			return nil, err
		}
	}

	var skillSel string
	if base, sel, hasAt := strings.Cut(work, "@"); hasAt {
		work = base
		skillSel = strings.TrimSpace(sel)
		if skillSel == "" {
			return nil, fmt.Errorf("%w: empty skill selector after '@'", ErrInvalidSource)
		}
		if err := validateSafeSelector(skillSel); err != nil {
			return nil, err
		}
	}

	segs := splitNonEmpty(work, "/")
	if len(segs) < 2 {
		return nil, fmt.Errorf("%w: expected owner/repo, URL, npx skills add, or local path", ErrInvalidSource)
	}
	owner := segs[0]
	repo := strings.TrimSuffix(segs[1], ".git")
	if !isSafeOwnerRepo(owner) || !isSafeOwnerRepo(repo) {
		return nil, fmt.Errorf("%w: invalid owner/repo %q", ErrInvalidSource, target)
	}

	p := &ParsedSource{
		Kind:     apitypes.SkillSourceKindGitHub,
		RawInput: rawOriginal,
		Owner:    owner,
		Repo:     repo,
		RepoURL:  fmt.Sprintf("https://github.com/%s/%s.git", owner, repo),
		Ref:      ref,
	}
	if len(segs) > 2 {
		sub, err := validateSafeSubpath(strings.Join(segs[2:], "/"))
		if err != nil {
			return nil, err
		}
		p.Subpath = sub
	}
	if skillSel != "" {
		p.SkillSelector = skillSel
		p.SkillSelectors = []string{skillSel}
	}
	return p, nil
}

func buildLocalSource(pathStr, rawOriginal string) (*ParsedSource, error) {
	isArch := isArchiveFilename(pathStr)
	kind := apitypes.SkillSourceKindLocal
	if isArch {
		kind = apitypes.SkillSourceKindArchive
	}
	return &ParsedSource{
		Kind:      kind,
		RawInput:  rawOriginal,
		LocalPath: pathStr,
		IsLocal:   true,
		IsArchive: isArch,
	}, nil
}

// buildClawHubDownloadURL 生成 ClawHub 官方 zip 下载接口地址。
func buildClawHubDownloadURL(owner, slug string) string {
	q := url.Values{}
	q.Set("slug", strings.TrimSpace(slug))
	if o := strings.TrimSpace(owner); o != "" {
		q.Set("ownerHandle", o)
	}
	return "https://clawhub.ai/api/v1/download?" + q.Encode()
}

// ValidateRemoteSource 校验解析后的来源是否允许发起远端拉取（拦截本地路径、file://、非法协议与 SSRF 地址）。
func ValidateRemoteSource(parsed *ParsedSource, allowPrivateNet bool) error {
	if parsed == nil {
		return ErrEmptySource
	}
	if parsed.IsLocal || parsed.Kind == apitypes.SkillSourceKindLocal || parsed.Kind == apitypes.SkillSourceKindArchive {
		return fmt.Errorf("%w: local path or archive cannot be fetched remotely", ErrUnsafeScheme)
	}
	if parsed.IsSSH {
		if !allowPrivateNet {
			return fmt.Errorf("%w: SSH git sources require an explicit private source configuration", ErrUnsafeScheme)
		}
		if strings.HasPrefix(parsed.RepoURL, "-") || hasControlChars(parsed.RepoURL) {
			return ErrUnsafeArgument
		}
		return nil
	}
	return ValidateRemoteFetchURL(parsed.RepoURL, allowPrivateNet)
}

// ValidateRemoteFetchURL 校验远端 HTTP/HTTPS 拉取地址，阻断 file://、非 HTTP(S) 协议、云元数据与未放行的内网/回环地址。
func ValidateRemoteFetchURL(rawURL string, allowPrivateNet bool) error {
	rawURL = strings.TrimSpace(rawURL)
	if rawURL == "" {
		return ErrEmptySource
	}
	if hasControlChars(rawURL) || strings.HasPrefix(rawURL, "-") {
		return ErrUnsafeArgument
	}
	lower := strings.ToLower(rawURL)
	if strings.HasPrefix(lower, "file:") || strings.HasPrefix(lower, "ext::") || strings.HasPrefix(lower, "git::") {
		return fmt.Errorf("%w: %q is blocked", ErrUnsafeScheme, rawURL)
	}

	u, err := url.Parse(rawURL)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrInvalidSource, err)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return fmt.Errorf("%w: remote fetch only allows http/https, got %q", ErrUnsafeScheme, u.Scheme)
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	if host == "" {
		return fmt.Errorf("%w: empty hostname", ErrInvalidSource)
	}

	// 无论是否放行内网私有源，云厂商元数据主机与 IP 一律永久阻断。
	if isCloudMetadataHost(host) {
		return fmt.Errorf("%w: cloud metadata endpoint %q is always blocked", ErrSSRFBlocked, host)
	}

	if !allowPrivateNet {
		if host == "localhost" || strings.HasSuffix(host, ".localhost") || strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".internal") {
			return fmt.Errorf("%w: local/internal hostname %q is blocked", ErrSSRFBlocked, host)
		}
		if ip := net.ParseIP(host); ip != nil {
			if isPrivateOrSpecialIP(ip) {
				return fmt.Errorf("%w: private/loopback IP %q is blocked", ErrSSRFBlocked, host)
			}
		}
	}

	return nil
}

func isCloudMetadataHost(host string) bool {
	switch host {
	case "169.254.169.254", "169.254.170.2", "100.100.100.200",
		"metadata.google.internal", "metadata.goog", "fd00:ec2::254":
		return true
	}
	if ip := net.ParseIP(host); ip != nil {
		if ip.Equal(net.ParseIP("169.254.169.254")) ||
			ip.Equal(net.ParseIP("169.254.170.2")) ||
			ip.Equal(net.ParseIP("100.100.100.200")) ||
			ip.Equal(net.ParseIP("fd00:ec2::254")) {
			return true
		}
	}
	return false
}

func isPrivateOrSpecialIP(ip net.IP) bool {
	if ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() || ip.IsMulticast() || ip.IsUnspecified() {
		return true
	}
	// 拦截 CGNAT 100.64.0.0/10（常用于内网与云元数据）
	if ip4 := ip.To4(); ip4 != nil {
		if ip4[0] == 100 && ip4[1] >= 64 && ip4[1] <= 127 {
			return true
		}
	}
	return false
}

func isWindowsDrivePath(s string) bool {
	return len(s) >= 3 &&
		((s[0] >= 'a' && s[0] <= 'z') || (s[0] >= 'A' && s[0] <= 'Z')) &&
		s[1] == ':' &&
		(s[2] == '\\' || s[2] == '/')
}

func isExplicitLocalPath(s string) bool {
	return strings.HasPrefix(s, "/") ||
		strings.HasPrefix(s, "\\") ||
		strings.HasPrefix(s, "./") ||
		strings.HasPrefix(s, "../") ||
		strings.HasPrefix(s, ".\\") ||
		strings.HasPrefix(s, "..\\") ||
		strings.HasPrefix(s, "~/") ||
		strings.HasPrefix(s, "~\\") ||
		s == "." || s == ".." || s == "~"
}

func isArchiveFilename(s string) bool {
	lower := strings.ToLower(s)
	return strings.HasSuffix(lower, ".zip") || strings.HasSuffix(lower, ".tar.gz") || strings.HasSuffix(lower, ".tgz")
}

func isSafeOwnerRepo(s string) bool {
	if !reOwnerRepoSeg.MatchString(s) {
		return false
	}
	return s != "." && s != ".." && !strings.Contains(s, "..")
}

func validateSafeGitRef(ref string) error {
	ref = strings.TrimSpace(ref)
	if ref == "" || strings.HasPrefix(ref, "-") || strings.Contains(ref, "..") || strings.ContainsAny(ref, " \t\r\n\\~^:?*[") || hasControlChars(ref) {
		return fmt.Errorf("%w: unsafe git ref %q", ErrUnsafeArgument, ref)
	}
	return nil
}

func validateSafeSubpath(sub string) (string, error) {
	if strings.HasPrefix(strings.TrimSpace(sub), "-") {
		return "", fmt.Errorf("%w: unsafe subpath %q", ErrUnsafeArgument, sub)
	}
	return sanitizeArchiveRelPath(sub)
}

func validateSafeSelector(sel string) error {
	sel = strings.TrimSpace(sel)
	if sel == "" || strings.HasPrefix(sel, "-") || strings.Contains(sel, "..") || strings.ContainsAny(sel, "\\\x00\r\n") || hasControlChars(sel) {
		return fmt.Errorf("%w: unsafe skill selector %q", ErrUnsafeArgument, sel)
	}
	return nil
}

func hasControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

func splitNonEmpty(s, sep string) []string {
	raw := strings.Split(s, sep)
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		if item != "" {
			out = append(out, item)
		}
	}
	return out
}

func indexOfSegment(segs []string, target string) int {
	for i, s := range segs {
		if s == target {
			return i
		}
	}
	return -1
}

// splitShellArgs 按 Shell 引号规则拆分单行命令字符串（支持单双引号与反斜杠转义）。
func splitShellArgs(input string) ([]string, error) {
	var args []string
	var cur strings.Builder
	inSingle := false
	inDouble := false
	hasToken := false

	for i := 0; i < len(input); i++ {
		c := input[i]
		switch {
		case inSingle:
			if c == '\'' {
				inSingle = false
			} else {
				cur.WriteByte(c)
			}
		case inDouble:
			if c == '\\' && i+1 < len(input) {
				i++
				cur.WriteByte(input[i])
			} else if c == '"' {
				inDouble = false
			} else {
				cur.WriteByte(c)
			}
		default:
			switch c {
			case '\'':
				inSingle = true
				hasToken = true
			case '"':
				inDouble = true
				hasToken = true
			case '\\':
				if i+1 < len(input) {
					i++
					cur.WriteByte(input[i])
					hasToken = true
				}
			case ' ', '\t':
				if hasToken {
					args = append(args, cur.String())
					cur.Reset()
					hasToken = false
				}
			default:
				cur.WriteByte(c)
				hasToken = true
			}
		}
	}
	if inSingle || inDouble {
		return nil, errors.New("unterminated quote in command")
	}
	if hasToken {
		args = append(args, cur.String())
	}
	return args, nil
}
