package mcpclients

import (
	"fmt"
	"os"
	"strings"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	// MaxApplyCASAttempts 写入客户端配置前的最大 CAS 重试次数。
	MaxApplyCASAttempts = 3
	// DefaultPreviewMaxBytes 预览文本字段默认截断上限（48 KiB，与远程命令 result_json 约束保持一致）。
	DefaultPreviewMaxBytes = 48 * 1024
)

// SetupRequest 描述客户端配置预览与一键写入的参数。
type SetupRequest struct {
	Client           string   // 预设客户端 ID 或别名
	TargetPath       string   // 可选候选路径覆盖（必须位于该客户端白名单内）
	GatewayURL       string   // 网关 MCP URL（如 http://127.0.0.1:18790/mcp 或含 ?project=<id>）
	Token            string   // 入口令牌明文（写入 Authorization: Bearer <token>）
	ServerKey        string   // 网关在客户端配置中的服务键名，默认 qingya
	ArchiveOldMCPs   bool     // 是否一并归档/移除已迁移的旧 MCP 条目
	ArchiveKeys      []string // 显式指定要归档移除的旧键名列表
	EnabledUpstreams []string // 已启用的网关上游名称/标题集合，用于检测可复用的旧 MCP
	ExpectedSHA256   string   // 可选 CAS 预期哈希（防止预览后文件被修改）
	RedactPreview    bool     // 预览内容与 diff 是否自动脱敏敏感凭据
	MaxContentBytes  int      // 预览文本上限：0 使用默认 48 KiB，<0 不截断
}

// PreviewDetail 在标准 MCPClientPreviewResult 之外附带预期文件哈希与检测到的冲突信息。
type PreviewDetail struct {
	Result         apitypes.MCPClientPreviewResult
	ExpectedSHA256 string
	Conflicts      []string
}

// testBeforeCASCheckHook 仅用于单测确定性地注入并发修改事件，生产环境恒为 nil。
var testBeforeCASCheckHook func(stage int, targetPath string)

// DetectClient 探测单个客户端（含 16 个支持预设及 dsh/cline/zed 等仅可见性预设）的接入状态。
func DetectClient(env Env, clientID, gatewayURL, serverKey string, enabledUpstreamKeys ...[]string) (apitypes.MCPClientSetupStatus, error) {
	spec, ok := LookupPreset(clientID)
	if !ok {
		return apitypes.MCPClientSetupStatus{}, fmt.Errorf("unknown client preset: %q", clientID)
	}
	sk := effectiveServerKey(serverKey)
	if !spec.Supported {
		return apitypes.MCPClientSetupStatus{
			Client:      spec.ID,
			DisplayName: spec.DisplayName,
			Format:      spec.Format,
			Supported:   false,
			ServerKey:   sk,
		}, nil
	}

	nenv := env.normalized()
	gwURL := strings.TrimSpace(gatewayURL)
	if gwURL == "" {
		gwURL = defaultGatewayURL()
	}
	var flatEnabled []string
	for _, list := range enabledUpstreamKeys {
		flatEnabled = append(flatEnabled, list...)
	}
	enabledSet := buildEnabledKeySet(flatEnabled)
	return detectSingleSupportedClient(spec, nenv, gwURL, sk, enabledSet), nil
}

// DetectClients 探测全部 16 个支持自动接入的预设客户端的安装状态、候选路径与网关接入状态。
func DetectClients(env Env, gatewayURL, serverKey string, enabledUpstreamKeys ...[]string) []apitypes.MCPClientSetupStatus {
	nenv := env.normalized()
	sk := effectiveServerKey(serverKey)
	gwURL := strings.TrimSpace(gatewayURL)
	if gwURL == "" {
		gwURL = defaultGatewayURL()
	}

	var flatEnabled []string
	for _, list := range enabledUpstreamKeys {
		flatEnabled = append(flatEnabled, list...)
	}
	enabledSet := buildEnabledKeySet(flatEnabled)

	statuses := make([]apitypes.MCPClientSetupStatus, 0, len(supportedClientSpecs))
	for _, spec := range supportedClientSpecs {
		statuses = append(statuses, detectSingleSupportedClient(spec, nenv, gwURL, sk, enabledSet))
	}
	return statuses
}

