package server

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/ynlea/agent-status/internal/skills"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	defaultSkillBundleGCGrace    = time.Hour
	defaultSkillBundleGCInterval = 30 * time.Minute
)

type skillBundleDirState struct {
	mu     sync.Mutex
	lastGC time.Time
}

var (
	skillBundleMetaMu       sync.Mutex
	skillBundleDirStates    = make(map[string]*skillBundleDirState)
	skillServerFallbackDirs = make(map[*Server]string)
)

type skillDBDirProvider interface {
	DBDir() string
}

// skillBundleDir 解析内容寻址归档目录，默认与 SQLite 数据库同目录：<dbDir>/skill-bundles。
func (s *Server) skillBundleDir() string {
	if envDir := strings.TrimSpace(os.Getenv("AGENT_STATUS_SKILL_BUNDLE_DIR")); envDir != "" {
		return filepath.Clean(envDir)
	}
	if s.Store != nil {
		if p, ok := s.Store.(skillDBDirProvider); ok {
			if dbDir := strings.TrimSpace(p.DBDir()); dbDir != "" {
				return filepath.Join(dbDir, "skill-bundles")
			}
		}
	}
	if rc := strings.TrimSpace(s.ReleaseCacheDir); rc != "" {
		return filepath.Join(filepath.Dir(filepath.Clean(rc)), "skill-bundles")
	}
	skillBundleMetaMu.Lock()
	defer skillBundleMetaMu.Unlock()
	if dir, ok := skillServerFallbackDirs[s]; ok && dir != "" {
		return dir
	}
	dir, err := os.MkdirTemp("", "agent-status-skill-bundles-*")
	if err != nil {
		dir = filepath.Join(os.TempDir(), "agent-status-skill-bundles")
	}
	skillServerFallbackDirs[s] = dir
	return dir
}

func getSkillBundleDirState(dir string) *skillBundleDirState {
	clean := filepath.Clean(dir)
	skillBundleMetaMu.Lock()
	defer skillBundleMetaMu.Unlock()
	st, ok := skillBundleDirStates[clean]
	if !ok {
		st = &skillBundleDirState{}
		skillBundleDirStates[clean] = st
	}
	return st
}

