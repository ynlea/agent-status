#!/usr/bin/env bash
# 轻芽 Qingya (v2) 安装与本机管理（Linux，单二进制 qingya）
# 交互：curl -fsSL .../install.sh | bash
# 非交互示例：
#   ./install.sh install --role serve --key KEY --yes
#   ./install.sh install --role monitor --server-url URL --key KEY --yes
#   ./install.sh install --role monitor --server-url URL --pair-token TOKEN --from-server --yes
#   ./install.sh status|start|stop|restart|doctor --role all
#   ./install.sh uninstall --purge -y
#   ./install.sh rebuild-usage --role all --yes --confirm-rebuild-usage
set -euo pipefail

REPO="${QINGYA_REPO:-${AGENT_STATUS_REPO:-ynlea/agent-status}}"
RELEASE_API="https://api.github.com/repos/${REPO}/releases"
RAW_BASE="https://raw.githubusercontent.com/${REPO}"
INSTALL_ROOT="${QINGYA_HOME:-${AGENT_STATUS_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/agent-status}}"
BIN_DIR="$INSTALL_ROOT/bin"
QINGYA_BIN="$BIN_DIR/qingya"
CONFIG_DIR="$INSTALL_ROOT/config"
DATA_DIR="$INSTALL_ROOT/data"
LOG_DIR="$INSTALL_ROOT/logs"
STATE_DIR="$INSTALL_ROOT/state"
SYSTEMD_USER_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
LOCAL_BIN="${QINGYA_LOCAL_BIN:-${AGENT_STATUS_LOCAL_BIN:-$HOME/.local/bin}}"

CMD="install"
ROLE=""
YES=0
VERSION="latest"
SERVER_URL=""
KEY=""
PAIR_TOKEN=""
FROM_SERVER=0
ADDR="0.0.0.0:29125"
NO_INIT_AGENTS=0
NO_ENABLE=0
LOCAL_BIN_SRC=""
FORCE_CONFIG=0
PURGE=0
CONFIRM_REBUILD_USAGE=0
FORCE_UPDATE=0
CONFIG_ACTION=""
CONFIG_KV=()

usage() {
  cat <<'EOF'
轻芽 Qingya (v2) 安装与管理工具（Linux，单二进制 qingya）

用法：
  install.sh [命令] [选项]

命令：
  install（默认）     安装或升级（统一单二进制 qingya）
  update              更新二进制（停服→下载→启动，保留配置）
  status              查看状态
  doctor              执行本机信号目录与代理接入健康诊断（qingya doctor）
  start|stop|restart  启停服务
  enable|disable      开机自启（systemd --user）
  config get|set      查看或更新配置
  init-agents         探测本机编码代理并配置状态钩子（qingya setup --all）
  uninstall           卸载服务；加 --purge 清理全部相关文件
  rebuild-usage       重建用量（清服务端事件 + 清监测游标并重扫）

选项：
  --role serve|server|monitor|all
  --yes, -y           非交互，跳过确认
  --version TAG|latest
  --server-url URL    监测端上报地址（也可用 --server）
  --key KEY           预共享密钥
  --pair-token TOKEN  一次性配对令牌（自动换取密钥，无需在命令行传密钥）
  --from-server       从中心服务端 /api/v2/releases/download 代理接口拉取二进制
  --addr ADDR         服务端监听地址（默认 0.0.0.0:29125）
  --no-init-agents    跳过 Agent 初始化
  --no-enable         不启用开机自启（仍会尝试启动）
  --local-bin DIR     使用本地 qingya 二进制，跳过下载
  --force-config      安装时覆盖已有配置
  --purge             彻底清理：安装目录、命令入口、用量游标、代理 hooks
  --confirm-rebuild-usage
                      与 --yes 联用，确认执行 rebuild-usage（防误触）
  --force             更新时即使版本相同也强制重装
  -h, --help
EOF
}

# --- UI (ANSI colors when TTY) ---
if [[ -t 1 ]] && [[ -z "${NO_COLOR:-}" ]]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_CYAN=$'\033[36m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'
  C_MAGENTA=$'\033[35m'
  C_BLUE=$'\033[34m'
  C_WHITE=$'\033[97m'
  C_BG=$'\033[48;5;236m'
  C_A1=$'\033[38;5;51m'
  C_A2=$'\033[38;5;45m'
  C_A3=$'\033[38;5;39m'
  C_A4=$'\033[38;5;33m'
  C_A5=$'\033[38;5;99m'
else
  C_RESET= C_BOLD= C_DIM= C_CYAN= C_GREEN= C_YELLOW= C_RED= C_MAGENTA= C_BLUE= C_WHITE= C_BG=
  C_A1= C_A2= C_A3= C_A4= C_A5=
fi

UI_STEP_CUR=0
UI_STEP_TOTAL=0
UI_WIDTH=54

log()  { printf '%s\n' "$*"; }
info() { printf '  %s›%s  %s\n' "${C_A2}" "${C_RESET}" "$*"; }
ok()   { printf '  %s✓%s  %s\n' "${C_GREEN}${C_BOLD}" "${C_RESET}" "$*"; }
warn() { printf '  %s!%s  %s\n' "${C_YELLOW}${C_BOLD}" "${C_RESET}" "$*"; }
err()  { printf '  %s✗%s  %s\n' "${C_RED}${C_BOLD}" "${C_RESET}" "$*" >&2; }
die()  { err "$*"; exit 1; }

hr() {
  local ch="${1:-─}" i
  printf '  %s' "${C_DIM}"
  for ((i = 0; i < UI_WIDTH; i++)); do printf '%s' "$ch"; done
  printf '%s\n' "${C_RESET}"
}

step() {
  UI_STEP_CUR=$((UI_STEP_CUR + 1))
  local label="$*"
  local n="$UI_STEP_CUR" t="$UI_STEP_TOTAL"
  printf '\n'
  hr
  if [[ "$t" -gt 0 ]]; then
    printf '  %s●%s %s步骤 %s/%s%s  %s%s%s\n' \
      "${C_A5}${C_BOLD}" "${C_RESET}" \
      "${C_DIM}" "$n" "$t" "${C_RESET}" \
      "${C_BOLD}${C_WHITE}" "$label" "${C_RESET}"
  else
    printf '  %s●%s  %s%s%s\n' \
      "${C_A5}${C_BOLD}" "${C_RESET}" \
      "${C_BOLD}${C_WHITE}" "$label" "${C_RESET}"
  fi
  hr
}

print_banner() {
  local title="${1:-Qingya v2}"
  local W=52
  printf '\n'
  box_top "$C_A4" "$W"
  box_blank "$C_A4" "$W"
  box_row "$C_A4" "   ██████╗  ██╗   ██╗" "$W"
  box_row "$C_A4" "  ██╔═══██╗ ╚██╗ ██╔╝" "$W"
  box_row "$C_A4" "  ██║   ██║  ╚████╔╝   轻芽 Qingya (v2)" "$W"
  box_row "$C_A4" "  ██║▄▄ ██║   ╚██╔╝    会话监测 · 用量额度 · 单二进制" "$W"
  box_row "$C_A4" "  ╚██████╔╝    ██║" "$W"
  box_row "$C_A4" "   ╚══▀▀═╝     ╚═╝" "$W"
  box_blank "$C_A4" "$W"
  box_row "$C_A4" "  ▸ ${title}" "$W"
  box_bot "$C_A4" "$W"
  printf '\n'
}

print_done() {
  local msg="${1:-完成}" dir="${2:-}"
  local W=52
  printf '\n'
  box_top "$C_GREEN" "$W"
  box_row "$C_GREEN" "  ✦  ${msg}" "$W"
  if [[ -n "$dir" ]]; then
    box_row "$C_GREEN" "  目录  $(pretty_path "$dir")" "$W"
  fi
  box_row "$C_GREEN" "  提示  agent-status status | update | doctor" "$W"
  box_bot "$C_GREEN" "$W"
  printf '\n'
}

kv() {
  printf '  %s%-10s%s %s\n' "${C_DIM}" "$1" "${C_RESET}" "$2"
}

pretty_path() {
  local p="$1"
  if [[ -n "${HOME:-}" && "$p" == "$HOME"* ]]; then
    printf '~%s' "${p#"$HOME"}"
  else
    printf '%s' "$p"
  fi
}

path_line() {
  printf '  %s%-10s%s %s%s%s\n' "${C_DIM}" "$1" "${C_RESET}" "${C_A2}" "$(pretty_path "$2")" "${C_RESET}"
}

human_size() {
  local b="$1"
  if command -v numfmt >/dev/null 2>&1; then
    numfmt --to=iec --suffix=B "$b" 2>/dev/null && return
  fi
  awk -v b="$b" 'BEGIN{
    s="B KMGTPE";
    while (b>=1024 && length(s)>1) { b/=1024; s=substr(s,2) }
    printf (b<10?"%.1f":"%.0f") "%sB\n", b, substr(s,1,1)
  }'
}