func detectSingleSupportedClient(spec ClientSpec, nenv Env, gwURL, sk string, enabledSet map[string]bool) apitypes.MCPClientSetupStatus {
	targets, err := CandidateTargets(spec.ID, nenv)
	if err != nil {
		return apitypes.MCPClientSetupStatus{
			Client:      spec.ID,
			DisplayName: spec.DisplayName,
			Format:      spec.Format,
			Supported:   spec.Supported,
			ServerKey:   sk,
		}
	}
	candidates := make([]string, 0, len(targets))
	pathStates := make([]apitypes.MCPClientPathState, 0, len(targets))

	var (
		anyExists     bool
		anyConfigured bool
		defaultPath   string
		allReusable   []string
		reusableSeen  = make(map[string]bool)
	)

	for _, t := range targets {
		candidates = append(candidates, t.Path)
		raw, exists, readErr := ReadBoundedFile(t.Path)
		state := apitypes.MCPClientPathState{
			Path:       t.Path,
			FileExists: exists && readErr == nil,
		}
		if exists && readErr == nil {
			anyExists = true
			if defaultPath == "" {
				defaultPath = t.Path
			}
			cfg, reusable := probeConfigEntries(spec, raw, sk, gwURL, enabledSet)
			state.Configured = cfg
			state.ReusableOldMCPs = reusable
			if cfg {
				anyConfigured = true
			}
			for _, r := range reusable {
				if !reusableSeen[r] {
					reusableSeen[r] = true
					allReusable = append(allReusable, r)
				}
			}
		}
		pathStates = append(pathStates, state)
	}

	if defaultPath == "" && len(candidates) > 0 {
		defaultPath = candidates[0]
	}

	return apitypes.MCPClientSetupStatus{
		Client:          spec.ID,
		DisplayName:     spec.DisplayName,
		Format:          spec.Format,
		Supported:       spec.Supported,
		Installed:       isClientInstalled(spec, nenv, targets),
		DefaultPath:     defaultPath,
		CandidatePaths:  candidates,
		FileExists:      anyExists,
		Configured:      anyConfigured,
		ServerKey:       sk,
		ReusableOldMCPs: allReusable,
		PathStates:      pathStates,
	}
}

// PreviewClient 生成指定客户端配置接入的只读差异预览（统一 diff、修改前后文本、旧条目提示）。
func PreviewClient(env Env, req SetupRequest) (apitypes.MCPClientPreviewResult, error) {
	detail, err := PreviewClientDetailed(env, req)
	if err != nil {
		return apitypes.MCPClientPreviewResult{}, err
	}
	return detail.Result, nil
}

