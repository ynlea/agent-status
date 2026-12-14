package apitypes

import (
	"strings"
	"time"
)

/*
Skill 管理协议契约与规划的 REST 接口清单（供 Wave 2 服务端 / 监测端 / 客户端对齐字段与路径）：

控制面与配置快照：
  - GET    /api/v1/skills/config                                    -> SkillConfigSnapshot
  - GET    /api/v1/skills/settings                                  -> SkillSettings
  - PUT    /api/v1/skills/settings                                  -> SkillSettings -> SkillMutationResponse
  - GET    /api/v1/skills                                           -> SkillRecordsListResponse
  - POST   /api/v1/skills                                           -> SkillRecord -> SkillMutationResponse
  - GET    /api/v1/skills/{id}                                      -> SkillRecord
  - PUT    /api/v1/skills/{id}                                      -> SkillRecord -> SkillMutationResponse
  - DELETE /api/v1/skills/{id}                                      -> SkillMutationResponse
  - GET    /api/v1/skills/assignments                               -> SkillAssignmentsListResponse
  - PUT    /api/v1/skills/assignments                               -> SkillAssignment -> SkillMutationResponse
  - POST   /api/v1/skills/assignments/batch                         -> SkillBatchAssignmentsRequest -> SkillMutationResponse
  - GET    /api/v1/skills/sources                                   -> SkillSourcesListResponse
  - POST   /api/v1/skills/sources                                   -> SkillSource -> SkillMutationResponse
  - PUT    /api/v1/skills/sources/{id}                              -> SkillSource -> SkillMutationResponse
  - DELETE /api/v1/skills/sources/{id}                              -> SkillMutationResponse

内容寻址归档流式存储（需在 server/http.go 中跳过 withGzip）：
  - GET    /api/v1/skills/bundles/{sha256}                          -> application/gzip (.tar.gz 归档流)
  - POST   /api/v1/skills/bundles/{sha256}                          -> application/gzip -> SkillBundleUploadResponse

监测端版本同步与状态上报：
  - GET    /api/v1/skills/sync?machine_id=&since_version=           -> SkillConfigSyncEnvelope (未变更返回 304)
  - POST   /api/v1/skills/report                                    -> SkillReportRequest -> SkillReportResponse
  - POST   /api/v1/skills/sync/trigger                              -> SkillSyncTriggerRequest -> SkillMutationResponse
  - GET    /api/v1/skills/machines                                  -> SkillMachinesOverviewResponse
  - GET    /api/v1/skills/machines/{machine_id}                     -> SkillMachineStatus

发现、拉取、导入与更新检测：
  - GET    /api/v1/skills/discover?q=&source=                       -> SkillSearchResponse
  - POST   /api/v1/skills/fetch                                     -> SkillFetchRequest -> SkillFetchPreviewResponse
  - POST   /api/v1/skills/install                                   -> SkillInstallRequest -> SkillMutationResponse
  - POST   /api/v1/skills/import/commit                             -> SkillImportCommitRequest -> SkillImportCommitResponse
  - POST   /api/v1/skills/check-updates                             -> SkillCheckUpdatesRequest -> SkillCheckUpdatesResponse

WebSocket 增量事件（常量定义于 pkg/apitypes/types.go）：
  - skill_config_updated (WSSkillConfigUpdated) -> WSSkillConfigUpdatedPayload
  - skill_status_updated (WSSkillStatusUpdated) -> WSSkillStatusUpdatedPayload
*/

// Skill 管理默认限额与协议常量。
const (
	// 归档与文件读取安全上限。
	SkillDefaultMaxCompressedBytes   int64 = 20 << 20 // 20 MiB
	SkillDefaultMaxUncompressedBytes int64 = 64 << 20 // 64 MiB
	SkillDefaultMaxFileCount         int   = 500
	SkillReadFileMaxBytes            int   = 48 * 1024 // 48 KiB，对齐 mcp_commands.go 单文件读取限额
	SkillMaxSnapshotsPerMachine      int   = 10
	SkillDefaultUpdateIntervalHours  int   = 24

	// 受管副本追踪清单文件名与本地中央库默认相对路径。
	SkillTrackedManifestFilename = ".agent-status-skill.json"
	SkillDefaultDataDirRel       = ".qingya/skills"
	SkillManagedByIdentifier     = "agent-status"

	// 技能作用域枚举。
	SkillScopeGlobal      = "global"       // 全设备同步（通过中心服务端归档中转）
	SkillScopeDeviceLocal = "device_local" // 仅限单机本地中央库，不跨设备同步
	SkillScopeProject     = "project"      // 绑定逻辑项目 ID，仅显式开启后写入项目目录

	// 分发落盘策略枚举。
	SkillDeployModeAuto     = "auto"     // 按平台与代理特性自适应
	SkillDeployModeSymlink  = "symlink"  // 单技能符号链接
	SkillDeployModeJunction = "junction" // Windows NTFS 目录联接
	SkillDeployModeCopy     = "copy"     // 受管副本（附 .agent-status-skill.json 追踪清单）

	// 目标磁盘路径五态分类枚举（Fail-Closed 保护核心）。
	SkillTargetStateAbsent             = "absent"
	SkillTargetStateManagedClean       = "managed_clean"
	SkillTargetStateManagedDirty       = "managed_dirty"
	SkillTargetStateSharedByOtherAgent = "shared_by_other_agent"
	SkillTargetStateUnmanagedExternal  = "unmanaged_external"

	// 技能来源类型枚举。
	SkillSourceKindGitHub     = "github"
	SkillSourceKindGit        = "git"
	SkillSourceKindPrivateGit = "private_git"
	SkillSourceKindLocal      = "local"
	SkillSourceKindArchive    = "archive"
	SkillSourceKindMarket     = "market"
	SkillSourceKindScanImport = "scan_import"

	// 在线公开技能市场标识。
	SkillMarketSkillsSh = "skills.sh"
	SkillMarketClawHub  = "clawhub"

	// 私有源认证方式枚举。
	SkillSourceAuthNone  = "none"
	SkillSourceAuthToken = "token"
	SkillSourceAuthBasic = "basic"
	SkillSourceAuthSSH   = "ssh"

	// 静态安全审计风险等级枚举。
	SkillAuditSeverityNone   = "none"
	SkillAuditSeverityLow    = "low"
	SkillAuditSeverityMedium = "medium"
	SkillAuditSeverityHigh   = "high"

	// 冲突类型枚举。
	SkillConflictKindManagedDirty      = "managed_dirty"
	SkillConflictKindUnmanagedExternal = "unmanaged_external"
	SkillConflictKindBrokenTarget      = "broken_target"
	SkillConflictKindHashMismatch      = "hash_mismatch"

	// 冲突三选一处置动作枚举。
	SkillConflictActionKeepLocal            = "keep_local"
	SkillConflictActionAdoptToHub           = "adopt_to_hub"
	SkillConflictActionSnapshotAndOverwrite = "snapshot_and_overwrite"

	// 单机技能同步汇总状态枚举。
	SkillSyncStateSynced   = "synced"
	SkillSyncStatePending  = "pending"
	SkillSyncStateConflict = "conflict"
	SkillSyncStateError    = "error"
	SkillSyncStateDisabled = "disabled"

	// 快照来源类型枚举。
	SkillSnapshotKindApply      = "apply"
	SkillSnapshotKindOverwrite  = "overwrite"
	SkillSnapshotKindRemove     = "remove"
	SkillSnapshotKindPreRestore = "pre_restore"

	// 代理运行环境分类枚举（用于区分宿主机、Orca 多账号、WSL 与项目目录）。
	SkillClientEnvNative  = "native"
	SkillClientEnvOrca    = "orca"
	SkillClientEnvWSL     = "wsl"
	SkillClientEnvProject = "project"
	SkillClientEnvCustom  = "custom"

	// 分发预览与执行动作类型枚举。
	SkillApplyActionCreate       = "create"
	SkillApplyActionUpdate       = "update"
	SkillApplyActionRemove       = "remove"
	SkillApplyActionDecrementRef = "decrement_ref"
	SkillApplyActionConflict     = "conflict"
	SkillApplyActionNoop         = "noop"

	// 批量导入单条技能处理结果枚举。
	SkillImportItemStatusCreated         = "created"
	SkillImportItemStatusUpdated         = "updated"
	SkillImportItemStatusSkipped         = "skipped"
	SkillImportItemStatusConflict        = "conflict"
	SkillImportItemStatusBlockedHighRisk = "blocked_high_risk"
	SkillImportItemStatusFailed          = "failed"

	// 批量导入冲突处置策略枚举。
	SkillImportConflictPolicySkip      = "skip"
	SkillImportConflictPolicyOverwrite = "overwrite"
)

