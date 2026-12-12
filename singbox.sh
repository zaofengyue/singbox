#!/bin/bash
# ==============================================================================
# singbox.sh - 一体化 Sing-box 跨平台服务端管理脚本
# 功能支持: 安装部署 / 守护进程 / 交互面板 / 订阅查看 / 证书申请 / 出口分流 / 探针监控
# ==============================================================================

# Alpine ash 兼容性处理：若当前不是 bash 则尝试唤起或自动安装 bash
if [ -z "${BASH_VERSION:-}" ]; then
  if command -v bash >/dev/null 2>&1; then
    exec bash "$0" "$@"
  elif [ "$(id -u)" = "0" ] && command -v apk >/dev/null 2>&1; then
    echo "检测到 Alpine 系统，自动安装 bash 与基础工具..."
    apk add --no-cache bash >/dev/null 2>&1 || true
    exec bash "$0" "$@"
  else
    echo "本脚本需要 bash 才能运行，当前系统未检测到 bash。"
    [ -x "$(command -v apk 2>/dev/null)" ] && echo "Alpine 用户请先执行: apk add --no-cache bash"
    [ -x "$(command -v apt-get 2>/dev/null)" ] && echo "Debian/Ubuntu 用户请先执行: apt-get install -y bash"
    exit 1
  fi
fi

export TERM="${TERM:-xterm}"
export LANG="${LANG:-C.UTF-8}"
export LC_ALL="${LC_ALL:-C.UTF-8}"

# ── 颜色与输出定义 ────────────────────────────────────────────────────────────
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
GRAY='\033[0;90m'
WHITE='\033[0;97m'
NC='\033[0m'
RESET='\033[0m'

log()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
die()  { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# ── 路径与常量定义 ────────────────────────────────────────────────────────────
BRANCH="${BRANCH:-main}"

HOME_DIR="${HOME:-/root}"
APP_DIR="$HOME_DIR/singbox"
STATE_DIR="$APP_DIR/state"
ENV_FILE="$APP_DIR/config.env"
LEGACY_WRAPPER="$APP_DIR/start.sh"
SUB_FILE="$APP_DIR/sub.txt"
LOG_FILE="$APP_DIR/run.log"
CF_LOG="$APP_DIR/cf.log"
KM_LOG="$APP_DIR/komari.log"
PID_FILE="$APP_DIR/singbox.pid"
SVCFILE="$HOME_DIR/.config/systemd/user/singbox.service"
LOCAL_BIN="$HOME_DIR/.local/bin"
export PATH="$LOCAL_BIN:/usr/local/bin:$PATH"

# 密钥与证书集中存放
UUID_FILE="$STATE_DIR/uuid.txt"
CONFIG_FILE="$STATE_DIR/sb-config.json"
REALITY_KEY_FILE="$STATE_DIR/reality-keys.txt"
OUTBOUND_FILE="$STATE_DIR/outbound.conf"
WARP_CONF="$STATE_DIR/warp.conf"
CERT_DIR="$STATE_DIR/certs"
DOMAIN_CERT_DIR="$STATE_DIR/domain-certs"
ACME_HOME="$STATE_DIR/acme.sh"

# 二进制存放目录（优先 /tmp/sb-bin-<uid> 避开 noexec，备用 $HOME_DIR/sb-bin）
BIN_DIR="/tmp/sb-bin-$(id -u 2>/dev/null || echo 0)"
SB_DIR="$BIN_DIR/singbox"
SB_BIN="$SB_DIR/sing-box"
SB_STABLE_VER="v1.14.4"   # 默认固定的 sing-box 稳定版本（只改这一处）
CF_BIN="$BIN_DIR/cloudflared"
KM_BIN="$BIN_DIR/komari-agent"
TURN2SOCKS_BIN="$BIN_DIR/turn2socks"
TURN2SOCKS_PID="$APP_DIR/turn2socks.pid"
TURN2SOCKS_LOG="$APP_DIR/turn2socks.log"

USED_PORTS_FILE="$STATE_DIR/used-ports.txt"

# 确保二进制目录安全创建、权限受限且属主正确（防止临时目录劫持与提权）
_ensure_bin_dir_safe() {
  local _dir="$1"
  mkdir -p "$_dir" 2>/dev/null || return 1
  local _owner
  _owner="$(stat -c '%U' "$_dir" 2>/dev/null || stat -f '%Su' "$_dir" 2>/dev/null || true)"
  local _cur_user
  _cur_user="$(id -un 2>/dev/null || true)"
  if [ -n "$_owner" ] && [ -n "$_cur_user" ] && [ "$_owner" != "$_cur_user" ]; then
    return 1
  fi
  chmod 700 "$_dir" 2>/dev/null || true
  return 0
}

# ── 配置文件读写工具 ──────────────────────────────────────────────────────────
get_val() {
  local key="$1" _val=""
  if [ -f "$ENV_FILE" ]; then
    _val="$(grep "^${key}=" "$ENV_FILE" 2>/dev/null | head -1 | cut -d'=' -f2-)"
  elif [ -f "$LEGACY_WRAPPER" ]; then
    _val="$(grep "^export ${key}=" "$LEGACY_WRAPPER" 2>/dev/null | head -1 | sed 's/.*="\(.*\)"/\1/')"
  fi
  [ -z "$_val" ] && return 0
  _val="${_val#\"}"
  _val="${_val%\"}"
  printf '%s' "$_val" | sed -e 's/\\\\/\x01/g' -e 's/\\"/"/g' -e 's/\\\$/$/g' -e 's/\\`/`/g' -e 's/\x01/\\/g'
}

# ── 转义工具函数(用于配置文件写入,防止被当做代码执行注入命令) ─────────────────
_escape_for_env() {
  # 转义会被 shell 执行或破坏双引号语法的字符：反斜杠、双引号、$、反引号
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\$/\\$/g' -e 's/`/\\`/g'
}

set_val() {
  local key="$1" val="$2"
  mkdir -p "$APP_DIR"
  if [ ! -f "$ENV_FILE" ]; then
    touch "$ENV_FILE"
    chmod 600 "$ENV_FILE" 2>/dev/null || true
  fi

  local _esc
  _esc="$(_escape_for_env "$val")"

  if grep -q "^${key}=" "$ENV_FILE" 2>/dev/null; then
    local _tmp
    _tmp="$(mktemp "${APP_DIR}/.env.XXXXXX" 2>/dev/null || mktemp /tmp/.env.XXXXXX)"
    grep -v "^${key}=" "$ENV_FILE" > "$_tmp"
    mv "$_tmp" "$ENV_FILE"
    chmod 600 "$ENV_FILE" 2>/dev/null || true
  fi
  printf '%s="%s"\n' "$key" "$_esc" >> "$ENV_FILE"

  if [ -f "$LEGACY_WRAPPER" ]; then
    local _tmp2
    _tmp2="$(mktemp "${APP_DIR}/.wrap.XXXXXX" 2>/dev/null || mktemp /tmp/.wrap.XXXXXX)"
    local _line2 _inserted2=0
    while IFS= read -r _line2 || [ -n "$_line2" ]; do
      case "$_line2" in
        "export ${key}="*) continue ;;
        "cd "*)
          if [ "$_inserted2" = "0" ]; then
            printf 'export %s="%s"\n' "$key" "$_esc" >> "$_tmp2"
            _inserted2=1
          fi
          ;;
      esac
      printf '%s\n' "$_line2" >> "$_tmp2"
    done < "$LEGACY_WRAPPER"
    if [ "$_inserted2" = "0" ]; then
      printf 'export %s="%s"\n' "$key" "$_esc" >> "$_tmp2"
    fi
    mv "$_tmp2" "$LEGACY_WRAPPER"
    chmod 700 "$LEGACY_WRAPPER" 2>/dev/null || true
  fi

  if [ -f "$SVCFILE" ]; then
    local _tmp3
    _tmp3="$(mktemp "${APP_DIR}/.svc.XXXXXX" 2>/dev/null || mktemp /tmp/.svc.XXXXXX)"
    local _line3 _inserted3=0
    while IFS= read -r _line3 || [ -n "$_line3" ]; do
      case "$_line3" in
        "Environment=${key}="*) continue ;;
        "[Install]"*)
          if [ "$_inserted3" = "0" ]; then
            printf 'Environment=%s=%s\n' "$key" "$_esc" >> "$_tmp3"
            _inserted3=1
          fi
          ;;
      esac
      printf '%s\n' "$_line3" >> "$_tmp3"
    done < "$SVCFILE"
    if [ "$_inserted3" = "0" ]; then
      printf 'Environment=%s=%s\n' "$key" "$_esc" >> "$_tmp3"
    fi
    mv "$_tmp3" "$SVCFILE"
    systemctl --user daemon-reload 2>/dev/null || true
  fi
}

load_env_file() {
  local _src=""
  if [ -f "$ENV_FILE" ]; then
    _src="$ENV_FILE"
  elif [ -f "$LEGACY_WRAPPER" ]; then
    log "从历史配置 start.sh 迁移配置项..."
    touch "$ENV_FILE"
    chmod 600 "$ENV_FILE" 2>/dev/null || true
    grep "^export " "$LEGACY_WRAPPER" | sed 's/^export //' >> "$ENV_FILE"
    _src="$ENV_FILE"
  fi
  [ -z "$_src" ] && return 0

  local _line _key _val
  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in
      ''|'#'*) continue ;;
      *=*) ;;
      *) continue ;;
    esac
    _key="${_line%%=*}"
    [[ "$_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    _val="${_line#*=}"
    _val="${_val#\"}"
    _val="${_val%\"}"
    _val="$(printf '%s' "$_val" | sed -e 's/\\\\/\x01/g' -e 's/\\"/"/g' -e 's/\\\$/$/g' -e 's/\\`/`/g' -e 's/\x01/\\/g')"
    printf -v "$_key" '%s' "$_val"
    export "$_key"
  done < "$_src"
}

# ── 基础依赖自动安装 ──────────────────────────────────────────────────────────
try_install_pkg() {
  local _pkg="$1"
  if command -v apk >/dev/null 2>&1; then
    [ "$(id -u)" = "0" ] && apk add --no-cache $_pkg >/dev/null 2>&1 || true
  elif command -v apt-get >/dev/null 2>&1; then
    [ "$(id -u)" = "0" ] && { apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq $_pkg >/dev/null 2>&1 || true; }
  fi
}

ensure_cron() {
  command -v crontab >/dev/null 2>&1 && return 0
  [ "$(id -u)" = "0" ] || return 1
  log "检测到未安装 cron 定时服务，正在自动安装并启动..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq cron >/dev/null 2>&1 || true
    (systemctl enable --now cron 2>/dev/null || service cron start 2>/dev/null || /etc/init.d/cron start 2>/dev/null) &
    sleep 1
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache cronie >/dev/null 2>&1 || true
    (crond 2>/dev/null || rc-service cronie start 2>/dev/null || true) &
    sleep 1
  fi
  command -v crontab >/dev/null 2>&1 && return 0
  return 1
}

_NAT64_APPLIED=0
_NAT64_TARGET_CONF=""
_NAT64_ORIG_CONTENT=""

# 上次被 SIGKILL / 断电打断时，会遗留 .sb-orig 和被改动的 resolv.conf；下次运行先还原
nat64_recover_leftover() {
  [ -f /etc/resolv.conf.sb-orig ] || return 0
  local _rc="/etc/resolv.conf"
  [ -L "$_rc" ] && _rc="$(readlink -f "$_rc" 2>/dev/null || echo "/etc/resolv.conf")"
  if [ -w "$_rc" ] && grep -q "2a01:4f8:c2c:123f::1" "$_rc" 2>/dev/null; then
    cat /etc/resolv.conf.sb-orig > "$_rc" 2>/dev/null || true
  fi
  rm -f /etc/resolv.conf.sb-orig 2>/dev/null || true
}

nat64_enable_temp() {
  local _probed="${1:-0}"
  [ "$(id -u)" = "0" ] || return 0
  nat64_recover_leftover
  local _has_v4=0
  if command -v ip >/dev/null 2>&1; then
    ip -4 route show default 2>/dev/null | grep -q default && _has_v4=1
  elif command -v route >/dev/null 2>&1; then
    route -n 2>/dev/null | grep -q '^0.0.0.0' && _has_v4=1
  fi
  [ "$_has_v4" = "1" ] && return 0

  if [ "$_probed" != "1" ] && command -v curl >/dev/null 2>&1; then
    curl -s --connect-timeout 2 -m 3 https://api.github.com >/dev/null 2>&1 && return 0
  fi

  local _rc="/etc/resolv.conf"
  [ -e "$_rc" ] || return 0
  if [ -L "$_rc" ]; then
    _rc="$(readlink -f "$_rc" 2>/dev/null || echo "/etc/resolv.conf")"
  fi
  [ -w "$_rc" ] || return 0

  local _n1="2a01:4f8:c2c:123f::1" _n2="2001:67c:2b0::4"
  if ! grep -q "$_n1" "$_rc" 2>/dev/null && ! grep -q "$_n2" "$_rc" 2>/dev/null; then
    # 只有确定要修改时才备份并注册 trap
    cp -f "$_rc" /etc/resolv.conf.sb-orig 2>/dev/null || return 0
    trap 'nat64_restore_temp' EXIT
    trap 'nat64_restore_temp; exit 130' INT
    trap 'nat64_restore_temp; exit 143' TERM
    trap 'nat64_restore_temp; exit 129' HUP
    _NAT64_TARGET_CONF="$_rc"
    _NAT64_ORIG_CONTENT="$(cat "$_rc" 2>/dev/null)"
    log "检测到纯 IPv6 环境无法直连 GitHub，正在临时挂载公共 NAT64/DNS64 辅助下载..."
    printf 'nameserver %s\nnameserver %s\n%s\n' "$_n1" "$_n2" "$_NAT64_ORIG_CONTENT" > "$_rc" 2>/dev/null || true
    _NAT64_APPLIED=1
  fi
}

nat64_restore_temp() {
  if [ "$_NAT64_APPLIED" = "1" ] && [ -n "$_NAT64_TARGET_CONF" ] && [ -w "$_NAT64_TARGET_CONF" ]; then
    if [ -f /etc/resolv.conf.sb-orig ]; then
      cat /etc/resolv.conf.sb-orig > "$_NAT64_TARGET_CONF" 2>/dev/null || true
    elif [ -n "$_NAT64_ORIG_CONTENT" ]; then
      printf '%s\n' "$_NAT64_ORIG_CONTENT" > "$_NAT64_TARGET_CONF" 2>/dev/null || true
    fi
    # 只在确实改过的情况下才删备份；未改动时遗留的备份留给 recover 处理
    rm -f /etc/resolv.conf.sb-orig 2>/dev/null || true
    trap - EXIT INT TERM HUP
  fi
  _NAT64_APPLIED=0
  _NAT64_TARGET_CONF=""
  _NAT64_ORIG_CONTENT=""
}

ensure_basic_deps() {
  nat64_enable_temp
  local _missing=""
  command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || _missing="$_missing curl"
  command -v tar     >/dev/null 2>&1 || _missing="$_missing tar"
  command -v openssl >/dev/null 2>&1 || _missing="$_missing openssl"
  # ca-certificates 没有对应的可执行命令，用证书目录探测大致是否已装
  [ -d /etc/ssl/certs ] || _missing="$_missing ca-certificates"
  if [ -n "$_missing" ]; then
    warn "检测到缺少基础工具:${_missing}，尝试自动安装..."
    try_install_pkg "$_missing"
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
      nat64_restore_temp
      die "缺少 curl/wget 且自动安装失败。Alpine: apk add --no-cache curl；Debian/Ubuntu: apt-get install -y curl"
    fi
    if ! command -v tar >/dev/null 2>&1; then
      nat64_restore_temp
      die "缺少 tar 且自动安装失败。Alpine: apk add --no-cache tar"
    fi
  fi
  ensure_cron || true
  nat64_restore_temp
}

# ── 通用工具函数 ──────────────────────────────────────────────────────────────
http_get() {
  local _ipopt="${1:--4}"
  local _url="$2"
  if [ -z "$_url" ]; then _url="$1"; _ipopt=""; fi

  if command -v curl >/dev/null 2>&1; then
    curl $_ipopt -fsSL --max-time 6 "$_url" 2>/dev/null || true
  else
    wget $_ipopt -qO- --timeout=6 "$_url" 2>/dev/null || true
  fi
}

dl() {
  local _url="$1" _out="$2" _allow_mirrors="${3:-true}"
  local _nat64_activated=0
  case "$_url" in
    *github.com*|*githubusercontent.com*)
      if [ "$(id -u)" = "0" ] && ! curl -s --connect-timeout 2 -m 3 https://api.github.com >/dev/null 2>&1; then
        nat64_enable_temp 1 && _nat64_activated=1
      fi
      ;;
  esac

  # 默认直连官方源；若明确允许或配置环境变量 SB_ALLOW_MIRRORS=true 时才回退第三方加速镜像
  local _mirrors=("")
  if [ "$_allow_mirrors" = "true" ] || [ "${SB_ALLOW_MIRRORS:-}" = "true" ]; then
    _mirrors+=("https://ghfast.top/" "https://ghproxy.net/")
  fi
  local _success=false
  for _prefix in "${_mirrors[@]}"; do
    local _target="${_prefix}${_url}"
    rm -f "$_out"
    if command -v curl >/dev/null 2>&1; then
      curl -sL --fail --connect-timeout 8 --max-time 90 "$_target" -o "$_out" 2>/dev/null || true
    else
      wget -q --connect-timeout=8 --timeout=90 "$_target" -O "$_out" 2>/dev/null || true
    fi
    if [ -s "$_out" ]; then
      # 简单检查是否被拦截下载为 HTML 错误页面
      if head -c 200 "$_out" 2>/dev/null | grep -qiE "<!DOCTYPE html|<html"; then
        rm -f "$_out"
        continue
      fi
      _success=true
      break
    fi
  done

  [ "$_nat64_activated" = "1" ] && nat64_restore_temp
  if $_success; then
    return 0
  else
    return 1
  fi
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  SB_ARCH="amd64";  CF_ARCH="linux-amd64"; KM_ARCH="linux-amd64" ;;
    aarch64|arm64) SB_ARCH="arm64";  CF_ARCH="linux-arm64"; KM_ARCH="linux-arm64" ;;
    armv7*|armv6*) SB_ARCH="armv7";  CF_ARCH="linux-arm";   KM_ARCH="linux-arm"   ;;
    i386|i686)     SB_ARCH="386";    CF_ARCH="linux-386";   KM_ARCH="linux-386"   ;;
    *)             SB_ARCH="amd64";  CF_ARCH="linux-amd64"; KM_ARCH="linux-amd64" ;;
  esac
}
detect_arch

format_komari_endpoint() {
  local ep="$1"
  # 剔除首尾空白与末尾斜杠
  ep="$(printf '%s' "$ep" | tr -d ' \r\n' | sed 's|/*$||')"
  case "$ep" in
    http://*|https://*)
      ;;
    *:25774|[0-9]*.[0-9]*.[0-9]*.[0-9]*:*|[0-9]*.[0-9]*.[0-9]*.[0-9]*)
      # 默认 25774 端口或纯 IP 通常为 HTTP 无证书服务
      ep="http://$ep"
      ;;
    *)
      # 域名默认走 HTTPS
      ep="https://$ep"
      ;;
  esac
  printf '%s' "$ep"
}

download_singbox() {
  detect_arch
  if ! _ensure_bin_dir_safe "$BIN_DIR" || [ ! -w "$BIN_DIR" ]; then
    BIN_DIR="$HOME_DIR/sb-bin"
    SB_DIR="$BIN_DIR/singbox"
    SB_BIN="$SB_DIR/sing-box"
    CF_BIN="$BIN_DIR/cloudflared"
    KM_BIN="$BIN_DIR/komari-agent"
    TURN2SOCKS_BIN="$BIN_DIR/turn2socks"
    mkdir -p "$BIN_DIR"
    chmod 700 "$BIN_DIR" 2>/dev/null || true
  fi
  mkdir -p "$SB_DIR"
  local SB_VER="${1:-$SB_STABLE_VER}" SB_FALLBACK_VER="$SB_STABLE_VER"
  log "正在检查/获取 sing-box (${SB_VER})..."

  _try_fetch_singbox() {
    local _v="$1" _vnum="${1#v}"
    local _tmp_tar="$BIN_DIR/.sing-box.tar.gz"
    for _suffix in "-musl" ""; do
      local _asset="sing-box-${_vnum}-linux-${SB_ARCH}${_suffix}.tar.gz"
      log "下载 sing-box ${_v} (${SB_ARCH}${_suffix:+ 静态musl})..."
      if dl "https://github.com/SagerNet/sing-box/releases/download/${_v}/${_asset}" "$_tmp_tar"; then
        if tar -tzf "$_tmp_tar" >/dev/null 2>&1; then
          rm -rf "$SB_DIR"; mkdir -p "$SB_DIR"
          tar -xzf "$_tmp_tar" -C "$SB_DIR" --strip-components=1
          chmod +x "$SB_BIN"
          rm -f "$_tmp_tar"
          if "$SB_BIN" version >/dev/null 2>&1; then return 0; fi
          warn "sing-box ${_v}${_suffix} 下载完整但无法执行"
        else
          warn "sing-box ${_v}${_suffix} 压缩包已损坏"
        fi
      fi
    done
    return 1
  }

  if _try_fetch_singbox "$SB_VER"; then
    log "sing-box 下载完成: $("$SB_BIN" version 2>/dev/null | head -1)"
    return 0
  fi
  if [ "$SB_VER" != "$SB_FALLBACK_VER" ]; then
    warn "${SB_VER} 不可用，回退到 ${SB_FALLBACK_VER}..."
    _try_fetch_singbox "$SB_FALLBACK_VER" && { log "sing-box 下载完成（回退版本）"; return 0; }
  fi
  return 1
}

download_komari() {
  detect_arch
  if ! _ensure_bin_dir_safe "$BIN_DIR" || [ ! -w "$BIN_DIR" ]; then
    BIN_DIR="$HOME_DIR/sb-bin"
    KM_BIN="$BIN_DIR/komari-agent"
    mkdir -p "$BIN_DIR"
    chmod 700 "$BIN_DIR" 2>/dev/null || true
  fi
  if [ -x "$KM_BIN" ] && ("$KM_BIN" --version >/dev/null 2>&1 || "$KM_BIN" --help >/dev/null 2>&1); then
    return 0
  fi
  [ -x "$KM_BIN" ] && { warn "已存在的 Komari 探针无法运行，重新下载"; rm -f "$KM_BIN"; }
  if [ "$KM_ARCH" != "linux-amd64" ] && [ "$KM_ARCH" != "linux-arm64" ]; then
    warn "Komari 官方探针暂不支持当前 CPU 架构 (${KM_ARCH:-未知})，仅支持 x86_64 与 aarch64"
    return 1
  fi
  log "正在检查/下载 Komari 探针..."
  if dl "https://github.com/komari-monitor/komari-agent/releases/latest/download/komari-agent-${KM_ARCH}" "$KM_BIN"; then
    chmod +x "$KM_BIN" 2>/dev/null || true
    if "$KM_BIN" --version >/dev/null 2>&1 || "$KM_BIN" --help >/dev/null 2>&1; then
      log "Komari 探针下载完成"
      return 0
    fi
    warn "Komari 探针下载完整但无法执行"
    rm -f "$KM_BIN"
  fi
  warn "Komari 探针下载失败"
  return 1
}

