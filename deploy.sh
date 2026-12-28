#!/usr/bin/env bash
# SPDX-License-Identifier: LicenseRef-MITNC-1.0
# warp-suite one-click interactive VPS installer
# Dedicated to Linux VPS: detects environment, checks/installs curl & coreutils,
# configures source (official Releases / self-hosted Worker+R2 / GitHub Fork),
# verifies SHA256SUMS over HTTPS TLS 1.3, installs warp, and launches WARP setup.

set -u

DEPLOY_SCRIPT_VERSION="1.1.0"
WARP_DIR="/etc/wireguard"
ENV_FILE="${WARP_DIR}/warp-suite.env"
INSTALL_BIN="/usr/local/bin/warp"
OFFICIAL_REPO="Michaol/warp-suite"
PLACEHOLDER_BASE_URL="https://warp.example.com"
PLACEHOLDER_DOMAIN="warp.example.com"
DEFAULT_SOCKS_PORT="40000"
DEFAULT_KEEPALIVE="5m"

# Detected environment
OS_NAME=""
OS_PRETTY="Linux"
RAW_ARCH=""
ARCH=""
IS_LINUX=0
PKG_MGR=""
HAS_IPV4=0
HAS_IPV6=0
NETWORK_LABEL="未检测"
RECOMMENDED_CHOICE="4"

# Existing env config (safely parsed, never sourced)
EXIST_BASE_URL=""
EXIST_ASSETS_BASE=""
EXIST_IP_API=""
EXIST_ENDPOINT=""
EXIST_PORT=""
EXIST_KEEPALIVE=""

# CLI flags
OPT_OFFICIAL=0
OPT_URL=""
OPT_REPO=""
OPT_ENDPOINT=""
OPT_PORT=""
OPT_KEEPALIVE=""
OPT_ACTION=""
ASSUME_YES=0
DRY_RUN=0

# Final resolved config
SOURCE_MODE=""
BASE_URL=""
ASSETS_BASE=""
IP_API=""
FINAL_ENDPOINT=""
FINAL_PORT=""
FINAL_KEEPALIVE=""
REUSED_EXISTING=0

# Runtime helpers
TMP_DIR=""
INPUT_VAL=""

# Colors & message helpers
red()    { printf '\033[31;1m%s\033[0m\n' "$*"; }
green()  { printf '\033[32;1m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33;1m%s\033[0m\n' "$*"; }
cyan()   { printf '\033[36;1m%s\033[0m\n' "$*"; }
bold()   { printf '\033[1m%s\033[0m\n' "$*"; }

info()   { cyan ">>> $*"; }
ok()     { green "[OK] $*"; }
warn()   { yellow "[提示] $*"; }
fail()   { red "[错误] $*" >&2; return 1; }

cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ensure_tmp() {
  if [ -z "$TMP_DIR" ] || [ ! -d "$TMP_DIR" ]; then
    TMP_DIR="$(mktemp -d)" || { fail "无法创建临时目录。"; return 1; }
  fi
}

show_help() {
  cat <<EOF
用法: sudo bash deploy.sh [选项]    (版本: ${DEPLOY_SCRIPT_VERSION})

仅用于 Linux VPS。不带参数运行进入一键交互部署向导。

下载源选项（三选一，不传则交互选择，默认官方 Releases）:
  --official              使用官方 GitHub Releases（${OFFICIAL_REPO}，免 Cloudflare 账号）
  --url <https://...>     使用自建 Cloudflare Worker + R2 地址（必须 https://）
  --repo <owner/repo>     使用指定 GitHub Fork 仓库的 Releases

可选高级参数:
  --endpoint <host:port>  覆盖默认 WireGuard Endpoint（如 [2606:4700:d0::a29f:c001]:2408）
  --port <1-65535>        WireProxy 默认 SOCKS5 监听端口（默认: ${DEFAULT_SOCKS_PORT}）
  --keepalive <间隔>      保活检测间隔（如 5m、30s、1h，默认: ${DEFAULT_KEEPALIVE}）

安装后动作与自动化选项:
  --action <动作>         安装完成后直接执行: 4 | 6 | d | w | menu | none
  -y, --yes               跳过安装前确认提示
  --dry-run               仅校验参数并预览配置与下载地址（不要求 root，不修改系统）
  -h, --help              显示本帮助信息
EOF
}