// DefaultSkillSettings 返回服务端与客户端通用的技能管理默认全局配置。
func DefaultSkillSettings() SkillSettings {
	return SkillSettings{
		DefaultDeployMode:          SkillDeployModeAuto,
		EnablePublicMarkets:        true,
		EnableSkillsSh:             true,
		EnableClawHub:              true,
		AutoCheckUpdates:           false, // 默认克制：仅按用户手动触发，避免隐私/无外网环境意外请求
		UpdateCheckIntervalHours:   SkillDefaultUpdateIntervalHours,
		BlockHighRiskByDefault:     true,
		MaxBundleCompressedBytes:   SkillDefaultMaxCompressedBytes,
		MaxBundleUncompressedBytes: SkillDefaultMaxUncompressedBytes,
		MaxBundleFileCount:         SkillDefaultMaxFileCount,
		MaxSnapshotsPerMachine:     SkillMaxSnapshotsPerMachine,
		SyncUniversalGlobalDir:     false,
	}
}

// ValidSkillSlug 校验技能目录标识（slug）是否安全合法：
// 1..64 字符，小写字母或数字开头，仅含小写字母、数字、-、_，并禁止保留名称（如 synced、.system）。
func ValidSkillSlug(raw string) bool {
	s := strings.TrimSpace(raw)
	if len(s) == 0 || len(s) > 64 {
		return false
	}
	if s == "." || s == ".." || s == "synced" || s == ".system" || s == ".trash" || s == ".staging" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		isAlphaNum := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if i == 0 && !isAlphaNum {
			return false
		}
		if !isAlphaNum && c != '-' && c != '_' {
			return false
		}
	}
	return true
}

// ValidSkillScope 校验技能作用域枚举是否合法。
func ValidSkillScope(scope string) bool {
	switch strings.ToLower(strings.TrimSpace(scope)) {
	case SkillScopeGlobal, SkillScopeDeviceLocal, SkillScopeProject:
		return true
	default:
		return false
	}
}

// NormalizeSkillDeployMode 规范化分发策略字符串（空值默认回落为 auto）。
func NormalizeSkillDeployMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", SkillDeployModeAuto:
		return SkillDeployModeAuto
	case SkillDeployModeSymlink:
		return SkillDeployModeSymlink
	case SkillDeployModeJunction:
		return SkillDeployModeJunction
	case SkillDeployModeCopy:
		return SkillDeployModeCopy
	default:
		return strings.ToLower(strings.TrimSpace(raw))
	}
}

// ValidSkillDeployMode 判断是否为受支持的技能分发落盘模式。
func ValidSkillDeployMode(raw string) bool {
	switch NormalizeSkillDeployMode(raw) {
	case SkillDeployModeAuto, SkillDeployModeSymlink, SkillDeployModeJunction, SkillDeployModeCopy:
		return true
	default:
		return false
	}
}

// ValidSkillConflictAction 判断是否为受支持的冲突三选一处置动作。
func ValidSkillConflictAction(action string) bool {
	switch strings.ToLower(strings.TrimSpace(action)) {
	case SkillConflictActionKeepLocal,
		SkillConflictActionAdoptToHub,
		SkillConflictActionSnapshotAndOverwrite:
		return true
	default:
		return false
	}
}

// ValidSkillAuditSeverity 校验审计风险等级枚举是否合法。
func ValidSkillAuditSeverity(sev string) bool {
	switch strings.ToLower(strings.TrimSpace(sev)) {
	case SkillAuditSeverityNone, SkillAuditSeverityLow, SkillAuditSeverityMedium, SkillAuditSeverityHigh:
		return true
	default:
		return false
	}
}

// ---- 全局设置、技能清单、来源与启停分配矩阵 ----

// SkillCustomClientConfig 描述用户自定义的额外编码代理技能目录配置。
type SkillCustomClientConfig struct {
	ID           string `json:"id"`
	DisplayName  string `json:"display_name"`
	GlobalPath   string `json:"global_path,omitempty"`
	ProjectPath  string `json:"project_path,omitempty"`
	DeployMode   string `json:"deploy_mode,omitempty"` // auto | symlink | copy
	MaxScanDepth int    `json:"max_scan_depth,omitempty"`
	Platform     string `json:"platform,omitempty"` // 空表示跨平台，或 linux | darwin | windows
	Enabled      bool   `json:"enabled"`
	Notes        string `json:"notes,omitempty"`
}