download_turn2socks() {
  local _force="${1:-}"
  detect_arch
  if ! _ensure_bin_dir_safe "$BIN_DIR" || [ ! -w "$BIN_DIR" ]; then
    BIN_DIR="$HOME_DIR/sb-bin"
    TURN2SOCKS_BIN="$BIN_DIR/turn2socks"
    mkdir -p "$BIN_DIR"
    chmod 700 "$BIN_DIR" 2>/dev/null || true
  fi
  if [ "$_force" != "force" ] && [ -x "$TURN2SOCKS_BIN" ] && "$TURN2SOCKS_BIN" -v >/dev/null 2>&1; then
    return 0
  fi
  local _tmp_bin="${TURN2SOCKS_BIN}.new.$$"
  rm -f "$_tmp_bin"
  # 优先尝试从本地源码构建（若存在源码且系统装有 go）
  local _src_dir=""
  if [ -d "$APP_DIR/turn2socks" ]; then
    _src_dir="$APP_DIR/turn2socks"
  elif [ -d "$(dirname "$0")/turn2socks" ]; then
    _src_dir="$(dirname "$0")/turn2socks"
  fi
  if [ -n "$_src_dir" ] && command -v go >/dev/null 2>&1; then
    log "检测到本地 Go 环境，正在编译 turn2socks..."
    if (cd "$_src_dir" && CGO_ENABLED=0 go build -ldflags="-s -w" -trimpath -o "$_tmp_bin" .) >/dev/null 2>&1; then
      chmod +x "$_tmp_bin" 2>/dev/null || true
      if [ -x "$_tmp_bin" ] && "$_tmp_bin" -v >/dev/null 2>&1; then
        mv -f "$_tmp_bin" "$TURN2SOCKS_BIN"
        log "turn2socks 本地编译成功: $("$TURN2SOCKS_BIN" -v 2>/dev/null | head -1)"
        return 0
      fi
      rm -f "$_tmp_bin"
    fi
  fi
  local _t2s_arch="amd64"
  [ "$SB_ARCH" = "arm64" ] && _t2s_arch="arm64"
  log "正在检查/下载 turn2socks 二进制 (${_t2s_arch})..."
  if dl "https://github.com/zaofengyue/singbox/releases/latest/download/turn2socks-linux-${_t2s_arch}" "$_tmp_bin"; then
    chmod +x "$_tmp_bin" 2>/dev/null || true
    if [ -x "$_tmp_bin" ] && "$_tmp_bin" -v >/dev/null 2>&1; then
      mv -f "$_tmp_bin" "$TURN2SOCKS_BIN"
      log "turn2socks 下载完成: $("$TURN2SOCKS_BIN" -v 2>/dev/null | head -1)"
      return 0
    fi
    rm -f "$_tmp_bin"
  fi
  warn "turn2socks 下载或编译失败"
  return 1
}

stop_turn2socks() {
  if [ -f "$TURN2SOCKS_PID" ]; then
    local _p
    _p="$(cat "$TURN2SOCKS_PID" 2>/dev/null)"
    [ -n "$_p" ] && kill "$_p" 2>/dev/null || true
    rm -f "$TURN2SOCKS_PID" 2>/dev/null || true
  fi
  pkill -x "turn2socks" 2>/dev/null || true
}

start_turn2socks() {
  [ -f "$OUTBOUND_FILE" ] || return 0
  local _type _addr _port _user _pass _lport
  _type="$(grep '^TYPE=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
  [ "$_type" = "turn" ] || return 0
  _addr="$(grep '^ADDR=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
  _port="$(grep '^PORT=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
  _user="$(grep '^USER=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
  _pass="$(grep '^PASS=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
  _lport="$(grep '^LOCAL_PORT=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
  [ -z "$_lport" ] && _lport=10808
  [ -z "$_addr" ] && return 0
  [ -z "$_port" ] && _port=3478

  stop_turn2socks
  if [ ! -x "$TURN2SOCKS_BIN" ]; then
    download_turn2socks || { warn "无法启动 turn2socks: 二进制不存在"; return 1; }
  fi

  local _turn_host="$_addr"
  case "$_turn_host" in
    *:*)
      _turn_host="${_turn_host#\[}"
      _turn_host="${_turn_host%\]*}"
      _turn_host="[${_turn_host}]"
      ;;
  esac
  local _args=(-listen "127.0.0.1:${_lport}" -turn "${_turn_host}:${_port}")
  [ -n "$_user" ] && _args+=(-user "$_user")

  TURN_PASS="$_pass" nohup "$TURN2SOCKS_BIN" "${_args[@]}" >> "$TURN2SOCKS_LOG" 2>&1 &
  local _pid=$!
  echo "$_pid" > "$TURN2SOCKS_PID"
  sleep 1
  if kill -0 "$_pid" 2>/dev/null; then
    log "turn2socks 出口桥接已启动 (PID: $_pid, 监听 127.0.0.1:${_lport})"
    T2S_PID="$_pid"
    T2S_ACTIVE=1
    return 0
  else
    warn "turn2socks 启动失败，请检查 $TURN2SOCKS_LOG"
    return 1
  fi
}

b64() {
  printf '%s' "$1" | base64 -w0 2>/dev/null || printf '%s' "$1" | base64 | tr -d '\n'
}

url_encode() {
  printf '%s' "$1" | sed \
    -e 's/ /%20/g' -e 's/#/%23/g' -e 's/&/%26/g' -e 's/+/%2B/g' \
    -e 's/,/%2C/g' -e 's/:/%3A/g' -e 's/;/%3B/g' -e 's/=/%3D/g' \
    -e 's/?/%3F/g' -e 's/@/%40/g'
}

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

format_addr() {
  case "$1" in
    *:*) printf '[%s]' "$1" ;;
    *)   printf '%s' "$1" ;;
  esac
}

press_any_key() {
  echo ""
  echo -e "${GRAY}按回车键返回...${RESET}"
  read -r
}

port_in_use_os() {
  local _p="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | grep -q ":${_p} " && return 0
    ss -lun 2>/dev/null | grep -q ":${_p} " && return 0
  elif command -v netstat >/dev/null 2>&1; then
    netstat -ltn 2>/dev/null | grep -q ":${_p} " && return 0
    netstat -lun 2>/dev/null | grep -q ":${_p} " && return 0
  fi
  return 1
}

port_ok() {
  local _p="$1"
  [ -z "$_p" ] && return 1
  case "$_p" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_p" -lt 1 ] || [ "$_p" -gt 65535 ] && return 1
  grep -qx "$_p" "$USED_PORTS_FILE" 2>/dev/null && return 1
  if port_in_use_os "$_p"; then return 1; fi
  echo "$_p" >> "$USED_PORTS_FILE"
  return 0
}

valid_port_range() {
  local _r="$1"
  case "$_r" in *[!0-9-]*) return 1 ;; esac
  local _start="${_r%%-*}"
  local _end="${_r##*-}"
  [ "$_r" = "${_start}-${_end}" ] || return 1
  case "$_start" in ''|*[!0-9]*) return 1 ;; esac
  case "$_end" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_start" -ge 1 ] && [ "$_end" -le 65535 ] && [ "$_start" -lt "$_end" ]
}

parse_extra_ports() {
  local _list="$1" _out="" _old_ifs="$IFS"
  IFS=','
  for _p in $_list; do
    IFS="$_old_ifs"
    _p="$(echo "$_p" | tr -d '[:space:]')"
    [ -z "$_p" ] && continue
    if port_ok "$_p"; then
      _out="${_out}${_out:+ }${_p}"
    else
      echo "[WARN] 额外端口 ${_p} 无效或冲突，已跳过" >&2
    fi
    IFS=','
  done
  IFS="$_old_ifs"
  echo "$_out"
}

get_free_port() {
  local _port=10086
  if command -v ss >/dev/null 2>&1; then
    for _try in 10086 10087 10088 10089 10090; do
      ss -ltn 2>/dev/null | grep -q ":${_try} " || { _port=$_try; break; }
    done
  elif command -v python3 >/dev/null 2>&1; then
    _port=$(python3 -c "import socket; s=socket.socket(); s.bind(('',0)); p=s.getsockname()[1]; s.close(); print(p)" 2>/dev/null) || _port=10086
  fi
  echo "$_port"
}

wait_port() {
  local _host="$1" _port="$2" _max="${3:-10}" _i=0
  while [ "$_i" -lt "$_max" ]; do
    if command -v nc >/dev/null 2>&1; then
      nc -z "$_host" "$_port" 2>/dev/null && return 0
    elif command -v ss >/dev/null 2>&1; then
      ss -ltn 2>/dev/null | grep -q ":${_port} " && return 0
    fi
    sleep 1
    _i=$((_i + 1))
  done
  return 1
}

valid_uuid() {
  case "$1" in
    [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]-[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
      return 0 ;;
    *) return 1 ;;
  esac
}

valid_ip() {
  local _v="$1"
  [ -z "$_v" ] && return 1
  [ "${#_v}" -gt 45 ] && return 1
  case "$_v" in
    *[!0-9a-fA-F:.]*) return 1 ;;
    *[0-9]*) : ;;
    *) return 1 ;;
  esac
  return 0
}

valid_ipv4() {
  local _v="$1"
  [ -z "$_v" ] && return 1
  case "$_v" in
    *:*) return 1 ;;
    *.*.*.*)
      local _o1 _o2 _o3 _o4
      IFS='.' read -r _o1 _o2 _o3 _o4 << EOF
$_v
EOF
      case "$_o1" in ''|*[!0-9]*) return 1 ;; esac
      case "$_o2" in ''|*[!0-9]*) return 1 ;; esac
      case "$_o3" in ''|*[!0-9]*) return 1 ;; esac
      case "$_o4" in ''|*[!0-9]*) return 1 ;; esac
      [ "$_o1" -le 255 ] && [ "$_o2" -le 255 ] && [ "$_o3" -le 255 ] && [ "$_o4" -le 255 ]
      ;;
    *) return 1 ;;
  esac
}

valid_ipv6() {
  local _v="$1"
  [ -z "$_v" ] && return 1
  [ "${#_v}" -gt 45 ] && return 1
  case "$_v" in
    *[!0-9a-fA-F:]*) return 1 ;;
    *:*:*) return 0 ;;
    *)     return 1 ;;
  esac
}

_is_private_ip() {
  local ip="$1"
  case "$ip" in
    10.*|192.168.*|127.*) return 0 ;;
    # 覆盖 172.16.0.0/12，同时有意保留对 Cloudflare WARP (wgcf) 默认 172.16.0.2 虚拟接口的过滤
    172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) return 0 ;;
    # 运营商级 CGNAT 100.64.0.0/10
    100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) return 0 ;;
    *) return 1 ;;
  esac
}

_domain_has_aaaa() {
  local _dom="$1"
  [ -z "$_dom" ] && return 0
  if command -v dig >/dev/null 2>&1; then
    dig +short AAAA "$_dom" 2>/dev/null | grep -qE '^[0-9a-fA-F:]+$'
  elif command -v host >/dev/null 2>&1; then
    host -t AAAA "$_dom" 2>/dev/null | grep -qi "has IPv6"
  else
    return 0  # 缺少探测工具时静默跳过，避免误报
  fi
}

# ── 服务控制与状态 ────────────────────────────────────────────────────────────
check_status() {
  local sb_s cf_s km_s cur_km_dom
  pgrep -f "sing-box" >/dev/null 2>&1    && sb_s="${GREEN}sing-box ✓${RESET}"    || sb_s="${RED}sing-box ✗${RESET}"
  pgrep -f "cloudflared" >/dev/null 2>&1 && cf_s="${GREEN}cloudflared ✓${RESET}" || cf_s="${RED}cloudflared ✗${RESET}"
  cur_km_dom=$(get_val KOMARI_DOMAIN)
  [ -z "$cur_km_dom" ] && cur_km_dom=$(get_val KOMARI_ENDPOINT)
  if [ -n "$cur_km_dom" ]; then
    pgrep -f "komari-agent" >/dev/null 2>&1 && km_s="${GREEN}komari ✓${RESET}" || km_s="${RED}komari ✗${RESET}"
    echo -e "状态: $sb_s  $cf_s  $km_s"
  else
    echo -e "状态: $sb_s  $cf_s"
  fi
}

_ensure_user_dbus() {
  local _uid
  _uid="$(id -u 2>/dev/null || echo 0)"
  if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/${_uid}" ]; then
    export XDG_RUNTIME_DIR="/run/user/${_uid}"
  fi
  if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "/run/user/${_uid}/bus" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${_uid}/bus"
  fi
}

do_stop() {
  echo -e "${YELLOW}正在停止服务...${RESET}"
  _ensure_user_dbus
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user stop singbox 2>/dev/null || true
  fi
  if [ -f "$PID_FILE" ]; then
    local _pid
    _pid="$(cat "$PID_FILE" 2>/dev/null)"
    if [ -n "$_pid" ] && [ "$_pid" != "$$" ] && kill -0 "$_pid" 2>/dev/null; then
      kill "$_pid" 2>/dev/null || true
    fi
    rm -f "$PID_FILE"
  fi
  # 停止由 nohup 守护的 singbox.sh run 实例，严格排除当前脚本命令自身
  pgrep -f "singbox\.sh run([[:space:]]|$)" 2>/dev/null | grep -v "^$$\$" | while read -r p; do
    [ -n "$p" ] && kill "$p" 2>/dev/null || true
  done
  # 仅根据进程二进制名称精确定位杀死 (-x)，杜绝匹配脚本路径中包含的 sing-box 导致自身闪退
  pkill -x "sing-box"             2>/dev/null || true
  pkill -x "cloudflared"          2>/dev/null || true
  pkill -x "komari-agent"         2>/dev/null || true
  stop_turn2socks                 2>/dev/null || true
  echo -e "${GREEN}服务已停止${RESET}"
}

do_restart() {
  echo -e "${YELLOW}正在重启服务...${RESET}"
  _ensure_user_dbus
  do_stop
  sleep 1
  if command -v systemctl >/dev/null 2>&1 && systemctl --user is-enabled singbox >/dev/null 2>&1 && systemctl --user restart singbox 2>/dev/null; then
    :
  else
    nohup bash "$APP_DIR/singbox.sh" run >> "$LOG_FILE" 2>&1 &
    echo $! > "$PID_FILE"
  fi
  echo -e "${GREEN}服务已重启${RESET}"
}

# ── 快捷命令软链接创建 ────────────────────────────────────────────────────────
create_symlinks() {
  mkdir -p "$LOCAL_BIN"
  for cmd in sb sb-sub sb-log sb-del sb-edit; do
    local subcmd=""
    case "$cmd" in
      sb)      subcmd="menu" ;;
      sb-sub)  subcmd="sub" ;;
      sb-log)  subcmd="log" ;;
      sb-del)  subcmd="uninstall" ;;
      sb-edit) subcmd="edit" ;;
    esac
    cat > "$LOCAL_BIN/$cmd" << WRAP
#!/usr/bin/env bash
if [ ! -s "$APP_DIR/singbox.sh" ]; then
  echo "检测到脚本文件为空或缺失，正在自动修复同步..."
  curl -fsSL "https://raw.githubusercontent.com/zaofengyue/singbox/${BRANCH:-main}/singbox.sh" -o "$APP_DIR/singbox.sh" 2>/dev/null || \
  wget -qO "$APP_DIR/singbox.sh" "https://raw.githubusercontent.com/zaofengyue/singbox/${BRANCH:-main}/singbox.sh" 2>/dev/null || true
  chmod +x "$APP_DIR/singbox.sh" 2>/dev/null || true
fi
exec bash "$APP_DIR/singbox.sh" $subcmd "\$@"
WRAP
    chmod +x "$LOCAL_BIN/$cmd"
  done

  if [ "$(id -u)" = "0" ] || [ -w /usr/local/bin ] 2>/dev/null; then
    mkdir -p /usr/local/bin 2>/dev/null || true
    for cmd in sb sb-sub sb-log sb-del sb-edit; do
      ln -sf "$LOCAL_BIN/$cmd" "/usr/local/bin/$cmd" 2>/dev/null || true
    done
    if [ -x /usr/local/bin/sb ]; then
      log "命令已链接到 /usr/local/bin，全局终端可直接输入 sb 使用"
    fi
  fi

  for RC in "$HOME_DIR/.profile" "$HOME_DIR/.bashrc"; do
    [ -e "$RC" ] || : > "$RC" 2>/dev/null || true
    if [ -f "$RC" ] && ! grep -q "# singbox PATH" "$RC" 2>/dev/null; then
      printf '\n# singbox PATH\nexport PATH="%s:$PATH"\n' "$LOCAL_BIN" >> "$RC" 2>/dev/null || true
    fi
  done
  # 仅在 .bash_profile / .zshrc 已存在时追加，避免凭空创建 .bash_profile 导致 Debian/Ubuntu SSH 跳过 .profile/.bashrc
  for RC in "$HOME_DIR/.bash_profile" "$HOME_DIR/.zshrc"; do
    if [ -f "$RC" ] && ! grep -q "# singbox PATH" "$RC" 2>/dev/null; then
      printf '\n# singbox PATH\nexport PATH="%s:$PATH"\n' "$LOCAL_BIN" >> "$RC" 2>/dev/null || true
    fi
  done
  export PATH="$LOCAL_BIN:/usr/local/bin:$PATH"
}