# ====== String & Validation Helpers ======
trim_str() {
  local s="${1:-}"
  s="${s%$'\r'}"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

normalize_url() {
  local u
  u="$(trim_str "${1:-}")"
  while [[ "$u" == */ ]]; do
    u="${u%/}"
  done
  printf '%s' "$u"
}

is_placeholder_url() {
  local u="${1:-}"
  local lower="${u,,}"
  lower="${lower#https://}"
  lower="${lower#http://}"
  local host="${lower%%/*}"
  host="${host%%:*}"
  [ "$host" = "$PLACEHOLDER_DOMAIN" ]
}

is_valid_port() {
  local port="${1:-}"
  [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

is_valid_https_url() {
  local u="${1:-}"
  [[ "$u" == https://* ]] || return 1
  [[ "$u" != *$'\n'* && "$u" != *$'\r'* && "$u" != *" "* && "$u" != *$'\t'* ]] || return 1
  [[ "$u" != *\"* && "$u" != *\'* && "$u" != *\`* && "$u" != *"<"* && "$u" != *">"* && "$u" != *";"* ]] || return 1
  local url_re='^https://[A-Za-z0-9._-]+(:[0-9]{1,5})?(/[][A-Za-z0-9._~:/?#@!$&()*+,;=%-]*)?$'
  [[ "$u" =~ $url_re ]] || return 1
  local rest="${u#https://}"
  local hostport="${rest%%/*}"
  if [[ "$hostport" == *:* ]]; then
    local p="${hostport##*:}"
    is_valid_port "$p" || return 1
  fi
  return 0
}

normalize_github_repo() {
  local r
  r="$(trim_str "${1:-}")"
  r="${r#https://github.com/}"
  r="${r#http://github.com/}"
  r="${r#git@github.com:}"
  r="${r%.git}"
  while [[ "$r" == */ ]]; do
    r="${r%/}"
  done
  printf '%s' "$r"
}

is_valid_github_repo() {
  local r="${1:-}"
  local repo_re='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
  [[ "$r" =~ $repo_re ]]
}

is_valid_endpoint() {
  local ep="${1:-}"
  local v6_re='^\[[0-9a-fA-F:]+\]:([0-9]{1,5})$'
  local host_re='^[A-Za-z0-9.-]+:([0-9]{1,5})$'
  if [[ "$ep" =~ $v6_re ]]; then
    is_valid_port "${BASH_REMATCH[1]}"
    return $?
  fi
  if [[ "$ep" =~ $host_re ]]; then
    is_valid_port "${BASH_REMATCH[1]}"
    return $?
  fi
  return 1
}

is_valid_keepalive() {
  local ka="${1:-}"
  local ka_re='^[0-9]+[smhd]$'
  [[ "$ka" =~ $ka_re ]]
}

is_valid_action() {
  case "${1:-}" in
    4 | 6 | d | w | menu | none) return 0 ;;
    *) return 1 ;;
  esac
}

# ====== Interactive Input Helpers (EOF-safe, no subshell) ======
prompt_input() {
  local label="$1"
  local default_val="${2:-}"
  local raw=""

  if [ -n "$default_val" ]; then
    printf '%s [%s]: ' "$label" "$default_val"
  else
    printf '%s: ' "$label"
  fi
  if ! IFS= read -r raw; then
    printf '\n'
    return 1
  fi
  raw="$(trim_str "$raw")"
  if [ -z "$raw" ]; then
    INPUT_VAL="$default_val"
  else
    INPUT_VAL="$raw"
  fi
  return 0
}

prompt_confirm() {
  local label="$1"
  local def="${2:-y}"
  local hint="[Y/n]"
  if [ "${def,,}" = "n" ]; then
    hint="[y/N]"
  fi
  local ans=""
  while true; do
    printf '%s %s: ' "$label" "$hint"
    if ! IFS= read -r ans; then
      printf '\n'
      return 1
    fi
    ans="$(trim_str "$ans")"
    if [ -z "$ans" ]; then
      [ "${def,,}" = "y" ] && return 0 || return 1
    fi
    case "${ans,,}" in
      y | yes) return 0 ;;
      n | no)  return 1 ;;
      *)       yellow "请输入 y 或 n。" ;;
    esac
  done
}

# ====== VPS Environment Detection ======
read_os_release_field() {
  local key="$1"
  [ -r /etc/os-release ] || return 0
  awk -F= -v k="$key" '$1 == k {
    v = substr($0, index($0, "=") + 1)
    gsub(/^["'\'']|["'\'']$/, "", v)
    print v
    exit
  }' /etc/os-release
}

detect_vps_env() {
  OS_NAME="$(uname -s 2>/dev/null || echo "Unknown")"
  RAW_ARCH="$(uname -m 2>/dev/null || echo "unknown")"
  case "$OS_NAME" in
    Linux) IS_LINUX=1 ;;
    *)     IS_LINUX=0 ;;
  esac

  case "$RAW_ARCH" in
    x86_64 | amd64)  ARCH="amd64" ;;
    aarch64 | arm64) ARCH="arm64" ;;
    i386 | i686)     ARCH="386" ;;
    s390x)           ARCH="s390x" ;;
    *)               ARCH="unsupported" ;;
  esac

  if [ "$IS_LINUX" -eq 1 ] && [ -r /etc/os-release ]; then
    local os_id="" os_like="" os_name="" os_ver=""
    os_id="$(read_os_release_field "ID")"
    os_like="$(read_os_release_field "ID_LIKE")"
    os_name="$(read_os_release_field "PRETTY_NAME")"
    if [ -z "$os_name" ]; then
      os_name="$(read_os_release_field "NAME")"
      os_ver="$(read_os_release_field "VERSION_ID")"
      [ -n "$os_ver" ] && os_name="${os_name} ${os_ver}"
    fi
    [ -n "$os_name" ] && OS_PRETTY="$os_name"

    case "$os_id" in
      debian | ubuntu)
        PKG_MGR="apt"
        ;;
      centos | rhel | rocky | almalinux | fedora | ol)
        PKG_MGR="dnf"
        ;;
      alpine)
        PKG_MGR="apk"
        ;;
      arch | manjaro)
        PKG_MGR="pacman"
        ;;
      *)
        case "$os_like" in
          *debian* | *ubuntu*) PKG_MGR="apt" ;;
          *rhel* | *fedora* | *centos*) PKG_MGR="dnf" ;;
          *arch*) PKG_MGR="pacman" ;;
          *) ;;
        esac
        ;;
    esac
  else
    OS_PRETTY="$OS_NAME"
  fi

  if [ "$PKG_MGR" = "dnf" ] && ! command -v dnf >/dev/null 2>&1; then
    PKG_MGR="yum"
  fi

  # Fast local route check (no external network call)
  if [ "$IS_LINUX" -eq 1 ] && command -v ip >/dev/null 2>&1; then
    ip -4 route show default 2>/dev/null | grep -q . && HAS_IPV4=1
    ip -6 route show default 2>/dev/null | grep -q . && HAS_IPV6=1
  fi

  if [ "$HAS_IPV4" -eq 1 ] && [ "$HAS_IPV6" -eq 1 ]; then
    NETWORK_LABEL="双栈 (IPv4+IPv6)"
    RECOMMENDED_CHOICE="4"
  elif [ "$HAS_IPV4" -eq 0 ] && [ "$HAS_IPV6" -eq 1 ]; then
    NETWORK_LABEL="仅 IPv6"
    RECOMMENDED_CHOICE="1"
  elif [ "$HAS_IPV4" -eq 1 ] && [ "$HAS_IPV6" -eq 0 ]; then
    NETWORK_LABEL="仅 IPv4"
    RECOMMENDED_CHOICE="4"
  else
    NETWORK_LABEL="未检测"
    RECOMMENDED_CHOICE="4"
  fi
}

