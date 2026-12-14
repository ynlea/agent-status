package monitor

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

// PullCommands leases pending commands for this machine.
func (r *Reporter) PullCommands(limit int) ([]apitypes.MachineCommand, error) {
	if limit <= 0 {
		limit = 1
	}
	req := apitypes.CommandsPullRequest{
		MachineID: r.Cfg.MachineID,
		Limit:     limit,
	}
	var resp apitypes.CommandsPullResponse
	if err := r.postJSONDecode("/api/v1/commands/pull", req, &resp); err != nil {
		return nil, err
	}
	if resp.Commands == nil {
		return []apitypes.MachineCommand{}, nil
	}
	return resp.Commands, nil
}

// ReportCommandProgress reports intermediate stage/progress and renews command lease.
func (r *Reporter) ReportCommandProgress(id, stage, stageMsg string, progress, extendSec int, resultJSON string) error {
	req := apitypes.CommandProgressRequest{
		MachineID:    r.Cfg.MachineID,
		Stage:        stage,
		StageMessage: stageMsg,
		Progress:     progress,
		ExtendSec:    extendSec,
		ResultJSON:   resultJSON,
	}
	return r.postJSON("/api/v1/commands/"+id+"/progress", req)
}

// CompleteCommandWithResult reports command outcome with optional result_json payload.
func (r *Reporter) CompleteCommandWithResult(id string, status, errMsg, resultJSON string) error {
	return r.CompleteCommandWithDetails(id, status, "", "", errMsg, resultJSON)
}

// CompleteCommandWithDetails reports command outcome along with optional stage metadata.
func (r *Reporter) CompleteCommandWithDetails(id, status, stage, stageMsg, errMsg, resultJSON string) error {
	req := apitypes.CommandResultRequest{
		MachineID:    r.Cfg.MachineID,
		Status:       status,
		Stage:        stage,
		StageMessage: stageMsg,
		ErrorMessage: errMsg,
		ResultJSON:   resultJSON,
	}
	return r.postJSON("/api/v1/commands/"+id+"/result", req)
}

func (r *Reporter) postJSONDecode(path string, payload, out interface{}) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	base, err := r.baseURL()
	if err != nil {
		return err
	}
	httpReq, err := http.NewRequest(http.MethodPost, base+path, bytes.NewReader(raw))
	if err != nil {
		return err
	}
	httpReq.Header.Set("Authorization", "Bearer "+r.Cfg.Key)
	httpReq.Header.Set("Content-Type", "application/json")
	res, err := r.Client.Do(httpReq)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	if res.StatusCode >= 300 {
		return fmt.Errorf("%s status %d: %s", path, res.StatusCode, string(body))
	}
	if out == nil {
		return nil
	}
	return json.Unmarshal(body, out)
}

// CommandController receives and executes remote monitor management commands.
type CommandController struct {
	Cfg    *Config
	Rep    *Reporter
	Usage  *UsageSyncer
	Quota  *QuotaSyncer
	State  *StateEngine
	MCP    *MCPController
	Skills *SkillController
	Logger *slog.Logger

	// OnRequestRestart 在 self_update 替换完成后触发，用于通知主进程优雅退出并拉起新版本。
	OnRequestRestart func()
	// OnSelfUpdateRestart 在 self_update 替换完成后触发并透传 commandID，用于独立模式回滚时回报服务端。
	OnSelfUpdateRestart func(commandID string)
	// DisableSelfUpdate 在 -local-server 内嵌本地模式下禁用远程 self_update（本地模式随桌面安装包更新）。
	DisableSelfUpdate bool
	// SelfUpdateExecPath 仅测试用：覆盖 os.Executable() 目标路径。
	SelfUpdateExecPath string
	// SelfUpdatePrecheckForTest 仅测试用：覆盖新二进制试跑预检逻辑。
	SelfUpdatePrecheckForTest func(stagedPath string) error
	// SelfUpdateReleaseRepo 可选覆盖默认发行版仓库（默认读取 AGENT_STATUS_RELEASE_REPO 或 ynlea/agent-status）。
	SelfUpdateReleaseRepo string
	// SelfUpdateGHProxiesForTest 仅测试用：覆盖 GitHub 加速代理列表（非 nil 时不读取环境变量与默认列表）。
	SelfUpdateGHProxiesForTest *[]string
	// SelfUpdateGitHubBaseForTest 仅测试用：覆盖 GitHub 下载根地址，便于离线验证直连与加速回退。
	SelfUpdateGitHubBaseForTest string
	// SelfUpdateGitHubAPIBaseForTest 仅测试用：覆盖 GitHub API 根地址，便于离线验证 digest 查询。
	SelfUpdateGitHubAPIBaseForTest string
	// SetupOptsForTest 仅测试用：覆盖 setup/detect 的主目录与二进制路径。
	SetupOptsForTest *SetupOptions
	// SyncRescanForTest 仅测试用：让 rescan_usage / update_usage_config 同步完成扫描再返回结果。
	SyncRescanForTest bool

	runMu sync.Mutex // serialize command execution across WS + poll
}