draw_bar() {
  local cur="${1:-0}" total="${2:-0}" label="${3:-}"
  local pct=0 w=36 filled empty i
  if [[ "$total" -gt 0 ]]; then
    pct=$(( cur * 100 / total ))
    (( pct > 100 )) && pct=100
  fi
  filled=$(( pct * w / 100 ))
  empty=$(( w - filled ))
  printf '\r  %s' "${C_A2}"
  printf '['
  for ((i=0; i<filled; i++)); do printf '█'; done
  for ((i=0; i<empty; i++)); do printf '░'; done
  printf ']%s %s%3d%%%s' "${C_RESET}" "${C_BOLD}" "$pct" "${C_RESET}"
  if [[ "$total" -gt 0 ]]; then
    printf '  %s%s%s / %s%s%s' "${C_DIM}" "$(human_size "$cur")" "${C_RESET}" "${C_DIM}" "$(human_size "$total")" "${C_RESET}"
  fi
  if [[ -n "$label" ]]; then
    printf '  %s%s%s' "${C_DIM}" "$label" "${C_RESET}"
  fi
  printf '   '
}

vis_width() {
  local s="$1"
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys,re,unicodedata
s=sys.argv[1]
s=re.sub(r"\x1b\[[0-9;]*m","",s)
w=0
for ch in s:
    w += 2 if unicodedata.east_asian_width(ch) in ("F","W") else 1
print(w)' "$s" 2>/dev/null && return
  fi
  printf '%s' "${#s}"
}

pad_vis() {
  local s="$1" target="$2" w pad
  w="$(vis_width "$s")"
  pad=$((target - w))
  (( pad < 0 )) && pad=0
  printf '%s%*s' "$s" "$pad" ''
}

box_row() {
  local color="${1:-$C_A4}" content="${2:-}" width="${3:-52}"
  printf '  %s│%s %s%s│%s\n' "$color" "${C_RESET}" "$(pad_vis "$content" "$width")" "$color" "${C_RESET}"
}

box_top() {
  local color="${1:-$C_A4}" width="${2:-52}" i
  printf '  %s╭' "$color"
  for ((i=0; i<width+2; i++)); do printf '─'; done
  printf '╮%s\n' "${C_RESET}"
}

box_bot() {
  local color="${1:-$C_A4}" width="${2:-52}" i
  printf '  %s╰' "$color"
  for ((i=0; i<width+2; i++)); do printf '─'; done
  printf '╯%s\n' "${C_RESET}"
}

box_blank() {
  box_row "${1:-$C_A4}" "" "${2:-52}"
}

box_title_row() {
  local color="${1:-$C_A5}" title="$2" width="${3:-52}"
  local plain="─ ${title} "
  local w pad i
  w="$(vis_width "$plain")"
  pad=$((width + 2 - w))
  (( pad < 0 )) && pad=0
  printf '  %s╭%s' "$color" "$plain"
  for ((i=0; i<pad; i++)); do printf '─'; done
  printf '╮%s\n' "${C_RESET}"
}

have_tty() { [[ -t 1 ]] && { [[ -t 0 ]] || [[ -r /dev/tty ]]; }; }

read_tty() {
  local __var="$1"
  local __line=""
  if [[ -t 0 ]]; then
    IFS= read -r __line || true
  elif [[ -r /dev/tty ]]; then
    IFS= read -r __line < /dev/tty || true
  else
    __line=""
  fi
  printf -v "$__var" '%s' "$__line"
}

prompt() {
  local msg="$1" def="${2:-}" ans
  if [[ -n "$def" ]]; then
    printf '  %s?%s  %s %s[%s]%s: ' "${C_A2}${C_BOLD}" "${C_RESET}" "$msg" "${C_DIM}" "$def" "${C_RESET}" >&2
    read_tty ans
    printf '%s' "${ans:-$def}"
  else
    printf '  %s?%s  %s: ' "${C_A2}${C_BOLD}" "${C_RESET}" "$msg" >&2
    read_tty ans
    printf '%s' "$ans"
  fi
}

confirm() {
  local msg="$1"
  [[ "$YES" -eq 1 ]] && return 0
  have_tty || die "非交互模式请加 --yes"
  local ans
  printf '  %s?%s  %s %s[y/N]%s: ' "${C_YELLOW}${C_BOLD}" "${C_RESET}" "$msg" "${C_DIM}" "${C_RESET}" >&2
  read_tty ans
  [[ "$ans" == "y" || "$ans" == "Y" || "$ans" == "yes" ]]
}

normalize_role() {
  case "${1:-}" in
    "") echo "" ;;
    serve|server) echo "server" ;;
    monitor) echo "monitor" ;;
    all) echo "all" ;;
    *) die "--role 只能是 serve|server|monitor|all（收到: $1）" ;;
  esac
}

normalize_listen_addr() {
  local a="${1:-0.0.0.0:29125}"
  a="${a#"${a%%[![:space:]]*}"}"
  a="${a%"${a##*[![:space:]]}"}"
  if [[ -z "$a" ]]; then
    echo "0.0.0.0:29125"
  elif [[ "$a" == :* ]]; then
    echo "0.0.0.0${a}"
  else
    echo "$a"
  fi
}

detect_arch() {
  local m
  m="$(uname -m)"
  case "$m" in
    x86_64|amd64) echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) die "不支持的 CPU 架构: $m" ;;
  esac
}

ensure_dirs() {
  mkdir -p "$BIN_DIR" "$CONFIG_DIR" "$DATA_DIR" "$LOG_DIR" "$STATE_DIR" "$SYSTEMD_USER_DIR" "$LOCAL_BIN"
}

random_key() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 24
  else
    head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

download() {
  local url="$1" dest="$2"
  local total=0 cur=0 pid err=0

  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    die "需要 curl 或 wget"
  fi

  path_line "目标" "$dest"
  printf '  %s%-10s%s %s\n' "${C_DIM}" "来源" "${C_RESET}" "$url"

  if command -v curl >/dev/null 2>&1; then
    if [[ -t 1 ]] && [[ -z "${NO_COLOR:-}" ]]; then
      total="$(curl -fsSIL "$url" 2>/dev/null | awk 'tolower($1)=="content-length:"{print $2}' | tr -d '\r' | tail -n1)"
      total="${total:-0}"
      if [[ "$total" =~ ^[0-9]+$ ]] && [[ "$total" -gt 0 ]]; then
        curl -fL --silent --show-error "$url" -o "$dest" &
        pid=$!
        while kill -0 "$pid" 2>/dev/null; do
          if [[ -f "$dest" ]]; then
            cur="$(wc -c <"$dest" 2>/dev/null | tr -d ' ' || echo 0)"
          else
            cur=0
          fi
          draw_bar "$cur" "$total"
          sleep 0.12
        done
        wait "$pid" || err=$?
        if [[ -f "$dest" ]]; then
          cur="$(wc -c <"$dest" 2>/dev/null | tr -d ' ' || echo 0)"
        fi
        draw_bar "$cur" "$total"
        printf '\n'
        [[ "$err" -eq 0 ]] || return "$err"
        ok "下载完成  $(human_size "$cur")"
        return 0
      fi
      printf '  %s' "${C_A2}"
      curl -fL --progress-bar "$url" -o "$dest"
      local rc=$?
      printf '%s' "${C_RESET}"
      [[ $rc -eq 0 ]] || return $rc
      if [[ -f "$dest" ]]; then
        ok "下载完成  $(human_size "$(wc -c <"$dest" | tr -d ' ')")"
      else
        ok "下载完成"
      fi
      return 0
    fi
    curl -fsSL "$url" -o "$dest"
    return $?
  fi

  wget -qO "$dest" "$url"
}

normalize_version() {
  local v
  v="$(printf '%s' "$1" | tr -d '\r\n')"
  v="${v#qingya }"
  v="$(printf '%s' "$v" | tr -d '[:space:]')"
  v="${v#v}"
  v="${v#V}"
  printf '%s' "$v"
}

local_binary_version() {
  [[ -x "$QINGYA_BIN" ]] || { printf ''; return 0; }
  local out
  out="$("$QINGYA_BIN" --version 2>/dev/null | head -n1 | tr -d '\r')" || out=""
  if [[ -z "$out" || "$out" == *"error:"* || "$out" == *"Usage:"* ]]; then
    printf ''
    return 0
  fi
  out="${out#qingya }"
  printf '%s' "$out"
}

should_skip_update() {
  local target="$1" local_ver local_n target_n
  if [[ "$FORCE_UPDATE" -eq 1 ]]; then
    return 1
  fi
  local_ver="$(local_binary_version)"
  if [[ -z "$local_ver" || "$local_ver" == "dev" ]]; then
    return 1
  fi
  local_n="$(normalize_version "$local_ver")"
  target_n="$(normalize_version "$target")"
  if [[ -n "$local_n" && -n "$target_n" && "$local_n" == "$target_n" ]]; then
    return 0
  fi
  return 1
}

github_release_tag() {
  if [[ "$VERSION" != "latest" ]]; then
    echo "$VERSION"
    return
  fi
  local json tag auth_hdr
  auth_hdr=()
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    auth_hdr=(-H "Authorization: Bearer $GITHUB_TOKEN")
  elif [[ -n "${GH_TOKEN:-}" ]]; then
    auth_hdr=(-H "Authorization: Bearer $GH_TOKEN")
  fi
  json="$(curl -fsSL "${auth_hdr[@]}" "${RELEASE_API}/latest" 2>/dev/null || true)"
  tag="$(printf '%s' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  if [[ -z "$tag" ]]; then
    if printf '%s' "$json" | grep -q 'rate limit'; then
      die "GitHub API 限流。请用 --version v2.0.0 指定版本，或设置 GITHUB_TOKEN 环境变量。"
    fi
    die "无法获取 $REPO 的最新 Release（请确认仓库已公开且已发版）"
  fi
  echo "$tag"
}