ensure_base_deps() {
  local -a missing_pkgs=()
  if ! command -v curl >/dev/null 2>&1; then
    missing_pkgs+=("curl")
  fi
  if ! command -v sha256sum >/dev/null 2>&1; then
    missing_pkgs+=("coreutils")
  fi
  [ "${#missing_pkgs[@]}" -eq 0 ] && return 0

  warn "缺少必需组件: ${missing_pkgs[*]}"
  if [ -z "$PKG_MGR" ]; then
    fail "未能识别系统包管理器，请先手动安装: ${missing_pkgs[*]}"
    return 1
  fi

  if [ "$ASSUME_YES" -ne 1 ]; then
    if ! prompt_confirm "是否自动使用 ${PKG_MGR} 安装 ${missing_pkgs[*]}？" "y"; then
      fail "请先安装 ${missing_pkgs[*]} 后重试。"
      return 1
    fi
  fi

  info "正在安装 ${missing_pkgs[*]} ..."
  case "$PKG_MGR" in
    apt)    apt-get update -y && apt-get install -y "${missing_pkgs[@]}" ;;
    dnf)    dnf install -y "${missing_pkgs[@]}" ;;
    yum)    yum install -y "${missing_pkgs[@]}" ;;
    apk)    apk add --no-cache "${missing_pkgs[@]}" ;;
    pacman) pacman -Sy --noconfirm "${missing_pkgs[@]}" ;;
    *)      fail "不支持的包管理器: ${PKG_MGR}"; return 1 ;;
  esac || { fail "自动安装依赖失败。"; return 1; }

  ok "基础依赖已就绪。"
}