// PreviewClientDetailed 生成包含预期 SHA-256 哈希与键冲突详情的只读差异预览。
func PreviewClientDetailed(env Env, req SetupRequest) (PreviewDetail, error) {
	nenv := env.normalized()
	spec, targetPath, err := ResolveWhitelistedPath(req.Client, req.TargetPath, nenv)
	if err != nil {
		return PreviewDetail{}, err
	}

	unlock := acquirePathLock(targetPath, nenv.GOOS)
	defer unlock()

	sk := effectiveServerKey(req.ServerKey)
	gwURL := strings.TrimSpace(req.GatewayURL)
	if gwURL == "" {
		gwURL = defaultGatewayURL()
	}

	existingBytes, exists, err := ReadBoundedFile(targetPath)
	if err != nil {
		return PreviewDetail{}, err
	}

	var expectedHash string
	if exists {
		expectedHash = sha256Hex(existingBytes)
	}

	enabledSet := buildEnabledKeySet(req.EnabledUpstreams)
	configured, reusable := probeConfigEntries(spec, existingBytes, sk, gwURL, enabledSet)
	archiveKeys := resolveArchiveKeys(req, reusable)

	conflicts := detectServerKeyConflicts(spec, existingBytes, exists, sk, gwURL)

	mergeRes, err := MergeClientConfig(spec, existingBytes, exists, MergeOptions{
		MCPURL:           gwURL,
		Token:            req.Token,
		ServerKey:        sk,
		ArchiveUpstreams: archiveKeys,
	})
	if err != nil {
		return PreviewDetail{}, err
	}

	beforeText := string(existingBytes)
	afterText := string(mergeRes.NextBytes)
	if req.RedactPreview {
		beforeText = RedactConfigText(beforeText)
		afterText = RedactConfigText(afterText)
	}
	diffText := UnifiedDiff(normalizeSlashPath(targetPath), normalizeSlashPath(targetPath), beforeText, afterText)

	maxBytes := req.MaxContentBytes
	if maxBytes == 0 {
		maxBytes = DefaultPreviewMaxBytes
	}
	truncated := false
	if maxBytes > 0 {
		var t1, t2, t3 bool
		beforeText, t1 = truncateUTF8Bytes(beforeText, maxBytes)
		afterText, t2 = truncateUTF8Bytes(afterText, maxBytes)
		diffText, t3 = truncateUTF8Bytes(diffText, maxBytes)
		truncated = t1 || t2 || t3
	}

	res := apitypes.MCPClientPreviewResult{
		OK:              true,
		Client:          spec.ID,
		TargetPath:      normalizeSlashPath(targetPath),
		ServerKey:       mergeRes.ServerKey,
		FileExists:      exists,
		Configured:      configured,
		UpToDate:        mergeRes.Unchanged,
		ReusableOldMCPs: reusable,
		CurrentContent:  beforeText,
		ProposedContent: afterText,
		DiffText:        diffText,
		Truncated:       truncated,
	}

	return PreviewDetail{
		Result:         res,
		ExpectedSHA256: expectedHash,
		Conflicts:      conflicts,
	}, nil
}