# ==============================================================================
# 模块 1: 安装流程 (do_install)
# ==============================================================================
do_install() {
  echo -e "${YELLOW}==================== singbox 安装向导 ====================${NC}"
  ensure_basic_deps

  mkdir -p "$APP_DIR" "$STATE_DIR"
  chmod 700 "$STATE_DIR" 2>/dev/null || true

  local _src_is_file=false
  case "$0" in
    /dev/*|/proc/*|bash|sh|-*) _src_is_file=false ;;
    *) [ -f "$0" ] && [ -s "$0" ] && _src_is_file=true ;;
  esac

  if $_src_is_file; then
    [ "$0" != "$APP_DIR/singbox.sh" ] && cp -f "$0" "$APP_DIR/singbox.sh"
  else
    log "检测到网络一键安装，正在保存脚本至本地..."
    local SCRIPT_RAW="https://raw.githubusercontent.com/zaofengyue/singbox/${BRANCH:-main}/singbox.sh"
    # 脚本自身下载默认仅信任官方源，杜绝静默回退第三方镜像引入供应链风险；需镜像加速可配置 SB_ALLOW_MIRRORS=true
    if ! dl "$SCRIPT_RAW" "$APP_DIR/singbox.sh" false; then
      curl -fsSL "$SCRIPT_RAW" -o "$APP_DIR/singbox.sh" 2>/dev/null || \
      wget -qO "$APP_DIR/singbox.sh" "$SCRIPT_RAW" 2>/dev/null || true
    fi
  fi
  chmod +x "$APP_DIR/singbox.sh"

  local IN_UUID="${UUID:-}"
  local IN_PORT="${PORT:-}"
  local IN_ARGO_PORT="${ARGO_PORT:-}"
  local IN_NAME="${NAME:-}"
  local IN_ARGO_DOMAIN="${ARGO_DOMAIN:-}"
  local IN_ARGO_AUTH="${ARGO_AUTH:-}"
  local IN_DISABLE_ARGO="${DISABLE_ARGO:-}"
  local IN_HY2_PORT="${HY2_PORT:-}"
  local IN_TUIC_PORT="${TUIC_PORT:-}"
  local IN_REALITY_PORT="${REALITY_PORT:-}"
  local IN_REALITY_DOMAIN="${REALITY_DOMAIN:-}"
  local IN_SS_PORT="${SS_PORT:-}"
  local IN_SOCKS5_PORT="${SOCKS5_PORT:-${S5_PORT:-}}"
  local IN_TROJAN_PORT="${TROJAN_PORT:-}"
  local IN_ANYTLS_PORT="${ANYTLS_PORT:-}"
  local IN_CF_PREFER_HOST="${CF_PREFER_HOST:-${CF_IP:-}}"
  local IN_KOMARI_DOMAIN="${KOMARI_DOMAIN:-${KOMARI_ENDPOINT:-${AGENT_ENDPOINT:-}}}"
  local IN_KOMARI_TOKEN="${KOMARI_TOKEN:-${AGENT_TOKEN:-}}"

  local HAS_ENV=false
  for v in "$IN_UUID" "$IN_PORT" "$IN_ARGO_PORT" "$IN_NAME" \
            "$IN_ARGO_DOMAIN" "$IN_ARGO_AUTH" "$IN_DISABLE_ARGO" \
            "$IN_HY2_PORT" "$IN_TUIC_PORT" "$IN_REALITY_PORT" \
            "$IN_REALITY_DOMAIN" "$IN_SS_PORT" "$IN_SOCKS5_PORT" \
            "$IN_TROJAN_PORT" "$IN_ANYTLS_PORT" "$IN_CF_PREFER_HOST" \
            "$IN_KOMARI_DOMAIN" "$IN_KOMARI_TOKEN"; do
    [ -n "$v" ] && HAS_ENV=true && break
  done

  if ! $HAS_ENV; then
    echo ""
    echo -e "${YELLOW}---------- 基础配置 ----------${NC}"
    read -p "UUID（留空自动生成）: "              IN_UUID
    read -p "NAME/节点名称前缀（留空自动识别）: " IN_NAME

    echo ""
    echo -e "${YELLOW}--- Argo 隧道 ---${NC}"
    read -p "是否启用 Argo 隧道？[Y/n]: " _ARGO_CHOICE
    _ARGO_CHOICE="$(echo "$_ARGO_CHOICE" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    if [ "$_ARGO_CHOICE" = "n" ]; then
      IN_DISABLE_ARGO="true"
      echo -e "${YELLOW}Argo 已禁用${NC}"
    else
      IN_DISABLE_ARGO=""
      echo -e "${GREEN}Argo 已启用（临时隧道），如需固定隧道可通过管理面板 sb 配置${NC}"
    fi

    echo ""
    echo -e "${YELLOW}--- 可选直连协议（留空跳过）---${NC}"
    echo -e "  ${GREEN}a${NC}. Hysteria2    (UDP)"
    echo -e "  ${GREEN}b${NC}. TUIC v5      (UDP)"
    echo -e "  ${GREEN}c${NC}. VLESS Reality(TCP)"
    echo -e "  ${GREEN}d${NC}. Shadowsocks  (TCP)"
    echo -e "  ${GREEN}e${NC}. SOCKS5       (TCP/UDP)"
    echo -e "  ${GREEN}f${NC}. Trojan       (TCP)"
    echo -e "  ${GREEN}g${NC}. AnyTLS       (TCP)"
    read -p "选择协议（如 ac 表示启用 a 和 c，输入 all 表示全部启用，留空跳过）: " _PROTO_CHOICE
    echo "$_PROTO_CHOICE" | grep -qi "^all$" && _PROTO_CHOICE="abcdefg"

    local _used_rand_ports=""
    _gen_rand_port() {
      local _p _tries=0
      while [ $_tries -lt 50 ]; do
        _p=$(( (RANDOM % 29152) + 20000 ))
        case " $_used_rand_ports " in
          *" $_p "*) _tries=$((_tries + 1)); continue ;;
        esac
        if command -v ss >/dev/null 2>&1 && ss -ltnu 2>/dev/null | grep -q ":${_p} "; then
          _tries=$((_tries + 1)); continue
        fi
        _GEN_PORT="$_p"
        _used_rand_ports="$_used_rand_ports $_p"
        return
      done
      _GEN_PORT="$_p"
      _used_rand_ports="$_used_rand_ports $_p"
    }

    if echo "$_PROTO_CHOICE" | grep -qi "a"; then
      _gen_rand_port; IN_HY2_PORT="$_GEN_PORT"
      echo -e "${GREEN}Hysteria2 端口: $IN_HY2_PORT${NC}"
    fi
    if echo "$_PROTO_CHOICE" | grep -qi "b"; then
      _gen_rand_port; IN_TUIC_PORT="$_GEN_PORT"
      echo -e "${GREEN}TUIC v5 端口: $IN_TUIC_PORT${NC}"
    fi
    if echo "$_PROTO_CHOICE" | grep -qi "c"; then
      _gen_rand_port; IN_REALITY_PORT="$_GEN_PORT"
      echo -e "${GREEN}VLESS Reality 端口: $IN_REALITY_PORT（伪装域名默认 www.iij.ad.jp）${NC}"
    fi
    if echo "$_PROTO_CHOICE" | grep -qi "d"; then
      _gen_rand_port; IN_SS_PORT="$_GEN_PORT"
      echo -e "${GREEN}Shadowsocks 端口: $IN_SS_PORT${NC}"
    fi
    if echo "$_PROTO_CHOICE" | grep -qi "e"; then
      _gen_rand_port; IN_SOCKS5_PORT="$_GEN_PORT"
      echo -e "${GREEN}SOCKS5 端口: $IN_SOCKS5_PORT${NC}"
    fi
    if echo "$_PROTO_CHOICE" | grep -qi "f"; then
      _gen_rand_port; IN_TROJAN_PORT="$_GEN_PORT"
      echo -e "${GREEN}Trojan 端口: $IN_TROJAN_PORT${NC}"
    fi
    if echo "$_PROTO_CHOICE" | grep -qi "g"; then
      _gen_rand_port; IN_ANYTLS_PORT="$_GEN_PORT"
      echo -e "${GREEN}AnyTLS 端口: $IN_ANYTLS_PORT${NC}"
    fi

    echo ""
    echo -e "${YELLOW}--- Komari 监控探针（可选）---${NC}"
    read -p "Komari 服务端地址（如 https://komari.example.com 或 http://IP:25774，留空跳过）: " IN_KOMARI_DOMAIN
    if [ -n "$IN_KOMARI_DOMAIN" ]; then
      read -p "Komari 探针密钥 Token: " IN_KOMARI_TOKEN
    fi
  fi

  IN_NAME="$(_escape_for_env "$IN_NAME")"
  IN_ARGO_DOMAIN="$(_escape_for_env "$IN_ARGO_DOMAIN")"
  IN_ARGO_AUTH="$(_escape_for_env "$IN_ARGO_AUTH")"
  IN_REALITY_DOMAIN="$(_escape_for_env "${IN_REALITY_DOMAIN:-www.iij.ad.jp}")"
  IN_KOMARI_DOMAIN="$(_escape_for_env "$IN_KOMARI_DOMAIN")"
  IN_KOMARI_TOKEN="$(_escape_for_env "$IN_KOMARI_TOKEN")"

  cat > "$ENV_FILE" << EOF
UUID="${IN_UUID}"
PORT="${IN_PORT}"
NAME="${IN_NAME}"
ARGO_PORT="${IN_ARGO_PORT}"
ARGO_DOMAIN="${IN_ARGO_DOMAIN}"
ARGO_AUTH="${IN_ARGO_AUTH}"
DISABLE_ARGO="${IN_DISABLE_ARGO}"
HY2_PORT="${IN_HY2_PORT}"
TUIC_PORT="${IN_TUIC_PORT}"
REALITY_PORT="${IN_REALITY_PORT}"
REALITY_DOMAIN="${IN_REALITY_DOMAIN}"
SS_PORT="${IN_SS_PORT}"
SOCKS5_PORT="${IN_SOCKS5_PORT}"
TROJAN_PORT="${IN_TROJAN_PORT}"
ANYTLS_PORT="${IN_ANYTLS_PORT}"
CF_PREFER_HOST="${IN_CF_PREFER_HOST}"
KOMARI_DOMAIN="${IN_KOMARI_DOMAIN}"
KOMARI_TOKEN="${IN_KOMARI_TOKEN}"
WS_PATH="${WS_PATH:-/fengyue}"
ARGO_PROTOCOL="${ARGO_PROTOCOL:-http2}"
EOF
  chmod 600 "$ENV_FILE"

  create_symlinks

  local USER_SYSTEMD_OK=false
  if command -v systemctl >/dev/null 2>&1 && systemctl --user status >/dev/null 2>&1; then
    USER_SYSTEMD_OK=true
  fi

  if $USER_SYSTEMD_OK; then
    local SYSTEMD_DIR="$HOME_DIR/.config/systemd/user"
    mkdir -p "$SYSTEMD_DIR"
    cat > "$SYSTEMD_DIR/singbox.service" << SVCEOF
[Unit]
Description=singbox service
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
Type=simple
WorkingDirectory=$APP_DIR
EnvironmentFile=-$ENV_FILE
ExecStart=/bin/bash $APP_DIR/singbox.sh run
Restart=always
RestartSec=10
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target
SVCEOF
    systemctl --user daemon-reload
    systemctl --user enable singbox
    systemctl --user restart singbox
    loginctl enable-linger "$(id -un 2>/dev/null || echo "$USER")" 2>/dev/null || true
    if command -v crontab >/dev/null 2>&1; then
      (crontab -l 2>/dev/null | grep -v "${APP_DIR}/singbox.sh" ; echo "0 3 * * * bash $APP_DIR/singbox.sh renew-cron >> $LOG_FILE 2>&1") | crontab - 2>/dev/null || true
    else
      warn "未检测到 crontab，系统级续期任务未注册，已启用常驻进程内的每日检查作为兜底"
    fi
    echo ""
    log "服务已通过用户级 systemd 启动并设置开机自启（证书自动续期已配置）"
  else
    do_restart
    # 针对容器/非 systemd 环境（如 SAP BAS / Docker / Codespaces），恢复终端入口唤醒保活守卫（带进程防重）
    for RC in "$HOME_DIR/.bashrc" "$HOME_DIR/.profile"; do
      [ -e "$RC" ] || : > "$RC" 2>/dev/null || true
      if [ -f "$RC" ]; then
        sed -i '/singbox.*run/d' "$RC" 2>/dev/null || true
        echo "[ -f \"$APP_DIR/config.env\" ] && ! pgrep -x \"sing-box\" >/dev/null 2>&1 && nohup bash \"$APP_DIR/singbox.sh\" run >> \"$LOG_FILE\" 2>&1 &" >> "$RC"
      fi
    done
    if [ -f "$HOME_DIR/.bash_profile" ]; then
      sed -i '/singbox.*run/d' "$HOME_DIR/.bash_profile" 2>/dev/null || true
      echo "[ -f \"$APP_DIR/config.env\" ] && ! pgrep -x \"sing-box\" >/dev/null 2>&1 && nohup bash \"$APP_DIR/singbox.sh\" run >> \"$LOG_FILE\" 2>&1 &" >> "$HOME_DIR/.bash_profile"
    fi

    _cron_daemon_running() {
      pgrep -x "cron" >/dev/null 2>&1 || pgrep -x "crond" >/dev/null 2>&1
    }

    if command -v crontab >/dev/null 2>&1; then
      if ! _cron_daemon_running; then
        (service cron start >/dev/null 2>&1 || cron 2>/dev/null || crond 2>/dev/null || /etc/init.d/cron start >/dev/null 2>&1) &
        sleep 1
      fi
      (crontab -l 2>/dev/null | grep -v "${APP_DIR}/singbox.sh" ; \
       echo "@reboot sleep 20 && bash $APP_DIR/singbox.sh run >> $LOG_FILE 2>&1" ; \
       echo "0 3 * * * bash $APP_DIR/singbox.sh renew-cron >> $LOG_FILE 2>&1") | crontab - 2>/dev/null || true
      if _cron_daemon_running; then
        echo ""
        log "服务已通过 nohup 后台启动；开机自启已注册 cron @reboot（守护进程确认运行）与 .bashrc 兜底唤醒"
      else
        echo ""
        warn "crontab 已注册，但未检测到 cron 守护进程运行——在容器环境（如 SAP BAS）中 @reboot 通常不会触发，将由 .bashrc/.profile 兜底：下次在此空间打开终端时会自动拉起服务"
      fi
    else
      warn "未检测到 crontab，开机自启将依赖 .bashrc/.profile 兜底守卫（打开终端时自动拉起）"
      echo ""
      log "服务已通过 nohup 后台启动"
    fi
  fi

  echo ""
  echo -e "${GREEN}==================== 安装完成 ====================${NC}"
  echo -e "${GREEN}管理面板: sb${NC}"
  echo -e "${GREEN}查看节点: sb-sub${NC}"
  echo -e "${GREEN}查看日志: sb-log${NC}"
  echo -e "${GREEN}修改配置: sb-edit${NC}"
  echo -e "${GREEN}彻底卸载: sb-del${NC}"
  echo ""
  echo -e "${YELLOW}等待服务初始化完成，节点链接将写入 $SUB_FILE${NC}"
  echo -e "${YELLOW}提示：如果你的开发空间平台支持\"启动后自动执行命令\"（如 devfile.yaml 的 postStart 钩子），${NC}"
  echo -e "${YELLOW}建议把 'bash $APP_DIR/singbox.sh run' 加进去，以实现空间重启后的全自动无缝自启。${RESET}"
}

# ==============================================================================
# 模块 2: 交互管理控制面板 (do_menu - 原 sb)
# ==============================================================================
do_update_script() {
  clear
  echo -e "${GREEN}======= 更新 singbox 管理脚本 =======${RESET}"
  local SCRIPT_RAW="https://raw.githubusercontent.com/zaofengyue/singbox/${BRANCH:-main}/singbox.sh"
  echo -e "${YELLOW}正在从 GitHub 检查并拉取最新脚本...${RESET}"
  mkdir -p "$APP_DIR"
  local _tmp_sh
  _tmp_sh="$(mktemp "$APP_DIR/sb-update.XXXXXX" 2>/dev/null || echo "$APP_DIR/sb-update-$$.sh")"
  rm -f "$_tmp_sh"

  if ! dl "$SCRIPT_RAW" "$_tmp_sh" false; then
    curl -fsSL "$SCRIPT_RAW" -o "$_tmp_sh" 2>/dev/null || \
    wget -qO "$_tmp_sh" "$SCRIPT_RAW" 2>/dev/null || true
  fi

  local _fsize=0
  [ -f "$_tmp_sh" ] && _fsize=$(wc -c < "$_tmp_sh" 2>/dev/null || stat -c %s "$_tmp_sh" 2>/dev/null || echo 0)

  if [ "$_fsize" -gt 40000 ] && \
     bash -n "$_tmp_sh" >/dev/null 2>&1 && \
     grep -q 'do_menu' "$_tmp_sh" 2>/dev/null && \
     tail -n 30 "$_tmp_sh" 2>/dev/null | grep -qE '__SINGBOX_SH_EOF__|esac'; then
    cp -f "$APP_DIR/singbox.sh" "$APP_DIR/singbox.sh.bak" 2>/dev/null || true
    mv -f "$_tmp_sh" "$APP_DIR/singbox.sh"
    chmod +x "$APP_DIR/singbox.sh"
    echo -e "${GREEN}脚本更新成功！正在自动重新载入管理面板...${RESET}"
    echo -e "${YELLOW}提示：若后台有正在运行的 sing-box 节点，建议在面板选择 3【重启sing-box】以载入新版守护逻辑。${RESET}"
    sleep 2
    exec bash "$APP_DIR/singbox.sh" menu
  else
    rm -f "$_tmp_sh"
    echo -e "${RED}更新失败：下载脚本内容不完整或语法校验未通过（现有脚本已受保护未被修改）${RESET}"
    press_any_key
  fi
}

do_menu() {
  while true; do
    clear
    echo -e "${GREEN}======= singbox 管理面板 =======${RESET}"
    check_status
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}1. 查看节点订阅${RESET}"
    echo -e "${WHITE}2. 查看运行日志${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}3. 重启sing-box${RESET}"
    echo -e "${WHITE}4. 更新sing-box${RESET}"
    echo -e "${WHITE}5. 卸载sing-box${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}6. 修改配置${RESET}"
    echo -e "${WHITE}7. 出口设置${RESET}"
    echo -e "${WHITE}8. 域名证书${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}9. 更新脚本${RESET}"
    echo -e "${WHITE}0. 退出脚本${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -ne "${GRAY}请输入选项: ${RESET}"
    read -r opt
    case "$opt" in
      1) do_sub; press_any_key ;;
      2) do_log ;;
      3) do_restart; sleep 2 ;;
      4) menu_update ;;
      5) do_uninstall ;;
      6) menu_config ;;
      7) menu_outbound ;;
      8) menu_domain_cert ;;
      9) do_update_script ;;
      0) exit 0 ;;
      *) ;;
    esac
  done
}

do_sub() {
  clear
  echo -e "${GREEN}======= 节点订阅 =======${RESET}"
  if [ ! -f "$SUB_FILE" ]; then
    echo -e "${RED}sub.txt 不存在，请等待服务启动完成${RESET}"
    return
  fi

  local decoded
  decoded=$(base64 -d < "$SUB_FILE" 2>/dev/null)
  if [ -z "$decoded" ]; then
    echo -e "${RED}订阅内容为空${RESET}"
    return
  fi

  echo -e "${GRAY}已启用协议:${RESET}"
  echo "$decoded" | while IFS= read -r line; do
    case "$line" in
      vmess://*)      echo -e "${GREEN}  ✓ VMess + WS + Argo TLS${RESET}" ;;
      hysteria2://*)  echo -e "${GREEN}  ✓ Hysteria2${RESET}" ;;
      tuic://*)       echo -e "${GREEN}  ✓ TUIC v5${RESET}" ;;
      vless://*)      echo -e "${GREEN}  ✓ VLESS Reality${RESET}" ;;
      ss://*)         echo -e "${GREEN}  ✓ Shadowsocks${RESET}" ;;
      socks5://*|socks://*) echo -e "${GREEN}  ✓ SOCKS5${RESET}" ;;
      trojan://*)     echo -e "${GREEN}  ✓ Trojan${RESET}" ;;
      anytls://*)     echo -e "${GREEN}  ✓ AnyTLS${RESET}" ;;
    esac
  done

  echo -e "${GRAY}--------------------------------${RESET}"
  echo -e "${GRAY}节点链接:${RESET}"
  echo "$decoded" | while IFS= read -r line; do
    [ -n "$line" ] && echo -e "${CYAN}$line${RESET}"
  done
}

do_log() {
  clear
  echo -e "${GREEN}======= 查看日志（Ctrl+C 退出）=======${RESET}"
  echo -e "${WHITE}1. sing-box 核心运行日志${RESET}"
  echo -e "${WHITE}2. cloudflared Argo 隧道日志${RESET}"
  echo -e "${WHITE}3. Komari 探针日志${RESET}"
  echo -e "${WHITE}0. 返回${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  read -p "请选择: " log_opt
  case "$log_opt" in
    1)
      clear
      echo -e "${GREEN}=== sing-box 核心日志 ===${RESET}"
      if systemctl --user is-active singbox >/dev/null 2>&1; then
        journalctl --user -u singbox -n 50 -f
      elif [ -f "$LOG_FILE" ]; then
        tail -n 50 -f "$LOG_FILE"
      else
        echo -e "${RED}未找到核心日志文件 ($LOG_FILE)${RESET}"
        press_any_key
      fi
      ;;
    2)
      clear
      echo -e "${GREEN}=== cloudflared Argo 隧道日志 ===${RESET}"
      if [ -f "$CF_LOG" ]; then
        tail -n 50 -f "$CF_LOG"
      else
        echo -e "${RED}未找到 Argo 日志文件 ($CF_LOG)${RESET}"
        press_any_key
      fi
      ;;
    3)
      clear
      echo -e "${GREEN}=== Komari 探针监控日志 ===${RESET}"
      if [ -f "$KM_LOG" ]; then
        tail -n 50 -f "$KM_LOG"
      else
        echo -e "${RED}未找到探针日志文件 ($KM_LOG)${RESET}"
        press_any_key
      fi
      ;;
    *) return ;;
  esac
}

menu_config() {
  while true; do
    clear
    echo -e "${GREEN}======= 修改配置 =======${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}1. UUID${RESET}"
    echo -e "${WHITE}2. 隧道管理${RESET}"
    echo -e "${WHITE}3. 协议端口${RESET}"
    echo -e "${WHITE}4. 证书绑定${RESET}"
    echo -e "${WHITE}5. 多端口${RESET}"
    echo -e "${WHITE}6. 端口跳跃${RESET}"
    echo -e "${WHITE}7. Komari探针${RESET}"
    echo -e "${WHITE}8. 网络与IP设置${RESET}"
    echo -e "${WHITE}0. 返回${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -ne "${GRAY}请输入选项: ${RESET}"
    read -r opt
    case "$opt" in
      1) config_uuid ;;
      2) config_argo ;;
      3) config_proto ;;
      4) config_cert_bind ;;
      5) config_extraports ;;
      6) config_hop ;;
      7) config_komari ;;
      8) config_ip_domain ;;
      0) return ;;
      *) ;;
    esac
  done
}

config_ip_domain() {
  clear
  echo -e "${GREEN}======= 网络与IP设置 (出入站) =======${RESET}"
  local cur_v cur_dom cur_pip
  cur_v=$(get_val IP_VERSION)
  cur_dom=$(get_val SERVER_DOMAIN)
  cur_pip=$(get_val PUBLIC_IP)
  echo -e "${GRAY}当前出栈 IP 偏好:   ${CYAN}${cur_v:-4 (IPv4优先)}${RESET}"
  echo -e "${GRAY}当前全局连接域名:   ${CYAN}${cur_dom:-未设置 (使用节点IP)}${RESET}"
  echo -e "${GRAY}自定义入站公网 IP:  ${CYAN}${cur_pip:-自动探测}${RESET}"
  if [ -n "$cur_dom" ]; then
    echo -e "${YELLOW}提示: 当前已配置全局连接域名，直连节点地址优先由该域名接管。${RESET}"
  fi
  echo -e "${GRAY}--------------------------------${RESET}"
  echo -e "${WHITE}1. 设置 IP 出栈偏好 (4: IPv4优先 | 6: IPv6优先 | auto: 自动)${RESET}"
  echo -e "${WHITE}2. 修改全局连接域名 (输入 0 清除恢复使用 IP)${RESET}"
  echo -e "${WHITE}3. 手动指定入站公网 IP (输入 0 清除恢复自动探测)${RESET}"
  echo -e "${WHITE}0. 返回${RESET}"
  read -p "选项: " opt
  case "$opt" in
    1)
      if [ -n "$cur_dom" ]; then
        echo -e "${YELLOW}检测到当前已绑定全局连接域名: ${CYAN}${cur_dom}${RESET}"
        echo -e "${YELLOW}（注意: 域名优先级高于 IP 设置。若保留域名，生成的直连节点地址将继续使用域名，选定的 IP 仅作为本机出栈使用）${RESET}"
        read -p "是否一并清空全局域名，以便直连节点直接使用并生效选定的 IP？[y/N]: " rm_dom
        if [ "$rm_dom" = "y" ] || [ "$rm_dom" = "Y" ]; then
          set_val SERVER_DOMAIN ""
          cur_dom=""
          echo -e "${GREEN}已清空全局域名，节点地址将由 IP 接管生效。${RESET}"
        fi
      fi
      read -p "请输入 IP 栈偏好 [4/6/auto]: " v
      case "$v" in
        6) set_val IP_VERSION "6" ;;
        auto) set_val IP_VERSION "auto" ;;
        *) set_val IP_VERSION "4" ;;
      esac
      do_restart; press_any_key ;;
    2)
      read -p "全局连接域名（如 node.example.com，输入 0 清除）: " d
      d="$(echo "$d" | tr -d '[:space:]')"
      [ "$d" = "0" ] && d=""
      set_val SERVER_DOMAIN "$d"
      do_restart; press_any_key ;;
    3)
      if [ -n "$cur_dom" ]; then
        echo -e "${YELLOW}检测到当前已绑定全局连接域名: ${CYAN}${cur_dom}${RESET}"
        echo -e "${YELLOW}（注意: 域名优先级高于手动指定的 IP。若保留域名，直连节点仍会优先显示域名）${RESET}"
        read -p "是否一并清空全局域名，以便节点直接显示并使用手动指定的 IP？[y/N]: " rm_dom3
        if [ "$rm_dom3" = "y" ] || [ "$rm_dom3" = "Y" ]; then
          set_val SERVER_DOMAIN ""
          cur_dom=""
          echo -e "${GREEN}已清空全局域名，节点地址将由手动指定的 IP 接管生效。${RESET}"
        fi
      fi
      read -p "手动指定公网 IP（如 1.2.3.4，输入 0 清除）: " ip
      ip="$(echo "$ip" | tr -d '[:space:]')"
      [ "$ip" = "0" ] && ip=""
      if [ -n "$ip" ] && ! valid_ip "$ip"; then
        warn "输入的 IP 格式无效，未进行修改"
        press_any_key
        return
      fi
      set_val PUBLIC_IP "$ip"
      do_restart; press_any_key ;;
    *) return ;;
  esac
}

config_uuid() {
  clear
  echo -e "${GREEN}======= 修改 UUID =======${RESET}"
  local cur
  cur=$(get_val UUID)
  echo -e "${GRAY}当前: ${CYAN}${cur:-未设置}${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  echo -e "${WHITE}1. 生成/输入新 UUID${RESET}"
  echo -e "${WHITE}0. 返回${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  echo -ne "${GRAY}请输入选项: ${RESET}"
  read -r opt
  case "$opt" in
    1)
      echo -e "${WHITE}新 UUID（留空自动生成，回车确认）:${RESET}"
      read -r new_uuid
      if [ -z "$new_uuid" ]; then
        new_uuid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || python3 -c 'import uuid; print(uuid.uuid4())' 2>/dev/null || od -x /dev/urandom | head -1 | awk '{print $2$3"-"$4"-"$5"-"$6"-"$7$8$9}')
      fi
      echo -e "${YELLOW}⚠ 修改后将删除 reality-keys.txt 并重启服务${RESET}"
      echo -ne "${GRAY}确认修改为 $new_uuid 并重启? [y/N]: ${RESET}"
      read -r confirm
      if [ "$confirm" = "y" ] || [ "$confirm" = "Y" ]; then
        set_val UUID "$new_uuid"
        rm -f "$REALITY_KEY_FILE"
        do_restart
        echo -e "${GREEN}UUID 已更新${RESET}"
        press_any_key
      fi
      ;;
    0|*) return ;;
  esac
}

config_argo() {
  while true; do
    clear
    echo -e "${GREEN}======= Argo 隧道模式 =======${RESET}"
    local cur_domain cur_auth cur_port cur_disable cur_protocol cur_cf
    cur_domain=$(get_val ARGO_DOMAIN)
    cur_auth=$(get_val ARGO_AUTH)
    cur_port=$(get_val ARGO_PORT)
    cur_disable=$(get_val DISABLE_ARGO)
    cur_protocol=$(get_val ARGO_PROTOCOL)
    cur_cf=$(get_val CF_PREFER_HOST)

    if [ "$cur_disable" = "true" ]; then
      echo -e "${GRAY}当前模式: ${RED}已禁用${RESET}"
    elif [ -n "$cur_domain" ] && [ -n "$cur_auth" ]; then
      echo -e "${GRAY}当前模式: ${CYAN}固定隧道 ($cur_domain)${RESET}"
    else
      echo -e "${GRAY}当前模式: ${CYAN}临时隧道${RESET}"
    fi
    echo -e "${GRAY}连接协议: ${CYAN}${cur_protocol:-http2(默认)}${RESET}"
    echo -e "${GRAY}CF 优选:  ${CYAN}${cur_cf:-www.visa.com.tw(默认)}${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}1. 临时隧道${RESET}"
    echo -e "${WHITE}2. 固定隧道${RESET}"
    echo -e "${WHITE}3. 禁用 Argo${RESET}"
    echo -e "${WHITE}4. 切换连接协议 (http2/quic/auto)${RESET}"
    echo -e "${WHITE}5. 优选域名/IP (输入 0 恢复默认)${RESET}"
    echo -e "${WHITE}0. 返回${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -ne "${GRAY}请输入选项: ${RESET}"
    read -r opt
    case "$opt" in
      1)
        set_val ARGO_DOMAIN ""
        set_val ARGO_AUTH ""
        set_val DISABLE_ARGO ""
        do_restart
        press_any_key
        ;;
      2)
        echo -ne "${WHITE}ARGO_DOMAIN [当前: ${CYAN}${cur_domain:-空}${WHITE}]: ${RESET}"
        read -r new_domain
        echo -ne "${WHITE}ARGO_AUTH   [当前: ${CYAN}${cur_auth:0:12}...${WHITE}]: ${RESET}"
        read -r new_auth
        echo -ne "${WHITE}ARGO_PORT   [当前: ${CYAN}${cur_port:-8001}${WHITE}]: ${RESET}"
        read -r new_port
        set_val ARGO_DOMAIN "${new_domain:-$cur_domain}"
        set_val ARGO_AUTH "${new_auth:-$cur_auth}"
        set_val ARGO_PORT "${new_port:-${cur_port:-8001}}"
        set_val DISABLE_ARGO ""
        do_restart
        press_any_key
        ;;
      3)
        set_val DISABLE_ARGO "true"
        set_val ARGO_DOMAIN ""
        set_val ARGO_AUTH ""
        do_restart
        press_any_key
        ;;
      4)
        echo -e "${WHITE}1. http2 (默认推荐)  2. quic  3. auto${RESET}"
        read -p "选择: " popt
        case "$popt" in
          1) set_val ARGO_PROTOCOL "http2" ;;
          2) set_val ARGO_PROTOCOL "quic" ;;
          3) set_val ARGO_PROTOCOL "auto" ;;
        esac
        do_restart
        press_any_key
        ;;
      5)
        echo -ne "${WHITE}CF 优选域名/IP [当前: ${CYAN}${cur_cf:-www.visa.com.tw}${WHITE}] (输入 0 恢复默认): ${RESET}"
        read -r new_cf
        new_cf="$(echo "$new_cf" | tr -d '[:space:]')"
        [ "$new_cf" = "0" ] && new_cf=""
        set_val CF_PREFER_HOST "$new_cf"
        do_restart
        press_any_key
        ;;
      0) return ;;
    esac
  done
}

config_proto() {
  while true; do
    clear
    echo -e "${GREEN}======= 可选协议端口 =======${RESET}"
    local hy2 tuic reality reality_domain ss socks5 trojan anytls
    hy2=$(get_val HY2_PORT)
    tuic=$(get_val TUIC_PORT)
    reality=$(get_val REALITY_PORT)
    reality_domain=$(get_val REALITY_DOMAIN)
    ss=$(get_val SS_PORT)
    socks5=$(get_val SOCKS5_PORT)
    trojan=$(get_val TROJAN_PORT)
    anytls=$(get_val ANYTLS_PORT)

    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}1. Hysteria2       (UDP)      [${CYAN}${hy2:-未启用}${WHITE}]${RESET}"
    echo -e "${WHITE}2. TUIC            (UDP)      [${CYAN}${tuic:-未启用}${WHITE}]${RESET}"
    echo -e "${WHITE}3. VLESS Reality   (TCP)      [${CYAN}${reality:-未启用}${WHITE}]${RESET}"
    echo -e "${WHITE}4. Reality 伪装域名           [${CYAN}${reality_domain:-www.iij.ad.jp}${WHITE}]${RESET}"
    echo -e "${WHITE}5. Shadowsocks     (TCP)      [${CYAN}${ss:-未启用}${WHITE}]${RESET}"
    echo -e "${WHITE}6. SOCKS5          (TCP/UDP)  [${CYAN}${socks5:-未启用}${WHITE}]${RESET}"
    echo -e "${WHITE}7. Trojan          (TCP)      [${CYAN}${trojan:-未启用}${WHITE}]${RESET}"
    echo -e "${WHITE}8. AnyTLS          (TCP)      [${CYAN}${anytls:-未启用}${WHITE}]${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}0. 确认并重启${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -ne "${GRAY}请输入选项: ${RESET}"
    read -r opt

    _set_port() {
      local key="$1" cur="$2" proto="$3"
      echo -ne "${GRAY}${key}（留空禁用）[当前: ${CYAN}${cur:-未启用}${GRAY}]: ${RESET}"
      read -r val
      val="$(echo "$val" | tr -d '[:space:]')"
      set_val "$key" "$val"
      echo -e "${GREEN}已更新${RESET}"
      sleep 1
    }

    case "$opt" in
      1) _set_port HY2_PORT     "$hy2"     "Hysteria2" ;;
      2) _set_port TUIC_PORT    "$tuic"    "TUIC" ;;
      3) _set_port REALITY_PORT "$reality" "VLESS Reality" ;;
      4)
        echo -ne "${GRAY}REALITY_DOMAIN [当前: ${CYAN}${reality_domain:-www.iij.ad.jp}${GRAY}]: ${RESET}"
        read -r val
        val="$(echo "$val" | tr -d '[:space:]')"
        [ -n "$val" ] && { set_val REALITY_DOMAIN "$val"; rm -f "$REALITY_KEY_FILE"; }
        ;;
      5) _set_port SS_PORT     "$ss"     "Shadowsocks" ;;
      6) _set_port SOCKS5_PORT "$socks5" "SOCKS5" ;;
      7) _set_port TROJAN_PORT "$trojan" "Trojan" ;;
      8) _set_port ANYTLS_PORT "$anytls" "AnyTLS" ;;
      0) do_restart; return ;;
    esac
  done
}

_list_domain_certs() {
  [ -d "$DOMAIN_CERT_DIR" ] || return 0
  for d in "$DOMAIN_CERT_DIR"/*/; do
    [ -d "$d" ] || continue
    local dom
    dom="$(basename "$d")"
    [ -f "$d/cert.pem" ] && [ -f "$d/key.pem" ] && echo "$dom"
  done
}