# ====== Safe Existing Env Reader (allowlist only, never source) ======
read_existing_env_summary() {
  [ -f "$ENV_FILE" ] && [ -r "$ENV_FILE" ] && [ ! -L "$ENV_FILE" ] || return 0

  local line="" key="" val=""
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in
      "" | \#*) continue ;;
      *=*) ;;
      *) continue ;;
    esac
    key="$(trim_str "${line%%=*}")"
    val="$(trim_str "${line#*=}")"
    if [[ "$val" =~ ^\"(.*)\"$ ]]; then
      val="${BASH_REMATCH[1]}"
    elif [[ "$val" =~ ^\'(.*)\'$ ]]; then
      val="${BASH_REMATCH[1]}"
    fi
    case "$key" in
      WARP_BASE_URL)           EXIST_BASE_URL="$val" ;;
      WARP_ASSETS_BASE)        EXIST_ASSETS_BASE="$val" ;;
      WARP_IP_API)             EXIST_IP_API="$val" ;;
      WARP_ENDPOINT)           EXIST_ENDPOINT="$val" ;;
      WARP_SOCKS_PORT)         EXIST_PORT="$val" ;;
      WARP_KEEPALIVE_INTERVAL) EXIST_KEEPALIVE="$val" ;;
      *) ;;
    esac
  done <"$ENV_FILE"
}

# ====== Download & SHA256 Verification ======
download_and_verify() {
  local url="$1"
  local sum_name="$2"
  local sums_file="$3"
  local dest_file="$4"

  local expected_hash=""
  expected_hash="$(awk -v name="$sum_name" '$2 == name || $2 == ("*" name) {print $1; exit}' "$sums_file")"
  if [ -z "$expected_hash" ]; then
    fail "SHA256SUMS 中未找到 ${sum_name} 的校验值。"
    return 1
  fi

  info "下载并校验 ${sum_name} ..."
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.3 --connect-timeout 10 --max-time 60 \
    -o "$dest_file" "$url"; then
    fail "下载 ${sum_name} 失败：${url}"
    return 1
  fi

  if ! printf '%s  %s\n' "$expected_hash" "$dest_file" | sha256sum -c - >/dev/null 2>&1; then
    fail "${sum_name} 的 SHA256 校验失败，已中止安装！"
    return 1
  fi
  ok "${sum_name} SHA256 校验通过。"
}

# ====== Source & Override Resolution ======
set_release_source() {
  local mode="$1"
  local repo="$2"
  SOURCE_MODE="$mode"
  BASE_URL="https://github.com/${repo}/releases/download/upstream-binaries-latest"
  ASSETS_BASE="$BASE_URL"
  IP_API=""
}

set_worker_source() {
  local url="$1"
  SOURCE_MODE="worker"
  BASE_URL="$url"
  ASSETS_BASE="${url}/bin"
  IP_API="$url"
}

validate_optional_overrides() {
  if [ -n "$FINAL_ENDPOINT" ] && ! is_valid_endpoint "$FINAL_ENDPOINT"; then
    fail "无效的 Endpoint: ${FINAL_ENDPOINT}（示例: [2606:4700:d0::a29f:c001]:2408 或 engage.cloudflareclient.com:2408）"
    return 1
  fi
  if [ -n "$FINAL_PORT" ] && ! is_valid_port "$FINAL_PORT"; then
    fail "无效的端口: ${FINAL_PORT}（范围 1-65535）"
    return 1
  fi
  if [ -n "$FINAL_KEEPALIVE" ] && ! is_valid_keepalive "$FINAL_KEEPALIVE"; then
    fail "无效的保活间隔: ${FINAL_KEEPALIVE}（示例: 30s、5m、1h）"
    return 1
  fi
  return 0
}

prompt_worker_url() {
  while true; do
    if ! prompt_input "请输入你的自建 Worker HTTPS 地址（如 https://warp.yourdomain.com）" ""; then
      return 1
    fi
    local u=""
    u="$(normalize_url "$INPUT_VAL")"
    if ! is_valid_https_url "$u"; then
      fail "URL 无效，必须以 https:// 开头且不包含空格或特殊字符。"
      continue
    fi
    if is_placeholder_url "$u"; then
      fail "不能使用示例占位域名 ${PLACEHOLDER_BASE_URL}，请填入你自己的域名。"
      continue
    fi
    set_worker_source "$u"
    return 0
  done
}