// ApplyClient 以按路径加锁 + 3 次 CAS 哈希守卫 + 去重滚动快照 + 符号链接安全原子写入的方式应用客户端配置。
func ApplyClient(env Env, snapshotDir string, req SetupRequest) (apitypes.MCPClientApplyResult, error) {
	nenv := env.normalized()
	spec, targetPath, err := ResolveWhitelistedPath(req.Client, req.TargetPath, nenv)
	if err != nil {
		return apitypes.MCPClientApplyResult{}, err
	}

	unlock := acquirePathLock(targetPath, nenv.GOOS)
	defer unlock()

	sk := effectiveServerKey(req.ServerKey)
	gwURL := strings.TrimSpace(req.GatewayURL)
	if gwURL == "" {
		gwURL = defaultGatewayURL()
	}
	enabledSet := buildEnabledKeySet(req.EnabledUpstreams)

	for attempt := 0; attempt < MaxApplyCASAttempts; attempt++ {
		existingBytes, exists, err := ReadBoundedFile(targetPath)
		if err != nil {
			return apitypes.MCPClientApplyResult{}, err
		}
		var expectedHash string
		if exists {
			expectedHash = sha256Hex(existingBytes)
		}

		// 若调用方传入了预览阶段的预期哈希，首次即强制校验。
		if attempt == 0 && strings.TrimSpace(req.ExpectedSHA256) != "" {
			if !strings.EqualFold(expectedHash, strings.TrimSpace(req.ExpectedSHA256)) {
				return apitypes.MCPClientApplyResult{}, fmt.Errorf("%w: expected %q, got %q", ErrCASConflict, req.ExpectedSHA256, expectedHash)
			}
		}

		_, reusable := probeConfigEntries(spec, existingBytes, sk, gwURL, enabledSet)
		archiveKeys := resolveArchiveKeys(req, reusable)

		mergeRes, err := MergeClientConfig(spec, existingBytes, exists, MergeOptions{
			MCPURL:           gwURL,
			Token:            req.Token,
			ServerKey:        sk,
			ArchiveUpstreams: archiveKeys,
		})
		if err != nil {
			return apitypes.MCPClientApplyResult{}, err
		}

		// 内容完全一致时直接返回 unchanged=true，不写盘也不产生冗余快照。
		if mergeRes.Unchanged {
			return apitypes.MCPClientApplyResult{
				OK:         true,
				Client:     spec.ID,
				TargetPath: normalizeSlashPath(targetPath),
				ServerKey:  mergeRes.ServerKey,
				Configured: true,
				Unchanged:  true,
			}, nil
		}

		// CAS 检查 #1（快照前）
		if testBeforeCASCheckHook != nil {
			testBeforeCASCheckHook(1, targetPath)
		}
		hashCheck1, existsCheck1, err := fileSHA256(targetPath)
		if err != nil {
			return apitypes.MCPClientApplyResult{}, err
		}
		if existsCheck1 != exists || hashCheck1 != expectedHash {
			continue
		}

		// 保存或复用 apply 快照
		var snapPtr *apitypes.MCPClientSnapshot
		if strings.TrimSpace(snapshotDir) != "" {
			snap, _, err := recordOrReuseSnapshot(
				nenv,
				snapshotDir,
				spec.ID,
				targetPath,
				existingBytes,
				exists,
				mergeRes.ServerKey,
				mergeRes.ArchivedUpstreams,
				apitypes.MCPSnapshotKindApply,
			)
			if err != nil {
				return apitypes.MCPClientApplyResult{}, err
			}
			snapPtr = &snap
		}

		// CAS 检查 #2（写盘前）
		if testBeforeCASCheckHook != nil {
			testBeforeCASCheckHook(2, targetPath)
		}
		hashCheck2, existsCheck2, err := fileSHA256(targetPath)
		if err != nil {
			return apitypes.MCPClientApplyResult{}, err
		}
		if existsCheck2 != exists || hashCheck2 != expectedHash {
			continue
		}

		// 符号链接安全原子写入
		if err := AtomicWriteFile(targetPath, mergeRes.NextBytes); err != nil {
			return apitypes.MCPClientApplyResult{}, err
		}

		return apitypes.MCPClientApplyResult{
			OK:                true,
			Client:            spec.ID,
			TargetPath:        normalizeSlashPath(targetPath),
			ServerKey:         mergeRes.ServerKey,
			Configured:        true,
			Unchanged:         false,
			ArchivedUpstreams: mergeRes.ArchivedUpstreams,
			Snapshot:          snapPtr,
		}, nil
	}

	return apitypes.MCPClientApplyResult{}, fmt.Errorf("%w: failed after %d CAS attempts", ErrCASConflict, MaxApplyCASAttempts)
}

