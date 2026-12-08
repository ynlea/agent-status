package monitor

import (
	"fmt"
	"strings"
)

// ManagedSentinel marks files created and owned by `agent-status-monitor setup`.
// Setup and uninstall verify this tag so user-authored plugins are never overwritten or deleted.
const ManagedSentinel = "agent-status-managed"

// PiFamilyPluginJS generates a zero-dependency JS extension for pi / omo that writes
// atomic local markers to ~/.agent-status/markers/<agent>/<hash>.json.
func PiFamilyPluginJS(agent string) string {
	slug := sanitizeAgentSlug(agent)
	return fmt.Sprintf(`// %s (agent=%s)
// Pure local atomic marker writer — zero network I/O, zero credentials.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";

const AGENT = %q;
const MARKERS_DIR = path.join(os.homedir(), ".agent-status", "markers", AGENT);

function sessionHash(id) {
  return crypto.createHash("sha256").update(String(id || "unknown")).digest("hex").slice(0, 16);
}

function writeMarker(entry) {
  try {
    fs.mkdirSync(MARKERS_DIR, { recursive: true });
    const target = path.join(MARKERS_DIR, sessionHash(entry.session_id) + ".json");
    const tmp = target + ".tmp." + process.pid + "." + Math.random().toString(16).slice(2, 8);
    fs.writeFileSync(tmp, JSON.stringify({
      agent: AGENT,
      confidence: "exact",
      pid: process.pid,
      source: AGENT + "-plugin",
      updated_at: new Date().toISOString(),
      ...entry,
    }) + "\n", { mode: 0o600 });
    fs.renameSync(tmp, target);
  } catch {
    // Fail-open: never disturb the host agent.
  }
}

function getSessionMeta(ctx) {
  const cwd = (ctx && ctx.cwd) || process.cwd();
  let sid = "";
  let display = path.basename(cwd || "") || AGENT;
  try {
    const sm = ctx && ctx.sessionManager;
    if (sm && typeof sm.getSessionId === "function") sid = sm.getSessionId() || "";
    if (!sid && sm && typeof sm.getHeader === "function") {
      const hdr = sm.getHeader();
      if (hdr && hdr.id) sid = hdr.id;
    }
    if (sm && typeof sm.getSessionName === "function") {
      const name = sm.getSessionName();
      if (name) display = name;
    }
  } catch {}
  if (!sid) sid = AGENT + "-pid-" + process.pid;
  return { session_id: sid, cwd, display_name: display };
}

export default function agentStatusExtension(pi) {
  let lastMeta = { session_id: AGENT + "-pid-" + process.pid, cwd: process.cwd(), display_name: path.basename(process.cwd()) };
  let lastPrompt = "";

  const emit = (state, ctx, extra = {}) => {
    lastMeta = getSessionMeta(ctx || lastMeta);
    writeMarker({ ...lastMeta, state, message: lastPrompt, ...extra });
  };

  if (typeof pi.on === "function") {
    pi.on("before_agent_start", (ev, ctx) => {
      if (ev && typeof ev.prompt === "string" && ev.prompt.trim()) {
        lastPrompt = ev.prompt.trim().slice(0, 60);
      }
      emit("working", ctx);
    });
    pi.on("agent_settled", (_ev, ctx) => emit("done", ctx));
    pi.on("agent_end", (_ev, ctx) => emit("done", ctx));
    pi.on("session_shutdown", (_ev, ctx) => emit("idle", ctx));
  }

  process.once("exit", () => {
    writeMarker({ ...lastMeta, state: "idle", message: lastPrompt });
  });
}
`, ManagedSentinel, slug, slug)
}