// SkillSettings 描述中心服务端保存的技能管理全局配置与版本号。
type SkillSettings struct {
	ConfigVersion              int64                     `json:"config_version,omitempty"`
	DefaultDeployMode          string                    `json:"default_deploy_mode"` // auto | symlink | copy
	EnablePublicMarkets        bool                      `json:"enable_public_markets"`
	EnableSkillsSh             bool                      `json:"enable_skills_sh"`
	EnableClawHub              bool                      `json:"enable_clawhub"`
	AutoCheckUpdates           bool                      `json:"auto_check_updates"`
	UpdateCheckIntervalHours   int                       `json:"update_check_interval_hours,omitempty"`
	BlockHighRiskByDefault     bool                      `json:"block_high_risk_by_default"`
	MaxBundleCompressedBytes   int64                     `json:"max_bundle_compressed_bytes,omitempty"`
	MaxBundleUncompressedBytes int64                     `json:"max_bundle_uncompressed_bytes,omitempty"`
	MaxBundleFileCount         int                       `json:"max_bundle_file_count,omitempty"`
	MaxSnapshotsPerMachine     int                       `json:"max_snapshots_per_machine,omitempty"`
	SyncUniversalGlobalDir     bool                      `json:"sync_universal_global_dir,omitempty"`
	WorkspaceAgents            map[string][]string       `json:"workspace_agents,omitempty"`   // machine_id -> 工作区常驻展示的代理 ID 列表（独立于网关与技能开关）
	ManagedClients             map[string][]string       `json:"managed_clients,omitempty"`    // machine_id -> 用户显式开启技能同步的 client_id 列表（空表示不接管任何代理技能）
	AgentDeployModes           map[string]string         `json:"agent_deploy_modes,omitempty"` // client_id -> auto|symlink|copy
	CustomClients              []SkillCustomClientConfig `json:"custom_clients,omitempty"`
	UpdatedAt                  time.Time                 `json:"updated_at,omitempty"`
}

// SkillAuditFinding 描述静态安全审计检出的单条风险发现。
type SkillAuditFinding struct {
	RuleID      string `json:"rule_id"`
	Severity    string `json:"severity"` // low | medium | high
	Category    string `json:"category"` // hidden_unicode | bidi_override | piped_exec | sensitive_exfil | prompt_injection | archive_safety
	FilePath    string `json:"file_path,omitempty"`
	Line        int    `json:"line,omitempty"`
	Column      int    `json:"column,omitempty"`
	Title       string `json:"title"`
	Description string `json:"description,omitempty"`
	Snippet     string `json:"snippet,omitempty"`
}

// SkillAuditSummary 描述单个技能包的静态安全审计汇总结论。
type SkillAuditSummary struct {
	RiskLevel        string              `json:"risk_level"` // none | low | medium | high
	BlockedByDefault bool                `json:"blocked_by_default"`
	Acknowledged     bool                `json:"acknowledged,omitempty"`
	AcknowledgedAt   *time.Time          `json:"acknowledged_at,omitempty"`
	HighCount        int                 `json:"high_count,omitempty"`
	MediumCount      int                 `json:"medium_count,omitempty"`
	LowCount         int                 `json:"low_count,omitempty"`
	Findings         []SkillAuditFinding `json:"findings,omitempty"`
	AuditedAt        time.Time           `json:"audited_at,omitempty"`
}

// SkillFileEntry 描述技能包目录树内的单个文件轻量元数据（严守 256 KiB 命令体积约束）。
type SkillFileEntry struct {
	Path         string `json:"path"` // UTF-8 正斜杠相对路径
	Size         int64  `json:"size"`
	SHA256       string `json:"sha256,omitempty"`
	Mode         string `json:"mode,omitempty"` // 如 "0644"、"0755"
	IsExecutable bool   `json:"is_executable,omitempty"`
	IsBinary     bool   `json:"is_binary,omitempty"`
}

// SkillBundleMeta 描述内容寻址技能归档包（.tar.gz）的元数据与校验摘要。
type SkillBundleMeta struct {
	SHA256            string           `json:"sha256"`                // .tar.gz 归档文件本身的 SHA-256
	TreeSHA256        string           `json:"tree_sha256,omitempty"` // 规范化目录树确定性 SHA-256
	CompressedBytes   int64            `json:"compressed_bytes"`
	UncompressedBytes int64            `json:"uncompressed_bytes"`
	FileCount         int              `json:"file_count"`
	Files             []SkillFileEntry `json:"files,omitempty"`
	CreatedAt         time.Time        `json:"created_at,omitempty"`
}

// SkillOrigin 记录技能的上游安装来源与追溯信息（支持公网与监测端双路拉取）。
type SkillOrigin struct {
	Kind             string `json:"kind"` // github | git | private_git | local | archive | market | scan_import
	SourceID         string `json:"source_id,omitempty"`
	RawInput         string `json:"raw_input,omitempty"`
	RepoURL          string `json:"repo_url,omitempty"`
	Owner            string `json:"owner,omitempty"`
	Repo             string `json:"repo,omitempty"`
	Ref              string `json:"ref,omitempty"`
	CommitSHA        string `json:"commit_sha,omitempty"`
	Subpath          string `json:"subpath,omitempty"`
	MarketName       string `json:"market_name,omitempty"` // skills.sh | clawhub
	MarketSlug       string `json:"market_slug,omitempty"`
	FetcherMachineID string `json:"fetcher_machine_id,omitempty"` // 非空表示经指定可达监测端拉取后中转
}

// SkillRecord 描述中心库托管的单个技能完整元数据记录。
type SkillRecord struct {
	ID                 string            `json:"id"`
	Slug               string            `json:"slug"`
	Name               string            `json:"name"`
	Description        string            `json:"description,omitempty"`
	License            string            `json:"license,omitempty"`
	Compatibility      string            `json:"compatibility,omitempty"`
	AllowedTools       []string          `json:"allowed_tools,omitempty"`
	Metadata           map[string]string `json:"metadata,omitempty"`
	Extensions         map[string]any    `json:"extensions,omitempty"` // 保留各代理厂商自定义 Frontmatter 扩展字段
	Scope              string            `json:"scope"`                // global | device_local | project
	MachineID          string            `json:"machine_id,omitempty"` // scope=device_local 时绑定所属机器
	ProjectID          string            `json:"project_id,omitempty"` // scope=project 时绑定逻辑项目 ID
	Tags               []string          `json:"tags,omitempty"`
	DeployMode         string            `json:"deploy_mode,omitempty"` // 空表示跟随全局/代理默认策略
	Enabled            bool              `json:"enabled"`
	BundleSHA256       string            `json:"bundle_sha256,omitempty"` // 对应 /api/v1/skills/bundles/{sha256}
	TreeSHA256         string            `json:"tree_sha256,omitempty"`   // CRLF 规范化目录树内容哈希
	Version            string            `json:"version,omitempty"`
	FileCount          int               `json:"file_count,omitempty"`
	TotalBytes         int64             `json:"total_bytes,omitempty"`
	Files              []SkillFileEntry  `json:"files,omitempty"`
	Origin             SkillOrigin       `json:"origin,omitempty"`
	Audit              SkillAuditSummary `json:"audit,omitempty"`
	UpdateAvailable    bool              `json:"update_available,omitempty"`
	LatestRemoteRef    string            `json:"latest_remote_ref,omitempty"`
	LatestRemoteCommit string            `json:"latest_remote_commit,omitempty"`
	LastCheckedAt      *time.Time        `json:"last_checked_at,omitempty"`
	CreatedAt          time.Time         `json:"created_at,omitempty"`
	UpdatedAt          time.Time         `json:"updated_at,omitempty"`
}