func isValidHexSHA256(raw string) bool {
	if len(raw) != 64 {
		return false
	}
	for i := 0; i < len(raw); i++ {
		c := raw[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func skillBundleFilePath(dir, sha256Hex string) (string, error) {
	sha := strings.ToLower(strings.TrimSpace(sha256Hex))
	if !isValidHexSHA256(sha) {
		return "", fmt.Errorf("invalid sha256 %q", sha256Hex)
	}
	filename := sha + ".tar.gz"
	if filepath.Base(filename) != filename {
		return "", fmt.Errorf("unsafe bundle filename")
	}
	return filepath.Join(dir, filename), nil
}

func bundleOptionsFromSettings(settings apitypes.SkillSettings) skills.BundleOptions {
	opts := skills.DefaultBundleOptions()
	if settings.MaxBundleCompressedBytes > 0 {
		opts.MaxCompressedBytes = settings.MaxBundleCompressedBytes
	}
	if settings.MaxBundleUncompressedBytes > 0 {
		opts.MaxUncompressedBytes = settings.MaxBundleUncompressedBytes
	}
	if settings.MaxBundleFileCount > 0 {
		opts.MaxFileCount = settings.MaxBundleFileCount
	}
	return opts
}

// inspectedSkillBundle 保存解包、解析、审计并规范重打包后的完整技能归档元数据。
type inspectedSkillBundle struct {
	Bundle        apitypes.SkillBundleMeta
	Audit         apitypes.SkillAuditSummary
	Parsed        *skills.ParsedSkillMD
	SuggestedSlug string
	MarkdownBody  string
	Truncated     bool
	Warnings      []string
	Reused        bool
}

// skillBundleUploadDetailedResponse 兼容 apitypes.SkillBundleUploadResponse，同时附带审计与 SKILL.md 预检元数据。
type skillBundleUploadDetailedResponse struct {
	apitypes.SkillBundleUploadResponse
	SuggestedSlug string                     `json:"suggested_slug,omitempty"`
	Name          string                     `json:"name,omitempty"`
	Description   string                     `json:"description,omitempty"`
	License       string                     `json:"license,omitempty"`
	Compatibility string                     `json:"compatibility,omitempty"`
	AllowedTools  []string                   `json:"allowed_tools,omitempty"`
	Metadata      map[string]string          `json:"metadata,omitempty"`
	Extensions    map[string]any             `json:"extensions,omitempty"`
	MarkdownBody  string                     `json:"markdown_body,omitempty"`
	Truncated     bool                       `json:"truncated,omitempty"`
	Audit         apitypes.SkillAuditSummary `json:"audit"`
	Warnings      []string                   `json:"warnings,omitempty"`
}

func truncateUTF8Bytes(s string, maxBytes int) (string, bool) {
	if maxBytes <= 0 || len(s) <= maxBytes {
		return s, false
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut], true
}

func slugifySkillName(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return ""
	}
	var b strings.Builder
	lastDash := false
	for _, r := range s {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			lastDash = false
		case r == '-' || r == '_' || r == ' ' || r == '.' || r == '/':
			if b.Len() > 0 && !lastDash {
				b.WriteByte('-')
				lastDash = true
			}
		}
		if b.Len() >= 64 {
			break
		}
	}
	out := strings.Trim(b.String(), "-_")
	if len(out) > 64 {
		out = strings.Trim(out[:64], "-_")
	}
	if !apitypes.ValidSkillSlug(out) {
		return ""
	}
	return out
}

func deriveSkillSlug(fm skills.SkillFrontmatter, fallbackHints ...string) string {
	if slug := slugifySkillName(fm.Name); slug != "" {
		return slug
	}
	for _, h := range fallbackHints {
		if slug := slugifySkillName(h); slug != "" {
			return slug
		}
	}
	return "skill"
}

// findSkillMDInDir 在指定目录根层查找 SKILL.md（精确大小写优先，其次不区分大小写）。
func findSkillMDInDir(dir string) (string, bool) {
	exact := filepath.Join(dir, "SKILL.md")
	if info, err := os.Stat(exact); err == nil && !info.IsDir() {
		return exact, true
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return "", false
	}
	for _, ent := range entries {
		if ent.IsDir() {
			continue
		}
		if strings.EqualFold(ent.Name(), "SKILL.md") {
			return filepath.Join(dir, ent.Name()), true
		}
	}
	return "", false
}

// resolveUnpackedSkillRoot 定位解压目录中的技能根目录（支持单层包裹文件夹，如 my-skill/SKILL.md）。
func resolveUnpackedSkillRoot(tmpDir string) (skillDir string, wrapperHint string, ok bool) {
	if _, found := findSkillMDInDir(tmpDir); found {
		return tmpDir, "", true
	}
	entries, err := os.ReadDir(tmpDir)
	if err != nil {
		return "", "", false
	}
	var candidateDirs []string
	for _, ent := range entries {
		name := ent.Name()
		if skills.ShouldExcludeEntryName(name) || strings.EqualFold(name, "__MACOSX") {
			continue
		}
		if !ent.IsDir() {
			// 根目录同时存在非目录文件且无 SKILL.md，说明不是单包裹目录结构。
			return "", "", false
		}
		candidateDirs = append(candidateDirs, name)
	}
	if len(candidateDirs) == 1 {
		sub := filepath.Join(tmpDir, candidateDirs[0])
		if _, found := findSkillMDInDir(sub); found {
			return sub, candidateDirs[0], true
		}
	}
	return "", "", false
}

// storeSkillBundleBytesAtomically 将校验通过的 .tar.gz 归档原子落盘至内容寻址目录。
func (s *Server) storeSkillBundleBytesAtomically(sha256Hex string, data []byte) (reused bool, err error) {
	dir := s.skillBundleDir()
	dstPath, err := skillBundleFilePath(dir, sha256Hex)
	if err != nil {
		return false, err
	}
	st := getSkillBundleDirState(dir)
	st.mu.Lock()
	defer st.mu.Unlock()

	if err := os.MkdirAll(dir, 0o755); err != nil {
		return false, fmt.Errorf("create skill bundle dir: %w", err)
	}
	if _, statErr := os.Stat(dstPath); statErr == nil {
		if existingSum, herr := fileSHA256(dstPath); herr == nil && existingSum == sha256Hex {
			now := time.Now().UTC()
			_ = os.Chtimes(dstPath, now, now)
			return true, nil
		}
		_ = os.Remove(dstPath)
	}

	tmpFile, err := os.CreateTemp(dir, ".tmp-bundle-*")
	if err != nil {
		return false, fmt.Errorf("create temp bundle file: %w", err)
	}
	tmpPath := tmpFile.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if _, err := tmpFile.Write(data); err != nil {
		_ = tmpFile.Close()
		return false, err
	}
	if err := tmpFile.Sync(); err != nil {
		_ = tmpFile.Close()
		return false, err
	}
	if err := tmpFile.Close(); err != nil {
		return false, err
	}
	if err := os.Chmod(tmpPath, 0o644); err != nil {
		return false, err
	}
	if err := os.Rename(tmpPath, dstPath); err != nil {
		return false, err
	}
	cleanup = false
	return false, nil
}

// ingestSkillDir 对已准备好的技能目录执行 SKILL.md 校验、静态安全审计、规范 .tar.gz 打包与内容寻址落盘。
func (s *Server) ingestSkillDir(skillDir string, opts skills.BundleOptions, slugHints ...string) (*inspectedSkillBundle, error) {
	skillMDPath, found := findSkillMDInDir(skillDir)
	if !found {
		return nil, errSkillMDNotFound
	}
	parsed, err := skills.ParseSkillFile(skillMDPath)
	if err != nil {
		return nil, fmt.Errorf("parse SKILL.md: %w", err)
	}
	suggestedSlug := deriveSkillSlug(parsed.Frontmatter, slugHints...)
	warnings := append([]string(nil), parsed.Warnings...)
	warnings = append(warnings, skills.ValidateFrontmatter(parsed.Frontmatter, suggestedSlug)...)

	audit, err := skills.AuditDir(skillDir)
	if err != nil {
		return nil, fmt.Errorf("audit skill dir: %w", err)
	}
	if audit == nil {
		audit = &apitypes.SkillAuditSummary{RiskLevel: apitypes.SkillAuditSeverityNone, AuditedAt: time.Now().UTC()}
	}

	bundleBytes, meta, err := skills.PackTarGzBytes(skillDir, &opts)
	if err != nil {
		return nil, err
	}
	reused, err := s.storeSkillBundleBytesAtomically(meta.SHA256, bundleBytes)
	if err != nil {
		return nil, err
	}

	mdBody, truncated := truncateUTF8Bytes(parsed.Body, apitypes.SkillReadFileMaxBytes)
	return &inspectedSkillBundle{
		Bundle:        *meta,
		Audit:         *audit,
		Parsed:        parsed,
		SuggestedSlug: suggestedSlug,
		MarkdownBody:  mdBody,
		Truncated:     truncated,
		Warnings:      warnings,
		Reused:        reused,
	}, nil
}

var (
	errSkillMDNotFound        = errors.New("SKILL.md not found in skill archive")
	errSkillBundleSHAMismatch = errors.New("uploaded bundle sha256 mismatch")
	errSkillBundleNotFound    = errors.New("skill bundle not found")
)

// ingestSkillArchiveBytes 解包校验上传或拉取的 .tar.gz / .zip 归档，执行审计、规范重打包与内容寻址持久化。
func (s *Server) ingestSkillArchiveBytes(raw []byte, expectedSHA string, opts skills.BundleOptions, slugHints ...string) (*inspectedSkillBundle, error) {
	if len(raw) == 0 {
		return nil, fmt.Errorf("%w: empty archive", skills.ErrUnsupportedArchive)
	}
	if int64(len(raw)) > opts.MaxCompressedBytes {
		return nil, fmt.Errorf("%w: %d > %d", skills.ErrArchiveTooLarge, len(raw), opts.MaxCompressedBytes)
	}

	rawSum := sha256.Sum256(raw)
	rawSHA := hex.EncodeToString(rawSum[:])
	isGzipTar := len(raw) >= 2 && raw[0] == 0x1f && raw[1] == 0x8b

	tmpDir, err := os.MkdirTemp("", "agent-status-skill-unpack-*")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmpDir)

	unpackOpts := opts
	unpackOpts.StripSingleRootDir = false
	if _, err := skills.UnpackArchiveBytes(raw, tmpDir, &unpackOpts); err != nil {
		return nil, err
	}

	skillDir, wrapperHint, ok := resolveUnpackedSkillRoot(tmpDir)
	if !ok {
		return nil, errSkillMDNotFound
	}
	hints := make([]string, 0, len(slugHints)+1)
	if wrapperHint != "" {
		hints = append(hints, wrapperHint)
	}
	hints = append(hints, slugHints...)

	skillMDPath, _ := findSkillMDInDir(skillDir)
	parsed, err := skills.ParseSkillFile(skillMDPath)
	if err != nil {
		return nil, fmt.Errorf("parse SKILL.md: %w", err)
	}
	suggestedSlug := deriveSkillSlug(parsed.Frontmatter, hints...)
	warnings := append([]string(nil), parsed.Warnings...)
	warnings = append(warnings, skills.ValidateFrontmatter(parsed.Frontmatter, suggestedSlug)...)

	audit, err := skills.AuditDir(skillDir)
	if err != nil {
		return nil, fmt.Errorf("audit skill dir: %w", err)
	}
	if audit == nil {
		audit = &apitypes.SkillAuditSummary{RiskLevel: apitypes.SkillAuditSeverityNone, AuditedAt: time.Now().UTC()}
	}

	canonicalBytes, meta, err := skills.PackTarGzBytes(skillDir, &opts)
	if err != nil {
		return nil, err
	}

	storeBytes := canonicalBytes
	if expectedSHA != "" {
		exp := strings.ToLower(strings.TrimSpace(expectedSHA))
		if meta.SHA256 == exp {
			storeBytes = canonicalBytes
		} else if isGzipTar && skillDir == tmpDir && rawSHA == exp {
			// 调用方按外部 tar 工具打包并指定了该 SHA-256；已通过全量安全解包校验，可原样保存以保持哈希一致。
			storeBytes = raw
			meta.SHA256 = rawSHA
			meta.CompressedBytes = int64(len(raw))
		} else {
			return nil, fmt.Errorf("%w: expected %s, got canonical %s (raw %s)", errSkillBundleSHAMismatch, exp, meta.SHA256, rawSHA)
		}
	}

	reused, err := s.storeSkillBundleBytesAtomically(meta.SHA256, storeBytes)
	if err != nil {
		return nil, err
	}

	mdBody, truncated := truncateUTF8Bytes(parsed.Body, apitypes.SkillReadFileMaxBytes)
	return &inspectedSkillBundle{
		Bundle:        *meta,
		Audit:         *audit,
		Parsed:        parsed,
		SuggestedSlug: suggestedSlug,
		MarkdownBody:  mdBody,
		Truncated:     truncated,
		Warnings:      warnings,
		Reused:        reused,
	}, nil
}