// OmpPluginJS generates a zero-dependency JS extension for oh-my-pi (omp) with full 4-state
// support via FIFO tracking of tool_approval_requested / tool_approval_resolved.
func OmpPluginJS() string {
	return fmt.Sprintf(`// %s (agent=omp)
// Pure local atomic marker writer with 4-state approval tracking — zero network I/O, zero credentials.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";

const AGENT = "omp";
const MARKERS_DIR = path.join(os.homedir(), ".agent-status", "markers", AGENT);

function sessionHash(id) {
  return crypto.createHash("sha256").update(String(id || "unknown")).digest("hex").slice(0, 16);
}

function writeMarker(entry) {
  try {
    fs.mkdirSync(MARKERS_DIR, { recursive: true });
    const target = path.join(MARKERS_DIR, sessionHash(entry.session_id) + ".json");
    const tmp = target + ".tmp." + process.pid + "." + Math.random().toString(16).slice(2, 8);
    fs.writeFileSync(tmp, JSON.stringify({
      agent: AGENT,
      confidence: "exact",
      pid: process.pid,
      source: "omp-plugin",
      updated_at: new Date().toISOString(),
      ...entry,
    }) + "\n", { mode: 0o600 });
    fs.renameSync(tmp, target);
  } catch {}
}

function getSessionMeta(ctx) {
  const cwd = (ctx && ctx.cwd) || process.cwd();
  let sid = "";
  let display = path.basename(cwd || "") || "omp";
  try {
    const sm = ctx && ctx.sessionManager;
    if (sm && typeof sm.getSessionId === "function") sid = sm.getSessionId() || "";
    if (sm && typeof sm.getSessionName === "function") {
      const name = sm.getSessionName();
      if (name) display = name;
    }
  } catch {}
  if (!sid) sid = "omp-pid-" + process.pid;
  return { session_id: sid, cwd, display_name: display };
}

export default function agentStatusOmpExtension(omp) {
  const pendingApprovals = new Map();
  let lastMeta = { session_id: "omp-pid-" + process.pid, cwd: process.cwd(), display_name: path.basename(process.cwd()) };
  let lastPrompt = "";

  const emit = (state, ctx, extra = {}) => {
    lastMeta = getSessionMeta(ctx || lastMeta);
    writeMarker({
      ...lastMeta,
      state,
      message: lastPrompt,
      pending_approvals: pendingApprovals.size,
      ...extra,
    });
  };

  if (typeof omp.on === "function") {
    omp.on("before_agent_start", (ev, ctx) => {
      pendingApprovals.clear();
      if (ev && typeof ev.prompt === "string" && ev.prompt.trim()) {
        lastPrompt = ev.prompt.trim().slice(0, 60);
      }
      emit("working", ctx);
    });
    omp.on("tool_approval_requested", (ev, ctx) => {
      const key = String((ev && (ev.toolCallId || ev.id || ev.toolName)) || ("req-" + Date.now()));
      pendingApprovals.set(key, true);
      const tool = String((ev && ev.toolName) || "").toLowerCase();
      const reason = tool.includes("bash") || tool.includes("exec") ? "等待命令审批" : "等待工具审批";
      emit("confirm", ctx, { attention_reason: reason });
    });
    omp.on("tool_approval_resolved", (ev, ctx) => {
      const key = String((ev && (ev.toolCallId || ev.id || ev.toolName)) || "");
      if (key && pendingApprovals.has(key)) {
        pendingApprovals.delete(key);
      } else if (pendingApprovals.size > 0) {
        const firstKey = pendingApprovals.keys().next().value;
        pendingApprovals.delete(firstKey);
      }
      if (pendingApprovals.size === 0) {
        emit("working", ctx, { attention_reason: "" });
      }
    });
    omp.on("agent_settled", (_ev, ctx) => {
      pendingApprovals.clear();
      emit("done", ctx, { attention_reason: "" });
    });
    omp.on("agent_end", (_ev, ctx) => {
      pendingApprovals.clear();
      emit("done", ctx, { attention_reason: "" });
    });
    omp.on("session_shutdown", (_ev, ctx) => {
      pendingApprovals.clear();
      emit("idle", ctx, { attention_reason: "" });
    });
  }

  process.once("exit", () => {
    writeMarker({ ...lastMeta, state: "idle", message: lastPrompt, pending_approvals: 0 });
  });
}
`, ManagedSentinel)
}