config_cert_bind() {
  while true; do
    clear
    echo -e "${GREEN}======= 协议证书绑定 =======${RESET}"
    local avail
    avail="$(_list_domain_certs)"
    if [ -z "$avail" ]; then
      echo -e "${YELLOW}还没有已签发的域名证书，请先到主菜单「8. 域名证书」申请${RESET}"
      press_any_key; return
    fi
    local _s_dom _h_dom _t_dom _tr_dom _a_dom
    _s_dom="$(get_val SERVER_DOMAIN)"
    _h_dom="$(get_val HY2_CERT_DOMAIN)"
    _t_dom="$(get_val TUIC_CERT_DOMAIN)"
    _tr_dom="$(get_val TROJAN_CERT_DOMAIN)"
    _a_dom="$(get_val ANYTLS_CERT_DOMAIN)"
    echo -e "${GRAY}可用域名证书: ${CYAN}$(echo "$avail" | tr '\n' ' ')${RESET}"
    echo -e "${GRAY}当前连接域名: ${CYAN}${_s_dom:-使用公网IP}${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}1. Hysteria2  [${CYAN}${_h_dom:-自签}${WHITE}]${RESET}"
    echo -e "${WHITE}2. TUIC       [${CYAN}${_t_dom:-自签}${WHITE}]${RESET}"
    echo -e "${WHITE}3. Trojan     [${CYAN}${_tr_dom:-自签}${WHITE}]${RESET}"
    echo -e "${WHITE}4. AnyTLS     [${CYAN}${_a_dom:-自签}${WHITE}]${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}5. 一键应用域名到全部协议并设为连接域名${RESET}"
    echo -e "${WHITE}6. 一键恢复全部自签证书与公网 IP${RESET}"
    echo -e "${WHITE}0. 返回${RESET}"
    read -p "选择: " popt
    case "$popt" in
      1)
        echo -ne "${WHITE}输入 Hysteria2 绑定的域名 (输入 0 恢复自签): ${RESET}"
        read -r dopt
        [ "$dopt" = "0" ] && set_val HY2_CERT_DOMAIN "" || { [ -n "$dopt" ] && set_val HY2_CERT_DOMAIN "$dopt"; }
        do_restart; press_any_key ;;
      2)
        echo -ne "${WHITE}输入 TUIC 绑定的域名 (输入 0 恢复自签): ${RESET}"
        read -r dopt
        [ "$dopt" = "0" ] && set_val TUIC_CERT_DOMAIN "" || { [ -n "$dopt" ] && set_val TUIC_CERT_DOMAIN "$dopt"; }
        do_restart; press_any_key ;;
      3)
        echo -ne "${WHITE}输入 Trojan 绑定的域名 (输入 0 恢复自签): ${RESET}"
        read -r dopt
        [ "$dopt" = "0" ] && set_val TROJAN_CERT_DOMAIN "" || { [ -n "$dopt" ] && set_val TROJAN_CERT_DOMAIN "$dopt"; }
        do_restart; press_any_key ;;
      4)
        echo -ne "${WHITE}输入 AnyTLS 绑定的域名 (输入 0 恢复自签): ${RESET}"
        read -r dopt
        [ "$dopt" = "0" ] && set_val ANYTLS_CERT_DOMAIN "" || { [ -n "$dopt" ] && set_val ANYTLS_CERT_DOMAIN "$dopt"; }
        do_restart; press_any_key ;;
      5)
        echo -ne "${WHITE}输入要一键应用的域名: ${RESET}"
        read -r dopt
        dopt="$(echo "$dopt" | tr -d '[:space:]')"
        if [ -n "$dopt" ]; then
          apply_domain_to_all_protos "$dopt"
        fi
        press_any_key ;;
      6)
        set_val SERVER_DOMAIN ""
        set_val HY2_CERT_DOMAIN ""
        set_val TUIC_CERT_DOMAIN ""
        set_val TROJAN_CERT_DOMAIN ""
        set_val ANYTLS_CERT_DOMAIN ""
        echo -e "${GREEN}已恢复全部自签证书与公网 IP 连接模式！${RESET}"
        do_restart; press_any_key ;;
      0) return ;;
      *) continue ;;
    esac
  done
}

config_extraports() {
  clear
  echo -e "${GREEN}======= 多端口管理 =======${RESET}"
  local hy2 tuic cur_hy2_extra cur_tuic_extra
  hy2=$(get_val HY2_PORT); tuic=$(get_val TUIC_PORT)
  if [ -z "$hy2" ] && [ -z "$tuic" ]; then
    echo -e "${YELLOW}当前没有已启用的 HY2/TUIC，请先在「修改协议端口」里开启${RESET}"
    press_any_key; return
  fi
  cur_hy2_extra="$(get_val HY2_EXTRA_PORTS)"
  cur_tuic_extra="$(get_val TUIC_EXTRA_PORTS)"
  echo -e "${GRAY}Hysteria2 额外端口: ${CYAN}${cur_hy2_extra:-未配置}${RESET}"
  echo -e "${GRAY}TUIC      额外端口: ${CYAN}${cur_tuic_extra:-未配置}${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  echo -e "${WHITE}1. 设置 Hysteria2 额外端口${RESET}"
  echo -e "${WHITE}2. 设置 TUIC 额外端口${RESET}"
  echo -e "${WHITE}0. 返回${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  echo -ne "${GRAY}请输入选项: ${RESET}"
  read -r opt
  case "$opt" in
    1)
      if [ -n "$hy2" ]; then
        echo -ne "Hysteria2 额外端口(逗号分隔，留空清除)[当前: ${cur_hy2_extra:-未配置}]: "
        read -r val; set_val HY2_EXTRA_PORTS "$val"
        do_restart; press_any_key
      else
        echo -e "${YELLOW}当前未启用 Hysteria2 主端口${RESET}"
        press_any_key
      fi
      ;;
    2)
      if [ -n "$tuic" ]; then
        echo -ne "TUIC 额外端口(逗号分隔，留空清除)[当前: ${cur_tuic_extra:-未配置}]: "
        read -r val2; set_val TUIC_EXTRA_PORTS "$val2"
        do_restart; press_any_key
      else
        echo -e "${YELLOW}当前未启用 TUIC 主端口${RESET}"
        press_any_key
      fi
      ;;
    0|*) return ;;
  esac
}

config_hop() {
  clear
  echo -e "${GREEN}======= 端口跳跃 =======${RESET}"
  echo -e "${YELLOW}提示: 需 root 权限 + nftables/iptables${RESET}"
  local hy2 tuic cur_hy2_hop cur_tuic_hop
  hy2=$(get_val HY2_PORT); tuic=$(get_val TUIC_PORT)
  if [ -z "$hy2" ] && [ -z "$tuic" ]; then
    echo -e "${YELLOW}当前没有已启用的 HY2/TUIC，请先在「修改协议端口」里开启${RESET}"
    press_any_key; return
  fi
  cur_hy2_hop="$(get_val HY2_HOP_RANGE)"
  cur_tuic_hop="$(get_val TUIC_HOP_RANGE)"
  echo -e "${GRAY}Hysteria2 跳跃范围: ${CYAN}${cur_hy2_hop:-未配置}${RESET}"
  echo -e "${GRAY}TUIC      跳跃范围: ${CYAN}${cur_tuic_hop:-未配置}${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  echo -e "${WHITE}1. 设置 Hysteria2 跳跃范围${RESET}"
  echo -e "${WHITE}2. 设置 TUIC 跳跃范围${RESET}"
  echo -e "${WHITE}0. 返回${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  echo -ne "${GRAY}请输入选项: ${RESET}"
  read -r opt
  case "$opt" in
    1)
      if [ -n "$hy2" ]; then
        echo -ne "Hysteria2 范围(如 20000-30000)[当前: ${cur_hy2_hop:-未配置}]: "
        read -r val; set_val HY2_HOP_RANGE "$val"
        do_restart; press_any_key
      else
        echo -e "${YELLOW}当前未启用 Hysteria2 主端口${RESET}"
        press_any_key
      fi
      ;;
    2)
      if [ -n "$tuic" ]; then
        echo -ne "TUIC 范围(如 20000-30000)[当前: ${cur_tuic_hop:-未配置}]: "
        read -r val2; set_val TUIC_HOP_RANGE "$val2"
        do_restart; press_any_key
      else
        echo -e "${YELLOW}当前未启用 TUIC 主端口${RESET}"
        press_any_key
      fi
      ;;
    0|*) return ;;
  esac
}

config_komari() {
  clear
  echo -e "${GREEN}======= Komari 探针 =======${RESET}"
  local cur_dom cur_tk
  cur_dom=$(get_val KOMARI_DOMAIN)
  [ -z "$cur_dom" ] && cur_dom=$(get_val KOMARI_ENDPOINT)
  cur_tk=$(get_val KOMARI_TOKEN)
  echo -e "当前: 服务端=[${CYAN}${cur_dom:-未启用}${RESET}] Token=[${CYAN}${cur_tk:+已配置}${RESET}]"
  echo -e "${WHITE}1. 修改配置  2. 禁用监控  3. 立即启动/重启探针  4. 查看探针日志  0. 返回${RESET}"
  read -p "请选择: " opt
  case "$opt" in
    1)
      read -p "Komari 服务端地址 (如 https://komari.example.com 或 http://IP:25774): " new_dom
      read -p "Komari 探针密钥 Token: " new_tk
      if [ -n "$new_dom" ] && [ -n "$new_tk" ]; then
        new_dom="$(format_komari_endpoint "$new_dom")"
        set_val KOMARI_DOMAIN "$new_dom"
        set_val KOMARI_ENDPOINT ""
        set_val KOMARI_TOKEN "$new_tk"
        download_komari || true
        do_restart
        sleep 2
        if pgrep -x "komari-agent" >/dev/null 2>&1; then
          echo -e "${GREEN}Komari 探针已成功运行！${RESET}"
        else
          echo -e "${YELLOW}探针已启动，如未常驻请选择 4 查看探针最新日志排查服务端连通性${RESET}"
        fi
      fi
      ;;
    2)
      set_val KOMARI_DOMAIN ""
      set_val KOMARI_ENDPOINT ""
      set_val KOMARI_TOKEN ""
      pkill -x "komari-agent" 2>/dev/null || true
      do_restart
      ;;
    3)
      if [ -z "$cur_dom" ] || [ -z "$cur_tk" ]; then
        echo -e "${RED}请先选择 1 配置服务端与 Token${RESET}"
      else
        echo -e "${YELLOW}正在检查探针组件并启动...${RESET}"
        download_komari || true
        do_restart
        sleep 2
        if pgrep -x "komari-agent" >/dev/null 2>&1; then
          echo -e "${GREEN}Komari 探针已成功运行！${RESET}"
        else
          echo -e "${YELLOW}探针已启动，如未常驻请选择 4 查看探针最新日志排查服务端连通性${RESET}"
        fi
      fi
      ;;
    4)
      if [ -f "$KM_LOG" ]; then
        echo -e "${CYAN}=== 探针最新日志 ($KM_LOG) ===${RESET}"
        tail -n 30 "$KM_LOG"
      else
        echo -e "${RED}暂无探针日志文件 ($KM_LOG)${RESET}"
      fi
      ;;
  esac
  press_any_key
}

menu_update() {
  clear
  echo -e "${GREEN}======= 更新组件 =======${RESET}"
  if [ ! -x "$SB_BIN" ] && [ -x "$HOME_DIR/sb-bin/singbox/sing-box" ]; then
    BIN_DIR="$HOME_DIR/sb-bin"
    SB_DIR="$BIN_DIR/singbox"
    SB_BIN="$SB_DIR/sing-box"
    TURN2SOCKS_BIN="$BIN_DIR/turn2socks"
  fi
  local cur_raw cur_ver="未安装"
  cur_raw="$("$SB_BIN" version 2>/dev/null | head -1 | awk '{print $3}')"
  [ -n "$cur_raw" ] && cur_ver="v${cur_raw#v}"
  local t2s_ver="未安装"
  if [ -x "$TURN2SOCKS_BIN" ]; then
    local _t2s_raw
    _t2s_raw="$("$TURN2SOCKS_BIN" -v 2>/dev/null | head -1 | awk '{print $2}')"
    t2s_ver="${_t2s_raw:-已安装}"
  fi
  echo -e "sing-box   当前版本: ${CYAN}${cur_ver}${RESET}"
  echo -e "turn2socks 当前版本: ${CYAN}${t2s_ver}${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  echo -e "${WHITE}1. 安装 sing-box 稳定版${RESET}"
  echo -e "${WHITE}2. 升级 sing-box 最新版${RESET}"
  echo -e "${WHITE}3. 更新 turn2socks${RESET}"
  echo -e "${WHITE}0. 取消${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  local up_opt
  read -p "请选择: " up_opt
  case "$up_opt" in
    1)
      echo -e "${YELLOW}正在安装 sing-box 稳定版 (${SB_STABLE_VER})...${RESET}"
      if download_singbox "$SB_STABLE_VER"; then
        do_restart
      else
        echo -e "${RED}安装失败${RESET}"
      fi
      ;;
    2)
      echo -e "${YELLOW}正在检查 GitHub 最新版本...${RESET}"
      nat64_enable_temp
      local latest_ver
      latest_ver=$(curl -sL --max-time 10 "https://api.github.com/repos/SagerNet/sing-box/releases/latest" \
        | grep '"tag_name"' | sed 's/.*"tag_name": *"v\([^"]*\)".*/\1/' | head -1)
      nat64_restore_temp
      if [ -z "$latest_ver" ]; then
        echo -e "${RED}获取最新版本号失败，请检查网络连接${RESET}"
      else
        echo -e "检测到 GitHub 最新版本: ${GREEN}v${latest_ver}${RESET}"
        read -p "确认下载并覆盖安装最新版? [y/N]: " confirm
        if [ "$confirm" = "y" ] || [ "$confirm" = "Y" ]; then
          if download_singbox "v${latest_ver}"; then
            do_restart
          else
            echo -e "${RED}升级失败，请检查网络后重试${RESET}"
          fi
        fi
      fi
      ;;
    3)
      echo -e "${YELLOW}正在拉取最新 turn2socks...${RESET}"
      if download_turn2socks force; then
        local _out_type=""
        [ -f "$OUTBOUND_FILE" ] && _out_type="$(grep '^TYPE=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
        if [ "$_out_type" = "turn" ]; then
          echo -e "${GREEN}turn2socks 更新成功，正在重启服务生效...${RESET}"
          do_restart
        else
          echo -e "${GREEN}turn2socks 更新成功！${RESET}"
        fi
      else
        echo -e "${RED}turn2socks 更新失败，请检查网络连接${RESET}"
      fi
      ;;
    *)
      return
      ;;
  esac
  press_any_key
}

prompt_route_mode() {
  echo -e "${GRAY}--------------------------------${RESET}" >&2
  echo -e "请选择分流模式:" >&2
  echo -e "${WHITE}1. 全局代理${RESET}" >&2
  echo -e "${WHITE}2. 智能分流${RESET}" >&2
  echo -e "${GRAY}--------------------------------${RESET}" >&2
  local rm_opt
  read -p "选项 [默认 1]: " rm_opt
  if [ "$rm_opt" = "2" ]; then
    printf 'split'
  else
    printf 'global'
  fi
}