// inspectStoredSkillBundle 从服务端内容寻址目录重新解包、校验哈希并执行权威静态安全审计（防止客户端伪造审计结论）。
func (s *Server) inspectStoredSkillBundle(sha256Hex string, settings apitypes.SkillSettings) (*inspectedSkillBundle, error) {
	dir := s.skillBundleDir()
	path, err := skillBundleFilePath(dir, sha256Hex)
	if err != nil {
		return nil, err
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, errSkillBundleNotFound
		}
		return nil, err
	}
	sum := sha256.Sum256(raw)
	actualSHA := hex.EncodeToString(sum[:])
	wantSHA := strings.ToLower(strings.TrimSpace(sha256Hex))
	if actualSHA != wantSHA {
		return nil, fmt.Errorf("%w: stored bundle corrupted (%s != %s)", errSkillBundleSHAMismatch, actualSHA, wantSHA)
	}

	opts := bundleOptionsFromSettings(settings)
	tmpDir, err := os.MkdirTemp("", "agent-status-skill-inspect-*")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmpDir)

	unpackOpts := opts
	unpackOpts.StripSingleRootDir = false
	if _, err := skills.UnpackArchiveBytes(raw, tmpDir, &unpackOpts); err != nil {
		return nil, err
	}
	skillDir, wrapperHint, ok := resolveUnpackedSkillRoot(tmpDir)
	if !ok {
		return nil, errSkillMDNotFound
	}
	skillMDPath, _ := findSkillMDInDir(skillDir)
	parsed, err := skills.ParseSkillFile(skillMDPath)
	if err != nil {
		return nil, fmt.Errorf("parse SKILL.md: %w", err)
	}
	hashRes, err := skills.HashDir(skillDir)
	if err != nil {
		return nil, fmt.Errorf("hash skill dir: %w", err)
	}
	audit, err := skills.AuditDir(skillDir)
	if err != nil {
		return nil, fmt.Errorf("audit skill dir: %w", err)
	}
	if audit == nil {
		audit = &apitypes.SkillAuditSummary{RiskLevel: apitypes.SkillAuditSeverityNone, AuditedAt: time.Now().UTC()}
	}
	suggestedSlug := deriveSkillSlug(parsed.Frontmatter, wrapperHint)
	warnings := append([]string(nil), parsed.Warnings...)
	warnings = append(warnings, skills.ValidateFrontmatter(parsed.Frontmatter, suggestedSlug)...)
	mdBody, truncated := truncateUTF8Bytes(parsed.Body, apitypes.SkillReadFileMaxBytes)

	return &inspectedSkillBundle{
		Bundle: apitypes.SkillBundleMeta{
			SHA256:            wantSHA,
			TreeSHA256:        hashRes.TreeSHA256,
			CompressedBytes:   int64(len(raw)),
			UncompressedBytes: hashRes.TotalBytes,
			FileCount:         hashRes.FileCount,
			Files:             hashRes.Files,
		},
		Audit:         *audit,
		Parsed:        parsed,
		SuggestedSlug: suggestedSlug,
		MarkdownBody:  mdBody,
		Truncated:     truncated,
		Warnings:      warnings,
		Reused:        true,
	}, nil
}

