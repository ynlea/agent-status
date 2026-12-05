// agent-status-managed (agent=pi)
// Thin local atomic marker writer for Pi Coding Agent.
// Zero network I/O, zero credentials — monitor daemon watches ~/.agent-status/markers/pi/ via fsnotify.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";

const AGENT = "pi";
const MARKERS_DIR = path.join(os.homedir(), ".agent-status", "markers", AGENT);

function sessionHash(id: string): string {
  return crypto.createHash("sha256").update(String(id || "unknown")).digest("hex").slice(0, 16);
}

function writeMarker(entry: Record<string, unknown>): void {
  try {
    fs.mkdirSync(MARKERS_DIR, { recursive: true });
    const sid = String(entry.session_id || `${AGENT}-pid-${process.pid}`);
    const target = path.join(MARKERS_DIR, `${sessionHash(sid)}.json`);
    const tmp = `${target}.tmp.${process.pid}.${Math.random().toString(16).slice(2, 8)}`;
    fs.writeFileSync(
      tmp,
      JSON.stringify({
        agent: AGENT,
        confidence: "exact",
        pid: process.pid,
        source: "pi-plugin",
        updated_at: new Date().toISOString(),
        ...entry,
      }) + "\n",
      { mode: 0o600 }
    );
    fs.renameSync(tmp, target);
  } catch {
    // Fail-open: never disturb the host agent.
  }
}

function getSessionMeta(ctx: any): { session_id: string; cwd: string; display_name: string } {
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
  if (!sid) sid = `${AGENT}-pid-${process.pid}`;
  return { session_id: sid, cwd, display_name: display };
}

export default function agentStatusExtension(pi: any): void {
  let lastMeta = {
    session_id: `${AGENT}-pid-${process.pid}`,
    cwd: process.cwd(),
    display_name: path.basename(process.cwd()),
  };
  let lastPrompt = "";

  const emit = (state: string, ctx?: any) => {
    lastMeta = getSessionMeta(ctx || lastMeta);
    writeMarker({ ...lastMeta, state, message: lastPrompt });
  };

  if (pi && typeof pi.on === "function") {
    pi.on("before_agent_start", (ev: any, ctx: any) => {
      if (ev && typeof ev.prompt === "string" && ev.prompt.trim()) {
        lastPrompt = ev.prompt.trim().slice(0, 60);
      }
      emit("working", ctx);
    });
    pi.on("agent_settled", (_ev: any, ctx: any) => emit("done", ctx));
    pi.on("agent_end", (_ev: any, ctx: any) => emit("done", ctx));
    pi.on("session_shutdown", (_ev: any, ctx: any) => emit("idle", ctx));
  }

  process.once("exit", () => {
    writeMarker({ ...lastMeta, state: "idle", message: lastPrompt });
  });
}