setup_warp_outbound() {
  clear
  echo -e "${GREEN}======= 设置 WARP 出口 =======${RESET}"
  local need_reg=1
  if [ -f "$WARP_CONF" ]; then
    local old_v4 old_v6
    old_v4="$(grep '^IPV4=' "$WARP_CONF" 2>/dev/null | cut -d'=' -f2-)"
    old_v4="${old_v4%:*}"
    case "$old_v4" in
      162.159.*|"") old_v4="172.16.0.2" ;;
    esac
    old_v6="$(grep '^IPV6=' "$WARP_CONF" 2>/dev/null | cut -d'=' -f2-)"
    old_v6="${old_v6%%/*}"
    old_v6="${old_v6#\[}"
    old_v6="${old_v6%%\]*}"
    echo -e "检测到已保存的 WARP 凭据 (IPv4: ${CYAN}${old_v4:-未知}${RESET}, IPv6: ${CYAN}${old_v6:-未知}${RESET})"
    echo -e "${WHITE}1. 使用已保存凭据  2. 重新注册生成新账号  0. 取消${RESET}"
    read -p "选项 [默认 1]: " warp_opt
    warp_opt="${warp_opt:-1}"
    case "$warp_opt" in
      1) need_reg=0 ;;
      2) need_reg=1 ;;
      *) return ;;
    esac
  fi

  if [ "$need_reg" = "1" ]; then
    echo -e "${YELLOW}正在生成 WireGuard 密钥对...${RESET}"
    [ -x "$SB_BIN" ] || download_singbox || { warn "sing-box 二进制未就绪，无法生成密钥"; return 1; }
    local keypair priv_key pub_key
    keypair="$("$SB_BIN" generate wg-keypair 2>/dev/null || true)"
    priv_key="$(echo "$keypair" | grep -i 'PrivateKey:' | head -1 | awk '{print $2}')"
    pub_key="$(echo "$keypair" | grep -i 'PublicKey:' | head -1 | awk '{print $2}')"

    if [ -z "$priv_key" ] || [ -z "$pub_key" ]; then
      warn "自动生成密钥失败，请手动输入："
      read -p "WireGuard 私钥 (PrivateKey): " priv_key
      read -p "WireGuard 公钥 (PublicKey): " pub_key
    fi
    [ -z "$priv_key" ] || [ -z "$pub_key" ] && { warn "私钥或公钥为空，操作取消"; return 1; }

    echo -e "${YELLOW}正在向 Cloudflare 官方 API 注册设备凭据...${RESET}"
    local reg_url="https://api.cloudflareclient.com/v0a2158/reg"
    local tos
    tos="$(date -u +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)"
    local post_data
    post_data="{\"key\":\"${pub_key}\",\"install_id\":\"\",\"fcm_token\":\"\",\"tos\":\"${tos}\",\"model\":\"PC\",\"type\":\"Android\",\"locale\":\"zh_CN\"}"
    local resp
    if command -v curl >/dev/null 2>&1; then
      resp="$(curl -s -X POST "$reg_url" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "User-Agent: okhttp/3.12.1" \
        -d "$post_data" 2>/dev/null || true)"
    else
      resp="$(wget -q -O- --header="Content-Type: application/json; charset=UTF-8" \
        --header="User-Agent: okhttp/3.12.1" \
        --post-data="$post_data" "$reg_url" 2>/dev/null || true)"
    fi

    local v4="172.16.0.2"
    local v6 peer_pub client_id
    peer_pub="$(echo "$resp" | grep -o '"public_key": *"[^"]*"' | head -1 | cut -d'"' -f4)"
    client_id="$(echo "$resp" | grep -o '"client_id": *"[^"]*"' | head -1 | cut -d'"' -f4)"

    if [ -z "$peer_pub" ]; then
      warn "Cloudflare API 注册失败，返回内容："
      echo "$resp" | head -n 5
      return 1
    fi

    v6="$(echo "$resp" | grep -o '"v6": *"[^"]*"' | tail -1 | cut -d'"' -f4)"
    v6="${v6%%/*}"
    v6="${v6#\[}"
    v6="${v6%%\]*}"
    case "$v6" in
      2606:4700:d0*) v6="" ;;
    esac
    if [ -n "$v6" ]; then
      case "$v6" in
        *::*) ;;
        *:*:*:*:*:*:*:*) ;;
        *) v6="" ;;
      esac
    fi

    local reserved="0, 0, 0"
    if [ -n "$client_id" ]; then
      local _dec=""
      if command -v python3 >/dev/null 2>&1; then
        _dec="$(python3 -c "import base64,sys; b=base64.b64decode(sys.argv[1]); print(f'{b[0]}, {b[1]}, {b[2]}')" "$client_id" 2>/dev/null || true)"
      fi
      if [ -z "$_dec" ]; then
        _dec="$(printf '%s' "$client_id" | base64 -d 2>/dev/null | head -c 3 | od -An -vtu1 2>/dev/null | awk '{if (NF>=3) print $1", "$2", "$3; else if (NF==2) print $1", "$2", 0"; else if (NF==1) print $1", 0, 0"}')"
      fi
      case "$_dec" in
        [0-9]*,*[0-9]*,*[0-9]*) reserved="$_dec" ;;
      esac
    fi

    cat > "$WARP_CONF" << EOF
PRIV_KEY=${priv_key}
PEER_PUB_KEY=${peer_pub:-bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=}
IPV4=${v4}
IPV6=${v6}
RESERVED=${reserved}
ENDPOINT=engage.cloudflareclient.com:2408
EOF
    chmod 600 "$WARP_CONF"
    echo -e "${GREEN}WARP 凭据生成成功！${RESET} (分配 IPv4: ${CYAN}${v4}${RESET}, IPv6: ${CYAN}${v6:-无}${RESET})"
  fi

  local rmode
  rmode="$(prompt_route_mode)"
  stop_turn2socks 2>/dev/null || true
  cat > "$OUTBOUND_FILE" << EOF
TYPE=warp
ADDR=engage.cloudflareclient.com
PORT=2408
ROUTE_MODE=${rmode}
EOF
  chmod 600 "$OUTBOUND_FILE"
  echo -e "${GREEN}WARP 出口配置已保存，正在重启服务生效...${RESET}"
  do_restart
}

menu_outbound() {
  clear
  echo -e "${GREEN}======= 出口设置 =======${RESET}"
  local cur_type cur_addr cur_port cur_rmode
  cur_type=$(grep '^TYPE=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)
  cur_addr=$(grep '^ADDR=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)
  cur_port=$(grep '^PORT=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)
  cur_rmode=$(grep '^ROUTE_MODE=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)
  local mode_desc="全局代理"
  [ "$cur_rmode" = "split" ] && mode_desc="智能分流"
  if [ -n "$cur_type" ]; then
    echo -e "当前出口: ${CYAN}${cur_type}${RESET} -> ${CYAN}${cur_addr}:${cur_port}${RESET} [模式: ${GREEN}${mode_desc}${RESET}]"
  else
    echo -e "当前出口: ${CYAN}直连 (默认)${RESET}"
  fi
  echo -e "${GRAY}--------------------------------${RESET}"
  echo -e "${WHITE}1. 设置 SOCKS5 出口${RESET}"
  echo -e "${WHITE}2. 设置 HTTP 出口${RESET}"
  echo -e "${WHITE}3. 设置 HTTPS 出口${RESET}"
  echo -e "${WHITE}4. 设置 TURN 出口${RESET}"
  echo -e "${WHITE}5. 设置 WARP 出口${RESET}"
  echo -e "${WHITE}6. 分流模式${RESET}"
  echo -e "${WHITE}7. 恢复直连${RESET}"
  echo -e "${WHITE}0. 返回${RESET}"
  echo -e "${GRAY}--------------------------------${RESET}"
  read -p "选项: " opt
  case "$opt" in
    1|2)
      local t="socks"
      [ "$opt" = "2" ] && t="http"
      read -p "服务器地址: " a
      a="${a#http://}"; a="${a#https://}"; a="${a#socks5://}"; a="${a%%/*}"
      read -p "服务器端口: " p
      case "$p" in ''|*[!0-9]*) p="" ;; esac
      if [ -n "$p" ] && { [ "$p" -lt 1 ] 2>/dev/null || [ "$p" -gt 65535 ] 2>/dev/null; }; then p=""; fi
      read -p "用户名（留空无认证）: " u
      local pass=""
      [ -n "$u" ] && read -p "密码: " pass
      if [ -n "$a" ] && [ -n "$p" ]; then
        local rmode
        rmode="$(prompt_route_mode)"
        stop_turn2socks 2>/dev/null || true
        cat > "$OUTBOUND_FILE" << EOF
TYPE=${t}
ADDR=${a}
PORT=${p}
USER=${u}
PASS=${pass}
ROUTE_MODE=${rmode}
EOF
        chmod 600 "$OUTBOUND_FILE"
        do_restart
      else
        warn "服务器地址或端口无效，已取消"
      fi
      ;;
    3)
      read -p "HTTPS 代理服务器地址（域名或 IP）: " a
      a="${a#https://}"; a="${a#http://}"; a="${a%%/*}"
      read -p "服务器端口 [默认 443]: " p
      p="${p:-443}"
      case "$p" in ''|*[!0-9]*) p=443 ;; esac
      [ "$p" -lt 1 ] 2>/dev/null || [ "$p" -gt 65535 ] 2>/dev/null && p=443
      read -p "用户名（留空无认证）: " u
      local pass=""
      [ -n "$u" ] && read -p "密码: " pass
      read -p "TLS SNI 域名（留空默认同服务器地址）: " sni
      read -p "是否跳过 TLS 证书校验（自签证书选 y）[y/N]: " insec_ans
      local insec_bool="false"
      case "$insec_ans" in y|Y|yes|YES) insec_bool="true" ;; esac
      if [ -n "$a" ] && [ -n "$p" ]; then
        local rmode
        rmode="$(prompt_route_mode)"
        stop_turn2socks 2>/dev/null || true
        cat > "$OUTBOUND_FILE" << EOF
TYPE=https
ADDR=${a}
PORT=${p}
USER=${u}
PASS=${pass}
SNI=${sni}
INSECURE=${insec_bool}
ROUTE_MODE=${rmode}
EOF
        chmod 600 "$OUTBOUND_FILE"
        echo -e "${GREEN}HTTPS 出口配置已保存，正在重启服务生效...${RESET}"
        do_restart
      else
        warn "服务器地址无效，已取消"
      fi
      ;;
    4)
      read -p "TURN 服务器地址: " a
      read -p "TURN 服务器端口 [默认 3478]: " p
      p="${p:-3478}"
      case "$p" in ''|*[!0-9]*) p=3478 ;; esac
      [ "$p" -lt 1 ] 2>/dev/null || [ "$p" -gt 65535 ] 2>/dev/null && p=3478
      read -p "用户名（留空无认证）: " u
      local pass=""
      [ -n "$u" ] && read -p "密码: " pass
      read -p "本地转接监听端口 [默认 10808]: " lp
      lp="${lp:-10808}"
      case "$lp" in ''|*[!0-9]*) lp=10808 ;; esac
      [ "$lp" -lt 1 ] 2>/dev/null || [ "$lp" -gt 65535 ] 2>/dev/null && lp=10808
      if [ -n "$a" ] && [ -n "$p" ]; then
        local rmode
        rmode="$(prompt_route_mode)"
        cat > "$OUTBOUND_FILE" << EOF
TYPE=turn
ADDR=${a}
PORT=${p}
USER=${u}
PASS=${pass}
LOCAL_PORT=${lp}
ROUTE_MODE=${rmode}
EOF
        chmod 600 "$OUTBOUND_FILE"
        echo -e "${GREEN}TURN 出口配置已保存，正在重启服务生效...${RESET}"
        do_restart
      fi
      ;;
    5)
      setup_warp_outbound
      ;;
    6)
      if [ ! -f "$OUTBOUND_FILE" ]; then
        warn "当前未设置任何出口，无法切换分流模式"
      else
        local new_mode
        new_mode="$(prompt_route_mode)"
        if grep -q '^ROUTE_MODE=' "$OUTBOUND_FILE" 2>/dev/null; then
          sed -i "s/^ROUTE_MODE=.*/ROUTE_MODE=${new_mode}/" "$OUTBOUND_FILE"
        else
          echo "ROUTE_MODE=${new_mode}" >> "$OUTBOUND_FILE"
        fi
        local m_name="全局代理"
        [ "$new_mode" = "split" ] && m_name="智能分流"
        echo -e "${GREEN}分流模式已切换为: ${m_name}，正在重启服务生效...${RESET}"
        do_restart
      fi
      ;;
    7)
      rm -f "$OUTBOUND_FILE"
      stop_turn2socks 2>/dev/null || true
      do_restart
      ;;
    0) return ;;
  esac
  press_any_key
}

apply_domain_to_all_protos() {
  local dom="$1"
  [ -z "$dom" ] && return
  set_val SERVER_DOMAIN "$dom"
  set_val HY2_CERT_DOMAIN "$dom"
  set_val TUIC_CERT_DOMAIN "$dom"
  set_val TROJAN_CERT_DOMAIN "$dom"
  set_val ANYTLS_CERT_DOMAIN "$dom"
  echo -e "${GREEN}已将 ${CYAN}${dom}${GREEN} 设为全局连接域名，并绑定至全部直连协议！${RESET}"
  do_restart
}

ensure_acme() {
  [ -x "$ACME_HOME/acme.sh" ] && return 0
  echo -e "${YELLOW}正在安装 acme.sh...${RESET}"
  mkdir -p "$STATE_DIR"
  local tmp_acme="$STATE_DIR/acme-install-$$"
  rm -rf "$tmp_acme" && mkdir -p "$tmp_acme"
  if ! dl "https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh" "$tmp_acme/acme.sh" false; then
    warn "下载 acme.sh 失败，请检查网络连接"
    rm -rf "$tmp_acme"
    return 1
  fi
  chmod +x "$tmp_acme/acme.sh"
  ensure_cron || true
  local _has_cron=1
  command -v crontab >/dev/null 2>&1 || _has_cron=0
  if [ "$_has_cron" = "1" ]; then
    (cd "$tmp_acme" && ./acme.sh --install --home "$ACME_HOME" >/dev/null 2>&1)
  else
    echo -e "${YELLOW}未检测到 crontab，跳过系统级续期定时任务${RESET}"
    (cd "$tmp_acme" && ./acme.sh --install --home "$ACME_HOME" --force >/dev/null 2>&1)
  fi
  rm -rf "$tmp_acme"
  if [ -x "$ACME_HOME/acme.sh" ]; then
    [ "$_has_cron" = "0" ] && echo -e "${YELLOW}⚠ 没有系统级自动续期，已启用看门狗常驻进程内每日检查作为兜底${RESET}"
    return 0
  fi
  return 1
}

_valid_cert_domain() {
  case "$1" in
    ''|.|..|-*|*/*|*..*|*[^a-zA-Z0-9._-]*) return 1 ;;
    *) return 0 ;;
  esac
}

menu_domain_cert() {
  while true; do
    clear
    echo -e "${GREEN}======= 域名证书 (acme.sh) =======${RESET}"
    local certs _s_dom
    certs="$(_list_domain_certs)"
    _s_dom="$(get_val SERVER_DOMAIN)"
    echo -e "${GRAY}已签发/导入证书:${RESET} ${CYAN}${certs:-无}${RESET}"
    echo -e "${GRAY}当前连接域名:${RESET}   ${CYAN}${_s_dom:-使用公网IP}${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    echo -e "${WHITE}1. 申请域名证书${RESET}"
    echo -e "${WHITE}2. 导入已有证书${RESET}"
    echo -e "${WHITE}3. 续期指定证书${RESET}"
    echo -e "${WHITE}4. 删除域名证书${RESET}"
    echo -e "${WHITE}0. 返回${RESET}"
    echo -e "${GRAY}--------------------------------${RESET}"
    read -p "选项: " opt
    case "$opt" in
      1)
        ensure_acme || { warn "acme.sh 初始化失败"; press_any_key; continue; }
        read -p "域名（需已解析到本机 IP，80 端口可用）: " domain
        domain="$(echo "$domain" | tr -d '[:space:]')"
        if ! _valid_cert_domain "$domain"; then
          warn "域名格式不合法或为空，已取消操作"
          press_any_key
          continue
        fi
        mkdir -p "$DOMAIN_CERT_DIR/$domain"
        "$ACME_HOME/acme.sh" --home "$ACME_HOME" --register-account -m "admin@${domain}" --server letsencrypt >/dev/null 2>&1 || true
        if "$ACME_HOME/acme.sh" --home "$ACME_HOME" --issue -d "$domain" --standalone --httpport 80 --server letsencrypt --force; then
          "$ACME_HOME/acme.sh" --home "$ACME_HOME" --install-cert -d "$domain" \
            --key-file "$DOMAIN_CERT_DIR/$domain/key.pem" \
            --fullchain-file "$DOMAIN_CERT_DIR/$domain/cert.pem" \
            --reloadcmd "pkill -f 'sing-box run' 2>/dev/null || true" >/dev/null 2>&1
          chmod 600 "$DOMAIN_CERT_DIR/$domain/key.pem" 2>/dev/null || true
          echo -e "${GREEN}证书申请成功！${RESET}"
          echo -ne "${YELLOW}是否将此域名一键应用到全部直连协议（连接地址替换为域名并绑定证书）？[Y/n]: ${RESET}"
          read -r _apply_all
          case "$_apply_all" in
            n|N) ;;
            *) apply_domain_to_all_protos "$domain" ;;
          esac
        else
          echo -e "${RED}申请失败，请确认域名解析及 80 端口未被占用${RESET}"
          rm -rf "$DOMAIN_CERT_DIR/$domain"
        fi
        press_any_key
        ;;
      2)
        read -p "域名标识: " domain
        domain="$(echo "$domain" | tr -d '[:space:]')"
        if ! _valid_cert_domain "$domain"; then
          warn "域名标识格式不合法或为空，已取消操作"
          press_any_key
          continue
        fi
        read -p "cert.pem 绝对路径: " cpath
        read -p "key.pem 绝对路径: " kpath
        if [ -f "$cpath" ] && [ -f "$kpath" ]; then
          mkdir -p "$DOMAIN_CERT_DIR/$domain"
          cp "$cpath" "$DOMAIN_CERT_DIR/$domain/cert.pem"
          cp "$kpath" "$DOMAIN_CERT_DIR/$domain/key.pem"
          chmod 600 "$DOMAIN_CERT_DIR/$domain/key.pem"
          echo -e "${GREEN}证书导入成功！${RESET}"
          echo -ne "${YELLOW}是否将此域名一键应用到全部直连协议（连接地址替换为域名并绑定证书）？[Y/n]: ${RESET}"
          read -r _apply_all
          case "$_apply_all" in
            n|N) ;;
            *) apply_domain_to_all_protos "$domain" ;;
          esac
        fi
        press_any_key
        ;;
      3)
        read -p "要续期的域名: " domain
        domain="$(echo "$domain" | tr -d '[:space:]')"
        if ! _valid_cert_domain "$domain"; then
          warn "域名格式不合法或为空，已取消操作"
          press_any_key
          continue
        fi
        if [ ! -d "$DOMAIN_CERT_DIR/$domain" ]; then
          warn "未找到域名 ${domain} 的本地证书目录"
          press_any_key
          continue
        fi
        if [ -x "$ACME_HOME/acme.sh" ]; then
          echo -e "${YELLOW}正在续期证书...${RESET}"
          if "$ACME_HOME/acme.sh" --home "$ACME_HOME" --renew -d "$domain" --force --standalone --httpport 80; then
            "$ACME_HOME/acme.sh" --home "$ACME_HOME" --install-cert -d "$domain" \
              --key-file "$DOMAIN_CERT_DIR/$domain/key.pem" \
              --fullchain-file "$DOMAIN_CERT_DIR/$domain/cert.pem" \
              --reloadcmd "pkill -f 'sing-box run' 2>/dev/null || true" >/dev/null 2>&1
            chmod 600 "$DOMAIN_CERT_DIR/$domain/key.pem" 2>/dev/null || true
            echo -e "${GREEN}证书续期并同步更新成功！${RESET}"
            do_restart
          else
            echo -e "${RED}续期失败，请确认 80 端口未被其他服务占用${RESET}"
          fi
        else
          warn "未检测到 acme.sh 工具，无法续期"
        fi
        press_any_key
        ;;
      4)
        read -p "要删除的域名: " domain
        domain="$(echo "$domain" | tr -d '[:space:]')"
        if ! _valid_cert_domain "$domain"; then
          warn "域名格式不合法或为空，已取消删除"
          press_any_key
          continue
        fi
        if [ ! -d "$DOMAIN_CERT_DIR/$domain" ]; then
          warn "未找到域名 ${domain} 的本地证书目录"
          press_any_key
          continue
        fi
        rm -rf "$DOMAIN_CERT_DIR/$domain"
        [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --home "$ACME_HOME" --remove -d "$domain" >/dev/null 2>&1 || true
        [ "$(get_val SERVER_DOMAIN)" = "$domain" ] && set_val SERVER_DOMAIN ""
        for k in HY2_CERT_DOMAIN TUIC_CERT_DOMAIN TROJAN_CERT_DOMAIN ANYTLS_CERT_DOMAIN; do
          [ "$(get_val "$k")" = "$domain" ] && set_val "$k" ""
        done
        do_restart
        echo -e "${GREEN}已删除${RESET}"
        press_any_key
        ;;
      0) return ;;
    esac
  done
}

# ==============================================================================
# 模块 3: 快捷子命令 (edit / uninstall)
# ==============================================================================
do_edit() {
  load_env_file
  echo -e "${GREEN}========== 修改配置 (直接回车保留原值) ==========${NC}"
  read -p "UUID            [${UUID:-自动生成}]: "          IN_UUID
  read -p "NAME            [${NAME:-自动识别}]: "          IN_NAME
  read -p "ARGO_DOMAIN     [${ARGO_DOMAIN:-临时隧道}]: "   IN_ARGO_DOMAIN
  read -p "ARGO_AUTH       [${ARGO_AUTH:+已设置}]: "       IN_ARGO_AUTH
  read -p "DISABLE_ARGO    [${DISABLE_ARGO:-false}]: "     IN_DISABLE_ARGO
  read -p "HY2_PORT        [${HY2_PORT:-未启用}]: "        IN_HY2_PORT
  read -p "TUIC_PORT       [${TUIC_PORT:-未启用}]: "       IN_TUIC_PORT
  read -p "REALITY_PORT    [${REALITY_PORT:-未启用}]: "    IN_REALITY_PORT
  read -p "REALITY_DOMAIN  [${REALITY_DOMAIN:-www.iij.ad.jp}]: " IN_REALITY_DOMAIN
  read -p "SS_PORT         [${SS_PORT:-未启用}]: "         IN_SS_PORT
  read -p "SOCKS5_PORT     [${SOCKS5_PORT:-未启用}]: "     IN_SOCKS5_PORT
  read -p "TROJAN_PORT     [${TROJAN_PORT:-未启用}]: "     IN_TROJAN_PORT
  read -p "ANYTLS_PORT     [${ANYTLS_PORT:-未启用}]: "     IN_ANYTLS_PORT
  read -p "KOMARI_DOMAIN   [${KOMARI_DOMAIN:-未启用}]: "   IN_KOMARI_DOMAIN
  read -p "KOMARI_TOKEN    [${KOMARI_TOKEN:+已设置}]: "     IN_KOMARI_TOKEN

  [ -n "$IN_UUID" ] && set_val UUID "$IN_UUID"
  [ -n "$IN_NAME" ] && set_val NAME "$IN_NAME"
  [ -n "$IN_ARGO_DOMAIN" ] && set_val ARGO_DOMAIN "$IN_ARGO_DOMAIN"
  [ -n "$IN_ARGO_AUTH" ] && set_val ARGO_AUTH "$IN_ARGO_AUTH"
  [ -n "$IN_DISABLE_ARGO" ] && set_val DISABLE_ARGO "$IN_DISABLE_ARGO"
  [ -n "$IN_HY2_PORT" ] && set_val HY2_PORT "$IN_HY2_PORT"
  [ -n "$IN_TUIC_PORT" ] && set_val TUIC_PORT "$IN_TUIC_PORT"
  [ -n "$IN_REALITY_PORT" ] && set_val REALITY_PORT "$IN_REALITY_PORT"
  [ -n "$IN_REALITY_DOMAIN" ] && set_val REALITY_DOMAIN "$IN_REALITY_DOMAIN"
  [ -n "$IN_SS_PORT" ] && set_val SS_PORT "$IN_SS_PORT"
  [ -n "$IN_SOCKS5_PORT" ] && set_val SOCKS5_PORT "$IN_SOCKS5_PORT"
  [ -n "$IN_TROJAN_PORT" ] && set_val TROJAN_PORT "$IN_TROJAN_PORT"
  [ -n "$IN_ANYTLS_PORT" ] && set_val ANYTLS_PORT "$IN_ANYTLS_PORT"
  [ -n "$IN_KOMARI_DOMAIN" ] && set_val KOMARI_DOMAIN "$IN_KOMARI_DOMAIN"
  [ -n "$IN_KOMARI_TOKEN" ] && set_val KOMARI_TOKEN "$IN_KOMARI_TOKEN"

  do_restart
  echo -e "${GREEN}配置已保存并重启${NC}"
}

do_uninstall() {
  clear
  echo -e "${RED}======= 彻底卸载 singbox =======${RESET}"
  read -p "确认彻底删除所有文件、配置与服务? [yes/N]: " confirm
  if [ "$confirm" != "yes" ]; then
    echo "已取消"
    return
  fi

  echo "正在清理并停止服务..."
  systemctl --user stop singbox 2>/dev/null || true
  systemctl --user disable singbox 2>/dev/null || true
  rm -f "$SVCFILE"
  systemctl --user daemon-reload 2>/dev/null || true

  do_stop
  (crontab -l 2>/dev/null | grep -v "${APP_DIR}/singbox.sh") | crontab - 2>/dev/null || true

  for RC in "$HOME_DIR/.bashrc" "$HOME_DIR/.profile" "$HOME_DIR/.bash_profile" "$HOME_DIR/.zshrc"; do
    sed -i '/singbox/d' "$RC" 2>/dev/null || true
  done

  [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --uninstall >/dev/null 2>&1 || true

  command -v nft >/dev/null 2>&1 && nft delete table inet singbox_hop >/dev/null 2>&1 || true
  if command -v iptables >/dev/null 2>&1; then
    iptables -t nat -F SINGBOX_HOP 2>/dev/null || true
    iptables -t nat -D PREROUTING -j SINGBOX_HOP 2>/dev/null || true
    iptables -t nat -X SINGBOX_HOP 2>/dev/null || true
  fi
  if command -v ip6tables >/dev/null 2>&1; then
    ip6tables -t nat -F SINGBOX_HOP 2>/dev/null || true
    ip6tables -t nat -D PREROUTING -j SINGBOX_HOP 2>/dev/null || true
    ip6tables -t nat -X SINGBOX_HOP 2>/dev/null || true
  fi

  # 恢复被 NAT64 注入的原始 resolv.conf (P2 & P4 兼容)
  local _rc="/etc/resolv.conf"
  [ -L "$_rc" ] && _rc="$(readlink -f "$_rc" 2>/dev/null || echo "/etc/resolv.conf")"
  if [ -f /etc/resolv.conf.sb-orig ]; then
    [ -w "$_rc" ] && cat /etc/resolv.conf.sb-orig > "$_rc" 2>/dev/null || true
    rm -f /etc/resolv.conf.sb-orig 2>/dev/null || true
  fi
  if [ -f /etc/resolv.conf.bak-sb ]; then
    [ -w "$_rc" ] && cat /etc/resolv.conf.bak-sb > "$_rc" 2>/dev/null || true
    rm -f /etc/resolv.conf.bak-sb 2>/dev/null || true
  fi

  rm -rf "$APP_DIR"
  rm -rf "$BIN_DIR" "$HOME_DIR/sb-bin" /tmp/sb-bin 2>/dev/null || true
  rm -f "$LOCAL_BIN/sb" "$LOCAL_BIN/sb-sub" "$LOCAL_BIN/sb-log" "$LOCAL_BIN/sb-del" "$LOCAL_BIN/sb-edit"
  rm -f /usr/local/bin/sb /usr/local/bin/sb-sub /usr/local/bin/sb-log /usr/local/bin/sb-del /usr/local/bin/sb-edit 2>/dev/null || true

  echo -e "${GREEN}卸载完成！${RESET}"
  exit 0
}

do_cron_renew() {
  load_env_file
  [ -d "$DOMAIN_CERT_DIR" ] || exit 0
  [ -x "$ACME_HOME/acme.sh" ] || exit 0
  local renewed=0
  for d in "$DOMAIN_CERT_DIR"/*/; do
    [ -d "$d" ] || continue
    local dom
    dom="$(basename "$d")"
    local _res=0
    "$ACME_HOME/acme.sh" --home "$ACME_HOME" --renew -d "$dom" --standalone --httpport 80 >/dev/null 2>&1 || _res=$?
    if [ "$_res" = "0" ]; then
      "$ACME_HOME/acme.sh" --home "$ACME_HOME" --install-cert -d "$dom" \
        --key-file "$DOMAIN_CERT_DIR/$dom/key.pem" \
        --fullchain-file "$DOMAIN_CERT_DIR/$dom/cert.pem" \
        --reloadcmd "pkill -f 'sing-box run' 2>/dev/null || true" >/dev/null 2>&1
      chmod 600 "$DOMAIN_CERT_DIR/$dom/key.pem" 2>/dev/null || true
      renewed=1
    elif [ "$_res" != "2" ]; then
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] 域名 ${dom} 证书续期失败 (错误码 ${_res})，请手动检查（80端口是否被占用）" >> "$LOG_FILE"
    fi
  done
  if [ "$renewed" = "1" ]; then
    # 若看门狗或 systemd 正在守护，仅重启 sing-box 进程加载新证书，避免打断 cloudflared 导致临时隧道换域名
    if pgrep -f "singbox\.sh run([[:space:]]|$)" >/dev/null 2>&1; then
      pkill -x "sing-box" 2>/dev/null || true
    else
      do_restart
    fi
  fi
}