prompt_fork_repo() {
  while true; do
    if ! prompt_input "请输入你的 GitHub Fork 仓库（格式: 用户名/仓库名，如 alice/warp-suite）" ""; then
      return 1
    fi
    local r=""
    r="$(normalize_github_repo "$INPUT_VAL")"
    if ! is_valid_github_repo "$r"; then
      fail "仓库格式无效，请输入 owner/repo（例如 alice/warp-suite）。"
      continue
    fi
    set_release_source "fork" "$r"
    return 0
  done
}

resolve_source_and_overrides() {
  local has_cli_source=0
  if [ "$OPT_OFFICIAL" -eq 1 ] || [ -n "$OPT_URL" ] || [ -n "$OPT_REPO" ]; then
    has_cli_source=1
  fi

  local has_cli_override=0
  if [ -n "$OPT_ENDPOINT" ] || [ -n "$OPT_PORT" ] || [ -n "$OPT_KEEPALIVE" ]; then
    has_cli_override=1
  fi

  # Apply CLI source if provided
  if [ "$OPT_OFFICIAL" -eq 1 ]; then
    set_release_source "official" "$OFFICIAL_REPO"
  elif [ -n "$OPT_URL" ]; then
    local norm_u=""
    norm_u="$(normalize_url "$OPT_URL")"
    if ! is_valid_https_url "$norm_u"; then
      fail "无效的 --url: ${OPT_URL}（必须以 https:// 开头）"
      return 1
    fi
    if is_placeholder_url "$norm_u"; then
      fail "不能使用示例占位域名 ${PLACEHOLDER_BASE_URL}，请填入你自己的域名。"
      return 1
    fi
    set_worker_source "$norm_u"
  elif [ -n "$OPT_REPO" ]; then
    local norm_r=""
    norm_r="$(normalize_github_repo "$OPT_REPO")"
    if ! is_valid_github_repo "$norm_r"; then
      fail "无效的 --repo: ${OPT_REPO}（格式应为 owner/repo）"
      return 1
    fi
    set_release_source "fork" "$norm_r"
  fi

  # Interactive source selection (or reuse existing config)
  if [ "$has_cli_source" -eq 0 ]; then
    if [ -n "$EXIST_BASE_URL" ] && ! is_placeholder_url "$EXIST_BASE_URL" && is_valid_https_url "$EXIST_BASE_URL"; then
      printf '\n'
      bold "检测到本机已有配置文件 ${ENV_FILE}："
      printf '  WARP_BASE_URL="%s"\n' "$EXIST_BASE_URL"
      [ -n "$EXIST_ENDPOINT" ] && printf '  WARP_ENDPOINT="%s"\n' "$EXIST_ENDPOINT"
      [ -n "$EXIST_PORT" ] && printf '  WARP_SOCKS_PORT="%s"\n' "$EXIST_PORT"
      [ -n "$EXIST_KEEPALIVE" ] && printf '  WARP_KEEPALIVE_INTERVAL="%s"\n' "$EXIST_KEEPALIVE"
      if prompt_confirm "是否直接沿用现有源并更新/重装脚本？" "y"; then
        REUSED_EXISTING=1
        BASE_URL="$(normalize_url "$EXIST_BASE_URL")"
        if [ -n "$EXIST_ASSETS_BASE" ]; then
          ASSETS_BASE="$(normalize_url "$EXIST_ASSETS_BASE")"
        else
          ASSETS_BASE="${BASE_URL}/bin"
        fi
        IP_API="$EXIST_IP_API"
        if [ "$ASSETS_BASE" = "$BASE_URL" ]; then
          SOURCE_MODE="fork"
        else
          SOURCE_MODE="worker"
        fi
        FINAL_ENDPOINT="$EXIST_ENDPOINT"
        FINAL_PORT="$EXIST_PORT"
        FINAL_KEEPALIVE="$EXIST_KEEPALIVE"
      fi
    fi

    if [ "$REUSED_EXISTING" -eq 0 ]; then
      printf '\n'
      bold "请选择下载源（新手直接回车即可）："
      printf '  1) 官方 GitHub Releases（推荐新手/懒人，开箱即用，免 Cloudflare 账号）\n'
      printf '  2) 自建 Cloudflare Worker + R2（输入你自己的 https:// 域名）\n'
      printf '  3) 自己的 GitHub Fork Releases（输入 用户名/仓库名）\n'
      while true; do
        prompt_input "请选择" "1" || return 1
        case "$INPUT_VAL" in
          1) set_release_source "official" "$OFFICIAL_REPO"; break ;;
          2) prompt_worker_url || return 1; break ;;
          3) prompt_fork_repo || return 1; break ;;
          *) yellow "请输入 1、2 或 3。" ;;
        esac
      done
    fi
  fi

  # CLI overrides always take precedence
  [ -n "$OPT_ENDPOINT" ] && FINAL_ENDPOINT="$OPT_ENDPOINT"
  [ -n "$OPT_PORT" ] && FINAL_PORT="$OPT_PORT"
  [ -n "$OPT_KEEPALIVE" ] && FINAL_KEEPALIVE="$OPT_KEEPALIVE"
  validate_optional_overrides || return 1

  # Optional interactive advanced overrides
  if [ "$REUSED_EXISTING" -eq 0 ] && [ "$has_cli_override" -eq 0 ] && [ "$ASSUME_YES" -ne 1 ]; then
    printf '\n'
    if prompt_confirm "是否自定义高级参数（Endpoint 覆盖 / WireProxy 端口 / 保活间隔）？" "n"; then
      while true; do
        prompt_input "WARP_ENDPOINT（留空自动选择，如 [2606:4700:d0::a29f:c001]:2408）" "" || return 1
        if [ -z "$INPUT_VAL" ] || is_valid_endpoint "$INPUT_VAL"; then
          FINAL_ENDPOINT="$INPUT_VAL"
          break
        fi
        fail "Endpoint 格式无效。"
      done
      while true; do
        prompt_input "WARP_SOCKS_PORT（留空默认 ${DEFAULT_SOCKS_PORT}）" "" || return 1
        if [ -z "$INPUT_VAL" ] || is_valid_port "$INPUT_VAL"; then
          FINAL_PORT="$INPUT_VAL"
          break
        fi
        fail "端口无效，请输入 1-65535 之间的数字。"
      done
      while true; do
        prompt_input "WARP_KEEPALIVE_INTERVAL（留空默认 ${DEFAULT_KEEPALIVE}，示例 5m）" "" || return 1
        if [ -z "$INPUT_VAL" ] || is_valid_keepalive "$INPUT_VAL"; then
          FINAL_KEEPALIVE="$INPUT_VAL"
          break
        fi
        fail "间隔格式无效，示例: 30s、5m、1h。"
      done
    fi
  fi

  return 0
}