// SkillSource 描述用户配置的自定义私有 Git 技能源（令牌复用中心 AES-256-GCM 密钥库）。
type SkillSource struct {
	ID               string     `json:"id"`
	Name             string     `json:"name"`
	Kind             string     `json:"kind"` // private_git | git | market
	RepoURL          string     `json:"repo_url"`
	DefaultBranch    string     `json:"default_branch,omitempty"`
	Subpath          string     `json:"subpath,omitempty"`
	SecretName       string     `json:"secret_name,omitempty"` // 引用 MCP 中心加密密钥库中的密钥名称
	AuthType         string     `json:"auth_type,omitempty"`   // none | token | basic | ssh
	AllowPrivateNet  bool       `json:"allow_private_net,omitempty"`
	FetcherMachineID string     `json:"fetcher_machine_id,omitempty"`
	Enabled          bool       `json:"enabled"`
	Description      string     `json:"description,omitempty"`
	LastSyncedAt     *time.Time `json:"last_synced_at,omitempty"`
	LastError        string     `json:"last_error,omitempty"`
	CreatedAt        time.Time  `json:"created_at,omitempty"`
	UpdatedAt        time.Time  `json:"updated_at,omitempty"`
}

// SkillAssignment 描述「技能 × 设备 × 代理/项目」维度的启用与落盘分配矩阵。
type SkillAssignment struct {
	ID         string    `json:"id,omitempty"`
	SkillID    string    `json:"skill_id"`
	MachineID  string    `json:"machine_id,omitempty"` // 空或 "*" 表示跨设备默认规则，指定机器 ID 时覆盖默认
	ClientID   string    `json:"client_id"`            // 编码代理规范 ID（如 claude-code、codex、antigravity）
	TargetKey  string    `json:"target_key,omitempty"` // 可选实例键（区分 Orca 多账号或特定 WSL 发行版）
	Scope      string    `json:"scope,omitempty"`      // global | project
	ProjectID  string    `json:"project_id,omitempty"` // scope=project 时必填逻辑项目 ID
	Enabled               bool      `json:"enabled"`
	DeployMode            string    `json:"deploy_mode,omitempty"`            // 空表示跟随代理默认，或 auto | symlink | copy
	ClearMachineOverrides bool      `json:"clear_machine_overrides,omitempty"` // 写通配规则时是否原子清理同维度的旧单机覆写（仅请求指令，不落库）
	UpdatedAt             time.Time `json:"updated_at,omitempty"`
}

// ---- 同步信封、单机状态、冲突模型与上报结构 ----

// SkillConflict 描述单台设备上被 Fail-Closed 保护拦截的磁盘冲突条目。
type SkillConflict struct {
	ID                 string    `json:"id"`
	SkillID            string    `json:"skill_id,omitempty"`
	SkillSlug          string    `json:"skill_slug"`
	MachineID          string    `json:"machine_id,omitempty"`
	ClientID           string    `json:"client_id"`
	TargetKey          string    `json:"target_key,omitempty"`
	TargetPath         string    `json:"target_path"`
	Kind               string    `json:"kind"`  // managed_dirty | unmanaged_external | broken_target | hash_mismatch
	State              string    `json:"state"` // 五态分类
	ExpectedTreeSHA256 string    `json:"expected_tree_sha256,omitempty"`
	DeployedTreeSHA256 string    `json:"deployed_tree_sha256,omitempty"`
	LocalTreeSHA256    string    `json:"local_tree_sha256,omitempty"`
	Message            string    `json:"message,omitempty"`
	DetectedAt         time.Time `json:"detected_at,omitempty"`
}

// SkillDeployedItem 描述某个编码代理目录下实际探测或部署的单条技能状态。
type SkillDeployedItem struct {
	SkillID    string     `json:"skill_id,omitempty"`
	Slug       string     `json:"slug"`
	Name       string     `json:"name,omitempty"`
	Path       string     `json:"path"`
	State      string     `json:"state"`                 // 五态分类
	DeployMode string     `json:"deploy_mode,omitempty"` // symlink | junction | copy | external
	TreeSHA256 string     `json:"tree_sha256,omitempty"`
	ReadOnly   bool       `json:"read_only,omitempty"` // 仓库自带未托管项目级技能标记为只读
	UpdatedAt  *time.Time `json:"updated_at,omitempty"`
}

// SkillClientStatus 描述某台设备上单个编码代理目标（含原生、Orca 多账号、WSL、项目目录）的技能目录状态。
type SkillClientStatus struct {
	ClientID            string              `json:"client_id"`
	DisplayName         string              `json:"display_name,omitempty"`
	TargetKey           string              `json:"target_key,omitempty"`
	Environment         string              `json:"environment,omitempty"`   // native | orca | wsl | project | custom
	AccountLabel        string              `json:"account_label,omitempty"` // Orca 账号名或 WSL 发行版名
	Installed           bool                `json:"installed"`
	Managed             bool                `json:"managed,omitempty"`        // 该代理是否已被用户显式添加到本机受管列表
	Universal           bool                `json:"universal,omitempty"`      // 是否为通用共享技能目录（如 ~/.agents/skills）
	CrossBoundary       bool                `json:"cross_boundary,omitempty"` // 跨边界目标（如 Windows 访问 WSL），强制 copy
	SkillsDir           string              `json:"skills_dir"`
	CanonicalDir        string              `json:"canonical_dir,omitempty"`
	SharedWithClients   []string            `json:"shared_with_clients,omitempty"` // 共享同一物理目录的其他代理提示
	DefaultDeployMode   string              `json:"default_deploy_mode,omitempty"`
	EffectiveDeployMode string              `json:"effective_deploy_mode,omitempty"`
	ManagedCount        int                 `json:"managed_count"`
	UnmanagedCount      int                 `json:"unmanaged_count"`
	ConflictCount       int                 `json:"conflict_count,omitempty"`
	ReloadHint          string              `json:"reload_hint,omitempty"`
	Notes               string              `json:"notes,omitempty"`
	ProjectID           string              `json:"project_id,omitempty"`
	DeployedSkills      []SkillDeployedItem `json:"deployed_skills,omitempty"`
}