asset_url() {
  local tag="$1" name="$2"
  echo "https://github.com/${REPO}/releases/download/${tag}/${name}"
}

install_binary_from_release() {
  local arch tag name tmp dest
  arch="$(detect_arch)"
  tag="$(github_release_tag)"
  name="qingya-linux-${arch}"
  dest="$QINGYA_BIN"
  tmp="$(mktemp)"
  printf '  %s%-10s%s %s  %s(%s)%s\n' "${C_DIM}" "资源" "${C_RESET}" "$name" "${C_A5}" "$tag" "${C_RESET}"
  if ! download "$(asset_url "$tag" "$name")" "$tmp"; then
    rm -f "$tmp"
    die "下载失败: $name"
  fi
  if [[ -f "$dest" ]]; then
    cp -f "$dest" "${dest}.bak"
    info "已备份 $(pretty_path "$dest").bak"
  fi
  install -m 755 "$tmp" "${dest}.tmp.$$"
  mv -f "${dest}.tmp.$$" "$dest"
  rm -f "$tmp"
  path_line "安装到" "$dest"
  ok "单二进制 qingya 就绪"
}

install_binary_local() {
  local arch src dest
  arch="$(detect_arch)"
  dest="$QINGYA_BIN"
  src="$LOCAL_BIN_SRC/qingya"
  [[ -f "$src" ]] || src="$LOCAL_BIN_SRC/qingya-linux-${arch}"
  [[ -f "$src" ]] || die "本地二进制不存在: $LOCAL_BIN_SRC/qingya 或 qingya-linux-${arch}"
  if [[ -f "$dest" ]]; then
    cp -f "$dest" "${dest}.bak"
  fi
  install -m 755 "$src" "${dest}.tmp.$$"
  mv -f "${dest}.tmp.$$" "$dest"
  path_line "安装到" "$dest"
  ok "单二进制 qingya 就绪（本地文件）"
}

install_binary_from_server() {
  local arch name dest tmp hdr_file url expected got auth_args=()
  [[ -n "$SERVER_URL" ]] || die "--from-server 需要指定 --server-url"
  arch="$(detect_arch)"
  name="qingya-linux-${arch}"
  dest="$QINGYA_BIN"
  url="${SERVER_URL%/}/api/v2/releases/download?version=${VERSION}&os=linux&arch=${arch}&proxy=1"
  tmp="$(mktemp)"
  hdr_file="$(mktemp)"
  if [[ -n "$KEY" ]]; then
    auth_args=(-H "Authorization: Bearer ${KEY}")
  fi
  printf '  %s%-10s%s %s  %s(server:%s)%s\n' "${C_DIM}" "资源" "${C_RESET}" "$name" "${C_A5}" "$VERSION" "${C_RESET}"
  if ! curl -fsSL -D "$hdr_file" "${auth_args[@]}" -o "$tmp" "$url"; then
    rm -f "$tmp" "$hdr_file"
    die "从服务端下载失败: $url"
  fi
  expected="$(grep -iE '^x-(checksum|content)-sha256:' "$hdr_file" | head -n1 | cut -d: -f2- | tr -d '[:space:]\r' | tr '[:upper:]' '[:lower:]' || true)"
  rm -f "$hdr_file"
  if [[ -n "$expected" ]] && command -v sha256sum >/dev/null 2>&1; then
    got="$(sha256sum "$tmp" | awk '{print tolower($1)}')"
    if [[ "$got" != "$expected" ]]; then
      rm -f "$tmp"
      die "下载文件 SHA256 校验失败: 期望 $expected 实际 $got"
    fi
    ok "SHA256 校验通过"
  fi
  if [[ -f "$dest" ]]; then
    cp -f "$dest" "${dest}.bak"
    info "已备份 $(pretty_path "$dest").bak"
  fi
  install -m 755 "$tmp" "${dest}.tmp.$$"
  mv -f "${dest}.tmp.$$" "$dest"
  rm -f "$tmp"
  path_line "安装到" "$dest"
  ok "单二进制 qingya 就绪（服务端转发）"
}

install_binary() {
  if [[ -n "$LOCAL_BIN_SRC" ]]; then
    install_binary_local
  elif [[ "$FROM_SERVER" -eq 1 ]]; then
    install_binary_from_server
  else
    install_binary_from_release
  fi
}

exchange_pairing_token() {
  [[ -n "$PAIR_TOKEN" ]] || return 0
  [[ -n "$SERVER_URL" ]] || die "使用 --pair-token 时必须同时指定 --server-url（或 --server）"
  [[ -n "$ROLE" ]] || ROLE="monitor"
  YES=1
  FORCE_CONFIG=1

  local host arch payload resp key_val
  host="$(hostname 2>/dev/null || echo linux-host)"
  arch="$(detect_arch)"
  if command -v python3 >/dev/null 2>&1; then
    payload="$(python3 -c 'import json,sys; print(json.dumps({"token":sys.argv[1],"machine_name":sys.argv[2],"platform":"linux","arch":sys.argv[3]}))' "$PAIR_TOKEN" "$host" "$arch")"
  else
    payload="{\"token\":\"${PAIR_TOKEN}\",\"machine_name\":\"${host}\",\"platform\":\"linux\",\"arch\":\"${arch}\"}"
  fi
  resp="$(curl -fsSL -X POST "${SERVER_URL%/}/api/v2/pairing/exchange" \
    -H "Content-Type: application/json" \
    -d "$payload" 2>/dev/null || true)"
  [[ -n "$resp" ]] || die "一次性配对失败：无法连接服务端或配对码无效/已过期"
  if command -v python3 >/dev/null 2>&1; then
    key_val="$(printf '%s' "$resp" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("key",""))' 2>/dev/null || true)"
  else
    key_val="$(printf '%s' "$resp" | sed -n 's/.*"key"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  fi
  [[ -n "$key_val" ]] || die "一次性配对失败：服务端未返回有效密钥（请重新生成配对码）"
  KEY="$key_val"
  ok "已通过一次性配对码完成设备授权"
}

read_server_env_val() {
  local envf="$CONFIG_DIR/server.env" suffix="$1" val=""
  [[ -f "$envf" ]] || return 0
  val="$(grep -E "^QINGYA_${suffix}=" "$envf" 2>/dev/null | head -n1 | cut -d= -f2- || true)"
  if [[ -z "$val" ]]; then
    val="$(grep -E "^AGENT_STATUS_${suffix}=" "$envf" 2>/dev/null | head -n1 | cut -d= -f2- || true)"
  fi
  printf '%s' "$val"
}

migrate_server_env_if_needed() {
  local path="$CONFIG_DIR/server.env"
  [[ -f "$path" ]] || return 0
  if grep -q '^QINGYA_KEY=' "$path" 2>/dev/null; then
    # 确保 QINGYA_ADDR 非 :PORT 简写
    local cur_addr norm_addr
    cur_addr="$(read_server_env_val ADDR)"
    norm_addr="$(normalize_listen_addr "$cur_addr")"
    if [[ -n "$cur_addr" && "$cur_addr" != "$norm_addr" ]]; then
      sed -i "s|^QINGYA_ADDR=.*|QINGYA_ADDR=${norm_addr}|" "$path"
    fi
    # 清理旧版价表同步关闭项，迁移至 QINGYA_AUTO_PRICING_* 默认开启语义
    if grep -qE '^QINGYA_PRICING_(LITELLM_)?SYNC=' "$path" 2>/dev/null; then
      sed -i '/^QINGYA_PRICING_\(LITELLM_\)\?SYNC=/d' "$path"
      ok "已清理旧版 QINGYA_PRICING_* 开关，恢复默认自动同步价表"
    fi
    return 0
  fi
  if ! grep -q '^AGENT_STATUS_' "$path" 2>/dev/null; then
    return 0
  fi

  cp -f "$path" "${path}.v1.bak-$(date +%Y%m%d%H%M%S)"
  local old_addr old_key old_db old_secret old_pub old_repo old_cache
  old_addr="$(normalize_listen_addr "$(read_server_env_val ADDR)")"
  old_key="$(read_server_env_val KEY)"
  old_db="$(read_server_env_val DB)"
  old_secret="$(read_server_env_val SECRET_KEY)"
  old_pub="$(read_server_env_val PUBLIC_URL)"
  old_repo="$(read_server_env_val RELEASE_REPO)"
  old_cache="$(read_server_env_val RELEASE_CACHE_DIR)"
  # v2 采用全新干净数据库表结构，避免直接覆写旧 v1 agent-status.db
  if [[ -z "$old_db" || "$old_db" == */agent-status.db || "$old_db" == "agent-status.db" ]]; then
    old_db="${DATA_DIR}/qingya.db"
  fi

  {
    printf 'QINGYA_ADDR=%s\n' "$old_addr"
    printf 'QINGYA_KEY=%s\n' "$old_key"
    printf 'QINGYA_DB=%s\n' "$old_db"
    [[ -n "$old_secret" ]] && printf 'QINGYA_SECRET_KEY=%s\n' "$old_secret"
    [[ -n "$old_pub" ]] && printf 'QINGYA_PUBLIC_URL=%s\n' "$old_pub"
    [[ -n "$old_repo" ]] && printf 'QINGYA_RELEASE_REPO=%s\n' "$old_repo"
    [[ -n "$old_cache" ]] && printf 'QINGYA_RELEASE_CACHE_DIR=%s\n' "$old_cache"
  } >"$path"
  chmod 600 "$path"
  ok "已将旧版 server.env 迁移至 v2 QINGYA_* 环境变量（原文件已备份）"
}