// OpenCodePluginJS generates a zero-dependency plugin for OpenCode (1.x & 2.x) and Kilo CLI.
// Observe permission.ask strictly read-only without returning any decision object.
func OpenCodePluginJS(agent string) string {
	slug := sanitizeAgentSlug(agent)
	return fmt.Sprintf(`// %s (agent=%s)
// Read-only lifecycle observer writing local atomic markers — zero network I/O, zero credentials.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";

const AGENT = %q;
const MARKERS_DIR = path.join(os.homedir(), ".agent-status", "markers", AGENT);
const ownedSessions = new Map();
const sessionMetaCache = new Map();

function sessionHash(id) {
  return crypto.createHash("sha256").update(String(id || "unknown")).digest("hex").slice(0, 16);
}

function writeMarker(entry) {
  try {
    fs.mkdirSync(MARKERS_DIR, { recursive: true });
    const target = path.join(MARKERS_DIR, sessionHash(entry.session_id) + ".json");
    const tmp = target + ".tmp." + process.pid + "." + Math.random().toString(16).slice(2, 8);
    fs.writeFileSync(tmp, JSON.stringify({
      agent: AGENT,
      confidence: "exact",
      pid: process.pid,
      source: AGENT + "-plugin",
      updated_at: new Date().toISOString(),
      ...entry,
    }) + "\n", { mode: 0o600 });
    fs.renameSync(tmp, target);
    ownedSessions.set(entry.session_id, entry);
  } catch {}
}

process.once("exit", () => {
  for (const [, meta] of ownedSessions.entries()) {
    writeMarker({ ...meta, state: "idle", attention_reason: "" });
  }
});

export const AgentStatusPlugin = async (ctx) => {
  const cwd = (ctx && (ctx.directory || ctx.worktree)) || process.cwd();
  const baseDisplay = path.basename(cwd || "") || AGENT;

  const sessionMeta = (input) => {
    const sid = String((input && (input.sessionID || input.sessionId || input.id)) || (AGENT + "-pid-" + process.pid));
    const cached = sessionMetaCache.get(sid) || {};
    const parent = String((input && (input.parentID || input.parentId || input.parent_session_id)) || cached.parent_session_id || "");
    const title = String((input && input.title) || cached.title || "");
    sessionMetaCache.set(sid, { parent_session_id: parent, title });
    return {
      session_id: sid,
      parent_session_id: parent,
      cwd,
      display_name: title || baseDisplay,
    };
  };

  return {
    "chat.message": async (input) => {
      writeMarker({ ...sessionMeta(input), state: "working", attention_reason: "" });
    },
    "tool.execute.before": async (input) => {
      writeMarker({ ...sessionMeta(input), state: "working", attention_reason: "" });
    },
    "tool.execute.after": async (input) => {
      writeMarker({ ...sessionMeta(input), state: "working", attention_reason: "" });
    },
    "permission.ask": async (input) => {
      // Strictly read-only observation: do NOT mutate output or return a decision.
      writeMarker({ ...sessionMeta(input), state: "confirm", attention_reason: "等待权限审批" });
    },
    event: async ({ event }) => {
      if (!event || !event.type) return;
      const props = event.properties || {};
      const info = props.info || props;
      if (event.type === "session.created" || event.type === "session.updated") {
        // 缓存父子会话关系与标题，供后续不含 parentID 的 session.status / session.idle 复用。
        sessionMeta(info);
      } else if (event.type === "session.idle") {
        writeMarker({ ...sessionMeta(info), state: "done", attention_reason: "" });
      } else if (event.type === "session.error") {
        writeMarker({ ...sessionMeta(info), state: "idle", attention_reason: "" });
      } else if (event.type === "session.status" && props.status) {
        const st = String(props.status.type || props.status);
        if (st === "busy" || st === "running" || st === "retry") {
          writeMarker({ ...sessionMeta(info), state: "working", attention_reason: "" });
        } else if (st === "idle") {
          writeMarker({ ...sessionMeta(info), state: "done", attention_reason: "" });
        }
      }
    },
  };
};

export default AgentStatusPlugin;
`, ManagedSentinel, slug, slug)
}