// SkillMachineStatus 描述单台监测端设备的技能中央库、同步版本、各代理落盘与冲突汇总状态。
type SkillMachineStatus struct {
	MachineID         string              `json:"machine_id"`
	MachineName       string              `json:"machine_name,omitempty"`
	Platform          string              `json:"platform,omitempty"`
	Online            bool                `json:"online,omitempty"`
	SyncState         string              `json:"sync_state"` // synced | pending | conflict | error | disabled
	ConfigVersion     int64               `json:"config_version"`
	ConfigHash        string              `json:"config_hash,omitempty"`
	CentralStoreDir   string              `json:"central_store_dir,omitempty"`
	ManagedSkillCount int                 `json:"managed_skill_count"`
	DeployedCount     int                 `json:"deployed_count"`
	UnmanagedCount    int                 `json:"unmanaged_count"`
	ConflictCount     int                 `json:"conflict_count"`
	SnapshotCount     int                 `json:"snapshot_count,omitempty"`
	PendingBundles    []string            `json:"pending_bundles,omitempty"`
	Clients           []SkillClientStatus `json:"clients,omitempty"`
	UniversalDir      *SkillClientStatus  `json:"universal_dir,omitempty"` // ~/.agents/skills 通用共享目录汇总（独立于各代理卡片）
	Conflicts         []SkillConflict     `json:"conflicts,omitempty"`
	LastError         string              `json:"last_error,omitempty"`
	LastSyncedAt      *time.Time          `json:"last_synced_at,omitempty"`
	UpdatedAt         time.Time           `json:"updated_at,omitempty"`
}

// SkillConfigSyncEnvelope 是中心服务端向已鉴权监测端下发的技能期望状态同步信封（GET /api/v1/skills/sync）。
type SkillConfigSyncEnvelope struct {
	Version         int64             `json:"version"`
	ConfigHash      string            `json:"config_hash"`
	MachineID       string            `json:"machine_id"`
	GeneratedAt     time.Time         `json:"generated_at"`
	Settings        SkillSettings     `json:"settings"`
	Skills          []SkillRecord     `json:"skills"`
	Assignments     []SkillAssignment `json:"assignments"`
	Sources         []SkillSource     `json:"sources,omitempty"`
	ProjectRoots    map[string]string `json:"project_roots,omitempty"`    // 复用设备逻辑项目根目录映射
	ResolvedSecrets map[string]string `json:"resolved_secrets,omitempty"` // 供本机拉取私有 Git 源使用的解密密钥
}

// SkillReportRequest 是监测端向中心服务端 POST /api/v1/skills/report 上报的本机技能扫描与落盘快照。
type SkillReportRequest struct {
	MachineID   string             `json:"machine_id"`
	MachineName string             `json:"machine_name,omitempty"`
	Platform    string             `json:"platform,omitempty"`
	ReportedAt  time.Time          `json:"reported_at"`
	Status      SkillMachineStatus `json:"status"`
}

// SkillReportResponse 是 POST /api/v1/skills/report 的响应体，携带最新服务端版本号供监测端追平。
type SkillReportResponse struct {
	OK            bool  `json:"ok"`
	ConfigVersion int64 `json:"config_version"`
}

// ---- 市场检索、拉取预览、安装与控制面列表响应 ----

// SkillSearchResult 描述从在线技能市场（skills.sh / ClawHub）检索到的单条技能结果。
type SkillSearchResult struct {
	ID          string     `json:"id"`
	Name        string     `json:"name"`
	Slug        string     `json:"slug,omitempty"`
	Description string     `json:"description,omitempty"`
	Market      string     `json:"market"` // skills.sh | clawhub
	Author      string     `json:"author,omitempty"`
	Repo        string     `json:"repo,omitempty"`
	Subpath     string     `json:"subpath,omitempty"`
	InstallSpec string     `json:"install_spec"` // 可直接传入万能解析器的安装标识（如 owner/repo@skill）
	HomepageURL string     `json:"homepage_url,omitempty"`
	Stars       int        `json:"stars,omitempty"`
	Installs    int        `json:"installs,omitempty"`
	Tags        []string   `json:"tags,omitempty"`
	UpdatedAt   *time.Time `json:"updated_at,omitempty"`
}

// SkillSearchResponse 是 GET /api/v1/skills/discover 的搜索响应。
type SkillSearchResponse struct {
	Query    string              `json:"query"`
	Enabled  bool                `json:"enabled"`
	Items    []SkillSearchResult `json:"items"`
	Warnings []string            `json:"warnings,omitempty"`
}

// SkillConfigSnapshot 是管理端 GET /api/v1/skills/config 返回的完整技能配置快照。
type SkillConfigSnapshot struct {
	Version     int64                `json:"version"`
	Settings    SkillSettings        `json:"settings"`
	Skills      []SkillRecord        `json:"skills"`
	Assignments []SkillAssignment    `json:"assignments"`
	Sources     []SkillSource        `json:"sources"`
	Machines    []SkillMachineStatus `json:"machines,omitempty"`
	UpdatedAt   time.Time            `json:"updated_at"`
}

// SkillRecordsListResponse 是 GET /api/v1/skills 的响应体。
type SkillRecordsListResponse struct {
	Version int64         `json:"version"`
	Items   []SkillRecord `json:"items"`
}

// SkillAssignmentsListResponse 是 GET /api/v1/skills/assignments 的响应体。
type SkillAssignmentsListResponse struct {
	Version int64             `json:"version"`
	Items   []SkillAssignment `json:"items"`
}

// SkillSourcesListResponse 是 GET /api/v1/skills/sources 的响应体。
type SkillSourcesListResponse struct {
	Version int64         `json:"version"`
	Items   []SkillSource `json:"items"`
}

// SkillMachinesOverviewResponse 是 GET /api/v1/skills/machines 的多设备总览响应。
type SkillMachinesOverviewResponse struct {
	ConfigVersion int64                `json:"config_version"`
	Machines      []SkillMachineStatus `json:"machines"`
}

// SkillBundleUploadResponse 是 POST /api/v1/skills/bundles/{sha256} 的上传响应。
type SkillBundleUploadResponse struct {
	OK     bool            `json:"ok"`
	Bundle SkillBundleMeta `json:"bundle"`
	Reused bool            `json:"reused,omitempty"`
}

// SkillBatchAssignmentsRequest 是 POST /api/v1/skills/assignments/batch 的批量启停请求。
type SkillBatchAssignmentsRequest struct {
	Items                 []SkillAssignment `json:"items"`
	ClearMachineOverrides bool              `json:"clear_machine_overrides,omitempty"` // 对批次中的通配规则统一原子清理旧单机覆写
}

// SkillSyncTriggerRequest 是 POST /api/v1/skills/sync/trigger 的手动触发同步请求。
type SkillSyncTriggerRequest struct {
	MachineID string `json:"machine_id,omitempty"` // 空表示广播唤醒全部在线监测端
	Reason    string `json:"reason,omitempty"`
}