// ReauditLegacyStoredSkills 在服务启动时自动刷新仍保存旧版英文审计结果的历史技能记录。
func (s *Server) ReauditLegacyStoredSkills() int {
	if s == nil || s.Store == nil {
		return 0
	}
	records, err := s.Store.ListSkillRecords()
	if err != nil {
		return 0
	}
	settings, err := s.Store.GetSkillSettings()
	if err != nil {
		return 0
	}
	updated := 0
	for _, rec := range records {
		if strings.TrimSpace(rec.BundleSHA256) == "" || !hasLegacyEnglishAudit(rec.Audit) {
			continue
		}
		inspected, ierr := s.inspectStoredSkillBundle(rec.BundleSHA256, settings)
		if ierr != nil {
			continue
		}
		nextAudit := inspected.Audit
		if rec.Audit.Acknowledged {
			nextAudit.Acknowledged = true
			nextAudit.AcknowledgedAt = rec.Audit.AcknowledgedAt
		}
		rec.Audit = nextAudit
		if _, _, uerr := s.Store.UpsertSkillRecord(rec); uerr == nil {
			updated++
		}
	}
	if updated > 0 && s.Logger != nil {
		s.Logger.Info("已按最新静态安全审计规则刷新历史技能审计结果", "updated", updated)
	}
	return updated
}