write_server_env() {
  local path="$CONFIG_DIR/server.env" key="$1" addr
  addr="$(normalize_listen_addr "$2")"
  if [[ -f "$path" && "$FORCE_CONFIG" -eq 0 ]]; then
    migrate_server_env_if_needed
    path_line "保留配置" "$path"
    return
  fi
  if [[ -f "$path" ]]; then
    cp -f "$path" "$path.bak-$(date +%Y%m%d%H%M%S)"
  fi
  cat >"$path" <<EOF
QINGYA_ADDR=${addr}
QINGYA_KEY=${key}
QINGYA_DB=${DATA_DIR}/qingya.db
EOF
  chmod 600 "$path"
  path_line "写入" "$path"
  ok "配置已就绪"
}

write_monitor_json() {
  local path="$CONFIG_DIR/monitor.json"
  local server_url="$1" key="$2"
  local machine_id machine_name platform
  machine_id="$(hostname 2>/dev/null || echo linux-host)"
  machine_name="$machine_id"
  platform="linux"
  if [[ -f "$path" && "$FORCE_CONFIG" -eq 0 ]]; then
    path_line "保留配置" "$path"
    return
  fi
  if [[ -f "$path" ]]; then
    cp -f "$path" "$path.bak-$(date +%Y%m%d%H%M%S)"
  fi
  cat >"$path" <<EOF
{
  "server_url": "${server_url}",
  "key": "${key}",
  "machine_id": "${machine_id}",
  "machine_name": "${machine_name}",
  "platform": "${platform}",
  "report_interval_sec": 60,
  "codex_file_watch": true,
  "codex_sessions_dir": "",
  "mcp_enabled": true,
  "skills_enabled": true
}
EOF
  chmod 600 "$path"
  path_line "写入" "$path"
  ok "配置已就绪"
}

unit_for_role() {
  case "$1" in
    serve|server) echo qingya-server.service ;;
    monitor) echo qingya-monitor.service ;;
    *) die "无效角色: $1" ;;
  esac
}

legacy_unit_for_role() {
  case "$1" in
    serve|server) echo agent-status-server.service ;;
    monitor) echo agent-status-monitor.service ;;
    *) die "无效角色: $1" ;;
  esac
}

cleanup_legacy_role() {
  local role="$1" legacy_unit legacy_bin
  legacy_unit="$(legacy_unit_for_role "$role")"
  legacy_bin="$BIN_DIR/agent-status-$role"
  local cleaned=0

  if [[ -f "$SYSTEMD_USER_DIR/$legacy_unit" ]] || systemctl --user is-active --quiet "$legacy_unit" 2>/dev/null; then
    systemctl --user disable --now "$legacy_unit" 2>/dev/null || true
    rm -f "$SYSTEMD_USER_DIR/$legacy_unit"
    cleaned=1
  fi
  if pkill -f "$legacy_bin" 2>/dev/null; then
    cleaned=1
  fi
  if [[ -f "$legacy_bin" || -f "${legacy_bin}.bak" ]]; then
    rm -f "$legacy_bin" "${legacy_bin}.bak"
    cleaned=1
  fi
  if [[ "$cleaned" -eq 1 ]]; then
    ok "已清理旧版 Go 服务与二进制 (${legacy_unit})"
  fi
}

write_systemd_server() {
  local unit="$SYSTEMD_USER_DIR/qingya-server.service"
  cat >"$unit" <<EOF
[Unit]
Description=轻芽 Qingya 服务端
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${CONFIG_DIR}/server.env
ExecStart=${QINGYA_BIN} serve
WorkingDirectory=${INSTALL_ROOT}
Restart=on-failure
RestartSec=5
StandardOutput=append:${LOG_DIR}/server.log
StandardError=append:${LOG_DIR}/server.log

[Install]
WantedBy=default.target
EOF
  path_line "单元" "$unit"
  ok "systemd 单元已写入"
}

write_systemd_monitor() {
  local unit="$SYSTEMD_USER_DIR/qingya-monitor.service"
  cat >"$unit" <<EOF
[Unit]
Description=轻芽 Qingya 监测端
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=QINGYA_SUPERVISED=1
Environment=AGENT_STATUS_SUPERVISED=1
ExecStart=${QINGYA_BIN} monitor --config ${CONFIG_DIR}/monitor.json
WorkingDirectory=${INSTALL_ROOT}
Restart=always
RestartSec=3
StandardOutput=append:${LOG_DIR}/monitor.log
StandardError=append:${LOG_DIR}/monitor.log

[Install]
WantedBy=default.target
EOF
  path_line "单元" "$unit"
  ok "systemd 单元已写入"
}

systemd_reload() {
  systemctl --user daemon-reload 2>/dev/null || true
}

roles_expand() {
  local r
  r="$(normalize_role "${1:-}")"
  if [[ -z "$r" || "$r" == "all" ]]; then
    local out=()
    if [[ -f "$SYSTEMD_USER_DIR/qingya-server.service" || -f "$CONFIG_DIR/server.env" || -f "$SYSTEMD_USER_DIR/agent-status-server.service" ]]; then
      out+=(server)
    fi
    if [[ -f "$SYSTEMD_USER_DIR/qingya-monitor.service" || -f "$CONFIG_DIR/monitor.json" || -f "$SYSTEMD_USER_DIR/agent-status-monitor.service" ]]; then
      out+=(monitor)
    fi
    if [[ ${#out[@]} -eq 0 ]]; then
      die "尚未安装，请指定 --role serve|monitor|all"
    fi
    printf '%s\n' "${out[@]}"
  else
    echo "$r"
  fi
}

svc() {
  local action="$1" role="$2" unit
  unit="$(unit_for_role "$role")"
  case "$action" in
    start|stop|restart|enable|disable)
      systemctl --user "$action" "$unit"
      ;;
    status)
      systemctl --user --no-pager --full status "$unit" || true
      ;;
    is-active)
      systemctl --user is-active "$unit" 2>/dev/null || echo inactive
      ;;
  esac
}

persist_self() {
  local dest="$INSTALL_ROOT/install.sh" self="${BASH_SOURCE[0]:-}"
  if [[ -n "$self" && -f "$self" && -r "$self" ]]; then
    cp -f "$self" "$dest"
  elif [[ "$FROM_SERVER" -eq 1 && -n "$SERVER_URL" ]]; then
    download "${SERVER_URL%/}/api/v2/install.sh" "$dest" || return 0
  elif [[ -n "${INSTALLER_SOURCE_URL:-}" ]]; then
    download "$INSTALLER_SOURCE_URL" "$dest" || return 0
  else
    download "${RAW_BASE}/main/scripts/install.sh" "$dest" || return 0
  fi
  chmod 755 "$dest" 2>/dev/null || true
  path_line "管理脚本" "$dest"
}

link_shim() {
  local self="$INSTALL_ROOT/install.sh" dest="$LOCAL_BIN/agent-status" qy_link="$LOCAL_BIN/qingya"
  mkdir -p "$LOCAL_BIN" 2>/dev/null || true
  if [[ -f "$self" ]]; then
    ln -sfn "$self" "$dest" 2>/dev/null || cp -f "$self" "$dest" 2>/dev/null || true
    if [[ -e "$dest" ]]; then
      chmod +x "$dest" 2>/dev/null || true
      path_line "管理入口" "$dest"
    fi
  fi
  if [[ -x "$QINGYA_BIN" ]]; then
    ln -sfn "$QINGYA_BIN" "$qy_link" 2>/dev/null || cp -f "$QINGYA_BIN" "$qy_link" 2>/dev/null || true
    if [[ -e "$qy_link" ]]; then
      path_line "CLI 入口" "$qy_link"
    fi
  fi
}

detect_claude() {
  command -v claude >/dev/null 2>&1 && return 0
  [[ -d "$HOME/.claude" ]] && return 0
  return 1
}

detect_codex() {
  command -v codex >/dev/null 2>&1 && return 0
  [[ -d "$HOME/.codex" ]] && return 0
  return 1
}