// SkillMutationResponse 是技能写操作控制面接口的统一响应体。
type SkillMutationResponse struct {
	OK               bool             `json:"ok"`
	Version          int64            `json:"version"`
	Settings         *SkillSettings   `json:"settings,omitempty"`
	Skill            *SkillRecord     `json:"skill,omitempty"`
	Assignment       *SkillAssignment `json:"assignment,omitempty"`
	Source           *SkillSource     `json:"source,omitempty"`
	OverridesCleared bool             `json:"overrides_cleared,omitempty"`
}

// SkillFetchRequest 是 POST /api/v1/skills/fetch 的服务端预拉取与审计预览请求。
type SkillFetchRequest struct {
	SourceInput      string `json:"source_input"`
	SourceID         string `json:"source_id,omitempty"`
	Ref              string `json:"ref,omitempty"`
	Subpath          string `json:"subpath,omitempty"`
	FetcherMachineID string `json:"fetcher_machine_id,omitempty"` // 指定由可达监测端拉取（内网私有源）
}

// SkillFetchPreviewResponse 描述来源拉取、解析与静态安全审计后的安装前预检结果。
type SkillFetchPreviewResponse struct {
	OK             bool              `json:"ok"`
	SuggestedSlug  string            `json:"suggested_slug"`
	Name           string            `json:"name"`
	Description    string            `json:"description,omitempty"`
	License        string            `json:"license,omitempty"`
	Compatibility  string            `json:"compatibility,omitempty"`
	AllowedTools   []string          `json:"allowed_tools,omitempty"`
	Metadata       map[string]string `json:"metadata,omitempty"`
	Extensions     map[string]any    `json:"extensions,omitempty"`
	MarkdownBody   string            `json:"markdown_body,omitempty"` // 截断至 SkillReadFileMaxBytes
	Truncated      bool              `json:"truncated,omitempty"`
	Origin         SkillOrigin       `json:"origin"`
	Bundle         SkillBundleMeta   `json:"bundle"`
	Audit          SkillAuditSummary `json:"audit"`
	Warnings       []string          `json:"warnings,omitempty"`
	AvailablePaths []string          `json:"available_paths,omitempty"` // 多技能仓库未指定子路径时列出候选技能路径
	Error          string            `json:"error,omitempty"`
}

// SkillInstallRequest 是用户查看安全审计明细后确认落库安装的请求（POST /api/v1/skills/install）。
type SkillInstallRequest struct {
	Slug          string            `json:"slug"`
	Name          string            `json:"name,omitempty"`
	Description   string            `json:"description,omitempty"`
	Scope         string            `json:"scope"` // global | device_local | project
	MachineID     string            `json:"machine_id,omitempty"`
	ProjectID     string            `json:"project_id,omitempty"`
	Tags          []string          `json:"tags,omitempty"`
	DeployMode    string            `json:"deploy_mode,omitempty"`
	BundleSHA256  string            `json:"bundle_sha256"`
	TreeSHA256    string            `json:"tree_sha256,omitempty"`
	Origin        SkillOrigin       `json:"origin,omitempty"`
	Audit         SkillAuditSummary `json:"audit,omitempty"`
	AllowHighRisk bool              `json:"allow_high_risk,omitempty"` // 明确二次确认放行高危审计项
	Assignments   []SkillAssignment `json:"assignments,omitempty"`     // 安装同时写入目标代理启用配置
	Overwrite     bool              `json:"overwrite,omitempty"`
}

// ---- 远程命令载荷（CommandPayload.Skill）与全部 9 类远程命令结果结构 ----

// SkillImportSelection 描述用户在扫描去重向导中确认导入纳管的单条技能选择。
type SkillImportSelection struct {
	CandidateID    string   `json:"candidate_id"`
	Slug           string   `json:"slug"`
	SourcePath     string   `json:"source_path"`
	RelinkPaths    []string `json:"relink_paths,omitempty"` // 该技能在多个已接管代理中的全部副本路径（用于统一回链）
	Scope          string   `json:"scope"`                  // global | device_local | project
	ProjectID      string   `json:"project_id,omitempty"`
	TargetClients  []string `json:"target_clients,omitempty"` // 导入后立即启用并回链的代理 ID 列表
	Tags           []string `json:"tags,omitempty"`
	Overwrite      bool     `json:"overwrite,omitempty"`
	ConflictPolicy string   `json:"conflict_policy,omitempty"` // skip | overwrite（默认 skip）
	AllowHighRisk  bool     `json:"allow_high_risk,omitempty"`
	RelinkSources  bool     `json:"relink_sources,omitempty"` // 是否将原散落副本收口为受管软链/受管副本
}

// SkillCommandPayload 承载所有 skill_* 远程命令的强类型参数（嵌套于 CommandPayload.Skill）。
type SkillCommandPayload struct {
	// 通用定位字段
	SkillID    string `json:"skill_id,omitempty"`
	SkillSlug  string `json:"skill_slug,omitempty"`
	ClientID   string `json:"client_id,omitempty"`
	TargetKey  string `json:"target_key,omitempty"`
	TargetPath string `json:"target_path,omitempty"`
	Scope      string `json:"scope,omitempty"`
	ProjectID  string `json:"project_id,omitempty"`

	// 扫描参数（skill_scan）
	IncludeProjectSkills bool `json:"include_project_skills,omitempty"`
	IncludeWSL           bool `json:"include_wsl,omitempty"`
	IncludeOrca          bool `json:"include_orca,omitempty"`
	IncludeUnmanaged     bool `json:"include_unmanaged,omitempty"` // true 表示扫描本机全部已安装代理（供“添加代理”使用）；false 仅扫描已添加接管的代理
	SkipCandidates       bool `json:"skip_candidates,omitempty"`   // true 表示仅探测已安装代理与计数，不哈希/审计单个技能候选

	// 预览与落盘参数（skill_preview_apply）
	Apply         bool  `json:"apply,omitempty"` // false=只读预览差异，true=执行落盘收敛
	TargetVersion int64 `json:"target_version,omitempty"`

	// 扫描导入参数（skill_import_commit）
	Imports []SkillImportSelection `json:"imports,omitempty"`

	// 双路来源拉取参数（skill_fetch_source）
	SourceInput   string `json:"source_input,omitempty"`
	SourceID      string `json:"source_id,omitempty"`
	Ref           string `json:"ref,omitempty"`
	Subpath       string `json:"subpath,omitempty"`
	UploadBundle  bool   `json:"upload_bundle,omitempty"`
	AllowHighRisk bool   `json:"allow_high_risk,omitempty"`

	// 按需单文件读取参数（skill_read_file，上限 48 KiB）
	RelativePath string `json:"relative_path,omitempty"`
	MaxBytes     int    `json:"max_bytes,omitempty"`

	// 冲突处置参数（skill_resolve_conflict）
	ConflictID     string `json:"conflict_id,omitempty"`
	ConflictAction string `json:"conflict_action,omitempty"` // keep_local | adopt_to_hub | snapshot_and_overwrite

	// 更新检测参数（skill_check_updates）
	SkillIDs []string `json:"skill_ids,omitempty"`

	// 快照回滚参数（skill_list_snapshots / skill_restore_snapshot）
	SnapshotID         string `json:"snapshot_id,omitempty"`
	ExpectedTreeSHA256 string `json:"expected_tree_sha256,omitempty"`
}