func hasLegacyEnglishAudit(sum apitypes.SkillAuditSummary) bool {
	for _, f := range sum.Findings {
		if strings.TrimSpace(f.Title) != "" && !containsHanRune(f.Title) {
			return true
		}
		if strings.TrimSpace(f.Description) != "" && !containsHanRune(f.Description) {
			return true
		}
	}
	return false
}

func containsHanRune(s string) bool {
	for _, r := range s {
		if unicode.Is(unicode.Han, r) {
			return true
		}
	}
	return false
}

// GCOrphanSkillBundles 清理未被任何技能记录引用且超过宽限期的孤儿归档文件及遗留临时文件。
func (s *Server) GCOrphanSkillBundles(grace time.Duration) (int, error) {
	if s.Store == nil {
		return 0, nil
	}
	if grace < 0 {
		grace = 0
	}
	dir := s.skillBundleDir()
	refs, err := s.Store.ListReferencedSkillBundleSHAs()
	if err != nil {
		return 0, err
	}

	st := getSkillBundleDirState(dir)
	st.mu.Lock()
	defer st.mu.Unlock()

	entries, err := os.ReadDir(dir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return 0, nil
		}
		return 0, err
	}

	cutoff := time.Now().UTC().Add(-grace)
	deleted := 0
	for _, ent := range entries {
		if ent.IsDir() {
			continue
		}
		name := ent.Name()
		fullPath := filepath.Join(dir, name)
		info, ierr := ent.Info()
		if ierr != nil {
			continue
		}
		if strings.HasPrefix(name, ".tmp-bundle-") {
			if !info.ModTime().UTC().After(cutoff) {
				if os.Remove(fullPath) == nil {
					deleted++
				}
			}
			continue
		}
		if !strings.HasSuffix(name, ".tar.gz") {
			continue
		}
		sha := strings.TrimSuffix(name, ".tar.gz")
		if !isValidHexSHA256(sha) {
			continue
		}
		if _, referenced := refs[sha]; referenced {
			continue
		}
		if info.ModTime().UTC().After(cutoff) {
			continue
		}
		if os.Remove(fullPath) == nil {
			deleted++
		}
	}
	st.lastGC = time.Now().UTC()
	return deleted, nil
}

