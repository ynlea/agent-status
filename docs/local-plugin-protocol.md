# 轻芽桌面端标准本地事件推送协议（v1）

轻芽桌面端在「桌面展示与插件」设置中提供独立的**标准本地事件推送**通道。启用后，轻芽会在状态快照变更或触发强提醒播报时，向你配置的本机地址发送标准 JSON 请求，方便自定义桌宠、提醒脚本、状态栏组件或第三方插件低成本接入。

## 传输约定

- **方法与格式**：`HTTP POST`，`Content-Type: application/json; charset=utf-8`
- **认证头（可选）**：在设置中填写令牌后自动附加 `Authorization: Bearer <token>`
- **用户代理**：`User-Agent: qingya-desktop-webhook/1`
- **超时与容错**：单次请求超时 3 秒；接收端失败或不可达仅记录最近一次错误，不会阻塞轻芽主界面或其他展示插件
- **安全建议**：仅建议指向本机回环地址（`http://127.0.0.1:<port>/...` 或 `http://localhost:<port>/...`），避免将任务摘要发送到不受信任的公网地址

## 事件类型

| `event` | 触发时机 | 频控策略 |
| --- | --- | --- |
| `snapshot` | 过滤后的最高优会话状态或在线/进行中计数变化 | 按内容签名去重并防抖 500ms |
| `announcement` | 会话发生满足强提醒条件的变更（复用通知分级、静默与免打扰规则） | 即时串行推送 |
| `test` | 用户在设置页点击「发送测试事件」 | 手动触发 |

## 请求体格式（`schema_version: 1`）

```json
{
  "schema_version": 1,
  "source": "qingya-desktop",
  "event": "announcement",
  "timestamp": "2026-12-07T10:30:00.000Z",
  "summary": {
    "connected": true,
    "online_machines": 2,
    "working_sessions": 1,
    "confirm_sessions": 1,
    "done_sessions": 0,
    "today_tokens": 172000000,
    "today_cost_usd": 4.25,
    "live_summary_line": "2 台在线 · 1 个进行中任务 · 172M"
  },
  "primary": {
    "session_key": "thinkpad|claude|s1",
    "state": "confirm",
    "machine_name": "ThinkPad-X1",
    "agent": "claude",
    "agent_label": "Claude",
    "project": "agent-status",
    "prompt": "等待确认执行命令"
  },
  "announcement": {
    "session_key": "thinkpad|claude|s1",
    "state": "confirm",
    "machine_name": "ThinkPad-X1",
    "agent_label": "Claude",
    "project_label": "agent-status",
    "prompt": "等待确认执行命令",
    "line": "ThinkPad-X1 · Claude · agent-status · 等待确认执行命令 · 待确认"
  }
}
```

字段说明：

- `summary`：全局聚合摘要；在无快照的手动测试场景下可能为 `null`。
- `primary`：按 `confirm > working > done > idle` 选出的当前最高优活跃会话；无活跃会话时为 `null`。
- `announcement`：仅在 `event == "announcement"` 时非空；遵循只读与最小摘要原则，不包含完整对话记录。

## 最小接收端示例（Python）

```python
from http.server import BaseHTTPRequestHandler, HTTPServer
import json


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        payload = json.loads(self.rfile.read(length).decode("utf-8"))
        print(f"[{payload.get('event')}] {payload.get('summary', {}).get('live_summary_line')}")
        if payload.get("announcement"):
            print("  ->", payload["announcement"]["line"])
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"ok":true}')


HTTPServer(("127.0.0.1", 18765), Handler).serve_forever()
```