// SkillScanCandidate 描述本机扫描在某个代理目录下发现的一条技能实例。
type SkillScanCandidate struct {
	ID            string            `json:"id"`
	Slug          string            `json:"slug"`
	Name          string            `json:"name,omitempty"`
	Description   string            `json:"description,omitempty"`
	ClientID      string            `json:"client_id"`
	TargetKey     string            `json:"target_key,omitempty"`
	Environment   string            `json:"environment,omitempty"`
	SourcePath    string            `json:"source_path"`
	CanonicalPath string            `json:"canonical_path,omitempty"`
	State         string            `json:"state"` // 五态分类
	TreeSHA256    string            `json:"tree_sha256,omitempty"`
	FileCount     int               `json:"file_count"`
	TotalBytes    int64             `json:"total_bytes"`
	ReadOnly      bool              `json:"read_only,omitempty"`
	ProjectID     string            `json:"project_id,omitempty"`
	AlreadyInHub  bool              `json:"already_in_hub,omitempty"`
	Audit         SkillAuditSummary `json:"audit,omitempty"`
	Warnings      []string          `json:"warnings,omitempty"`
}

// SkillScanDuplicateGroup 描述本机扫描按 slug + tree_sha256 去重归并后的分组结果。
type SkillScanDuplicateGroup struct {
	Slug              string               `json:"slug"`
	IdenticalContent  bool                 `json:"identical_content"` // true 表示所有副本内容完全一致，可一键折叠收口
	DistinctHashCount int                  `json:"distinct_hash_count"`
	Candidates        []SkillScanCandidate `json:"candidates"`
}

// SkillScanResult 是 skill_scan 命令写入 result_json 的扫描探测与去重候选清单。
type SkillScanResult struct {
	MachineID       string                    `json:"machine_id"`
	CentralStoreDir string                    `json:"central_store_dir,omitempty"`
	Clients         []SkillClientStatus       `json:"clients"`
	UniversalDir    *SkillClientStatus        `json:"universal_dir,omitempty"`
	Candidates      []SkillScanCandidate      `json:"candidates"`
	DuplicateGroups []SkillScanDuplicateGroup `json:"duplicate_groups,omitempty"`
	Conflicts       []SkillConflict           `json:"conflicts,omitempty"`
	ScannedAt       time.Time                 `json:"scanned_at"`
}

// SkillImportItemResult 描述一键导入过程中单条技能的独立处理结果。
type SkillImportItemResult struct {
	CandidateID string   `json:"candidate_id,omitempty"`
	Slug        string   `json:"slug"`
	SkillID     string   `json:"skill_id,omitempty"`
	Scope       string   `json:"scope,omitempty"`
	Status      string   `json:"status"` // created | updated | skipped | conflict | blocked_high_risk | failed
	Relinked    int      `json:"relinked,omitempty"`
	Reason      string   `json:"reason,omitempty"`
	Warnings    []string `json:"warnings,omitempty"`
}

// SkillImportCommitItem 描述监测端向服务端提交导入纳管的单条技能记录。
type SkillImportCommitItem struct {
	CandidateID  string            `json:"candidate_id,omitempty"`
	Record       SkillRecord       `json:"record"`
	Assignments  []SkillAssignment `json:"assignments,omitempty"`
	Overwrite    bool              `json:"overwrite,omitempty"`
	BundleSHA256 string            `json:"bundle_sha256,omitempty"`
}

// SkillImportCommitRequest 是监测端向 POST /api/v1/skills/import/commit 提交的批量入库请求（单条隔离）。
type SkillImportCommitRequest struct {
	MachineID string                  `json:"machine_id"`
	Items     []SkillImportCommitItem `json:"items"`
}

// SkillImportCommitResponse 是 POST /api/v1/skills/import/commit 的服务端响应。
type SkillImportCommitResponse struct {
	OK            bool                    `json:"ok"`
	ConfigVersion int64                   `json:"config_version"`
	Created       int                     `json:"created"`
	Updated       int                     `json:"updated"`
	Skipped       int                     `json:"skipped"`
	Conflict      int                     `json:"conflict,omitempty"`
	Failed        int                     `json:"failed,omitempty"`
	ImportedIDs   []string                `json:"imported_ids,omitempty"`
	Items         []SkillImportItemResult `json:"items,omitempty"`
	Warnings      []string                `json:"warnings,omitempty"`
}

// SkillImportCommitResult 是 skill_import_commit 远程命令写入 result_json 的导入汇总。
type SkillImportCommitResult struct {
	OK              bool                    `json:"ok"`
	Imported        int                     `json:"imported"`
	Created         int                     `json:"created"`
	Updated         int                     `json:"updated"`
	Skipped         int                     `json:"skipped"`
	Conflict        int                     `json:"conflict,omitempty"`
	Failed          int                     `json:"failed,omitempty"`
	Relinked        int                     `json:"relinked,omitempty"`
	UploadedBundles int                     `json:"uploaded_bundles,omitempty"`
	ConfigVersion   int64                   `json:"config_version,omitempty"`
	ImportedIDs     []string                `json:"imported_ids,omitempty"`
	Items           []SkillImportItemResult `json:"items,omitempty"`
	Warnings        []string                `json:"warnings,omitempty"`
	Error           string                  `json:"error,omitempty"`
}

// SkillApplyAction 描述同步预览或落盘执行中的单条目标目录操作项。
type SkillApplyAction struct {
	SkillID        string `json:"skill_id"`
	SkillSlug      string `json:"skill_slug"`
	ClientID       string `json:"client_id"`
	TargetKey      string `json:"target_key,omitempty"`
	TargetPath     string `json:"target_path"`
	Action         string `json:"action"`                // create | update | remove | decrement_ref | conflict | noop
	DeployMode     string `json:"deploy_mode,omitempty"` // symlink | junction | copy
	PreviousState  string `json:"previous_state,omitempty"`
	ResultState    string `json:"result_state,omitempty"`
	SharedRefCount int    `json:"shared_ref_count,omitempty"`
	SnapshotID     string `json:"snapshot_id,omitempty"`
	Reason         string `json:"reason,omitempty"`
}