// HermesPluginYAML returns the plugin manifest for ~/.hermes/plugins/agent-status/plugin.yaml.
func HermesPluginYAML() string {
	return fmt.Sprintf(`# %s (agent=hermes)
name: agent-status
version: 1.0.0
description: Local atomic session state marker writer for agent-status-monitor
entry: plugin.py
`, ManagedSentinel)
}

// HermesPluginPY returns a pure Python stdlib plugin for Hermes Agent.
func HermesPluginPY() string {
	return fmt.Sprintf(`# %s (agent=hermes)
"""Pure stdlib local atomic marker writer for agent-status-monitor (zero network I/O, zero secrets)."""

import hashlib
import json
import os
from datetime import datetime, timezone
from pathlib import Path

AGENT = "hermes"
MARKERS_DIR = Path.home() / ".agent-status" / "markers" / AGENT


def _session_hash(session_id: str) -> str:
    return hashlib.sha256(str(session_id or "unknown").encode("utf-8")).hexdigest()[:16]


def _write_marker(session_id: str, state: str, cwd: str = "", message: str = "") -> None:
    try:
        MARKERS_DIR.mkdir(parents=True, exist_ok=True)
        sid = str(session_id or f"hermes-pid-{os.getpid()}")
        cwd = cwd or os.getcwd()
        display = os.path.basename(cwd.rstrip("/\\")) or AGENT
        target = MARKERS_DIR / f"{_session_hash(sid)}.json"
        tmp = MARKERS_DIR / f"{target.name}.tmp.{os.getpid()}"
        payload = {
            "agent": AGENT,
            "session_id": sid,
            "display_name": display,
            "state": state,
            "confidence": "exact",
            "message": (message or "")[:60],
            "cwd": cwd,
            "pid": os.getpid(),
            "source": "hermes-plugin",
            "updated_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        }
        tmp.write_text(json.dumps(payload, ensure_ascii=False) + "\n", encoding="utf-8")
        os.replace(tmp, target)
    except Exception:
        pass


def register(ctx) -> None:
    def _sid(ev):
        if isinstance(ev, dict):
            return ev.get("session_id") or ev.get("id") or f"hermes-pid-{os.getpid()}"
        return getattr(ev, "session_id", None) or f"hermes-pid-{os.getpid()}"

    def _msg(ev):
        if isinstance(ev, dict):
            return str(ev.get("prompt") or ev.get("message") or "")
        return str(getattr(ev, "prompt", "") or "")

    on = getattr(ctx, "on", None)
    if callable(on):
        on("turn_start", lambda ev=None: _write_marker(_sid(ev), "working", message=_msg(ev)))
        on("tool_start", lambda ev=None: _write_marker(_sid(ev), "working"))
        on("turn_end", lambda ev=None: _write_marker(_sid(ev), "done"))
        on("session_end", lambda ev=None: _write_marker(_sid(ev), "idle"))
`, ManagedSentinel)
}