init_agents() {
  local cfg="$CONFIG_DIR/monitor.json"
  [[ -x "$QINGYA_BIN" ]] || die "单二进制 qingya 不存在，请先 install --role monitor"
  [[ -f "$cfg" ]] || die "监测端配置不存在: $cfg"

  local claude_ok=0 codex_ok=0 W=52
  detect_claude && claude_ok=1
  detect_codex && codex_ok=1

  printf '\n'
  box_title_row "$C_A5" "Agent 探测" "$W"
  if [[ "$claude_ok" -eq 1 ]]; then
    box_row "$C_A5" "  ●  Claude Code    已发现  $(pretty_path "$HOME/.claude")" "$W"
  else
    box_row "$C_A5" "  ○  Claude Code    未发现" "$W"
  fi
  if [[ "$codex_ok" -eq 1 ]]; then
    box_row "$C_A5" "  ●  Codex          已发现  $(pretty_path "$HOME/.codex")" "$W"
  else
    box_row "$C_A5" "  ○  Codex          未发现" "$W"
  fi
  box_bot "$C_A5" "$W"

  info "初始化已探测代理的状态监控 hooks/插件..."
  local out rc=0
  out="$("$QINGYA_BIN" setup --all --config "$cfg" 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    ok "多代理状态接入已完成（可用 qingya setup --detect 或 qingya doctor 查看详情）"
  else
    warn "多代理状态接入初始化失败"
    if [[ -n "$out" ]]; then
      printf '  %s── 详情 ──────────────────────────────────────────────%s\n' "${C_DIM}" "${C_RESET}"
      printf '%s\n' "$out" | sed 's/^/  │ /'
    fi
  fi
  if [[ "$codex_ok" -eq 1 ]]; then
    info "Codex 走文件监听，无需额外 hooks"
  fi
}

cmd_doctor() {
  [[ -x "$QINGYA_BIN" ]] || die "单二进制 qingya 不存在，请先执行 install"
  local cfg="$CONFIG_DIR/monitor.json"
  if [[ -f "$cfg" ]]; then
    "$QINGYA_BIN" doctor --config "$cfg"
  else
    "$QINGYA_BIN" doctor
  fi
}

cmd_status() {
  local r unit active ver
  local W=52
  printf '\n'
  box_top "$C_A3" "$W"
  box_row "$C_A3" "  系统状态" "$W"
  box_bot "$C_A3" "$W"

  ver="$(local_binary_version)"
  while IFS= read -r r; do
    printf '\n'
    printf '  %s◆ %s%s%s\n' "${C_A5}${C_BOLD}" "${C_RESET}${C_BOLD}" "$r" "${C_RESET}"
    hr "·"

    if [[ -x "$QINGYA_BIN" ]]; then
      kv "二进制" "$QINGYA_BIN"
      [[ -n "$ver" ]] && kv "版本" "$ver"
    else
      kv "二进制" "缺失"
    fi

    case "$r" in
      server)
        if [[ -f "$CONFIG_DIR/server.env" ]]; then
          local line k v
          while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "$line" || "$line" == \#* ]] && continue
            k="${line%%=*}"; v="${line#*=}"
            case "$k" in
              QINGYA_KEY|AGENT_STATUS_KEY) kv "KEY" "****" ;;
              QINGYA_SECRET_KEY|AGENT_STATUS_SECRET_KEY) kv "SECRET" "****" ;;
              QINGYA_ADDR|AGENT_STATUS_ADDR) kv "ADDR" "$v" ;;
              QINGYA_DB|AGENT_STATUS_DB) kv "DB" "$v" ;;
              *) kv "$k" "$v" ;;
            esac
          done < "$CONFIG_DIR/server.env"
        fi
        ;;
      monitor)
        if [[ -f "$CONFIG_DIR/monitor.json" ]] && command -v python3 >/dev/null 2>&1; then
          local url machine platform
          url="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("server_url",""))' "$CONFIG_DIR/monitor.json" 2>/dev/null || true)"
          machine="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("machine_name") or d.get("machine_id",""))' "$CONFIG_DIR/monitor.json" 2>/dev/null || true)"
          platform="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("platform",""))' "$CONFIG_DIR/monitor.json" 2>/dev/null || true)"
          [[ -n "$url" ]] && kv "URL" "$url"
          [[ -n "$machine" ]] && kv "机器" "$machine"
          [[ -n "$platform" ]] && kv "平台" "$platform"
          kv "KEY" "****"
        fi
        ;;
    esac

    unit="$(unit_for_role "$r")"
    active="$(systemctl --user is-active "$unit" 2>/dev/null || echo inactive)"
    if [[ "$active" == "active" ]]; then
      printf '  %s%-10s%s %s● active%s  %s\n' "${C_DIM}" "服务" "${C_RESET}" "${C_GREEN}${C_BOLD}" "${C_RESET}" "$unit"
    else
      printf '  %s%-10s%s %s○ %s%s  %s\n' "${C_DIM}" "服务" "${C_RESET}" "${C_YELLOW}" "$active" "${C_RESET}" "$unit"
    fi
  done < <(roles_expand "$ROLE")
  printf '\n'
}

cmd_control() {
  local action="$1" r
  while IFS= read -r r; do
    log "执行 $action → $r"
    svc "$action" "$r"
  done < <(roles_expand "$ROLE")
}

cmd_config_get() {
  local r
  ROLE="${ROLE:-all}"
  while IFS= read -r r; do
    case "$r" in
      server)
        [[ -f "$CONFIG_DIR/server.env" ]] || { log "服务端配置不存在"; continue; }
        sed -E 's/^((QINGYA|AGENT_STATUS)_(SECRET_)?KEY=).*/\1****/' "$CONFIG_DIR/server.env"
        ;;
      monitor)
        [[ -f "$CONFIG_DIR/monitor.json" ]] || { log "监测端配置不存在"; continue; }
        if command -v python3 >/dev/null 2>&1; then
          python3 - "$CONFIG_DIR/monitor.json" <<'PY'
import json,sys
p=sys.argv[1]
with open(p) as f: d=json.load(f)
if "key" in d: d["key"]="****"
print(json.dumps(d, ensure_ascii=False, indent=2))
PY
        else
          cat "$CONFIG_DIR/monitor.json"
        fi
        ;;
    esac
  done < <(roles_expand "$ROLE")
}

cmd_config_set() {
  local r key val
  [[ ${#CONFIG_KV[@]} -ge 1 ]] || die "config set 需要 KEY=VALUE"
  r="$(normalize_role "${ROLE:-}")"
  [[ -n "$r" && "$r" != "all" ]] || die "config set 需要 --role serve|monitor"
  for pair in "${CONFIG_KV[@]}"; do
    key="${pair%%=*}"
    val="${pair#*=}"
    [[ "$key" != "$pair" ]] || die "参数格式错误: $pair（应为 KEY=VALUE）"
    case "$r" in
      server)
        local envf="$CONFIG_DIR/server.env"
        [[ -f "$envf" ]] || die "缺少文件 $envf"
        migrate_server_env_if_needed
        cp -f "$envf" "$envf.bak-$(date +%Y%m%d%H%M%S)"
        case "$key" in
          key|QINGYA_KEY|AGENT_STATUS_KEY) key=QINGYA_KEY ;;
          secret-key|secret_key|QINGYA_SECRET_KEY|AGENT_STATUS_SECRET_KEY) key=QINGYA_SECRET_KEY ;;
          addr|QINGYA_ADDR|AGENT_STATUS_ADDR) key=QINGYA_ADDR; val="$(normalize_listen_addr "$val")" ;;
          db|QINGYA_DB|AGENT_STATUS_DB) key=QINGYA_DB ;;
          public-url|public_url|QINGYA_PUBLIC_URL|AGENT_STATUS_PUBLIC_URL) key=QINGYA_PUBLIC_URL ;;
        esac
        if grep -q "^${key}=" "$envf"; then
          sed -i "s|^${key}=.*|${key}=${val}|" "$envf"
        else
          echo "${key}=${val}" >>"$envf"
        fi
        log "已更新 $envf 的 $key"
        ;;
      monitor)
        local mf="$CONFIG_DIR/monitor.json"
        [[ -f "$mf" ]] || die "缺少文件 $mf"
        cp -f "$mf" "$mf.bak-$(date +%Y%m%d%H%M%S)"
        case "$key" in
          server-url|server_url) key=server_url ;;
          machine-id|machine_id) key=machine_id ;;
          machine-name|machine_name) key=machine_name ;;
        esac
        python3 - "$mf" "$key" "$val" <<'PY'
import json, sys
path, k, v = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, encoding="utf-8") as f:
    d = json.load(f)
if v.lower() in ("true", "false"):
    d[k] = v.lower() == "true"
elif v.isdigit():
    d[k] = int(v)
else:
    d[k] = v
with open(path, "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("updated", path, k)
PY
        ;;
    esac
  done
}

resolve_server_db() {
  local db
  db="$(read_server_env_val DB)"
  [[ -n "$db" ]] || db="$DATA_DIR/qingya.db"
  printf '%s' "$db"
}

resolve_usage_cursor() {
  local cfg="$CONFIG_DIR/monitor.json"
  local default="${HOME}/.agent-status/usage-cursors.json"
  if [[ -f "$cfg" ]] && command -v python3 >/dev/null 2>&1; then
    python3 -c 'import json,sys
cfg,default=sys.argv[1],sys.argv[2]
try:
  d=json.load(open(cfg))
  p=(d.get("usage_state_file") or "").strip()
  print(p if p else default)
except Exception:
  print(default)
' "$cfg" "$default"
  else
    printf '%s' "$default"
  fi
}