// SkillPreviewApplyResult 是 skill_preview_apply 命令写入 result_json 的差异预览或落盘结果。
type SkillPreviewApplyResult struct {
	OK            bool               `json:"ok"`
	DryRun        bool               `json:"dry_run"`
	ConfigVersion int64              `json:"config_version"`
	Actions       []SkillApplyAction `json:"actions"`
	Conflicts     []SkillConflict    `json:"conflicts,omitempty"`
	AppliedCount  int                `json:"applied_count"`
	ConflictCount int                `json:"conflict_count"`
	SkippedCount  int                `json:"skipped_count"`
	Error         string             `json:"error,omitempty"`
}

// SkillFetchSourceResult 是 skill_fetch_source 远程命令写入 result_json 的监测端拉取预览与中转结果。
type SkillFetchSourceResult struct {
	OK             bool                      `json:"ok"`
	MachineID      string                    `json:"machine_id"`
	UploadedBundle bool                      `json:"uploaded_bundle,omitempty"`
	Preview        SkillFetchPreviewResponse `json:"preview"`
	Error          string                    `json:"error,omitempty"`
}

// SkillReadFileResult 是 skill_read_file 命令写入 result_json 的单文件按需只读内容（上限 48 KiB）。
type SkillReadFileResult struct {
	OK           bool   `json:"ok"`
	SkillID      string `json:"skill_id,omitempty"`
	SkillSlug    string `json:"skill_slug,omitempty"`
	RelativePath string `json:"relative_path"`
	Content      string `json:"content,omitempty"`
	TotalBytes   int64  `json:"total_bytes"`
	ReadBytes    int    `json:"read_bytes"`
	Truncated    bool   `json:"truncated,omitempty"`
	Binary       bool   `json:"binary,omitempty"`
	SHA256       string `json:"sha256,omitempty"`
	Error        string `json:"error,omitempty"`
}

// SkillResolveConflictResult 是 skill_resolve_conflict 命令写入 result_json 的冲突处理结果。
type SkillResolveConflictResult struct {
	OK                  bool               `json:"ok"`
	ConflictID          string             `json:"conflict_id"`
	Action              string             `json:"action"` // keep_local | adopt_to_hub | snapshot_and_overwrite
	SkillID             string             `json:"skill_id,omitempty"`
	SkillSlug           string             `json:"skill_slug"`
	TargetPath          string             `json:"target_path"`
	ResultState         string             `json:"result_state,omitempty"`
	SnapshotID          string             `json:"snapshot_id,omitempty"`
	AdoptedTreeSHA256   string             `json:"adopted_tree_sha256,omitempty"`
	AdoptedBundleSHA256 string             `json:"adopted_bundle_sha256,omitempty"`
	Audit               *SkillAuditSummary `json:"audit,omitempty"`
	ConfigVersion       int64              `json:"config_version,omitempty"`
	Error               string             `json:"error,omitempty"`
}

// SkillUpdateCheckItem 描述单个技能的上游版本更新检测结果。
type SkillUpdateCheckItem struct {
	SkillID         string `json:"skill_id"`
	SkillSlug       string `json:"skill_slug"`
	CurrentCommit   string `json:"current_commit,omitempty"`
	LatestCommit    string `json:"latest_commit,omitempty"`
	CurrentTreeHash string `json:"current_tree_hash,omitempty"`
	LatestTreeHash  string `json:"latest_tree_hash,omitempty"`
	UpdateAvailable bool   `json:"update_available"`
	Error           string `json:"error,omitempty"`
}

// SkillCheckUpdatesRequest 是 POST /api/v1/skills/check-updates 的服务端更新检测请求。
type SkillCheckUpdatesRequest struct {
	SkillIDs []string `json:"skill_ids,omitempty"` // 空表示检查全部支持上游追踪的技能
}

// SkillCheckUpdatesResponse 是 POST /api/v1/skills/check-updates 的响应体。
type SkillCheckUpdatesResponse struct {
	OK           bool                   `json:"ok"`
	CheckedCount int                    `json:"checked_count"`
	UpdatesFound int                    `json:"updates_found"`
	Items        []SkillUpdateCheckItem `json:"items"`
	CheckedAt    time.Time              `json:"checked_at"`
}

// SkillCheckUpdatesResult 是 skill_check_updates 远程命令写入 result_json 的结果。
type SkillCheckUpdatesResult = SkillCheckUpdatesResponse

// SkillSnapshotMeta 描述监测端本机滚动快照目录中的单份快照元数据。
type SkillSnapshotMeta struct {
	ID             string    `json:"id"`
	SkillID        string    `json:"skill_id,omitempty"`
	SkillSlug      string    `json:"skill_slug"`
	ClientID       string    `json:"client_id,omitempty"`
	TargetKey      string    `json:"target_key,omitempty"`
	TargetPath     string    `json:"target_path"`
	Kind           string    `json:"kind"` // apply | overwrite | remove | pre_restore
	TreeSHA256     string    `json:"tree_sha256,omitempty"`
	FileCount      int       `json:"file_count"`
	TotalBytes     int64     `json:"total_bytes"`
	ExistedBefore  bool      `json:"existed_before"`
	MatchesCurrent bool      `json:"matches_current,omitempty"`
	CreatedAt      time.Time `json:"created_at"`
}

// SkillListSnapshotsResult 是 skill_list_snapshots 命令写入 result_json 的快照列表。
type SkillListSnapshotsResult struct {
	MachineID string              `json:"machine_id,omitempty"`
	Items     []SkillSnapshotMeta `json:"items"`
}

// SkillRestoreSnapshotResult 是 skill_restore_snapshot 命令写入 result_json 的回滚结果。
type SkillRestoreSnapshotResult struct {
	OK                   bool   `json:"ok"`
	RestoredID           string `json:"restored_id"`
	SkillSlug            string `json:"skill_slug,omitempty"`
	TargetPath           string `json:"target_path"`
	PreRestoreSnapshotID string `json:"pre_restore_snapshot_id,omitempty"`
	RemovedTarget        bool   `json:"removed_target,omitempty"`
	AlreadyMatched       bool   `json:"already_matched,omitempty"`
	RestoredTreeSHA256   string `json:"restored_tree_sha256,omitempty"`
	Error                string `json:"error,omitempty"`
}

// ---- WebSocket 推送事件载荷 ----

// WSSkillConfigUpdatedPayload 通过 WebSocket 通知客户端与监测端技能配置版本已更新。
type WSSkillConfigUpdatedPayload struct {
	Version   int64     `json:"version"`
	MachineID string    `json:"machine_id,omitempty"` // 非空表示定向某台设备，空表示全局广播
	Reason    string    `json:"reason,omitempty"`
	At        time.Time `json:"at"`
}

// WSSkillStatusUpdatedPayload 通过 WebSocket 向客户端推送单台设备技能同步与扫描状态变更。
type WSSkillStatusUpdatedPayload struct {
	MachineID string             `json:"machine_id"`
	Status    SkillMachineStatus `json:"status"`
	At        time.Time          `json:"at"`
}