func (p *CommandController) log() *slog.Logger {
	if p.Logger != nil {
		return p.Logger
	}
	return slog.Default()
}

// RunLoop connects to the server command WebSocket and optionally polls as a fallback.
func (p *CommandController) RunLoop(stop <-chan struct{}) {
	if p == nil || p.Cfg == nil || p.Rep == nil {
		return
	}
	pollSec := p.Cfg.CommandPollSec

	var pollC <-chan time.Time
	var pollT *time.Ticker
	if pollSec > 0 {
		pollT = time.NewTicker(time.Duration(pollSec) * time.Second)
		pollC = pollT.C
		defer pollT.Stop()
	}

	// Long-lived command channel (sub-second wakeups); poll remains a safety net.
	go p.runCommandWS(stop)

	for {
		select {
		case <-stop:
			return
		case <-pollC:
			p.pullAndRun()
		}
	}
}

func (p *CommandController) pullAndRun() {
	p.runMu.Lock()
	defer p.runMu.Unlock()
	if p.Rep == nil {
		return
	}
	cmds, err := p.Rep.PullCommands(1)
	if err != nil {
		p.log().Warn("拉取远程命令失败", "错误", err)
		return
	}
	for _, cmd := range cmds {
		p.runOne(cmd)
	}
}

func (p *CommandController) runCommandWS(stop <-chan struct{}) {
	backoff := time.Second
	for {
		select {
		case <-stop:
			return
		default:
		}
		err := p.commandWSSession(stop)
		if err != nil {
			p.log().Warn("命令通道会话结束", "错误", err)
		}
		select {
		case <-stop:
			return
		case <-time.After(backoff):
		}
		if backoff < 15*time.Second {
			backoff *= 2
			if backoff > 15*time.Second {
				backoff = 15 * time.Second
			}
		}
	}
}

func (p *CommandController) commandWSSession(stop <-chan struct{}) error {
	if p.Rep == nil || p.Cfg == nil {
		return fmt.Errorf("reporter not configured")
	}
	base, err := p.Rep.baseURL()
	if err != nil {
		return err
	}
	wsBase := base
	if strings.HasPrefix(wsBase, "https://") {
		wsBase = "wss://" + strings.TrimPrefix(wsBase, "https://")
	} else if strings.HasPrefix(wsBase, "http://") {
		wsBase = "ws://" + strings.TrimPrefix(wsBase, "http://")
	} else {
		return fmt.Errorf("unsupported server_url scheme")
	}
	u, err := url.Parse(wsBase + "/api/v1/monitor/ws")
	if err != nil {
		return err
	}
	q := u.Query()
	q.Set("machine_id", p.Cfg.MachineID)
	u.RawQuery = q.Encode()

	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer "+p.Cfg.Key)
	hdr.Set("X-Agent-Status-Key", p.Cfg.Key)

	dialer := websocket.Dialer{HandshakeTimeout: 15 * time.Second}
	conn, resp, err := dialer.Dial(u.String(), hdr)
	if err != nil {
		if resp != nil {
			return fmt.Errorf("ws dial: %w (status %d)", err, resp.StatusCode)
		}
		return fmt.Errorf("ws dial: %w", err)
	}
	defer conn.Close()
	p.log().Info("已连接服务端命令通道", "地址", u.String())

	// Drain any backlog immediately.
	p.pullAndRun()

	done := make(chan struct{})
	outboundCh := make(chan []byte, 128)
	if p.MCP != nil {
		p.MCP.SetLiveSink(func(ev apitypes.WSEvent) {
			data, err := json.Marshal(ev)
			if err != nil {
				return
			}
			select {
			case outboundCh <- data:
			case <-done:
			default:
				// 队列满时主动丢弃最旧未发送帧，绝不阻塞本地工具调用执行
			}
		})
		defer p.MCP.SetLiveSink(nil)
	}

	// 单写协程统一承载心跳 ping 与按需实时路由事件，保证 websocket 写入严格串行。
	go func() {
		ticker := time.NewTicker(25 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-stop:
				_ = conn.Close()
				return
			case <-done:
				return
			case msg := <-outboundCh:
				_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
				if err := conn.WriteMessage(websocket.TextMessage, msg); err != nil {
					_ = conn.Close()
					return
				}
			case <-ticker.C:
				_ = conn.WriteControl(websocket.PingMessage, []byte("ping"), time.Now().Add(5*time.Second))
			}
		}
	}()
	defer close(done)

	_ = conn.SetReadDeadline(time.Now().Add(90 * time.Second))
	conn.SetPongHandler(func(string) error {
		_ = conn.SetReadDeadline(time.Now().Add(90 * time.Second))
		return nil
	})

	for {
		select {
		case <-stop:
			return nil
		default:
		}
		_, data, err := conn.ReadMessage()
		if err != nil {
			return err
		}
		_ = conn.SetReadDeadline(time.Now().Add(90 * time.Second))
		var ev struct {
			Type    string          `json:"type"`
			Payload json.RawMessage `json:"payload"`
		}
		if err := json.Unmarshal(data, &ev); err != nil {
			continue
		}
		switch ev.Type {
		case apitypes.WSCommandAvailable, apitypes.WSMonitorCommand:
			p.pullAndRun()
		case apitypes.WSMCPConfigUpdated:
			if p.MCP != nil {
				p.MCP.TriggerSync()
			}
		case apitypes.WSSkillConfigUpdated:
			if p.Skills != nil {
				var payload apitypes.WSSkillConfigUpdatedPayload
				if err := json.Unmarshal(ev.Payload, &payload); err == nil {
					if payload.MachineID == "" || payload.MachineID == p.Cfg.MachineID {
						p.Skills.TriggerSync()
					}
				} else {
					p.Skills.TriggerSync()
				}
			}
		case apitypes.WSMCPLiveWatch:
			if p.MCP != nil {
				var payload apitypes.WSMCPLiveWatchPayload
				if err := json.Unmarshal(ev.Payload, &payload); err == nil {
					p.MCP.SetLiveWatch(payload.Active)
				}
			}
		default:
			// ignore unknown
		}
	}
}