# ==============================================================================
# 模块 4: 守护进程运行器 (do_run / 原 singbox.sh 核心主体)
# ==============================================================================
do_run() {
  load_env_file

  UUID="${UUID:-}"
  PORT="${PORT:-3000}"
  ARGO_PORT="${ARGO_PORT:-}"
  NAME="${NAME:-}"
  ARGO_DOMAIN="${ARGO_DOMAIN:-}"
  ARGO_AUTH="${ARGO_AUTH:-}"
  DISABLE_ARGO="${DISABLE_ARGO:-}"
  ARGO_PROTOCOL="${ARGO_PROTOCOL:-http2}"
  HY2_PORT="${HY2_PORT:-}"
  TUIC_PORT="${TUIC_PORT:-}"
  REALITY_PORT="${REALITY_PORT:-}"
  REALITY_DOMAIN="${REALITY_DOMAIN:-www.iij.ad.jp}"
  SS_PORT="${SS_PORT:-}"
  SOCKS5_PORT="${SOCKS5_PORT:-}"
  TROJAN_PORT="${TROJAN_PORT:-}"
  ANYTLS_PORT="${ANYTLS_PORT:-}"
  KOMARI_DOMAIN="${KOMARI_DOMAIN:-${KOMARI_ENDPOINT:-}}"
  KOMARI_TOKEN="${KOMARI_TOKEN:-}"
  HY2_CERT_DOMAIN="${HY2_CERT_DOMAIN:-}"
  TUIC_CERT_DOMAIN="${TUIC_CERT_DOMAIN:-}"
  TROJAN_CERT_DOMAIN="${TROJAN_CERT_DOMAIN:-}"
  ANYTLS_CERT_DOMAIN="${ANYTLS_CERT_DOMAIN:-}"
  HY2_EXTRA_PORTS="${HY2_EXTRA_PORTS:-}"
  HY2_HOP_RANGE="${HY2_HOP_RANGE:-}"
  TUIC_EXTRA_PORTS="${TUIC_EXTRA_PORTS:-}"
  TUIC_HOP_RANGE="${TUIC_HOP_RANGE:-}"
  IP_VERSION="${IP_VERSION:-4}"
  SERVER_DOMAIN="${SERVER_DOMAIN:-}"
  PUBLIC_IP="${PUBLIC_IP:-${IP:-}}"
  CF_PREFER_HOST="${CF_PREFER_HOST:-www.visa.com.tw}"
  WS_PATH="${WS_PATH:-/fengyue}"

  # ── CF 优选域名探活降级（仅当未禁用 Argo 时执行，非阻塞轻量检测）──
  if [ "${DISABLE_ARGO:-}" != "true" ]; then
    _CF_CANDIDATES="cf.877774.xyz cf.zhetengsha.eu.org cf.090227.xyz ip.sb www.visa.com.tw www.visa.com.sg time.is cdns.doon.eu.org skk.moe www.visa.com.hk"
    _cf_probe_ok() {
      local _h="$1"
      # 若本身已是合法 IP，直接视为有效，无需 DNS 解析
      valid_ip "$_h" && return 0
      if command -v host >/dev/null 2>&1; then
        host -t A "$_h" >/dev/null 2>&1 && return 0
        host -t AAAA "$_h" >/dev/null 2>&1 && return 0
      elif command -v dig >/dev/null 2>&1; then
        dig +short +timeout=3 "$_h" 2>/dev/null | grep -qE '^[0-9a-fA-F.:]+$' && return 0
      elif command -v nslookup >/dev/null 2>&1; then
        nslookup "$_h" >/dev/null 2>&1 && return 0
      elif command -v getent >/dev/null 2>&1; then
        getent hosts "$_h" >/dev/null 2>&1 && return 0
      else
        # 系统缺少任何 DNS 探测命令行工具时静默放行，避免误报导致优选域名被清空
        return 0
      fi
      return 1
    }
    if ! _cf_probe_ok "$CF_PREFER_HOST"; then
      warn "CF 优选域名 ${CF_PREFER_HOST} DNS 解析失败，自动从候选池中选择..."
      _cf_found=""
      for _cand in $_CF_CANDIDATES; do
        [ "$_cand" = "$CF_PREFER_HOST" ] && continue
        if _cf_probe_ok "$_cand"; then
          _cf_found="$_cand"
          break
        fi
      done
      if [ -n "$_cf_found" ]; then
        CF_PREFER_HOST="$_cf_found"
        log "CF 优选域名已降级至备用: ${CF_PREFER_HOST}"
      else
        log "CF 候选池全部探活失败，已兜底至 Argo 隧道域名（将在隧道启动后生效）"
        CF_PREFER_HOST=""  # 空值：generate_sub 中将使用 ARGO_HOST 兜底
      fi
    fi
  fi

  # 如果是从未持久化 WS_PATH 的旧版本升级，补全历史默认值 /fengyue 并写回 config.env
  if [ -z "$WS_PATH" ] || [ "$WS_PATH" = "/fengyue-vm" ]; then
    # 若被误设置为 /fengyue-vm 且不是用户主动配置（比如之前脚本写死导致），或为空，统一恢复为历史默认值 /fengyue
    if [ -z "$WS_PATH" ]; then
      WS_PATH="/fengyue"
      set_val WS_PATH "$WS_PATH"
      warn "检测到配置文件缺少 WS_PATH（旧版配置），已固定为历史默认值 /fengyue 并写回，确保旧订阅链接不失效"
    fi
  fi

  setup_port_hop() {
    if [ "$(id -u)" != "0" ]; then
      if [ -n "$HY2_HOP_RANGE" ] || [ -n "$TUIC_HOP_RANGE" ]; then
        warn "端口跳跃需要 root 权限，本次跳过（协议本身仍会用主端口正常工作）"
      fi
      return 0
    fi

    # 无论本次是否启用端口跳跃，都先清理上一次运行遗留的规则，
    # 避免用户关闭/修改该功能后旧的重定向规则残留
    command -v nft >/dev/null 2>&1 && nft delete table inet singbox_hop >/dev/null 2>&1
    if command -v iptables >/dev/null 2>&1; then
      iptables -t nat -F SINGBOX_HOP 2>/dev/null
      iptables -t nat -D PREROUTING -j SINGBOX_HOP 2>/dev/null
      iptables -t nat -X SINGBOX_HOP 2>/dev/null
    fi
    if command -v ip6tables >/dev/null 2>&1; then
      ip6tables -t nat -F SINGBOX_HOP 2>/dev/null
      ip6tables -t nat -D PREROUTING -j SINGBOX_HOP 2>/dev/null
      ip6tables -t nat -X SINGBOX_HOP 2>/dev/null
    fi

    HY2_HOP_ACTIVE=0
    TUIC_HOP_ACTIVE=0
    [ -n "$HY2_HOP_RANGE" ] || [ -n "$TUIC_HOP_RANGE" ] || return 0

    local _backend=""
    if command -v nft >/dev/null 2>&1; then
      _backend="nft"
    elif command -v iptables >/dev/null 2>&1; then
      _backend="iptables"
    else
      warn "缺少 nft/iptables，尝试自动安装..."
      try_install_pkg nftables
      command -v nft >/dev/null 2>&1 && _backend="nft"
      if [ -z "$_backend" ]; then
        try_install_pkg iptables
        command -v iptables >/dev/null 2>&1 && _backend="iptables"
      fi
    fi
    [ -z "$_backend" ] && { warn "缺少 nft/iptables 且自动安装失败，端口跳跃本次未生效"; return 1; }

    local _table="singbox_hop"
    if [ "$_backend" = "nft" ]; then
      nft add table inet "$_table" 2>/dev/null
      nft "add chain inet $_table prerouting { type nat hook prerouting priority -100 ; }" 2>/dev/null
      nft flush chain inet "$_table" prerouting 2>/dev/null
    else
      iptables -t nat -N SINGBOX_HOP 2>/dev/null
      iptables -t nat -C PREROUTING -j SINGBOX_HOP 2>/dev/null || iptables -t nat -A PREROUTING -j SINGBOX_HOP 2>/dev/null
      iptables -t nat -F SINGBOX_HOP 2>/dev/null
      command -v ip6tables >/dev/null 2>&1 && {
        ip6tables -t nat -N SINGBOX_HOP 2>/dev/null
        ip6tables -t nat -C PREROUTING -j SINGBOX_HOP 2>/dev/null || ip6tables -t nat -A PREROUTING -j SINGBOX_HOP 2>/dev/null
        ip6tables -t nat -F SINGBOX_HOP 2>/dev/null
      }
    fi

    _hop_add_rule() {
      local _label="$1" _range="$2" _port="$3"
      valid_port_range "$_range" || { warn "${_label}_HOP_RANGE 格式不合法(${_range})，应为如 20000-30000"; return 1; }
      if [ "$_backend" = "nft" ]; then
        nft add rule inet "$_table" prerouting udp dport "$_range" redirect to ":${_port}" 2>/dev/null \
          && { log "端口跳跃已生效(nftables): ${_label} UDP ${_range} -> ${_port}"; return 0; }
      else
        local _dports="${_range%-*}:${_range#*-}"
        iptables -t nat -A SINGBOX_HOP -p udp --dport "$_dports" -j REDIRECT --to-ports "$_port" 2>/dev/null || return 1
        command -v ip6tables >/dev/null 2>&1 && ip6tables -t nat -A SINGBOX_HOP -p udp --dport "$_dports" -j REDIRECT --to-ports "$_port" 2>/dev/null
        log "端口跳跃已生效(iptables): ${_label} UDP ${_range} -> ${_port}"
        return 0
      fi
      warn "${_label} 端口跳跃规则下发失败"
      return 1
    }

    [ -n "$HY2_HOP_RANGE" ] && [ "$HY2_ACTIVE" = "1" ] && _hop_add_rule "Hysteria2" "$HY2_HOP_RANGE" "$HY2_PORT" && HY2_HOP_ACTIVE=1
    [ -n "$TUIC_HOP_RANGE" ] && [ "$TUIC_ACTIVE" = "1" ] && _hop_add_rule "TUIC" "$TUIC_HOP_RANGE" "$TUIC_PORT" && TUIC_HOP_ACTIVE=1
  }

  mkdir -p "$STATE_DIR" "$APP_DIR"
  chmod 700 "$STATE_DIR" 2>/dev/null || true

  if ! _ensure_bin_dir_safe "$BIN_DIR"; then
    BIN_DIR="$HOME_DIR/sb-bin"
    SB_DIR="$BIN_DIR/singbox"
    SB_BIN="$SB_DIR/sing-box"
    CF_BIN="$BIN_DIR/cloudflared"
    KM_BIN="$BIN_DIR/komari-agent"
    TURN2SOCKS_BIN="$BIN_DIR/turn2socks"
    mkdir -p "$BIN_DIR"
    chmod 700 "$BIN_DIR" 2>/dev/null || true
  fi

  ensure_basic_deps

  if [ -n "$UUID" ]; then
    valid_uuid "$UUID" || die "UUID 格式不合法: ${UUID}"
    echo "$UUID" > "$UUID_FILE"
  elif [ -f "$UUID_FILE" ]; then
    UUID="$(cat "$UUID_FILE")"
    valid_uuid "$UUID" || die "uuid.txt 中的 UUID 格式已损坏"
  else
    UUID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null \
      || python3 -c 'import uuid; print(uuid.uuid4())' 2>/dev/null \
      || od -x /dev/urandom | head -1 | awk '{print $2$3"-"$4"-"$5"-"$6"-"$7$8$9}')"
    echo "$UUID" > "$UUID_FILE"
  fi
  chmod 600 "$UUID_FILE" 2>/dev/null || true

  SOCKS5_USER="${UUID%%-*}"
  SOCKS5_PASS="${UUID##*-}"

  SS_PASS=""
  if command -v python3 >/dev/null 2>&1; then
    SS_PASS="$(python3 -c "u='$UUID'.replace('-','')[:32]; import base64, binascii; print(base64.b64encode(binascii.unhexlify(u)).decode())" 2>/dev/null)" || SS_PASS=""
  fi
  if [ -z "$SS_PASS" ] && command -v openssl >/dev/null 2>&1; then
    _hex="$(echo "$UUID" | tr -d '-' | cut -c1-32)"
    _hexesc="$(printf '%s' "$_hex" | sed 's/\(..\)/\\x\1/g')"
    SS_PASS="$(printf "$_hexesc" | openssl base64 -A 2>/dev/null)" || SS_PASS=""
  fi
  if [ -z "$SS_PASS" ] && [ -n "$SS_PORT" ]; then
    warn "SS2022 密码生成失败（需要 python3 或 openssl），Shadowsocks 本次将被跳过"
  fi

  case "$(uname -m)" in
    x86_64|amd64)  SB_ARCH="amd64";  CF_ARCH="linux-amd64"; KM_ARCH="linux-amd64" ;;
    aarch64|arm64) SB_ARCH="arm64";  CF_ARCH="linux-arm64"; KM_ARCH="linux-arm64" ;;
    armv7*|armv6*) SB_ARCH="armv7";  CF_ARCH="linux-arm";   KM_ARCH="linux-arm"   ;;
    i386|i686)     SB_ARCH="386";    CF_ARCH="linux-386";   KM_ARCH="linux-386"   ;;
    *)             SB_ARCH="amd64";  CF_ARCH="linux-amd64"; KM_ARCH="linux-amd64" ;;
  esac

  download_cloudflared() {
    log "正在下载 cloudflared..."
    if dl "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-${CF_ARCH}" "$CF_BIN"; then
      chmod +x "$CF_BIN"
      if "$CF_BIN" --version >/dev/null 2>&1; then return 0; fi
    fi
    warn "cloudflared 下载或校验失败，Argo 隧道本次将禁用"
    DISABLE_ARGO="true"
    return 1
  }

  pkill -f "$SB_BIN" 2>/dev/null || true
  pkill -f "$CF_BIN" 2>/dev/null || true
  pkill -f "$KM_BIN" 2>/dev/null || true

  [ -x "$SB_BIN" ] && ! "$SB_BIN" version >/dev/null 2>&1 && { warn "已存在的 sing-box 无法运行，重新下载"; rm -f "$SB_BIN"; }
  [ -x "$SB_BIN" ] || download_singbox || die "sing-box 下载失败"
  if [ "${DISABLE_ARGO:-}" != "true" ]; then
    [ -x "$CF_BIN" ] && ! "$CF_BIN" --version >/dev/null 2>&1 && { warn "已存在的 cloudflared 无法运行，重新下载"; rm -f "$CF_BIN"; }
    [ -x "$CF_BIN" ] || download_cloudflared || true
  fi
  if [ -n "$KOMARI_DOMAIN" ] && [ -n "$KOMARI_TOKEN" ]; then
    [ -x "$KM_BIN" ] && ! ("$KM_BIN" --version >/dev/null 2>&1 || "$KM_BIN" --help >/dev/null 2>&1) && { warn "已存在的 Komari 探针无法运行，重新下载"; rm -f "$KM_BIN"; }
    [ -x "$KM_BIN" ] || download_komari || true
  fi

  rm -f "$USED_PORTS_FILE"
  if [ "${DISABLE_ARGO:-}" != "true" ]; then
    if [ -n "$ARGO_DOMAIN" ] && [ -n "$ARGO_AUTH" ]; then
      ARGO_PORT="${ARGO_PORT:-8001}"
    else
      ARGO_PORT="${ARGO_PORT:-$(get_free_port)}"
    fi
    echo "$ARGO_PORT" >> "$USED_PORTS_FILE"
  fi

  if [ -z "$NAME" ]; then
    local COUNTRY ASN_ORG
    COUNTRY="$(http_get 'https://ipinfo.io/country' | tr -d '[:space:]')"
    ASN_ORG="$(http_get 'https://ipinfo.io/org' | sed -e 's/^AS[0-9]* //' -e 's/,\? *Inc\.*//' | cut -c1-20)"
    if [ -n "$COUNTRY" ] && [ -n "$ASN_ORG" ]; then
      NAME="${COUNTRY}-${ASN_ORG}"
    elif [ -n "$COUNTRY" ]; then
      NAME="${COUNTRY}-sbx"
    else
      NAME="sbx"
    fi
  fi
  NAME_ENCODED="$(url_encode "$NAME")"

  # ── 网络拓扑探测与入站直连 IP 判定 ──
  local _has_local_v4=0 _local_v4=""
  if command -v ip >/dev/null 2>&1; then
    _local_v4="$(ip -4 addr show scope global 2>/dev/null | grep -oE 'inet [0-9.]+' | head -1 | awk '{print $2}')"
  elif command -v ifconfig >/dev/null 2>&1; then
    _local_v4="$(ifconfig 2>/dev/null | grep -Eo 'inet (addr:)?([0-9]*\.){3}[0-9]*' | grep -v '127.0.0.1' | head -1 | awk '{print $NF}' | tr -d 'addr:')"
  fi
  [ -n "$_local_v4" ] && _has_local_v4=1

  local _is_pure_ipv6=0
  [ "$_has_local_v4" = "0" ] && _is_pure_ipv6=1

  local _is_nat_v4=0
  if [ "$_has_local_v4" = "1" ] && _is_private_ip "$_local_v4"; then
    _is_nat_v4=1
  fi

  local _has_warp=0
  if command -v ip >/dev/null 2>&1; then
    ip link show 2>/dev/null | grep -qiE "warp|wgcf|cloudflare" && _has_warp=1
  elif command -v ifconfig >/dev/null 2>&1; then
    ifconfig 2>/dev/null | grep -qiE "warp|wgcf|cloudflare" && _has_warp=1
  fi

  if [ "$_is_pure_ipv6" = "1" ] && [ "$_has_warp" = "0" ]; then
    warn "检测到当前为纯 IPv6 环境且未安装 WARP，本机可能无法直连访问仅支持 IPv4 的外网目标；如需访问 IPv4 网络，建议为系统安装 Cloudflare WARP 补齐 IPv4 出栈能力"
  fi

  if [ -n "$SERVER_DOMAIN" ]; then
    log "节点直连地址由全局连接域名接管: ${SERVER_DOMAIN}"
    if [ "$_is_pure_ipv6" = "1" ] && ! _domain_has_aaaa "$SERVER_DOMAIN"; then
      warn "当前为纯 IPv6 环境，但未检测到全局域名 ${SERVER_DOMAIN} 的 AAAA (IPv6) 解析记录，IPv6 环境下客户端可能无法连接！"
    fi
  fi

  if [ -n "$PUBLIC_IP" ]; then
    log "使用用户指定的入站公网 IP: ${PUBLIC_IP}"
  elif [ -n "$HY2_PORT" ] || [ -n "$TUIC_PORT" ] || [ -n "$REALITY_PORT" ] || [ -n "$SS_PORT" ] || [ -n "$SOCKS5_PORT" ] || [ -n "$TROJAN_PORT" ] || [ -n "$ANYTLS_PORT" ]; then
    local _detected_v4="" _detected_v6=""
    if [ "$_is_pure_ipv6" = "0" ]; then
      local _v4_sources=('https://api.ipify.org' 'https://ipinfo.io/ip' 'https://ifconfig.co/ip' 'https://icanhazip.com')
      for _ipsrc in "${_v4_sources[@]}"; do
        local _cand
        _cand="$(http_get -4 "$_ipsrc" | tr -d '[:space:]')"
        if valid_ipv4 "$_cand" && ! _is_private_ip "$_cand"; then
          _detected_v4="$_cand"
          break
        fi
      done
    fi

    local _v6_sources=('https://api6.ipify.org' 'https://api64.ipify.org' 'https://ifconfig.co/ip' 'https://icanhazip.com')
    for _ipsrc in "${_v6_sources[@]}"; do
      local _cand
      _cand="$(http_get -6 "$_ipsrc" | tr -d '[:space:]')"
      if valid_ipv6 "$_cand"; then
        _detected_v6="$_cand"
        break
      fi
    done

    # 统一公理：存在有效公网 IPv4（非私网段）优先使用 IPv4；无独立公网 IPv4 则使用公网 IPv6
    if [ "$_is_nat_v4" = "0" ] && [ -n "$_detected_v4" ]; then
      PUBLIC_IP="$_detected_v4"
      log "自动选择入站直连 IP: IPv4 ($PUBLIC_IP)"
    elif [ -n "$_detected_v6" ]; then
      PUBLIC_IP="$_detected_v6"
      log "自动选择入站直连 IP: IPv6 ($PUBLIC_IP)"
      if [ "$_is_nat_v4" = "1" ]; then
        warn "检测到本机 IPv4 为内网/NAT 地址 (${_local_v4})，节点已自动切换为公网 IPv6 (${PUBLIC_IP})。若该 NAT 网关已为本机配置了公网端口映射，可通过管理面板选项 8【手动指定公网 IP】填入映射后的公网地址；否则将默认使用已探测到的公网 IPv6"
      fi
    elif [ -n "$_detected_v4" ]; then
      PUBLIC_IP="$_detected_v4"
      log "自动选择入站直连 IP: NAT 出口 IPv4 ($PUBLIC_IP)"
      warn "本机 IPv4 为内网地址 (${_local_v4})，已使用探测到的公网出口 IPv4 (${PUBLIC_IP})。若外部无法直连，请在网关配置端口映射或在管理面板中手动指定公网 IP"
    else
      warn "未能自动探测到有效公网 IP，直连节点可能无法外部连接，建议在管理面板中手动指定公网 IP 或配置全局连接域名"
    fi
  fi

  CERT_PATH=""
  KEY_PATH=""
  if [ -n "$HY2_PORT" ] || [ -n "$TUIC_PORT" ] || [ -n "$TROJAN_PORT" ] || [ -n "$ANYTLS_PORT" ]; then
    mkdir -p "$CERT_DIR"
    CERT_PATH="$CERT_DIR/cert.pem"
    KEY_PATH="$CERT_DIR/key.pem"
    if [ ! -f "$CERT_PATH" ] || [ ! -f "$KEY_PATH" ]; then
      if command -v openssl >/dev/null 2>&1; then
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 3650 -nodes \
          -keyout "$KEY_PATH" -out "$CERT_PATH" \
          -subj "/CN=bing.com/O=Microsoft/C=US" 2>/dev/null
      else
        warn "系统缺少 openssl，将使用内置共享自签证书（仅供测试）"
        cat > "$KEY_PATH" << 'KEYEOF'