delete_usage_events_db() {
  local db="$1"
  if [[ ! -f "$db" ]]; then
    info "服务端数据库不存在，跳过: $(pretty_path "$db")"
    return 0
  fi
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$db" "DELETE FROM usage_events;"
    sqlite3 "$db" "DELETE FROM usage_hourly_rollups;" 2>/dev/null || true
    ok "已清空 usage_events 与预聚合表（sqlite3）"
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sqlite3,sys
db=sys.argv[1]
c=sqlite3.connect(db)
try:
  for tbl in ("usage_events", "usage_hourly_rollups"):
    try:
      c.execute(f"DELETE FROM {tbl}")
    except sqlite3.OperationalError:
      pass
  c.commit()
finally:
  c.close()
' "$db"
    ok "已清空 usage_events 与预聚合表（python3）"
    return 0
  fi
  die "清理服务端用量需要 sqlite3 或 python3"
}

cmd_rebuild_usage() {
  print_banner "重建用量"
  local W=52
  local want_server=0 want_monitor=0 norm_role
  norm_role="$(normalize_role "${ROLE:-}")"
  if [[ -z "$norm_role" || "$norm_role" == "all" ]]; then
    [[ -f "$SYSTEMD_USER_DIR/qingya-server.service" || -f "$CONFIG_DIR/server.env" ]] && want_server=1
    [[ -f "$SYSTEMD_USER_DIR/qingya-monitor.service" || -f "$CONFIG_DIR/monitor.json" ]] && want_monitor=1
  else
    case "$norm_role" in
      server) want_server=1 ;;
      monitor) want_monitor=1 ;;
      *) die "rebuild-usage 的 --role 只能是 serve|server|monitor|all" ;;
    esac
  fi
  if [[ "$want_server" -eq 0 && "$want_monitor" -eq 0 ]]; then
    die "本机未检测到 server/monitor，无法重建用量"
  fi

  local db cursor
  db="$(resolve_server_db)"
  cursor="$(resolve_usage_cursor)"

  box_top "$C_YELLOW" "$W"
  box_row "$C_YELLOW" "  将执行（不可恢复）：" "$W"
  if [[ "$want_server" -eq 1 ]]; then
    box_row "$C_YELLOW" "  · 服务端清空 usage_events 与预聚合表" "$W"
    box_row "$C_YELLOW" "    DB  $(pretty_path "$db")" "$W"
  fi
  if [[ "$want_monitor" -eq 1 ]]; then
    box_row "$C_YELLOW" "  · 删除监测端用量游标并重启 monitor" "$W"
    box_row "$C_YELLOW" "    游标  $(pretty_path "$cursor")" "$W"
  fi
  box_bot "$C_YELLOW" "$W"

  if [[ "$YES" -eq 1 ]]; then
    if [[ "$CONFIRM_REBUILD_USAGE" -ne 1 ]]; then
      die "非交互重建用量请同时指定 --yes 与 --confirm-rebuild-usage"
    fi
  else
    have_tty || die "非交互重建用量请加 --yes --confirm-rebuild-usage"
    if ! confirm "确认删除用量数据并触发全盘重扫"; then
      info "已取消"
      return 0
    fi
    local ans
    printf '  %s?%s  二次确认请输入 %sYES%s: ' "${C_YELLOW}${C_BOLD}" "${C_RESET}" "${C_BOLD}" "${C_RESET}" >&2
    read_tty ans
    if [[ "$ans" != "YES" ]]; then
      info "已取消（未输入 YES）"
      return 0
    fi
  fi

  UI_STEP_CUR=0
  UI_STEP_TOTAL=0
  [[ "$want_monitor" -eq 1 ]] && UI_STEP_TOTAL=$((UI_STEP_TOTAL + 2))
  [[ "$want_server" -eq 1 ]] && UI_STEP_TOTAL=$((UI_STEP_TOTAL + 1))
  [[ "$want_monitor" -eq 1 ]] && UI_STEP_TOTAL=$((UI_STEP_TOTAL + 1))

  if [[ "$want_monitor" -eq 1 ]]; then
    step "停止监测端（便于清游标）"
    systemctl --user stop qingya-monitor.service 2>/dev/null || true
    systemctl --user stop agent-status-monitor.service 2>/dev/null || true
    pkill -f "$QINGYA_BIN monitor" 2>/dev/null || true
    pkill -f "$BIN_DIR/agent-status-monitor" 2>/dev/null || true
    ok "监测端已停止"
  fi

  if [[ "$want_server" -eq 1 ]]; then
    step "清空服务端 usage_events"
    delete_usage_events_db "$db"
  fi

  if [[ "$want_monitor" -eq 1 ]]; then
    step "删除用量游标"
    if [[ -f "$cursor" ]]; then
      rm -f "$cursor"
      path_line "已删除" "$cursor"
      ok "游标已删除"
    else
      info "游标不存在，跳过: $(pretty_path "$cursor")"
    fi
    if [[ -f "${HOME}/.agent-status/usage-cursors.json" && "$cursor" != "${HOME}/.agent-status/usage-cursors.json" ]]; then
      rm -f "${HOME}/.agent-status/usage-cursors.json" || true
    fi

    step "重启监测端以全盘重扫"
    if [[ -f "$SYSTEMD_USER_DIR/qingya-monitor.service" ]]; then
      systemctl --user start qingya-monitor.service || systemctl --user restart qingya-monitor.service
      ok "监测端已启动"
    elif [[ -x "$QINGYA_BIN" ]]; then
      warn "未找到 systemd 单元，请手动 start monitor"
    else
      warn "单二进制 qingya 不存在，跳过启动"
    fi
  fi

  print_done "用量重建完成"
  info "新用量将按当前解析算法重新上报；请稍后在用量页查看"
}