# ====== Config Preview & Writer ======
print_config_preview() {
  printf '\n'
  bold "即将写入 ${ENV_FILE}："
  printf '  WARP_BASE_URL="%s"\n' "$BASE_URL"
  if [ "$SOURCE_MODE" != "worker" ]; then
    printf '  WARP_ASSETS_BASE="%s"\n' "$ASSETS_BASE"
    printf '  WARP_IP_API="%s"\n' "$IP_API"
  elif [ "$REUSED_EXISTING" -eq 1 ] && [ -n "$EXIST_ASSETS_BASE" ]; then
    printf '  WARP_ASSETS_BASE="%s"\n' "$ASSETS_BASE"
    printf '  WARP_IP_API="%s"\n' "$IP_API"
  fi
  [ -n "$FINAL_ENDPOINT" ] && printf '  WARP_ENDPOINT="%s"\n' "$FINAL_ENDPOINT"
  [ -n "$FINAL_PORT" ] && printf '  WARP_SOCKS_PORT="%s"\n' "$FINAL_PORT"
  [ -n "$FINAL_KEEPALIVE" ] && printf '  WARP_KEEPALIVE_INTERVAL="%s"\n' "$FINAL_KEEPALIVE"
  printf '校验清单: %s/SHA256SUMS\n' "$ASSETS_BASE"
  [ -n "$OPT_ACTION" ] && printf '安装后动作: %s\n' "$OPT_ACTION"
  printf '\n'
}

write_env_file() {
  local dest="$1"
  {
    printf 'WARP_BASE_URL="%s"\n' "$BASE_URL"
    if [ "$SOURCE_MODE" != "worker" ]; then
      printf 'WARP_ASSETS_BASE="%s"\n' "$ASSETS_BASE"
      printf 'WARP_IP_API="%s"\n' "$IP_API"
    elif [ "$REUSED_EXISTING" -eq 1 ] && [ -n "$EXIST_ASSETS_BASE" ]; then
      printf 'WARP_ASSETS_BASE="%s"\n' "$ASSETS_BASE"
      printf 'WARP_IP_API="%s"\n' "$IP_API"
    fi
    [ -n "$FINAL_ENDPOINT" ] && printf 'WARP_ENDPOINT="%s"\n' "$FINAL_ENDPOINT"
    [ -n "$FINAL_PORT" ] && printf 'WARP_SOCKS_PORT="%s"\n' "$FINAL_PORT"
    [ -n "$FINAL_KEEPALIVE" ] && printf 'WARP_KEEPALIVE_INTERVAL="%s"\n' "$FINAL_KEEPALIVE"
  } >"$dest" || { fail "生成临时配置文件失败。"; return 1; }
  chmod 600 "$dest"
}