// maybeRunSkillBundleGC 节流触发后台孤儿归档清理，避免频繁扫盘或测试期间泄露常驻协程。
func (s *Server) maybeRunSkillBundleGC() {
	dir := s.skillBundleDir()
	st := getSkillBundleDirState(dir)
	st.mu.Lock()
	due := st.lastGC.IsZero() || time.Since(st.lastGC) >= defaultSkillBundleGCInterval
	if due {
		st.lastGC = time.Now().UTC()
	}
	st.mu.Unlock()
	if !due {
		return
	}
	go func() {
		if deleted, err := s.GCOrphanSkillBundles(defaultSkillBundleGCGrace); err == nil && deleted > 0 {
			s.log().Info("孤儿技能归档已清理", "数量", deleted)
		}
	}()
}

// readSkillBundleUploadPayload 从原始二进制体或 multipart/form-data 中安全读取受限体积的归档字节与可选文件名。
func readSkillBundleUploadPayload(w http.ResponseWriter, r *http.Request, maxBytes int64) ([]byte, string, error) {
	ct := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	if strings.HasPrefix(ct, "multipart/form-data") {
		r.Body = http.MaxBytesReader(w, r.Body, maxBytes+(1<<20))
		mr, err := r.MultipartReader()
		if err != nil {
			return nil, "", fmt.Errorf("parse multipart body: %w", err)
		}
		var fallbackData []byte
		var fallbackName string
		for {
			part, err := mr.NextPart()
			if errors.Is(err, io.EOF) {
				break
			}
			if err != nil {
				return nil, "", fmt.Errorf("read multipart part: %w", err)
			}
			fname := part.FileName()
			field := part.FormName()
			if fname == "" && field != "file" && field != "bundle" {
				_ = part.Close()
				continue
			}
			data, rerr := io.ReadAll(io.LimitReader(part, maxBytes+1))
			_ = part.Close()
			if rerr != nil {
				return nil, "", rerr
			}
			if int64(len(data)) > maxBytes {
				return nil, "", fmt.Errorf("%w: exceeds %d bytes", skills.ErrArchiveTooLarge, maxBytes)
			}
			if field == "file" || field == "bundle" {
				return data, fname, nil
			}
			if fallbackData == nil {
				fallbackData = data
				fallbackName = fname
			}
		}
		if fallbackData == nil {
			return nil, "", fmt.Errorf("%w: missing archive file part", skills.ErrUnsupportedArchive)
		}
		return fallbackData, fallbackName, nil
	}

	data, err := io.ReadAll(io.LimitReader(r.Body, maxBytes+1))
	if err != nil {
		return nil, "", err
	}
	if int64(len(data)) > maxBytes {
		return nil, "", fmt.Errorf("%w: exceeds %d bytes", skills.ErrArchiveTooLarge, maxBytes)
	}
	return data, "", nil
}

func writeSkillArchiveError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, skills.ErrArchiveTooLarge):
		writeErr(w, http.StatusRequestEntityTooLarge, "archive_too_large", err.Error())
	case errors.Is(err, skills.ErrUncompressedTooLarge):
		writeErr(w, http.StatusRequestEntityTooLarge, "uncompressed_too_large", err.Error())
	case errors.Is(err, skills.ErrTooManyFiles):
		writeErr(w, http.StatusBadRequest, "too_many_files", err.Error())
	case errors.Is(err, skills.ErrPathTraversal):
		writeErr(w, http.StatusBadRequest, "unsafe_path_traversal", err.Error())
	case errors.Is(err, skills.ErrSymlinkBlocked), errors.Is(err, skills.ErrHardlinkBlocked), errors.Is(err, skills.ErrSpecialFileBlocked):
		writeErr(w, http.StatusBadRequest, "unsafe_archive_entry", err.Error())
	case errors.Is(err, skills.ErrUnsupportedArchive):
		writeErr(w, http.StatusBadRequest, "unsupported_archive", err.Error())
	case errors.Is(err, errSkillMDNotFound):
		writeErr(w, http.StatusBadRequest, "skill_md_not_found", err.Error())
	case errors.Is(err, errSkillBundleSHAMismatch):
		writeErr(w, http.StatusBadRequest, "sha256_mismatch", err.Error())
	case errors.Is(err, errSkillBundleNotFound):
		writeErr(w, http.StatusNotFound, "bundle_not_found", err.Error())
	case errors.Is(err, skills.ErrUnclosedFrontmatter):
		writeErr(w, http.StatusBadRequest, "invalid_frontmatter", err.Error())
	default:
		writeErr(w, http.StatusBadRequest, "invalid_skill_bundle", err.Error())
	}
}