// UnapplyClient 先创建可回滚快照，再从客户端配置文件中精准移除轻芽网关条目（保留用户其余配置不动）。
func UnapplyClient(env Env, snapshotDir string, req SetupRequest) (apitypes.MCPClientApplyResult, error) {
	nenv := env.normalized()
	sk := effectiveServerKey(req.ServerKey)
	gwURL := strings.TrimSpace(req.GatewayURL)
	if gwURL == "" {
		gwURL = defaultGatewayURL()
	}

	var (
		spec        ClientSpec
		targetPaths []string
	)
	if strings.TrimSpace(req.TargetPath) != "" {
		s, tp, err := ResolveWhitelistedPath(req.Client, req.TargetPath, nenv)
		if err != nil {
			return apitypes.MCPClientApplyResult{}, err
		}
		spec = s
		targetPaths = []string{tp}
	} else {
		s, ok := LookupPreset(req.Client)
		if !ok {
			return apitypes.MCPClientApplyResult{}, fmt.Errorf("unknown client preset: %q", req.Client)
		}
		if !s.Supported {
			return apitypes.MCPClientApplyResult{}, fmt.Errorf("client %q does not support automatic config setup", s.ID)
		}
		spec = s
		candidates, err := CandidatePaths(spec.ID, nenv)
		if err != nil {
			return apitypes.MCPClientApplyResult{}, err
		}
		if len(candidates) == 0 {
			return apitypes.MCPClientApplyResult{}, fmt.Errorf("no candidate config paths resolved for client %q", spec.ID)
		}
		for _, c := range candidates {
			if isRegularFileExists(c) {
				targetPaths = append(targetPaths, c)
			}
		}
		if len(targetPaths) == 0 {
			return apitypes.MCPClientApplyResult{
				OK:         true,
				Client:     spec.ID,
				TargetPath: normalizeSlashPath(candidates[0]),
				ServerKey:  sk,
				Configured: false,
				Unchanged:  true,
			}, nil
		}
	}

	var (
		anyChanged bool
		lastPath   = targetPaths[0]
		lastSnap   *apitypes.MCPClientSnapshot
	)
	for _, tp := range targetPaths {
		changed, snapPtr, err := unapplySinglePath(nenv, spec, snapshotDir, tp, sk, gwURL, req.ExpectedSHA256)
		if err != nil {
			return apitypes.MCPClientApplyResult{}, err
		}
		if changed {
			anyChanged = true
			lastPath = tp
			if snapPtr != nil {
				lastSnap = snapPtr
			}
		}
	}

	return apitypes.MCPClientApplyResult{
		OK:         true,
		Client:     spec.ID,
		TargetPath: normalizeSlashPath(lastPath),
		ServerKey:  sk,
		Configured: false,
		Unchanged:  !anyChanged,
		Snapshot:   lastSnap,
	}, nil
}

func unapplySinglePath(
	nenv Env,
	spec ClientSpec,
	snapshotDir string,
	targetPath string,
	serverKey string,
	gatewayURL string,
	callerExpectedSHA string,
) (bool, *apitypes.MCPClientSnapshot, error) {
	unlock := acquirePathLock(targetPath, nenv.GOOS)
	defer unlock()

	for attempt := 0; attempt < MaxApplyCASAttempts; attempt++ {
		existingBytes, exists, err := ReadBoundedFile(targetPath)
		if err != nil {
			return false, nil, err
		}
		if !exists {
			return false, nil, nil
		}
		expectedHash := sha256Hex(existingBytes)
		if attempt == 0 && strings.TrimSpace(callerExpectedSHA) != "" {
			if !strings.EqualFold(expectedHash, strings.TrimSpace(callerExpectedSHA)) {
				return false, nil, fmt.Errorf("%w: expected %q, got %q", ErrCASConflict, callerExpectedSHA, expectedHash)
			}
		}

		keysToRemove := findGatewayEntryKeys(spec, existingBytes, serverKey, gatewayURL)
		hasTargetKey := false
		for _, k := range keysToRemove {
			if k == serverKey {
				hasTargetKey = true
				break
			}
		}
		if !hasTargetKey {
			keysToRemove = append([]string{serverKey}, keysToRemove...)
		}

		curBytes := existingBytes
		anyRemoved := false
		emptyDoc := false
		for _, k := range keysToRemove {
			nextBytes, changed, isEmpty, rerr := RemoveGatewayEntry(spec, curBytes, k)
			if rerr != nil {
				return false, nil, rerr
			}
			if changed {
				anyRemoved = true
				curBytes = nextBytes
				emptyDoc = isEmpty
				if emptyDoc {
					break
				}
			}
		}
		if !anyRemoved {
			return false, nil, nil
		}

		if testBeforeCASCheckHook != nil {
			testBeforeCASCheckHook(1, targetPath)
		}
		hashCheck1, existsCheck1, err := fileSHA256(targetPath)
		if err != nil {
			return false, nil, err
		}
		if !existsCheck1 || hashCheck1 != expectedHash {
			continue
		}

		var snapPtr *apitypes.MCPClientSnapshot
		if strings.TrimSpace(snapshotDir) != "" {
			snap, _, err := recordOrReuseSnapshot(
				nenv,
				snapshotDir,
				spec.ID,
				targetPath,
				existingBytes,
				true,
				serverKey,
				nil,
				apitypes.MCPSnapshotKindRemove,
			)
			if err != nil {
				return false, nil, err
			}
			snapPtr = &snap
		}

		if testBeforeCASCheckHook != nil {
			testBeforeCASCheckHook(2, targetPath)
		}
		hashCheck2, existsCheck2, err := fileSHA256(targetPath)
		if err != nil {
			return false, nil, err
		}
		if !existsCheck2 || hashCheck2 != expectedHash {
			continue
		}

		if emptyDoc {
			resolved, err := resolveAtomicWriteTarget(targetPath)
			if err != nil {
				return false, nil, err
			}
			if err := os.Remove(resolved); err != nil && !os.IsNotExist(err) {
				return false, nil, err
			}
		} else {
			if err := AtomicWriteFile(targetPath, curBytes); err != nil {
				return false, nil, err
			}
		}
		return true, snapPtr, nil
	}

	return false, nil, fmt.Errorf("%w: failed after %d CAS attempts", ErrCASConflict, MaxApplyCASAttempts)
}