cmd_uninstall() {
  print_banner "卸载"
  local W=52 norm_role
  norm_role="$(normalize_role "${ROLE:-all}")"

  local roles=()
  if [[ "$norm_role" == "all" || -z "$norm_role" ]]; then
    [[ -f "$SYSTEMD_USER_DIR/qingya-server.service" || -f "$CONFIG_DIR/server.env" || -f "$SYSTEMD_USER_DIR/agent-status-server.service" ]] && roles+=(server)
    [[ -f "$SYSTEMD_USER_DIR/qingya-monitor.service" || -f "$CONFIG_DIR/monitor.json" || -f "$SYSTEMD_USER_DIR/agent-status-monitor.service" ]] && roles+=(monitor)
    if [[ ${#roles[@]} -eq 0 ]]; then
      roles=(server monitor)
    fi
  else
    roles=("$norm_role")
  fi

  if [[ "$PURGE" -eq 1 ]]; then
    box_top "$C_YELLOW" "$W"
    box_row "$C_YELLOW" "  将彻底删除以下内容：" "$W"
    box_row "$C_YELLOW" "  · 服务单元 / 进程（含旧版 agent-status-* 单元）" "$W"
    box_row "$C_YELLOW" "  · 安装目录  $(pretty_path "$INSTALL_ROOT")" "$W"
    box_row "$C_YELLOW" "  · 命令入口  $(pretty_path "$LOCAL_BIN/qingya") & agent-status" "$W"
    box_row "$C_YELLOW" "  · 用量游标  ~/.agent-status" "$W"
    box_row "$C_YELLOW" "  · 编码代理中的 qingya / agent-status hooks" "$W"
    box_bot "$C_YELLOW" "$W"
    if ! confirm "确认彻底卸载并清理全部数据"; then
      info "已取消卸载"
      return 0
    fi
  else
    info "标准卸载：停止服务并移除单元，保留安装目录"
    info "彻底清理请加：--purge -y"
  fi

  UI_STEP_CUR=0
  UI_STEP_TOTAL=2
  [[ "$PURGE" -eq 1 ]] && UI_STEP_TOTAL=5

  step "停止并禁用服务"
  local r unit legacy_unit
  for r in "${roles[@]}"; do
    unit="$(unit_for_role "$r" 2>/dev/null || true)"
    legacy_unit="$(legacy_unit_for_role "$r" 2>/dev/null || true)"
    [[ -n "$unit" ]] && systemctl --user disable --now "$unit" 2>/dev/null || true
    [[ -n "$legacy_unit" ]] && systemctl --user disable --now "$legacy_unit" 2>/dev/null || true
    if [[ "$r" == "server" ]]; then
      pkill -f "$QINGYA_BIN serve" 2>/dev/null || true
      pkill -f "$BIN_DIR/agent-status-server" 2>/dev/null || true
    else
      pkill -f "$QINGYA_BIN monitor" 2>/dev/null || true
      pkill -f "$BIN_DIR/agent-status-monitor" 2>/dev/null || true
    fi
    ok "已停止 $r"
  done

  step "移除服务单元"
  for r in "${roles[@]}"; do
    unit="$(unit_for_role "$r" 2>/dev/null || true)"
    legacy_unit="$(legacy_unit_for_role "$r" 2>/dev/null || true)"
    [[ -n "$unit" ]] && rm -f "$SYSTEMD_USER_DIR/$unit"
    [[ -n "$legacy_unit" ]] && rm -f "$SYSTEMD_USER_DIR/$legacy_unit"
    path_line "已删单元" "$SYSTEMD_USER_DIR/${unit:-$r}"
  done
  systemd_reload
  ok "systemd 用户单元已清理"

  if [[ "$PURGE" -eq 1 ]]; then
    step "清理编码代理 hooks"
    if [[ -x "$QINGYA_BIN" ]]; then
      "$QINGYA_BIN" setup --uninstall --all --config "$CONFIG_DIR/monitor.json" >/dev/null 2>&1 || true
    fi
    remove_claude_hooks || true

    step "删除安装目录与命令入口"
    if [[ -e "$INSTALL_ROOT" ]]; then
      rm -rf "$INSTALL_ROOT"
      path_line "已删除" "$INSTALL_ROOT"
    else
      info "安装目录不存在，跳过"
    fi
    for link in "$LOCAL_BIN/agent-status" "$LOCAL_BIN/qingya"; do
      if [[ -L "$link" || -f "$link" ]]; then
        rm -f "$link"
        path_line "已删除" "$link"
      fi
    done
    ok "安装文件已清理"

    step "清理用量游标与本地状态"
    local as_home="${HOME}/.agent-status"
    if [[ -d "$as_home" ]]; then
      rm -rf "$as_home"
      path_line "已删除" "$as_home"
      ok "用量游标目录已清理"
    else
      info "无 ~/.agent-status，跳过"
    fi
  else
    info "已保留安装目录：$(pretty_path "$INSTALL_ROOT")"
    info "配置 / 日志 / 数据库仍在，可再次 install 复用"
  fi

  print_done "卸载完成"
}

remove_claude_hooks() {
  local settings="${HOME}/.claude/settings.json"
  if [[ ! -f "$settings" ]]; then
    info "未找到 Claude settings，跳过 hooks 清理"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    warn "无 python3，无法自动清理 hooks，请手动编辑 $(pretty_path "$settings")"
    return 0
  fi
  local result
  result="$(python3 - "$settings" <<'PY'
import json, sys, os, shutil
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    doc = json.load(f)
hooks = doc.get("hooks")
if not isinstance(hooks, dict):
    print("SKIP|no-hooks")
    raise SystemExit(0)

def is_ours(cmd: str) -> bool:
    c = (cmd or "").replace("\\", "/")
    is_v2 = ("qingya" in c) and (" hook --agent " in c or " statusline" in c)
    is_v1 = ("agent-status-monitor" in c) and (" hook --agent " in c or "claude-hook" in c)
    return is_v2 or is_v1

changed = 0
new_hooks = {}
for event, groups in hooks.items():
    if not isinstance(groups, list):
        new_hooks[event] = groups
        continue
    kept_groups = []
    for g in groups:
        if not isinstance(g, dict):
            kept_groups.append(g)
            continue
        hs = g.get("hooks")
        if not isinstance(hs, list):
            kept_groups.append(g)
            continue
        kept_h = []
        for h in hs:
            if isinstance(h, dict) and is_ours(str(h.get("command", ""))):
                changed += 1
                continue
            kept_h.append(h)
        if kept_h:
            ng = dict(g)
            ng["hooks"] = kept_h
            kept_groups.append(ng)
    if kept_groups:
        new_hooks[event] = kept_groups

if changed == 0:
    print("SKIP|none")
    raise SystemExit(0)

bak = path + ".qingya.uninstall.bak"
shutil.copy2(path, bak)
doc["hooks"] = new_hooks
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(doc, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.replace(tmp, path)
print(f"OK|{changed}|{bak}")
PY
)" || true
  case "$result" in
    OK\|*)
      local n bak
      n="$(printf '%s' "$result" | cut -d'|' -f2)"
      bak="$(printf '%s' "$result" | cut -d'|' -f3)"
      path_line "设置文件" "$settings"
      path_line "备份" "$bak"
      ok "已移除 ${n} 条 qingya / agent-status hooks"
      ;;
    SKIP\|*)
      info "Claude settings 中无 qingya / agent-status hooks"
      ;;
    *)
      warn "清理 hooks 时出现问题，请检查 $(pretty_path "$settings")"
      ;;
  esac
}

cmd_update() {
  print_banner "更新单二进制 qingya"
  local r target local_ver
  ROLE="${ROLE:-all}"
  local roles=()
  while IFS= read -r r; do roles+=("$r"); done < <(roles_expand "$ROLE")

  if [[ "$FROM_SERVER" -eq 1 ]]; then
    if [[ -z "$SERVER_URL" && -f "$CONFIG_DIR/monitor.json" ]] && command -v python3 >/dev/null 2>&1; then
      SERVER_URL="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("server_url",""))' "$CONFIG_DIR/monitor.json" 2>/dev/null || true)"
    fi
    if [[ -z "$KEY" && -f "$CONFIG_DIR/monitor.json" ]] && command -v python3 >/dev/null 2>&1; then
      KEY="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("key",""))' "$CONFIG_DIR/monitor.json" 2>/dev/null || true)"
    fi
    target="$VERSION"
  else
    target="$(github_release_tag)"
  fi

  info "目标版本  $target"
  UI_STEP_CUR=0
  UI_STEP_TOTAL=3

  step "检查本地版本"
  local_ver="$(local_binary_version)"
  if [[ -n "$local_ver" ]]; then
    kv "本地" "$local_ver"
  else
    kv "本地" "未知（未安装或旧版 Go 二进制）"
  fi
  kv "目标" "$target"

  if [[ "$FROM_SERVER" -eq 0 ]] && should_skip_update "$target"; then
    ok "qingya 已是最新（$local_ver），无需更新"
    print_done "已是最新，无需更新"
    cmd_status
    return 0
  fi

  step "停服并下载单二进制 qingya"
  for r in "${roles[@]}"; do
    systemctl --user stop "$(unit_for_role "$r")" 2>/dev/null || true
    cleanup_legacy_role "$r"
  done

  local prev_version="$VERSION"
  VERSION="$target"
  install_binary
  VERSION="$prev_version"

  step "刷新单元并重启服务"
  for r in "${roles[@]}"; do
    if [[ "$r" == "server" ]]; then
      migrate_server_env_if_needed
      write_systemd_server
    else
      write_systemd_monitor
    fi
  done
  systemd_reload
  link_shim
  for r in "${roles[@]}"; do
    systemctl --user enable --now "$(unit_for_role "$r")" 2>/dev/null || systemctl --user restart "$(unit_for_role "$r")" || true
  done

  local_ver="$(local_binary_version)"
  ok "已更新 qingya → ${local_ver:-$target}"
  print_done "更新完成" "$INSTALL_ROOT"
  cmd_status
}

interactive_pick_command() {
  local W=52 c
  print_banner "管理面板"
  printf '  %s请选择操作%s\n' "${C_BOLD}" "${C_RESET}"
  box_top "$C_DIM" "$W"
  box_row "$C_DIM" "  1  安装 / 升级  install" "$W"
  box_row "$C_DIM" "  2  更新二进制   update" "$W"
  box_row "$C_DIM" "  3  查看状态     status" "$W"
  box_row "$C_DIM" "  4  健康诊断     doctor" "$W"
  box_row "$C_DIM" "  5  启动服务     start" "$W"
  box_row "$C_DIM" "  6  停止服务     stop" "$W"
  box_row "$C_DIM" "  7  重启服务     restart" "$W"
  box_row "$C_DIM" "  8  卸载         uninstall" "$W"
  box_row "$C_DIM" "  9  彻底清理     uninstall --purge" "$W"
  box_row "$C_DIM" "  10 重建用量     rebuild-usage" "$W"
  box_bot "$C_DIM" "$W"
  c="$(prompt "请输入序号" "1")"
  case "$c" in
    1) CMD="install" ;;
    2) CMD="update" ;;
    3) CMD="status" ;;
    4) CMD="doctor" ;;
    5) CMD="start" ;;
    6) CMD="stop" ;;
    7) CMD="restart" ;;
    8) CMD="uninstall"; PURGE=0 ;;
    9) CMD="uninstall"; PURGE=1 ;;
    10) CMD="rebuild-usage" ;;
    *) die "无效选项: $c" ;;
  esac
  case "$CMD" in
    update|status|start|stop|restart|enable|disable|rebuild-usage|uninstall)
      [[ -z "$ROLE" ]] && ROLE="all"
      ;;
  esac
}