func (p *CommandController) runOne(cmd apitypes.MachineCommand) {
	p.log().Info("开始执行远程命令",
		"命令标识", cmd.ID,
		"应用", cmd.App,
		"类型", cmd.Type,
	)

	if cmd.Type == apitypes.CommandTypeSelfUpdate {
		p.runSelfUpdateCommand(cmd)
		return
	}

	resJSON, execErr := p.runMonitorCommand(cmd)
	status := apitypes.CommandStatusSucceeded
	errMsg := ""
	if execErr != nil {
		status = apitypes.CommandStatusFailed
		errMsg = execErr.Error()
		if len(errMsg) > 400 {
			errMsg = errMsg[:400]
		}
		p.log().Warn("监测端远程命令执行失败", "命令标识", cmd.ID, "类型", cmd.Type, "错误", errMsg)
	} else {
		p.log().Info("监测端远程命令执行成功", "命令标识", cmd.ID, "类型", cmd.Type)
	}
	if err := p.Rep.CompleteCommandWithResult(cmd.ID, status, errMsg, resJSON); err != nil {
		p.log().Warn("回报命令结果失败", "命令标识", cmd.ID, "错误", err)
	}
}

func (p *CommandController) runSelfUpdateCommand(cmd apitypes.MachineCommand) {
	if p.DisableSelfUpdate {
		errMsg := "self_update is disabled in local-server mode"
		p.log().Warn("本地服务模式已禁用远程自更新命令", "命令标识", cmd.ID)
		if err := p.Rep.CompleteCommandWithDetails(cmd.ID, apitypes.CommandStatusFailed, apitypes.CommandStageDownloading, errMsg, errMsg, ""); err != nil {
			p.log().Warn("回报升级失败结果失败", "命令标识", cmd.ID, "错误", err)
		}
		return
	}
	resJSON, failedStage, awaitingOnline, execErr := p.executeSelfUpdate(cmd)
	if execErr != nil {
		errMsg := execErr.Error()
		if len(errMsg) > 400 {
			errMsg = errMsg[:400]
		}
		p.log().Warn("远程升级执行失败", "命令标识", cmd.ID, "阶段", failedStage, "错误", errMsg)
		if err := p.Rep.CompleteCommandWithDetails(cmd.ID, apitypes.CommandStatusFailed, failedStage, errMsg, errMsg, resJSON); err != nil {
			p.log().Warn("回报升级失败结果失败", "命令标识", cmd.ID, "错误", err)
		}
		return
	}

	if awaitingOnline {
		p.log().Info("新版本文件已替换并等待重启上线", "命令标识", cmd.ID)
		restartWithID := p.OnSelfUpdateRestart
		restartSimple := p.OnRequestRestart
		if restartWithID != nil || restartSimple != nil {
			go func() {
				time.Sleep(300 * time.Millisecond)
				if restartWithID != nil {
					restartWithID(cmd.ID)
				} else if restartSimple != nil {
					restartSimple()
				}
			}()
		}
		return
	}

	p.log().Info("监测端自更新执行完成（未配置自动重启）", "命令标识", cmd.ID)
	if err := p.Rep.CompleteCommandWithDetails(cmd.ID, apitypes.CommandStatusSucceeded, apitypes.CommandStageCompleted, "升级完成", "", resJSON); err != nil {
		p.log().Warn("回报升级成功结果失败", "命令标识", cmd.ID, "错误", err)
	}
}