# ====== Post-Install Launch ======
launch_warp_action() {
  local act="$OPT_ACTION"
  if [ -z "$act" ]; then
    printf '\n'
    bold "warp-suite 已安装完成！接下来你想如何启用 WARP？"
    printf '  1) WireGuard 仅接管 IPv4 出口（纯 IPv6 VPS 补齐 IPv4 推荐）    [warp 4]\n'
    printf '  2) WireGuard 仅接管 IPv6 出口（纯 IPv4 VPS 补齐 IPv6 推荐）    [warp 6]\n'
    printf '  3) WireGuard 双栈接管 IPv4 + IPv6（全局流量走 WARP）            [warp d]\n'
    printf '  4) WireProxy 本地 SOCKS5 代理（不动系统路由、不掉 SSH，最安全） [warp w]\n'
    printf '  5) 进入完整管理菜单（0-18，含 Zero Trust Team / WARP+ 等）      [warp]\n'
    printf '  0) 暂不启用，稍后手动输入 warp 管理\n'

    while true; do
      if ! prompt_input "请选择" "$RECOMMENDED_CHOICE"; then
        act="none"
        break
      fi
      case "$INPUT_VAL" in
        1) act="4"; break ;;
        2) act="6"; break ;;
        3) act="d"; break ;;
        4) act="w"; break ;;
        5) act="menu"; break ;;
        0) act="none"; break ;;
        *) yellow "请输入 0-5。" ;;
      esac
    done
  fi

  case "$act" in
    4)
      cleanup
      exec "$INSTALL_BIN" 4
      ;;
    6)
      cleanup
      exec "$INSTALL_BIN" 6
      ;;
    d)
      cleanup
      exec "$INSTALL_BIN" d
      ;;
    w)
      cleanup
      exec "$INSTALL_BIN" w "${FINAL_PORT:-$DEFAULT_SOCKS_PORT}"
      ;;
    menu)
      cleanup
      exec "$INSTALL_BIN"
      ;;
    none)
      ok "已就绪，随时输入 warp 即可打开管理菜单。"
      ;;
  esac
}

# ====== Argument Parser ======
parse_args() {
  local source_count=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --official)
        OPT_OFFICIAL=1
        source_count=$((source_count + 1))
        shift
        ;;
      --url)
        [ "$#" -ge 2 ] || { fail "--url 需要参数（https://...）。"; exit 1; }
        OPT_URL="$2"
        source_count=$((source_count + 1))
        shift 2
        ;;
      --repo)
        [ "$#" -ge 2 ] || { fail "--repo 需要参数（owner/repo）。"; exit 1; }
        OPT_REPO="$2"
        source_count=$((source_count + 1))
        shift 2
        ;;
      --endpoint)
        [ "$#" -ge 2 ] || { fail "--endpoint 需要参数（host:port）。"; exit 1; }
        OPT_ENDPOINT="$2"
        shift 2
        ;;
      --port)
        [ "$#" -ge 2 ] || { fail "--port 需要参数（1-65535）。"; exit 1; }
        OPT_PORT="$2"
        shift 2
        ;;
      --keepalive)
        [ "$#" -ge 2 ] || { fail "--keepalive 需要参数（如 5m）。"; exit 1; }
        OPT_KEEPALIVE="$2"
        shift 2
        ;;
      --action)
        [ "$#" -ge 2 ] || { fail "--action 需要参数（4|6|d|w|menu|none）。"; exit 1; }
        OPT_ACTION="$2"
        shift 2
        ;;
      -y | --yes)
        ASSUME_YES=1
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h | --help)
        show_help
        exit 0
        ;;
      *)
        fail "未知参数: $1（使用 --help 查看用法）"
        exit 1
        ;;
    esac
  done

  if [ "$source_count" -gt 1 ]; then
    fail "--official、--url、--repo 互斥，只能指定其中一个。"
    exit 1
  fi
  if [ -n "$OPT_ACTION" ] && ! is_valid_action "$OPT_ACTION"; then
    fail "无效的 --action: ${OPT_ACTION}（仅支持: 4 | 6 | d | w | menu | none）"
    exit 1
  fi
}