interactive_fill() {
  exchange_pairing_token
  local want_server=0 want_monitor=0
  local keep_server=0 keep_monitor=0
  local existing_url="" existing_key="" default_url="http://127.0.0.1:29125"

  ROLE="$(normalize_role "$ROLE")"
  if [[ -z "$ROLE" ]]; then
    have_tty || die "非交互安装请指定 --role 与 --yes"
    local W=52
    printf '  %s选择要安装的角色%s\n' "${C_BOLD}" "${C_RESET}"
    box_top "$C_DIM" "$W"
    box_row "$C_DIM" "  1  服务端 serve      接收上报 / WebSocket / API v2" "$W"
    box_row "$C_DIM" "  2  监测端 monitor    扫描会话 / 用量 / 额度并上报" "$W"
    box_row "$C_DIM" "  3  两者都装 all      本机完整部署（共用单二进制）" "$W"
    box_bot "$C_DIM" "$W"
    local def_role=""
    if [[ -f "$CONFIG_DIR/server.env" && ! -f "$CONFIG_DIR/monitor.json" ]]; then
      def_role="1"
    elif [[ -f "$CONFIG_DIR/monitor.json" && ! -f "$CONFIG_DIR/server.env" ]]; then
      def_role="2"
    elif [[ -f "$CONFIG_DIR/server.env" && -f "$CONFIG_DIR/monitor.json" ]]; then
      def_role="3"
    fi
    local c
    if [[ -n "$def_role" ]]; then
      c="$(prompt "请输入序号" "$def_role")"
    else
      c="$(prompt "请输入序号" "")"
      [[ -n "$c" ]] || die "请选择角色 1/2/3"
    fi
    case "$c" in
      1) ROLE=server ;;
      2) ROLE=monitor ;;
      3) ROLE=all ;;
      *) die "无效选项: $c" ;;
    esac
  fi
  case "$ROLE" in
    server) want_server=1 ;;
    monitor) want_monitor=1 ;;
    all) want_server=1; want_monitor=1 ;;
    *) die "--role 只能是 serve|server|monitor|all" ;;
  esac

  if [[ -f "$CONFIG_DIR/server.env" ]]; then
    existing_key="$(read_server_env_val KEY)"
    [[ "$FORCE_CONFIG" -eq 0 ]] && keep_server=1
  fi
  if [[ -f "$CONFIG_DIR/monitor.json" ]]; then
    if command -v python3 >/dev/null 2>&1; then
      existing_url="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("server_url",""))' "$CONFIG_DIR/monitor.json" 2>/dev/null || true)"
      if [[ -z "$existing_key" ]]; then
        existing_key="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("key",""))' "$CONFIG_DIR/monitor.json" 2>/dev/null || true)"
      fi
    fi
    [[ "$FORCE_CONFIG" -eq 0 ]] && keep_monitor=1
  fi
  [[ -n "$existing_url" ]] && default_url="$existing_url"

  if [[ "$want_server" -eq 1 ]]; then
    if [[ "$keep_server" -eq 1 ]]; then
      ok "复用已有服务端配置"
      [[ -n "$KEY" ]] || KEY="$existing_key"
    else
      if [[ -z "$KEY" ]]; then
        if have_tty && [[ "$YES" -eq 0 ]]; then
          if [[ -n "$existing_key" ]]; then
            KEY="$(prompt "服务端密钥（留空沿用已有）" "$existing_key")"
          else
            KEY="$(prompt "服务端密钥（留空则自动生成）" "")"
          fi
        elif [[ -n "$existing_key" ]]; then
          KEY="$existing_key"
        fi
        [[ -n "$KEY" ]] || KEY="$(random_key)"
      fi
      if have_tty && [[ "$YES" -eq 0 ]]; then
        ADDR="$(prompt "监听地址" "$ADDR")"
      fi
      ADDR="$(normalize_listen_addr "$ADDR")"
    fi
  fi

  if [[ "$want_monitor" -eq 1 ]]; then
    if [[ "$keep_monitor" -eq 1 ]]; then
      ok "复用已有监测端配置（${default_url}）"
      [[ -n "$SERVER_URL" ]] || SERVER_URL="$default_url"
      if [[ -z "$KEY" ]]; then
        KEY="$existing_key"
      fi
    else
      if [[ -z "$SERVER_URL" ]]; then
        if have_tty && [[ "$YES" -eq 0 ]]; then
          SERVER_URL="$(prompt "服务端地址" "$default_url")"
        else
          SERVER_URL="$default_url"
        fi
      fi
      if [[ -z "$KEY" ]]; then
        if have_tty && [[ "$YES" -eq 0 ]]; then
          if [[ -n "$existing_key" ]]; then
            KEY="$(prompt "共享密钥（留空沿用已有）" "$existing_key")"
          else
            KEY="$(prompt "共享密钥" "")"
          fi
        else
          KEY="$existing_key"
        fi
      fi
      [[ -n "$KEY" ]] || die "安装监测端需要 --key"
    fi
  fi
}

cmd_install() {
  print_banner "安装向导"
  ensure_dirs
  interactive_fill

  local want_server=0 want_monitor=0
  case "$ROLE" in
    server) want_server=1 ;;
    monitor) want_monitor=1 ;;
    all) want_server=1; want_monitor=1 ;;
  esac

  UI_STEP_CUR=0
  UI_STEP_TOTAL=2
  [[ "$want_server" -eq 1 ]] && UI_STEP_TOTAL=$((UI_STEP_TOTAL + 1))
  [[ "$want_monitor" -eq 1 ]] && UI_STEP_TOTAL=$((UI_STEP_TOTAL + 1))
  [[ "$want_monitor" -eq 1 && "$NO_INIT_AGENTS" -eq 0 ]] && UI_STEP_TOTAL=$((UI_STEP_TOTAL + 1))

  step "安装单二进制 qingya"
  # 替换前先停用旧版 Go 服务与当前待更新角色的服务
  if [[ "$want_server" -eq 1 ]]; then
    systemctl --user stop qingya-server.service 2>/dev/null || true
    cleanup_legacy_role server
  fi
  if [[ "$want_monitor" -eq 1 ]]; then
    systemctl --user stop qingya-monitor.service 2>/dev/null || true
    cleanup_legacy_role monitor
  fi
  install_binary

  if [[ "$want_server" -eq 1 ]]; then
    step "配置服务端 (qingya serve)"
    write_server_env "$KEY" "$ADDR"
    write_systemd_server
    ok "服务端就绪"
  fi
  if [[ "$want_monitor" -eq 1 ]]; then
    step "配置监测端 (qingya monitor)"
    write_monitor_json "$SERVER_URL" "$KEY"
    write_systemd_monitor
    ok "监测端就绪"
  fi

  step "启用并启动"
  systemd_reload
  persist_self
  link_shim

  if [[ "$NO_ENABLE" -eq 0 ]]; then
    [[ "$want_server" -eq 1 ]] && systemctl --user enable --now qingya-server.service
    [[ "$want_monitor" -eq 1 ]] && systemctl --user enable --now qingya-monitor.service
  else
    [[ "$want_server" -eq 1 ]] && { systemctl --user restart qingya-server.service 2>/dev/null || systemctl --user start qingya-server.service || true; }
    [[ "$want_monitor" -eq 1 ]] && { systemctl --user restart qingya-monitor.service 2>/dev/null || systemctl --user start qingya-monitor.service || true; }
  fi
  ok "服务已启动"

  if [[ "$want_monitor" -eq 1 && "$NO_INIT_AGENTS" -eq 0 ]]; then
    step "初始化 Agent"
    init_agents || true
  fi

  print_done "安装完成" "$INSTALL_ROOT"
  cmd_status
}

parse_args() {
  if [[ $# -eq 0 ]]; then
    CMD="install"
    return
  fi
  case "$1" in
    install|update|status|doctor|start|stop|restart|enable|disable|config|init-agents|uninstall|rebuild-usage)
      CMD="$1"; shift
      ;;
    -h|--help)
      usage; exit 0
      ;;
    --*)
      CMD="install"
      ;;
    *)
      CMD="install"
      ;;
  esac

  if [[ "$CMD" == "config" ]]; then
    CONFIG_ACTION="${1:-get}"
    shift || true
    if [[ "$CONFIG_ACTION" != "get" && "$CONFIG_ACTION" != "set" ]]; then
      die "config 子命令只能是 get|set"
    fi
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --role) ROLE="$(normalize_role "${2:-}")"; shift 2 ;;
      --yes|-y) YES=1; shift ;;
      --version) VERSION="${2:-}"; shift 2 ;;
      --server-url|--server) SERVER_URL="${2:-}"; shift 2 ;;
      --key) KEY="${2:-}"; shift 2 ;;
      --pair-token) PAIR_TOKEN="${2:-}"; shift 2 ;;
      --from-server) FROM_SERVER=1; shift ;;
      --addr) ADDR="${2:-}"; shift 2 ;;
      --no-init-agents) NO_INIT_AGENTS=1; shift ;;
      --no-enable) NO_ENABLE=1; shift ;;
      --local-bin) LOCAL_BIN_SRC="${2:-}"; shift 2 ;;
      --force-config) FORCE_CONFIG=1; shift ;;
      --purge) PURGE=1; shift ;;
      --confirm-rebuild-usage) CONFIRM_REBUILD_USAGE=1; shift ;;
      --force) FORCE_UPDATE=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *=*)
        if [[ "$CMD" == "config" && "$CONFIG_ACTION" == "set" ]]; then
          CONFIG_KV+=("$1"); shift
        else
          die "未知参数: $1"
        fi
        ;;
      *)
        die "未知参数: $1"
        ;;
    esac
  done
}

main() {
  local argc=$#
  parse_args "$@"
  if [[ "$argc" -eq 0 ]] && have_tty && [[ "$YES" -eq 0 ]]; then
    interactive_pick_command
  fi
  case "$CMD" in
    install) cmd_install ;;
    update)  cmd_update ;;
    status) cmd_status ;;
    doctor) cmd_doctor ;;
    start|stop|restart|enable|disable) cmd_control "$CMD" ;;
    config)
      if [[ "$CONFIG_ACTION" == "set" ]]; then cmd_config_set; else cmd_config_get; fi
      ;;
    init-agents) init_agents ;;
    uninstall) cmd_uninstall ;;
    rebuild-usage) cmd_rebuild_usage ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"