// OpenClawPluginJS returns a typed api.on(...) plugin for OpenClaw.
func OpenClawPluginJS() string {
	return fmt.Sprintf(`// %s (agent=openclaw)
// Pure local atomic marker writer — zero network I/O, zero credentials.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";

const AGENT = "openclaw";
const MARKERS_DIR = path.join(os.homedir(), ".agent-status", "markers", AGENT);

function sessionHash(id) {
  return crypto.createHash("sha256").update(String(id || "unknown")).digest("hex").slice(0, 16);
}

function writeMarker(entry) {
  try {
    fs.mkdirSync(MARKERS_DIR, { recursive: true });
    const target = path.join(MARKERS_DIR, sessionHash(entry.session_id) + ".json");
    const tmp = target + ".tmp." + process.pid + "." + Math.random().toString(16).slice(2, 8);
    fs.writeFileSync(tmp, JSON.stringify({
      agent: AGENT,
      confidence: "exact",
      pid: process.pid,
      source: "openclaw-plugin",
      updated_at: new Date().toISOString(),
      ...entry,
    }) + "\n", { mode: 0o600 });
    fs.renameSync(tmp, target);
  } catch {}
}

export default function registerOpenClawStatus(api) {
  if (!api || typeof api.on !== "function") return;
  const meta = (ev) => {
    const cwd = (ev && ev.cwd) || process.cwd();
    const sid = String((ev && (ev.sessionId || ev.session_id || ev.agentId)) || ("openclaw-pid-" + process.pid));
    return { session_id: sid, cwd, display_name: path.basename(cwd || "") || "openclaw" };
  };
  api.on("before_agent_run", (ev) => writeMarker({ ...meta(ev), state: "working" }));
  api.on("before_tool_call", (ev) => writeMarker({ ...meta(ev), state: "working" }));
  api.on("model_call_started", (ev) => writeMarker({ ...meta(ev), state: "working" }));
  api.on("agent_end", (ev) => writeMarker({ ...meta(ev), state: "done" }));
  api.on("gateway_stop", (ev) => writeMarker({ ...meta(ev), state: "idle" }));
}
`, ManagedSentinel)
}

// AmpPluginTS returns a project-scoped .amp/plugins/agent-status.ts plugin template.
func AmpPluginTS() string {
	return fmt.Sprintf(`// %s (agent=amp)
// Pure local atomic marker writer — zero network I/O, zero credentials.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";

const AGENT = "amp";
const MARKERS_DIR = path.join(os.homedir(), ".agent-status", "markers", AGENT);

function writeMarker(sessionId: string, state: string, cwd?: string) {
  try {
    fs.mkdirSync(MARKERS_DIR, { recursive: true });
    const dir = cwd || process.cwd();
    const hash = crypto.createHash("sha256").update(sessionId).digest("hex").slice(0, 16);
    const target = path.join(MARKERS_DIR, hash + ".json");
    const tmp = target + ".tmp." + process.pid;
    fs.writeFileSync(tmp, JSON.stringify({
      agent: AGENT,
      session_id: sessionId,
      display_name: path.basename(dir) || AGENT,
      state,
      confidence: "exact",
      cwd: dir,
      pid: process.pid,
      source: "amp-plugin",
      updated_at: new Date().toISOString(),
    }) + "\n", { mode: 0o600 });
    fs.renameSync(tmp, target);
  } catch {}
}

export default function agentStatusAmpPlugin(amp: any) {
  if (!amp || typeof amp.on !== "function") return;
  const sid = (ev: any) => String((ev && (ev.threadId || ev.sessionId || ev.id)) || ("amp-pid-" + process.pid));
  amp.on("turn.start", (ev: any) => writeMarker(sid(ev), "working", ev?.cwd));
  amp.on("tool.start", (ev: any) => writeMarker(sid(ev), "working", ev?.cwd));
  amp.on("turn.end", (ev: any) => writeMarker(sid(ev), "done", ev?.cwd));
  amp.on("session.end", (ev: any) => writeMarker(sid(ev), "idle", ev?.cwd));
}
`, ManagedSentinel)
}

// isManagedFileContent reports whether content carries our ManagedSentinel marker.
func isManagedFileContent(content string) bool {
	return strings.Contains(content, ManagedSentinel)
}