# ====== Main ======
main() {
  parse_args "$@"
  detect_vps_env

  if [ "$DRY_RUN" -ne 1 ]; then
    if [ "$IS_LINUX" -ne 1 ]; then
      fail "本脚本仅适用于 Linux VPS（当前系统: ${OS_NAME}）。"
      exit 1
    fi
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
      fail "安装到 ${WARP_DIR} 与 ${INSTALL_BIN} 需要 root 权限。"
      printf '请使用 sudo 重新运行：\n  sudo bash %s\n' "${BASH_SOURCE[0]:-deploy.sh}"
      exit 1
    fi
    if [ "$ARCH" = "unsupported" ]; then
      fail "不支持的 CPU 架构: ${RAW_ARCH}（支持 amd64 / arm64 / 386 / s390x）"
      exit 1
    fi
    ensure_base_deps || exit 1
  fi

  read_existing_env_summary

  printf '\n'
  bold "============================================================"
  cyan "      warp-suite Linux VPS 一键交互部署 (v${DEPLOY_SCRIPT_VERSION})"
  bold "============================================================"
  local exist_label="未配置"
  [ -n "$EXIST_BASE_URL" ] && exist_label="已存在"
  printf '系统: %s | 架构: %s | 网络: %s | 现有配置: %s\n' \
    "$OS_PRETTY" "$RAW_ARCH" "$NETWORK_LABEL" "$exist_label"
  printf '%s\n' "------------------------------------------------------------"

  resolve_source_and_overrides || exit 1
  print_config_preview

  if [ "$DRY_RUN" -eq 1 ]; then
    ok "[DRY-RUN] 参数与配置预览完成，未对系统做任何修改。"
    exit 0
  fi

  local has_cli_source=0
  if [ "$OPT_OFFICIAL" -eq 1 ] || [ -n "$OPT_URL" ] || [ -n "$OPT_REPO" ]; then
    has_cli_source=1
  fi
  if [ "$ASSUME_YES" -ne 1 ] && [ "$has_cli_source" -eq 0 ]; then
    if ! prompt_confirm "确认下载校验并安装到当前 VPS 吗？" "y"; then
      info "已取消安装。"
      exit 0
    fi
  fi

  ensure_tmp || exit 1
  local sums_file="${TMP_DIR}/SHA256SUMS"
  local warp_tmp="${TMP_DIR}/warp.sh"
  local api_tmp="${TMP_DIR}/api.sh"
  local env_tmp="${TMP_DIR}/warp-suite.env"

  info "正在获取校验清单: ${ASSETS_BASE}/SHA256SUMS"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.3 --connect-timeout 10 --max-time 30 \
    -o "$sums_file" "${ASSETS_BASE}/SHA256SUMS"; then
    fail "无法下载 SHA256SUMS：${ASSETS_BASE}/SHA256SUMS"
    printf '\n'
    yellow "常见原因排查："
    case "$SOURCE_MODE" in
      official)
        printf '  1. VPS 当前无法访问 GitHub（可尝试切回自建 Worker + R2 或检查 DNS/IPv6 网络）。\n'
        ;;
      worker)
        printf '  1. Worker 地址填写错误，或自定义域名 TLS 证书尚未生效。\n'
        printf '  2. 尚未在你的 Fork 仓库运行 "Build & Sync Binaries" 同步至 R2。\n'
        ;;
      fork)
        printf '  1. GitHub 仓库名填写错误，或尚未运行 Actions 生成 upstream-binaries-latest Release。\n'
        ;;
    esac
    exit 1
  fi

  download_and_verify "${BASE_URL}/warp.sh" "warp.sh" "$sums_file" "$warp_tmp" || exit 1
  download_and_verify "${BASE_URL}/api.sh" "api.sh" "$sums_file" "$api_tmp" || exit 1
  write_env_file "$env_tmp" || exit 1

  mkdir -p "$WARP_DIR" && chmod 700 "$WARP_DIR"
  mv -f "$env_tmp" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  cp -f "$warp_tmp" "${WARP_DIR}/warp.sh" && chmod 700 "${WARP_DIR}/warp.sh"
  cp -f "$api_tmp" "${WARP_DIR}/api.sh" && chmod 700 "${WARP_DIR}/api.sh"
  ln -sf "${WARP_DIR}/warp.sh" "$INSTALL_BIN"

  printf '\n'
  ok "配置已写入 ${ENV_FILE}（权限 600）"
  ok "已安装 ${WARP_DIR}/warp.sh 与 ${WARP_DIR}/api.sh（已通过 SHA256SUMS 校验）"
  ok "全局命令已就绪：${INSTALL_BIN} -> 以后直接输入 warp 即可打开菜单！"

  launch_warp_action
}

main "$@"