func resolveArchiveKeys(req SetupRequest, reusable []string) []string {
	var keys []string
	if req.ArchiveOldMCPs {
		keys = append(keys, reusable...)
	}
	keys = append(keys, req.ArchiveKeys...)
	return dedupeTrimStrings(keys)
}

func detectServerKeyConflicts(spec ClientSpec, existing []byte, exists bool, serverKey, gatewayURL string) []string {
	if !exists || len(existing) == 0 {
		return nil
	}
	var existingURL string
	var keyPresent bool

	if spec.Dialect == DialectCodexToml || spec.Format == apitypes.MCPClientFormatTOML {
		servers, err := extractTOMLMCPServers(existing)
		if err != nil {
			return nil
		}
		if entry, ok := servers[serverKey]; ok {
			keyPresent = true
			existingURL = extractMapURL(entry)
		}
	} else {
		val, err := ParseOrderedJSONC(existing)
		if err != nil {
			return nil
		}
		root, ok := val.(*OrderedObject)
		if !ok {
			return nil
		}
		if container := lookupOrderedContainer(root, spec.ContainerPath); container != nil {
			if entry, ok := container.Get(serverKey); ok {
				keyPresent = true
				existingURL = extractOrderedEntryURL(entry)
			}
		}
	}

	if !keyPresent {
		return nil
	}
	if !IsGatewayEntry(serverKey, existingURL, serverKey, gatewayURL) {
		return []string{fmt.Sprintf("existing non-gateway entry %q will be overwritten", serverKey)}
	}
	if existingURL != "" && existingURL != gatewayURL {
		return []string{fmt.Sprintf("existing gateway entry %q URL (%s) differs from target (%s)", serverKey, existingURL, gatewayURL)}
	}
	return nil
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

// UnifiedDiff 基于行级 LCS 生成标准 unified diff（上下文 3 行）。
func UnifiedDiff(oldLabel, newLabel, before, after string) string {
	if before == after {
		return ""
	}
	a := splitDiffLines(before)
	b := splitDiffLines(after)

	ops := computeLineDiffOps(a, b)
	type hunkRange struct {
		start int
		end   int
	}
	const ctxLines = 3
	var hunks []hunkRange
	for i, op := range ops {
		if op.kind == ' ' {
			continue
		}
		start := i - ctxLines
		if start < 0 {
			start = 0
		}
		end := i + ctxLines + 1
		if end > len(ops) {
			end = len(ops)
		}
		if len(hunks) > 0 && start <= hunks[len(hunks)-1].end {
			if end > hunks[len(hunks)-1].end {
				hunks[len(hunks)-1].end = end
			}
		} else {
			hunks = append(hunks, hunkRange{start: start, end: end})
		}
	}
	if len(hunks) == 0 {
		return ""
	}

	var out strings.Builder
	fmt.Fprintf(&out, "--- a/%s\n+++ b/%s\n", strings.TrimPrefix(oldLabel, "/"), strings.TrimPrefix(newLabel, "/"))
	for _, h := range hunks {
		oldStart, oldCount := 0, 0
		newStart, newCount := 0, 0
		for i := h.start; i < h.end; i++ {
			op := ops[i]
			switch op.kind {
			case ' ':
				if oldStart == 0 {
					oldStart = op.oldLine
				}
				if newStart == 0 {
					newStart = op.newLine
				}
				oldCount++
				newCount++
			case '-':
				if oldStart == 0 {
					oldStart = op.oldLine
				}
				oldCount++
			case '+':
				if newStart == 0 {
					newStart = op.newLine
				}
				newCount++
			}
		}
		if oldCount == 0 && oldStart == 0 {
			// 纯新增块定位前一行
			if h.start > 0 {
				oldStart = ops[h.start-1].oldLine
			}
		}
		if newCount == 0 && newStart == 0 {
			if h.start > 0 {
				newStart = ops[h.start-1].newLine
			}
		}
		fmt.Fprintf(&out, "@@ -%d,%d +%d,%d @@\n", oldStart, oldCount, newStart, newCount)
		for i := h.start; i < h.end; i++ {
			out.WriteByte(ops[i].kind)
			out.WriteString(ops[i].text)
			out.WriteByte('\n')
		}
	}
	return out.String()
}

type diffOp struct {
	kind    byte // ' ', '-', '+'
	text    string
	oldLine int
	newLine int
}

func splitDiffLines(s string) []string {
	if s == "" {
		return nil
	}
	norm := strings.ReplaceAll(s, "\r\n", "\n")
	norm = strings.TrimSuffix(norm, "\n")
	return strings.Split(norm, "\n")
}

func computeLineDiffOps(a, b []string) []diffOp {
	// 对超大文件避免 O(N*M) 内存爆炸，退化为简明全量替换块。
	if len(a)*len(b) > 400000 {
		ops := make([]diffOp, 0, len(a)+len(b))
		for i, line := range a {
			ops = append(ops, diffOp{kind: '-', text: line, oldLine: i + 1})
		}
		for j, line := range b {
			ops = append(ops, diffOp{kind: '+', text: line, newLine: j + 1})
		}
		return ops
	}

	m, n := len(a), len(b)
	dp := make([][]int, m+1)
	for i := range dp {
		dp[i] = make([]int, n+1)
	}
	for i := m - 1; i >= 0; i-- {
		for j := n - 1; j >= 0; j-- {
			if a[i] == b[j] {
				dp[i][j] = dp[i+1][j+1] + 1
			} else if dp[i+1][j] >= dp[i][j+1] {
				dp[i][j] = dp[i+1][j]
			} else {
				dp[i][j] = dp[i][j+1]
			}
		}
	}

	ops := make([]diffOp, 0, m+n)
	i, j := 0, 0
	for i < m && j < n {
		if a[i] == b[j] {
			ops = append(ops, diffOp{kind: ' ', text: a[i], oldLine: i + 1, newLine: j + 1})
			i++
			j++
		} else if dp[i+1][j] >= dp[i][j+1] {
			ops = append(ops, diffOp{kind: '-', text: a[i], oldLine: i + 1})
			i++
		} else {
			ops = append(ops, diffOp{kind: '+', text: b[j], newLine: j + 1})
			j++
		}
	}
	for i < m {
		ops = append(ops, diffOp{kind: '-', text: a[i], oldLine: i + 1})
		i++
	}
	for j < n {
		ops = append(ops, diffOp{kind: '+', text: b[j], newLine: j + 1})
		j++
	}
	return ops
}