-----BEGIN EC PARAMETERS-----
BggqhkjOPQMBBw==
-----END EC PARAMETERS-----
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIM4792SEtPqIt1ywqTd/0bYidBqpYV/++siNnfBYsdUYoAoGCCqGSM49
AwEHoUQDQgAE1kHafPj07rJG+HboH2ekAI4r+e6TL38GWASANnngZreoQDF16ARa
/TsyLyFoPkhLxSbehH/NBEjHtSZGaDhMqQ==
-----END EC PRIVATE KEY-----
KEYEOF
        cat > "$CERT_PATH" << 'CERTEOF'
-----BEGIN CERTIFICATE-----
MIIBejCCASGgAwIBAgIUfWeQL3556PNJLp/veCFxGNj9crkwCgYIKoZIzj0EAwIw
EzERMA8GA1UEAwwIYmluZy5jb20wHhcNMjUwOTE4MTgyMDIyWhcNMzUwOTE2MTgy
MDIyWjATMREwDwYDVQQDDAhiaW5nLmNvbTBZMBMGByqGSM49AgEGCCqGSM49AwEH
A0IABNZB2nz49O6yRvh26B9npACOK/nuky9/BlgEgDZ54Ga3qEAxdegEWv07Mi8h
aD5IS8Um3oR/zQRIx7UmRmg4TKmjUzBRMB0GA1UdDgQWBBTV1cFID7UISE7PLTBR
BfGbgkrMNzAfBgNVHSMEGDAWgBTV1cFID7UISE7PLTBRBfGbgkrMNzAPBgNVHRMB
Af8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCIAIDAJvg0vd/ytrQVvEcSm6XTlB+
eQ6OFb9LbLYL9f+sAiAffoMbi4y/0YUSlTtz7as9S8/lciBF5VCUoVIKS+vX2g==
-----END CERTIFICATE-----
CERTEOF
      fi
    fi
    chmod 600 "$KEY_PATH" 2>/dev/null || true
  fi

  resolve_cert_for() {
    local _dom="$1"
    if [ -n "$_dom" ] && [ -f "$DOMAIN_CERT_DIR/$_dom/cert.pem" ] && [ -f "$DOMAIN_CERT_DIR/$_dom/key.pem" ]; then
      _RC_CERT="$DOMAIN_CERT_DIR/$_dom/cert.pem"
      _RC_KEY="$DOMAIN_CERT_DIR/$_dom/key.pem"
      _RC_SNI="$_dom"
      _RC_INSECURE=0
    else
      _RC_CERT="$CERT_PATH"
      _RC_KEY="$KEY_PATH"
      _RC_SNI=""
      _RC_INSECURE=1
    fi
  }

  resolve_cert_for "$HY2_CERT_DOMAIN"; HY2_TLS_CERT="$_RC_CERT"; HY2_TLS_KEY="$_RC_KEY"; HY2_TLS_SNI="$_RC_SNI"; HY2_TLS_INSECURE="$_RC_INSECURE"
  resolve_cert_for "$TUIC_CERT_DOMAIN"; TUIC_TLS_CERT="$_RC_CERT"; TUIC_TLS_KEY="$_RC_KEY"; TUIC_TLS_SNI="$_RC_SNI"; TUIC_TLS_INSECURE="$_RC_INSECURE"
  resolve_cert_for "$TROJAN_CERT_DOMAIN"; TROJAN_TLS_CERT="$_RC_CERT"; TROJAN_TLS_KEY="$_RC_KEY"; TROJAN_TLS_SNI="$_RC_SNI"; TROJAN_TLS_INSECURE="$_RC_INSECURE"
  resolve_cert_for "$ANYTLS_CERT_DOMAIN"; ANYTLS_TLS_CERT="$_RC_CERT"; ANYTLS_TLS_KEY="$_RC_KEY"; ANYTLS_TLS_SNI="$_RC_SNI"; ANYTLS_TLS_INSECURE="$_RC_INSECURE"

  REALITY_PRIV=""
  REALITY_PUB=""
  if [ -n "$REALITY_PORT" ]; then
    if [ -f "$REALITY_KEY_FILE" ]; then
      REALITY_PRIV="$(grep '^PrivateKey:' "$REALITY_KEY_FILE" | sed 's/PrivateKey: *//')"
      REALITY_PUB="$(grep  '^PublicKey:'  "$REALITY_KEY_FILE" | sed 's/PublicKey: *//')"
    fi
    if [ -z "$REALITY_PRIV" ] || [ -z "$REALITY_PUB" ]; then
      local KEYPAIR
      KEYPAIR="$("$SB_BIN" generate reality-keypair 2>/dev/null || true)"
      REALITY_PRIV="$(echo "$KEYPAIR" | grep PrivateKey | sed 's/PrivateKey: *//')"
      REALITY_PUB="$(echo  "$KEYPAIR" | grep PublicKey  | sed 's/PublicKey: *//')"
      if [ -n "$REALITY_PRIV" ] && [ -n "$REALITY_PUB" ]; then
        printf 'PrivateKey: %s\nPublicKey: %s\n' "$REALITY_PRIV" "$REALITY_PUB" > "$REALITY_KEY_FILE"
        chmod 600 "$REALITY_KEY_FILE"
      else
        REALITY_PORT=""
      fi
    fi
  fi

  EXTRA_OUTBOUND_JSON=""
  ENDPOINTS_JSON=""
  CUSTOM_OUT_TYPE=""
  if [ -f "$OUTBOUND_FILE" ]; then
    CUSTOM_OUT_TYPE="$(grep '^TYPE=' "$OUTBOUND_FILE" | cut -d'=' -f2-)"
    local o_addr o_port o_user o_pass o_lport o_sni o_insecure
    o_addr="$(grep '^ADDR=' "$OUTBOUND_FILE" | cut -d'=' -f2-)"
    o_addr="${o_addr#\[}"; o_addr="${o_addr%\]}"
    o_port="$(grep '^PORT=' "$OUTBOUND_FILE" | cut -d'=' -f2-)"
    o_user="$(grep '^USER=' "$OUTBOUND_FILE" | cut -d'=' -f2-)"
    o_pass="$(grep '^PASS=' "$OUTBOUND_FILE" | cut -d'=' -f2-)"
    o_lport="$(grep '^LOCAL_PORT=' "$OUTBOUND_FILE" | cut -d'=' -f2-)"
    o_sni="$(grep '^SNI=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
    o_insecure="$(grep '^INSECURE=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
    [ -z "$o_lport" ] && o_lport=10808
    if [ "$CUSTOM_OUT_TYPE" = "turn" ]; then
      EXTRA_OUTBOUND_JSON=",
    {
      \"type\": \"socks\",
      \"tag\": \"custom-out\",
      \"server\": \"127.0.0.1\",
      \"server_port\": ${o_lport}
    }"
    elif [ "$CUSTOM_OUT_TYPE" = "warp" ] && [ -f "$WARP_CONF" ]; then
      local w_priv w_peer w_v4 w_v6 w_res w_ep w_host w_port
      w_priv="$(grep '^PRIV_KEY=' "$WARP_CONF" | cut -d'=' -f2-)"
      w_peer="$(grep '^PEER_PUB_KEY=' "$WARP_CONF" | cut -d'=' -f2-)"
      w_v4="$(grep '^IPV4=' "$WARP_CONF" | cut -d'=' -f2-)"
      w_v4="${w_v4%:*}"
      case "$w_v4" in
        162.159.*|"") w_v4="172.16.0.2" ;;
      esac
      w_v6="$(grep '^IPV6=' "$WARP_CONF" | cut -d'=' -f2-)"
      w_v6="${w_v6%%/*}"
      w_v6="${w_v6#\[}"
      w_v6="${w_v6%%\]*}"
      case "$w_v6" in
        2606:4700:d0*) w_v6="" ;;
      esac
      if [ -n "$w_v6" ]; then
        case "$w_v6" in
          *::*) ;;
          *:*:*:*:*:*:*:*) ;;
          *) w_v6="" ;;
        esac
      fi
      w_res="$(grep '^RESERVED=' "$WARP_CONF" | cut -d'=' -f2-)"
      w_ep="$(grep '^ENDPOINT=' "$WARP_CONF" | cut -d'=' -f2-)"
      [ -z "$w_peer" ] && w_peer="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
      [ -z "$w_res" ] && w_res="0, 0, 0"
      [ -z "$w_ep" ] && w_ep="engage.cloudflareclient.com:2408"
      w_host="${w_ep%:*}"
      w_port="${w_ep##*:}"
      [ -z "$w_port" ] && w_port=2408
      w_host="$(json_escape "$w_host")"
      w_priv="$(json_escape "$w_priv")"
      w_peer="$(json_escape "$w_peer")"

      local local_addrs="\"${w_v4}/32\""
      [ -n "$w_v6" ] && local_addrs="\"${w_v4}/32\", \"${w_v6}/128\""

      ENDPOINTS_JSON=',
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "custom-out",
      "system": false,
      "address": [ '"${local_addrs}"' ],
      "private_key": "'"${w_priv}"'",
      "peers": [
        {
          "address": "'"${w_host}"'",
          "port": '"${w_port}"',
          "public_key": "'"${w_peer}"'",
          "allowed_ips": [ "0.0.0.0/0", "::/0" ],
          "reserved": [ '"${w_res}"' ]
        }
      ]
    }
  ]'
    elif [ "$CUSTOM_OUT_TYPE" = "https" ] && [ -n "$o_addr" ] && [ -n "$o_port" ]; then
      o_addr="$(json_escape "$o_addr")"
      o_user="$(json_escape "$o_user")"
      o_pass="$(json_escape "$o_pass")"
      o_sni="$(json_escape "$o_sni")"
      local _tls_fields="\"enabled\": true"
      [ -n "$o_sni" ] && _tls_fields="${_tls_fields}, \"server_name\": \"${o_sni}\""
      [ "$o_insecure" = "true" ] && _tls_fields="${_tls_fields}, \"insecure\": true"
      if [ -n "$o_user" ]; then
        EXTRA_OUTBOUND_JSON=",
    {
      \"type\": \"http\",
      \"tag\": \"custom-out\",
      \"server\": \"${o_addr}\",
      \"server_port\": ${o_port},
      \"username\": \"${o_user}\",
      \"password\": \"${o_pass}\",
      \"tls\": { ${_tls_fields} }
    }"
      else
        EXTRA_OUTBOUND_JSON=",
    {
      \"type\": \"http\",
      \"tag\": \"custom-out\",
      \"server\": \"${o_addr}\",
      \"server_port\": ${o_port},
      \"tls\": { ${_tls_fields} }
    }"
      fi
    elif [ -n "$o_addr" ] && [ -n "$o_port" ]; then
      CUSTOM_OUT_TYPE="$(json_escape "$CUSTOM_OUT_TYPE")"
      o_addr="$(json_escape "$o_addr")"
      o_user="$(json_escape "$o_user")"
      o_pass="$(json_escape "$o_pass")"
      if [ -n "$o_user" ]; then
        EXTRA_OUTBOUND_JSON=",
    {
      \"type\": \"${CUSTOM_OUT_TYPE}\",
      \"tag\": \"custom-out\",
      \"server\": \"${o_addr}\",
      \"server_port\": ${o_port},
      \"username\": \"${o_user}\",
      \"password\": \"${o_pass}\"
    }"
      else
        EXTRA_OUTBOUND_JSON=",
    {
      \"type\": \"${CUSTOM_OUT_TYPE}\",
      \"tag\": \"custom-out\",
      \"server\": \"${o_addr}\",
      \"server_port\": ${o_port}
    }"
      fi
    fi
  fi

  HY2_ACTIVE=0; TUIC_ACTIVE=0; REALITY_ACTIVE=0; SS_ACTIVE=0; SOCKS5_ACTIVE=0; TROJAN_ACTIVE=0; ANYTLS_ACTIVE=0
  [ -n "$HY2_PORT" ]     && port_ok "$HY2_PORT"     && HY2_ACTIVE=1     || true
  [ -n "$TUIC_PORT" ]    && port_ok "$TUIC_PORT"    && TUIC_ACTIVE=1    || true
  [ -n "$REALITY_PORT" ] && port_ok "$REALITY_PORT" && REALITY_ACTIVE=1 || true
  [ -n "$SS_PORT" ] && [ -n "$SS_PASS" ] && port_ok "$SS_PORT" && SS_ACTIVE=1 || true
  [ -n "$SOCKS5_PORT" ]  && port_ok "$SOCKS5_PORT"  && SOCKS5_ACTIVE=1  || true
  [ -n "$TROJAN_PORT" ]  && port_ok "$TROJAN_PORT"  && TROJAN_ACTIVE=1  || true
  [ -n "$ANYTLS_PORT" ]  && port_ok "$ANYTLS_PORT"  && ANYTLS_ACTIVE=1  || true

  _inbounds=""
  _sep=""

  try_add_inbound() {
    local _label="$1" _snippet="$2"
    local _trial="${_inbounds}${_sep}
      ${_snippet}"
    local _tc="/tmp/sb-trycfg-$$.json"
    printf '{\n  "log": { "level": "warn" },\n  "inbounds": [\n    %s\n  ],\n  "outbounds": [{ "type": "direct", "tag": "direct" }]\n}\n' "$_trial" > "$_tc"
    if "$SB_BIN" check -c "$_tc" >/dev/null 2>&1; then
      _inbounds="$_trial"
      _sep=","
      rm -f "$_tc"
      return 0
    else
      warn "${_label} 配置校验未通过，已跳过该协议"
      rm -f "$_tc"
      return 1
    fi
  }

  if [ "${DISABLE_ARGO:-}" != "true" ]; then
    _vmess_json="{
        \"type\": \"vmess\",
        \"tag\": \"vmess-in\",
        \"listen\": \"127.0.0.1\",
        \"listen_port\": ${ARGO_PORT},
        \"users\": [{ \"uuid\": \"${UUID}\", \"alterId\": 0 }],
        \"transport\": { \"type\": \"ws\", \"path\": \"$(json_escape "$WS_PATH")\" }
      }"
    try_add_inbound "VMess/Argo" "$_vmess_json" || DISABLE_ARGO="true"
  fi

  HY2_ACTIVE_PORTS=""
  if [ "$HY2_ACTIVE" = "1" ]; then
    _hy2_ports="$HY2_PORT"
    [ -n "$HY2_EXTRA_PORTS" ] && _hy2_ports="$_hy2_ports $(parse_extra_ports "$HY2_EXTRA_PORTS")"
    _idx=0
    for _p in $_hy2_ports; do
      _idx=$((_idx + 1))
      _tag="hy2-in"
      [ "$_idx" -gt 1 ] && _tag="hy2-in-${_idx}"
      _hy2_json="{
        \"type\": \"hysteria2\",
        \"tag\": \"${_tag}\",
        \"listen\": \"::\",
        \"listen_port\": ${_p},
        \"users\": [{ \"password\": \"${UUID}\" }],
        \"masquerade\": \"https://bing.com\",
        \"tls\": {
          \"enabled\": true,
          \"alpn\": [\"h3\"],
          \"certificate_path\": \"${HY2_TLS_CERT}\",
          \"key_path\": \"${HY2_TLS_KEY}\"
        }
      }"
      if try_add_inbound "Hysteria2(${_p})" "$_hy2_json"; then
        HY2_ACTIVE_PORTS="${HY2_ACTIVE_PORTS}${HY2_ACTIVE_PORTS:+ }${_p}"
      fi
    done
    [ -z "$HY2_ACTIVE_PORTS" ] && HY2_ACTIVE=0
  fi

  TUIC_ACTIVE_PORTS=""
  if [ "$TUIC_ACTIVE" = "1" ]; then
    _tuic_ports="$TUIC_PORT"
    [ -n "$TUIC_EXTRA_PORTS" ] && _tuic_ports="$_tuic_ports $(parse_extra_ports "$TUIC_EXTRA_PORTS")"
    _idx=0
    for _p in $_tuic_ports; do
      _idx=$((_idx + 1))
      _tag="tuic-in"
      [ "$_idx" -gt 1 ] && _tag="tuic-in-${_idx}"
      _tuic_json="{
        \"type\": \"tuic\",
        \"tag\": \"${_tag}\",
        \"listen\": \"::\",
        \"listen_port\": ${_p},
        \"users\": [{ \"uuid\": \"${UUID}\", \"password\": \"${UUID}\" }],
        \"congestion_control\": \"bbr\",
        \"tls\": {
          \"enabled\": true,
          \"alpn\": [\"h3\"],
          \"certificate_path\": \"${TUIC_TLS_CERT}\",
          \"key_path\": \"${TUIC_TLS_KEY}\"
        }
      }"
      if try_add_inbound "TUIC(${_p})" "$_tuic_json"; then
        TUIC_ACTIVE_PORTS="${TUIC_ACTIVE_PORTS}${TUIC_ACTIVE_PORTS:+ }${_p}"
      fi
    done
    [ -z "$TUIC_ACTIVE_PORTS" ] && TUIC_ACTIVE=0
  fi

  if [ "$REALITY_ACTIVE" = "1" ]; then
    _reality_json="{
        \"type\": \"vless\",
        \"tag\": \"reality-in\",
        \"listen\": \"::\",
        \"listen_port\": ${REALITY_PORT},
        \"users\": [{ \"uuid\": \"${UUID}\", \"flow\": \"xtls-rprx-vision\" }],
        \"tls\": {
          \"enabled\": true,
          \"server_name\": \"${REALITY_DOMAIN}\",
          \"reality\": {
            \"enabled\": true,
            \"handshake\": { \"server\": \"${REALITY_DOMAIN}\", \"server_port\": 443 },
            \"private_key\": \"${REALITY_PRIV}\",
            \"short_id\": [\"\"]
          }
        }
      }"
    try_add_inbound "VLESS Reality" "$_reality_json" || REALITY_ACTIVE=0
  fi

  if [ "$SS_ACTIVE" = "1" ]; then
    _ss_json="{
        \"type\": \"shadowsocks\",
        \"tag\": \"ss-in\",
        \"listen\": \"::\",
        \"listen_port\": ${SS_PORT},
        \"network\": \"tcp\",
        \"method\": \"2022-blake3-aes-128-gcm\",
        \"password\": \"${SS_PASS}\"
      }"
    try_add_inbound "Shadowsocks" "$_ss_json" || SS_ACTIVE=0
  fi

  if [ "$SOCKS5_ACTIVE" = "1" ]; then
    _socks5_json="{
        \"type\": \"socks\",
        \"tag\": \"socks5-in\",
        \"listen\": \"::\",
        \"listen_port\": ${SOCKS5_PORT},
        \"users\": [{ \"username\": \"${SOCKS5_USER}\", \"password\": \"${SOCKS5_PASS}\" }]
      }"
    try_add_inbound "SOCKS5" "$_socks5_json" || SOCKS5_ACTIVE=0
  fi

  if [ "$TROJAN_ACTIVE" = "1" ]; then
    _trojan_json="{
        \"type\": \"trojan\",
        \"tag\": \"trojan-in\",
        \"listen\": \"::\",
        \"listen_port\": ${TROJAN_PORT},
        \"users\": [{ \"password\": \"${UUID}\" }],
        \"tls\": {
          \"enabled\": true,
          \"certificate_path\": \"${TROJAN_TLS_CERT}\",
          \"key_path\": \"${TROJAN_TLS_KEY}\"
        }
      }"
    try_add_inbound "Trojan" "$_trojan_json" || TROJAN_ACTIVE=0
  fi

  if [ "$ANYTLS_ACTIVE" = "1" ]; then
    _anytls_json="{
        \"type\": \"anytls\",
        \"tag\": \"anytls-in\",
        \"listen\": \"::\",
        \"listen_port\": ${ANYTLS_PORT},
        \"users\": [{ \"password\": \"${UUID}\" }],
        \"tls\": {
          \"enabled\": true,
          \"certificate_path\": \"${ANYTLS_TLS_CERT}\",
          \"key_path\": \"${ANYTLS_TLS_KEY}\"
        }
      }"
    try_add_inbound "AnyTLS" "$_anytls_json" || ANYTLS_ACTIVE=0
  fi

  [ -z "$_inbounds" ] && die "所有协议均校验失败，无法启动"

  # 始终输出 sing-box v1.14+ 标准 DNS 与 default_domain_resolver（兼容 WARP / 域名落地出站，IP_VERSION=4/6 附加策略）
  local DNS_JSON="" _RESOLVER_JSON="" _dns_strat=""
  case "$IP_VERSION" in
    4) _dns_strat="prefer_ipv4" ;;
    6) _dns_strat="prefer_ipv6" ;;
    *) _dns_strat="" ;;
  esac
  if [ -n "$_dns_strat" ]; then
    DNS_JSON=",
  \"dns\": {
    \"servers\": [{ \"type\": \"local\", \"tag\": \"dns-local\" }],
    \"strategy\": \"${_dns_strat}\"
  }"
    _RESOLVER_JSON="\"default_domain_resolver\": { \"server\": \"dns-local\", \"strategy\": \"${_dns_strat}\" }"
  else
    DNS_JSON=",
  \"dns\": {
    \"servers\": [{ \"type\": \"local\", \"tag\": \"dns-local\" }]
  }"
    _RESOLVER_JSON="\"default_domain_resolver\": { \"server\": \"dns-local\" }"
  fi

  local ROUTE_JSON=""
  if [ -n "$EXTRA_OUTBOUND_JSON" ] || [ -n "$ENDPOINTS_JSON" ]; then
    local _rmode="global"
    [ -f "$OUTBOUND_FILE" ] && _rmode="$(grep '^ROUTE_MODE=' "$OUTBOUND_FILE" 2>/dev/null | cut -d'=' -f2-)"
    if [ "$_rmode" = "split" ]; then
      ROUTE_JSON=",
  \"route\": {${_RESOLVER_JSON:+
    ${_RESOLVER_JSON},}
    \"rules\": [
      { \"action\": \"sniff\" },
      {
        \"domain_suffix\": [
          \"openai.com\", \"chatgpt.com\", \"oaistatic.com\", \"oaiusercontent.com\",
          \"anthropic.com\", \"claude.ai\",
          \"gemini.google.com\", \"generativelanguage.googleapis.com\",
          \"netflix.com\", \"netflix.net\", \"nflximg.net\", \"nflxvideo.net\", \"nflxext.com\", \"nflxso.net\",
          \"disneyplus.com\", \"disney-plus.net\", \"dssott.com\", \"bamgrid.com\",
          \"spotify.com\", \"scdn.co\",
          \"tiktok.com\", \"byteoversea.com\", \"ibytedtos.com\"
        ],
        \"outbound\": \"custom-out\"
      },
      {
        \"domain_keyword\": [
          \"openai\", \"chatgpt\", \"anthropic\", \"claude\"
        ],
        \"outbound\": \"custom-out\"
      }
    ],
    \"final\": \"direct\"
  }"
    else
      ROUTE_JSON=",
  \"route\": {${_RESOLVER_JSON:+ ${_RESOLVER_JSON},} \"final\": \"custom-out\" }"
    fi
  elif [ -n "$_RESOLVER_JSON" ]; then
    ROUTE_JSON=",
  \"route\": { ${_RESOLVER_JSON}, \"final\": \"direct\" }"
  fi

  printf '{\n  "log": { "level": "warn", "timestamp": false }%s,\n  "inbounds": [\n    %s\n  ],\n  "outbounds": [{ "type": "direct", "tag": "direct"}%s]%s%s\n}\n' \
    "$DNS_JSON" "$_inbounds" "$EXTRA_OUTBOUND_JSON" "$ENDPOINTS_JSON" "$ROUTE_JSON" > "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"

  if ! "$SB_BIN" check -c "$CONFIG_FILE" >/dev/null 2>&1; then
    if [ -n "$ENDPOINTS_JSON" ] || [ -n "$EXTRA_OUTBOUND_JSON" ]; then
      warn "检测到自定义出口 (${CUSTOM_OUT_TYPE:-未知}) 导致配置校验失败，输出错误详情："
      "$SB_BIN" check -c "$CONFIG_FILE" 2>&1 | head -n 10
      warn "为保障节点核心服务正常运行，已自动熔断回退该出口（保持直连），其它协议正常启动"
      EXTRA_OUTBOUND_JSON=""
      ENDPOINTS_JSON=""
      ROUTE_JSON=""
      [ -n "$_RESOLVER_JSON" ] && ROUTE_JSON=",
  \"route\": { ${_RESOLVER_JSON}, \"final\": \"direct\" }"
      printf '{\n  "log": { "level": "warn", "timestamp": false }%s,\n  "inbounds": [\n    %s\n  ],\n  "outbounds": [{ "type": "direct", "tag": "direct"}]%s\n}\n' \
        "$DNS_JSON" "$_inbounds" "$ROUTE_JSON" > "$CONFIG_FILE"
      chmod 600 "$CONFIG_FILE"
    fi
  fi

  if ! "$SB_BIN" check -c "$CONFIG_FILE" >/dev/null 2>&1; then
    warn "生成的 sing-box 配置文件校验失败，输出错误详情："
    "$SB_BIN" check -c "$CONFIG_FILE" 2>&1 | head -n 10
    die "配置校验未通过，请检查参数设置"
  fi

  start_singbox() {
    "$SB_BIN" run -c "$CONFIG_FILE" &
    SB_PID=$!
    if [ "${DISABLE_ARGO:-}" != "true" ]; then
      wait_port 127.0.0.1 "$ARGO_PORT" 10
    fi
    if ! kill -0 $SB_PID 2>/dev/null; then return 1; fi
    log "sing-box 已启动 (PID: $SB_PID)"
    return 0
  }

  T2S_PID=""
  T2S_ACTIVE=0
  if [ "$CUSTOM_OUT_TYPE" = "turn" ]; then
    start_turn2socks || true
  fi

  start_singbox || die "sing-box 启动失败"
  setup_port_hop

  KM_PID=""
  KM_ACTIVE=0
  start_komari() {
    [ -n "$KOMARI_DOMAIN" ] && [ -n "$KOMARI_TOKEN" ] || return 0
    local _endpoint
    _endpoint="$(format_komari_endpoint "$KOMARI_DOMAIN")"
    if [ ! -x "$KM_BIN" ] || ! ("$KM_BIN" --version >/dev/null 2>&1 || "$KM_BIN" --help >/dev/null 2>&1); then
      if ! download_komari; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] 探针二进制下载失败，等待下次重试" >> "$KM_LOG"
        return 1
      fi
    fi
    pkill -x "komari-agent" 2>/dev/null || true
    AGENT_IGNORE_UNSAFE_CERT=true AGENT_ENDPOINT="$_endpoint" AGENT_TOKEN="$KOMARI_TOKEN" \
      nohup "$KM_BIN" -e "$_endpoint" >> "$KM_LOG" 2>&1 &
    KM_PID=$!
    KM_ACTIVE=1
    log "Komari 监控探针已启动 (PID: $KM_PID)"
    return 0
  }
  start_komari || true

  ARGO_HOST=""
  CF_PID=""
  start_cloudflared() {
    if [ -n "$ARGO_DOMAIN" ] && [ -n "$ARGO_AUTH" ]; then
      TUNNEL_TOKEN="$ARGO_AUTH" "$CF_BIN" tunnel --edge-ip-version auto --protocol "$ARGO_PROTOCOL" --no-autoupdate \
        run >/dev/null 2>&1 &
      CF_PID=$!
      sleep 3
      ARGO_HOST="$ARGO_DOMAIN"
    else
      rm -f "$CF_LOG"
      "$CF_BIN" tunnel --edge-ip-version auto --protocol "$ARGO_PROTOCOL" --no-autoupdate \
        --url "http://127.0.0.1:${ARGO_PORT}" \
        --logfile "$CF_LOG" >/dev/null 2>&1 &
      CF_PID=$!
      local i=0 _new_host=""
      while [ $i -lt 30 ]; do
        _new_host="$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' "$CF_LOG" 2>/dev/null | grep -v '^https://api\.trycloudflare\.com$' | head -1 | sed 's|https://||')"
        [ -n "$_new_host" ] && break
        sleep 1
        i=$((i+1))
      done
      ARGO_HOST="${_new_host:-your-domain.com}"
    fi
    log "Argo 隧道域名: $ARGO_HOST"
    generate_sub
  }

  generate_sub() {
    local ALL_LINKS=""
    if [ "${DISABLE_ARGO:-}" != "true" ]; then
      # CF 优选域名：优先用探活后的 CF_PREFER_HOST，为空（全部候选均不可达）时兜底 Argo 隧道域名
      local _cf_add="${CF_PREFER_HOST:-${ARGO_HOST}}"
      local VMESS_JSON="{\"v\":\"2\",\"ps\":\"$(json_escape "$NAME")\",\"add\":\"${_cf_add}\",\"port\":\"443\",\"id\":\"${UUID}\",\"aid\":\"0\",\"scy\":\"auto\",\"net\":\"ws\",\"type\":\"none\",\"host\":\"${ARGO_HOST}\",\"path\":\"$(json_escape "$WS_PATH")\",\"tls\":\"tls\",\"sni\":\"${ARGO_HOST}\"}"
      ALL_LINKS="vmess://$(b64 "$VMESS_JSON")"
    fi

    # 全局直连连接主机名：优先使用自定义连接域名，留空则使用公网 IP
    local NODE_HOST="${SERVER_DOMAIN:-}"
    [ -z "$NODE_HOST" ] && [ -n "$PUBLIC_IP" ] && NODE_HOST="$(format_addr "$PUBLIC_IP")"

    if [ "$HY2_ACTIVE" = "1" ] && [ -n "$NODE_HOST" ]; then
      local _h_addr _h_sni _h_insec
      [ "$HY2_TLS_INSECURE" = "0" ] && { _h_addr="${HY2_TLS_SNI:-$NODE_HOST}"; _h_sni="$HY2_TLS_SNI"; _h_insec="0"; } || { _h_addr="$NODE_HOST"; _h_sni="www.bing.com"; _h_insec="1"; }
      local _h_hopq=""
      [ "${HY2_HOP_ACTIVE:-0}" = "1" ] && _h_hopq="&mport=${HY2_HOP_RANGE}"
      local _idx=0
      for _p in $HY2_ACTIVE_PORTS; do
        _idx=$((_idx + 1))
        local _h_name="$NAME_ENCODED" _h_q=""
        if [ "$_idx" -gt 1 ]; then _h_name="${NAME_ENCODED}-P${_idx}"; else _h_q="$_h_hopq"; fi
        local _link="hysteria2://${UUID}@${_h_addr}:${_p}?sni=${_h_sni}&insecure=${_h_insec}&alpn=h3&obfs=none${_h_q}#${_h_name}"
        ALL_LINKS="${ALL_LINKS:+${ALL_LINKS}
}${_link}"
      done
    fi

    if [ "$TUIC_ACTIVE" = "1" ] && [ -n "$NODE_HOST" ]; then
      local _t_addr _t_sni _t_insec
      [ "$TUIC_TLS_INSECURE" = "0" ] && { _t_addr="${TUIC_TLS_SNI:-$NODE_HOST}"; _t_sni="$TUIC_TLS_SNI"; _t_insec="0"; } || { _t_addr="$NODE_HOST"; _t_sni="www.bing.com"; _t_insec="1"; }
      local _t_hopq=""
      [ "${TUIC_HOP_ACTIVE:-0}" = "1" ] && _t_hopq="&mport=${TUIC_HOP_RANGE}"
      local _idx=0
      for _p in $TUIC_ACTIVE_PORTS; do
        _idx=$((_idx + 1))
        local _t_name="$NAME_ENCODED" _t_q=""
        if [ "$_idx" -gt 1 ]; then _t_name="${NAME_ENCODED}-P${_idx}"; else _t_q="$_t_hopq"; fi
        local _link="tuic://${UUID}:${UUID}@${_t_addr}:${_p}?sni=${_t_sni}&congestion_control=bbr&udp_relay_mode=native&alpn=h3&allow_insecure=${_t_insec}${_t_q}#${_t_name}"
        ALL_LINKS="${ALL_LINKS:+${ALL_LINKS}
}${_link}"
      done
    fi

    if [ "$REALITY_ACTIVE" = "1" ] && [ -n "$NODE_HOST" ] && [ -n "$REALITY_PUB" ]; then
      local _link="vless://${UUID}@${NODE_HOST}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_DOMAIN}&fp=firefox&pbk=${REALITY_PUB}&type=tcp&headerType=none#${NAME_ENCODED}"
      ALL_LINKS="${ALL_LINKS:+${ALL_LINKS}
}${_link}"
    fi

    if [ "$SS_ACTIVE" = "1" ] && [ -n "$NODE_HOST" ]; then
      local SS_USERINFO
      SS_USERINFO="$(b64 "2022-blake3-aes-128-gcm:${SS_PASS}")"
      local _link="ss://${SS_USERINFO}@${NODE_HOST}:${SS_PORT}#${NAME_ENCODED}"
      ALL_LINKS="${ALL_LINKS:+${ALL_LINKS}
}${_link}"
    fi

    if [ "$SOCKS5_ACTIVE" = "1" ] && [ -n "$NODE_HOST" ]; then
      local S5_USERINFO
      S5_USERINFO="$(b64 "${SOCKS5_USER}:${SOCKS5_PASS}")"
      local _link="socks://${S5_USERINFO}@${NODE_HOST}:${SOCKS5_PORT}#${NAME_ENCODED}"
      ALL_LINKS="${ALL_LINKS:+${ALL_LINKS}
}${_link}"
    fi

    if [ "$TROJAN_ACTIVE" = "1" ] && [ -n "$NODE_HOST" ]; then
      local _tr_addr _tr_sni _tr_insec
      [ "$TROJAN_TLS_INSECURE" = "0" ] && { _tr_addr="${TROJAN_TLS_SNI:-$NODE_HOST}"; _tr_sni="$TROJAN_TLS_SNI"; _tr_insec="0"; } || { _tr_addr="$NODE_HOST"; _tr_sni="bing.com"; _tr_insec="1"; }
      local _link="trojan://${UUID}@${_tr_addr}:${TROJAN_PORT}?security=tls&sni=${_tr_sni}&allowInsecure=${_tr_insec}&fp=firefox#${NAME_ENCODED}"
      ALL_LINKS="${ALL_LINKS:+${ALL_LINKS}
}${_link}"
    fi

    if [ "$ANYTLS_ACTIVE" = "1" ] && [ -n "$NODE_HOST" ]; then
      local _at_addr _at_sni _at_insec
      [ "$ANYTLS_TLS_INSECURE" = "0" ] && { _at_addr="${ANYTLS_TLS_SNI:-$NODE_HOST}"; _at_sni="$ANYTLS_TLS_SNI"; _at_insec="0"; } || { _at_addr="$NODE_HOST"; _at_sni="bing.com"; _at_insec="1"; }
      local _link="anytls://${UUID}@${_at_addr}:${ANYTLS_PORT}?sni=${_at_sni}&insecure=${_at_insec}#${NAME_ENCODED}"
      ALL_LINKS="${ALL_LINKS:+${ALL_LINKS}
}${_link}"
    fi

    local SUB_BASE64
    SUB_BASE64="$(b64 "$ALL_LINKS")"
    echo "$SUB_BASE64" > "$SUB_FILE"
    chmod 600 "$SUB_FILE" 2>/dev/null || true

    log "================= 节点订阅刷新 ================="
    echo "$SUB_BASE64"
    log "================================================"
  }

  if [ "${DISABLE_ARGO:-}" != "true" ]; then
    start_cloudflared
  else
    generate_sub
  fi

  ACME_CRON_MARK="$STATE_DIR/.last-acme-cron"
  ACME_CRON_INTERVAL=86400

  acme_cron_check() {
    [ -x "$ACME_HOME/acme.sh" ] || return 0
    local _now _last=0
    _now="$(date +%s 2>/dev/null || echo 0)"
    [ -f "$ACME_CRON_MARK" ] && _last="$(cat "$ACME_CRON_MARK" 2>/dev/null || echo 0)"
    if [ $((_now - _last)) -ge "$ACME_CRON_INTERVAL" ]; then
      log "检查域名证书是否需要续期..."
      "$ACME_HOME/acme.sh" --cron --home "$ACME_HOME" >/dev/null 2>&1
      echo "$_now" > "$ACME_CRON_MARK" 2>/dev/null || true
    fi
  }

  log "进入后台守护看门狗状态..."
  local SB_FAIL=0 CF_FAIL=0
  while true; do
    if ! kill -0 $SB_PID 2>/dev/null; then
      SB_FAIL=$((SB_FAIL + 1))
      local _backoff=$((SB_FAIL * 5)); [ "$_backoff" -gt 60 ] && _backoff=60
      warn "sing-box 异常退出 (连续第 $SB_FAIL 次)，${_backoff} 秒后重启..."
      sleep "$_backoff"
      if start_singbox; then SB_FAIL=0; else warn "重启失败，继续等待..."; sleep 10; continue; fi
    fi

    if [ "${DISABLE_ARGO:-}" != "true" ]; then
      if [ -z "$CF_PID" ] || ! kill -0 "$CF_PID" 2>/dev/null; then
        CF_FAIL=$((CF_FAIL + 1))
        local _cf_backoff=$((CF_FAIL * 5)); [ "$_cf_backoff" -gt 60 ] && _cf_backoff=60
        warn "cloudflared 异常退出 (连续第 $CF_FAIL 次)，${_cf_backoff} 秒后重启..."
        pkill -f "$CF_BIN" 2>/dev/null || true
        sleep "$_cf_backoff"
        start_cloudflared
      else
        CF_FAIL=0
      fi
    fi

    if [ "${KM_ACTIVE}" = "1" ]; then
      if [ -z "$KM_PID" ] || ! kill -0 "$KM_PID" 2>/dev/null; then
        warn "Komari 探针异常退出，正在重启..."
        sleep 2
        start_komari || true
      fi
    fi

    if [ "${T2S_ACTIVE}" = "1" ]; then
      if [ -z "$T2S_PID" ] || ! kill -0 "$T2S_PID" 2>/dev/null; then
        warn "turn2socks 桥接异常退出，正在重启..."
        sleep 2
        start_turn2socks || true
      fi
    fi

    acme_cron_check

    sleep 10
  done
}

# ==============================================================================
# 命令路由分发入口
# ==============================================================================
CMD="${1:-}"

case "$CMD" in
  install)
    shift; do_install "$@"
    ;;
  menu)
    shift; do_menu "$@"
    ;;
  sub)
    shift; do_sub "$@"
    ;;
  log)
    shift; do_log "$@"
    ;;
  edit)
    shift; do_edit "$@"
    ;;
  uninstall)
    shift; do_uninstall "$@"
    ;;
  restart)
    do_restart
    ;;
  status)
    check_status
    ;;
  stop)
    do_stop
    ;;
  update-script|upgrade-script)
    do_update_script
    ;;
  renew-cron|cron-renew)
    do_cron_renew
    ;;
  run|daemon|start)
    shift; do_run "$@"
    ;;
  *)
    if [ ! -f "$ENV_FILE" ] && [ ! -f "$LEGACY_WRAPPER" ]; then
      do_install "$@"
    else
      if [ -t 0 ]; then
        do_menu "$@"
      else
        do_run "$@"
      fi
    fi
    ;;
esac
# __SINGBOX_SH_EOF__