func (s *Server) handleSkillBundleUpload(w http.ResponseWriter, r *http.Request, expectedSHA string) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	if expectedSHA != "" {
		expectedSHA = strings.ToLower(strings.TrimSpace(expectedSHA))
		if !isValidHexSHA256(expectedSHA) {
			writeErr(w, http.StatusBadRequest, "invalid_sha256", "sha256 must be 64 lowercase hex characters")
			return
		}
	}

	settings, err := s.Store.GetSkillSettings()
	if err != nil {
		s.writeSkillError(w, err, "读取技能归档配置失败")
		return
	}
	opts := bundleOptionsFromSettings(settings)

	raw, filename, err := readSkillBundleUploadPayload(w, r, opts.MaxCompressedBytes)
	if err != nil {
		writeSkillArchiveError(w, err)
		return
	}

	var hints []string
	if filename != "" {
		base := filepath.Base(filename)
		base = strings.TrimSuffix(base, ".tar.gz")
		base = strings.TrimSuffix(base, ".tgz")
		base = strings.TrimSuffix(base, ".zip")
		if base != "" {
			hints = append(hints, base)
		}
	}

	inspected, err := s.ingestSkillArchiveBytes(raw, expectedSHA, opts, hints...)
	if err != nil {
		writeSkillArchiveError(w, err)
		return
	}
	s.maybeRunSkillBundleGC()

	resp := skillBundleUploadDetailedResponse{
		SkillBundleUploadResponse: apitypes.SkillBundleUploadResponse{
			OK:     true,
			Bundle: inspected.Bundle,
			Reused: inspected.Reused,
		},
		SuggestedSlug: inspected.SuggestedSlug,
		Name:          inspected.Parsed.Frontmatter.Name,
		Description:   inspected.Parsed.Frontmatter.Description,
		License:       inspected.Parsed.Frontmatter.License,
		Compatibility: inspected.Parsed.Frontmatter.Compatibility,
		AllowedTools:  inspected.Parsed.Frontmatter.AllowedTools,
		Metadata:      inspected.Parsed.Frontmatter.Metadata,
		Extensions:    inspected.Parsed.Frontmatter.Extensions,
		MarkdownBody:  inspected.MarkdownBody,
		Truncated:     inspected.Truncated,
		Audit:         inspected.Audit,
		Warnings:      inspected.Warnings,
	}
	if resp.Name == "" {
		resp.Name = resp.SuggestedSlug
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleSkillBundleDownload(w http.ResponseWriter, r *http.Request, sha256Arg string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET or HEAD required")
		return
	}
	sha := strings.ToLower(strings.TrimSpace(sha256Arg))
	if !isValidHexSHA256(sha) {
		writeErr(w, http.StatusBadRequest, "invalid_sha256", "sha256 must be 64 lowercase hex characters")
		return
	}
	path, err := skillBundleFilePath(s.skillBundleDir(), sha)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_sha256", err.Error())
		return
	}
	f, err := os.Open(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			writeErr(w, http.StatusNotFound, "bundle_not_found", "skill bundle not found")
			return
		}
		writeErr(w, http.StatusInternalServerError, "bundle_read_error", "failed to open skill bundle")
		return
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || fi.IsDir() {
		writeErr(w, http.StatusNotFound, "bundle_not_found", "skill bundle not found")
		return
	}

	w.Header().Set("Content-Type", "application/gzip")
	w.Header().Set("Content-Disposition", fmt.Sprintf("attachment; filename=%q", sha+".tar.gz"))
	w.Header().Set("X-Content-SHA256", sha)
	w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
	http.ServeContent(w, r, sha+".tar.gz", fi.ModTime(), f)
}

func isTarGzBytes(raw []byte) bool {
	return len(raw) >= 2 && bytes.Equal(raw[:2], []byte{0x1f, 0x8b})
}
