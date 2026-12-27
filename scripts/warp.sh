#!/usr/bin/env bash
# SPDX-License-Identifier: LicenseRef-MITNC-1.0
# warp-suite lightweight manager
# Single-screen flat menu (0-18) + CLI for WireGuard (IPv4/IPv6/Dual, Global/Non-Global,
# Kernel/wireguard-go switch), WireProxy SOCKS5, IPv4/IPv6 priority, Free/Zero Trust/License.

set -u

WARP_SUITE_VERSION="1.0.0-lite"
WARP_DIR="/etc/wireguard"
ENV_FILE="${WARP_DIR}/warp-suite.env"
ACCOUNT_FILE="${WARP_DIR}/warp-account.conf"
WG_CONF="${WARP_DIR}/warp.conf"
PROXY_CONF="${WARP_DIR}/proxy.conf"
NONGLOBAL_SCRIPT="${WARP_DIR}/NonGlobal.sh"
KEEPALIVE_SCRIPT="${WARP_DIR}/keepalive.sh"
INSTALL_BIN="/usr/local/bin/warp"
WG_GO_BIN="/usr/local/bin/wireguard-go"
WG_GO_MARKER="# warp-suite-wireguard-go"
PLACEHOLDER_BASE_URL="https://warp.example.com"
DEFAULT_CF_PUBKEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="

# Check whether env file is owned by root (when running as root) and not group/other writable.
is_safe_env_file() {
  local env_path="$1"
  [ -f "$env_path" ] && [ -r "$env_path" ] && [ ! -L "$env_path" ] || return 1

  if command -v stat >/dev/null 2>&1; then
    local uid perm
    uid="$(stat -c '%u' "$env_path" 2>/dev/null || true)"
    perm="$(stat -c '%a' "$env_path" 2>/dev/null || true)"
    if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "$uid" ] && [ "$uid" != "0" ]; then
      printf '\033[33;1m提示: %s 非 root 所有，已忽略加载。\033[0m\n' "$env_path" >&2
      return 1
    fi
    if [[ "$perm" =~ ^[0-7]{3,4}$ ]]; then
      local mode_num=$((8#$perm))
      if [ $((mode_num & 0022)) -ne 0 ]; then
        printf '\033[33;1m提示: %s 存在组/其他用户写权限 (%s)，已忽略加载。\033[0m\n' "$env_path" "$perm" >&2
        return 1
      fi
      return 0
    fi
  fi

  if [ -n "$(find "$env_path" -maxdepth 0 -perm /022 2>/dev/null || true)" ]; then
    printf '\033[33;1m提示: %s 存在组/其他用户写权限，已忽略加载。\033[0m\n' "$env_path" >&2
    return 1
  fi
  return 0
}

# Safe allowlisted KEY=VALUE loader (never executes shell code via source)
load_env_file() {
  local env_path="$1"
  is_safe_env_file "$env_path" || return 0

  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in
      "" | \#*) continue ;;
      *=*) ;;
      *) continue ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ "$val" =~ ^\"(.*)\"$ ]]; then
      val="${BASH_REMATCH[1]}"
    elif [[ "$val" =~ ^\'(.*)\'$ ]]; then
      val="${BASH_REMATCH[1]}"
    fi
    case "$key" in
      WARP_BASE_URL)           if [ -z "${WARP_BASE_URL+x}" ]; then WARP_BASE_URL="$val"; fi ;;
      WARP_IP_API)             if [ -z "${WARP_IP_API+x}" ]; then WARP_IP_API="$val"; fi ;;
      WARP_ASSETS_BASE)        if [ -z "${WARP_ASSETS_BASE+x}" ]; then WARP_ASSETS_BASE="$val"; fi ;;
      WARP_SOCKS_PORT)         if [ -z "${WARP_SOCKS_PORT+x}" ]; then WARP_SOCKS_PORT="$val"; fi ;;
      WARP_KEEPALIVE_INTERVAL) if [ -z "${WARP_KEEPALIVE_INTERVAL+x}" ]; then WARP_KEEPALIVE_INTERVAL="$val"; fi ;;
      WARP_ENDPOINT)           if [ -z "${WARP_ENDPOINT+x}" ]; then WARP_ENDPOINT="$val"; fi ;;
    esac
  done <"$env_path"
  return 0
}

load_env_file "$ENV_FILE"

WARP_BASE_URL="${WARP_BASE_URL:-${PLACEHOLDER_BASE_URL}}"
# Use unset-only expansion so explicit WARP_IP_API="" disables Worker IP API queries (Mode B).
WARP_IP_API="${WARP_IP_API-${WARP_BASE_URL}}"
WARP_ASSETS_BASE="${WARP_ASSETS_BASE:-${WARP_BASE_URL}/bin}"
WARP_SOCKS_PORT="${WARP_SOCKS_PORT:-40000}"
WARP_KEEPALIVE_INTERVAL="${WARP_KEEPALIVE_INTERVAL:-5m}"
WARP_ENDPOINT="${WARP_ENDPOINT:-}"

# Runtime state
TMP_DIR=""
SUMS_FILE=""
SCRIPT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]:-}" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
API_SCRIPT=""
OS_FAMILY=""
OS_SHORT="Linux"
ARCH=""
PKG_MGR=""
INIT_SYS=""
VIRT=""
IPV4_SUPPORT=0
IPV6_SUPPORT=0
LAN4=""
LAN6=""
IN_MENU=0

# Colors & error helpers
red()    { printf '\033[31;1m%s\033[0m\n' "$*"; }
green()  { printf '\033[32;1m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33;1m%s\033[0m\n' "$*"; }
fail()   { red "错误: $*" >&2; return 1; }
die()    { red "错误: $*" >&2; exit 1; }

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

require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    fail "此操作需要 root 权限，请使用 sudo 或切换至 root 后重试。"
    return 1
  fi
}

get_wg_quick_bin() {
  command -v wg-quick 2>/dev/null || echo "/usr/bin/wg-quick"
}

show_version() {
  echo "warp-suite ${WARP_SUITE_VERSION}"
}

show_help() {
  cat <<EOF
用法: warp [命令] [参数]    (版本: ${WARP_SUITE_VERSION})

不带参数运行进入一屏扁平交互菜单（0-18，无二级菜单）。

快捷命令:
  4                      安装/切换 WireGuard（仅 IPv4 出口）
  6                      安装/切换 WireGuard（仅 IPv6 出口）
  d                      安装/切换 WireGuard（双栈 IPv4+IPv6 出口）
  g                      切换 WireGuard 全局 / 非全局 (Table = off) 模式
  o                      开启 / 关闭 WireGuard 接口
  b                      切换 WireGuard 后端（内核 / wireguard-go）
  w [端口]               安装/重装 WireProxy SOCKS5 代理
  p [端口]               修改 WireProxy SOCKS5 监听端口
  s [4|6|d]              切换 IPv4 优先 / IPv6 优先 / 恢复系统默认
  n                      刷新出口 IP（Free 重注册，Team/Plus 重启重连）
  team                   登录 Zero Trust Team 账号
  status                 刷新并查看当前网络与 WARP 状态
  u                      彻底卸载 WARP 与 WireProxy
  -h, --help             显示帮助信息
  -v, --version          显示版本号

环境变量（也可写入 ${ENV_FILE}）:
  WARP_BASE_URL          一体化自建服务地址（默认: ${PLACEHOLDER_BASE_URL}）
  WARP_IP_API            IP 查询 Worker HTTPS 地址（置空则仅用 /cdn-cgi/trace）
  WARP_ASSETS_BASE       二进制与 SHA256SUMS 地址（默认: \${WARP_BASE_URL}/bin）
  WARP_SOCKS_PORT        WireProxy 默认端口（默认: 40000）
  WARP_KEEPALIVE_INTERVAL  保活检测间隔（默认: 5m）
  WARP_ENDPOINT          可选，覆盖默认 Endpoint（如 [2606:4700:d0::a29f:c001]:2408）
EOF
}

# ====== Strict Validators (prevent injection from API JSON into configs/scripts) ======
is_valid_ipv4() {
  local ip="${1:-}"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS=.
  local -a o
  read -r -a o <<<"$ip"
  local part
  for part in "${o[@]}"; do
    [[ "$part" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    [ "$part" -le 255 ] || return 1
  done
}

is_valid_ipv6() {
  local ip="${1:-}"
  [ -n "$ip" ] && [ "${#ip}" -le 45 ] || return 1
  [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]] || return 1
  [[ "$ip" == *:* ]] || return 1
  [[ "$ip" != *:::* ]] || return 1
  local dc="${ip//[^:]/}"
  [ "${#dc}" -ge 1 ] || return 1
  awk -v s="$ip" '
    BEGIN {
      if (gsub(/::/, "::", s) > 1) exit 1
      if (index(s, "::") > 0) {
        split(s, p, "::")
        ln = (p[1] == "") ? 0 : split(p[1], l, ":")
        rn = (p[2] == "") ? 0 : split(p[2], r, ":")
        if (ln + rn >= 8) exit 1
        for (i = 1; i <= ln; i++) if (l[i] !~ /^[0-9a-fA-F]{1,4}$/) exit 1
        for (i = 1; i <= rn; i++) if (r[i] !~ /^[0-9a-fA-F]{1,4}$/) exit 1
      } else {
        n = split(s, g, ":")
        if (n != 8) exit 1
        for (i = 1; i <= n; i++) if (g[i] !~ /^[0-9a-fA-F]{1,4}$/) exit 1
      }
      exit 0
    }'
}

is_valid_wg_key() {
  [[ "${1:-}" =~ ^[A-Za-z0-9+/]{42,43}=$ ]]
}

is_valid_reserved() {
  local r="${1:-}"
  [[ "$r" =~ ^\[([0-9]{1,3}),[[:space:]]([0-9]{1,3}),[[:space:]]([0-9]{1,3})\]$ ]] || return 1
  local b0="${BASH_REMATCH[1]}" b1="${BASH_REMATCH[2]}" b2="${BASH_REMATCH[3]}"
  [ "$b0" -le 255 ] && [ "$b1" -le 255 ] && [ "$b2" -le 255 ]
}

is_valid_endpoint() {
  local ep="${1:-}"
  if [[ "$ep" =~ ^\[[0-9a-fA-F:]+\]:([0-9]{1,5})$ ]]; then
    validate_port "${BASH_REMATCH[1]}"
    return $?
  fi
  if [[ "$ep" =~ ^[A-Za-z0-9.-]+:([0-9]{1,5})$ ]]; then
    validate_port "${BASH_REMATCH[1]}"
    return $?
  fi
  return 1
}

validate_port() {
  local port="${1:-}"
  [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

# ====== Strict HTTPS + SHA256 Verification (parent-shell safe) ======
fetch_sums_file() {
  local base="${WARP_ASSETS_BASE%/}"
  case "$base" in
    https://*) ;;
    *) fail "WARP_ASSETS_BASE 必须使用 https:// 协议: ${base}"; return 1 ;;
  esac
  ensure_tmp || return 1
  SUMS_FILE="${TMP_DIR}/SHA256SUMS"
  if [ ! -s "$SUMS_FILE" ]; then
    yellow "下载校验清单: ${base}/SHA256SUMS" >&2
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.3 --connect-timeout 10 --max-time 30 \
      -o "$SUMS_FILE" "${base}/SHA256SUMS" \
      || { fail "下载 SHA256SUMS 失败，请检查 ${base}/SHA256SUMS。"; return 1; }
  fi
}

download_verified_url() {
  local url="$1"
  local sum_name="$2"
  local dest_path="$3"

  case "$url" in
    https://*) ;;
    *) fail "下载地址必须使用 https:// 协议: ${url}"; return 1 ;;
  esac
  if ! command -v sha256sum >/dev/null 2>&1; then
    fail "缺少 sha256sum 命令，无法校验下载文件完整性。"
    return 1
  fi

  fetch_sums_file || return 1
  local expected_hash asset_file
  expected_hash="$(awk -v name="$sum_name" '$2 == name || $2 == ("*" name) {print $1; exit}' "$SUMS_FILE")"
  if [ -z "$expected_hash" ]; then
    fail "SHA256SUMS 中未找到 ${sum_name} 的校验值。"
    return 1
  fi

  ensure_tmp || return 1
  asset_file="${TMP_DIR}/${sum_name}"
  yellow "下载并校验: ${sum_name}" >&2
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.3 --connect-timeout 10 --max-time 120 \
    -o "$asset_file" "$url" \
    || { fail "下载 ${sum_name} 失败。"; return 1; }

  if ! printf '%s  %s\n' "$expected_hash" "$asset_file" | sha256sum -c - >/dev/null 2>&1; then
    fail "${sum_name} SHA256 校验失败，已中止！"
    return 1
  fi

  cp -f "$asset_file" "$dest_path"
}

download_verified() {
  local asset_name="$1"
  local dest_path="$2"
  download_verified_url "${WARP_ASSETS_BASE%/}/${asset_name}" "$asset_name" "$dest_path"
}

resolve_api_script() {
  if [ -n "$SCRIPT_DIR" ] && [ -f "${SCRIPT_DIR}/api.sh" ]; then
    API_SCRIPT="${SCRIPT_DIR}/api.sh"
  elif [ -f "${WARP_DIR}/api.sh" ]; then
    API_SCRIPT="${WARP_DIR}/api.sh"
  else
    require_root || return 1
    mkdir -p "$WARP_DIR"
    chmod 700 "$WARP_DIR"
    download_verified_url "${WARP_BASE_URL%/}/api.sh" "api.sh" "${WARP_DIR}/api.sh" || return 1
    chmod 700 "${WARP_DIR}/api.sh"
    API_SCRIPT="${WARP_DIR}/api.sh"
  fi
}

# ====== Environment Detection ======
detect_env() {
  local raw_arch
  raw_arch="$(uname -m)"
  case "$raw_arch" in
    x86_64 | amd64)   ARCH="amd64" ;;
    aarch64 | arm64)  ARCH="arm64" ;;
    i386 | i686)      ARCH="386" ;;
    s390x)            ARCH="s390x" ;;
    *)                die "不支持的 CPU 架构: ${raw_arch}" ;;
  esac

  if [ -r /etc/os-release ]; then
    # shellcheck source=/dev/null
    . /etc/os-release
    OS_SHORT="${NAME:-${ID:-Linux}} ${VERSION_ID:-}"
    case "${ID:-}" in
      debian)                                    OS_FAMILY="debian"; PKG_MGR="apt" ;;
      ubuntu)                                    OS_FAMILY="ubuntu"; PKG_MGR="apt" ;;
      centos | rhel | rocky | almalinux | fedora | ol)
                                                 OS_FAMILY="rhel"; PKG_MGR="dnf" ;;
      alpine)                                    OS_FAMILY="alpine"; PKG_MGR="apk" ;;
      arch | manjaro)                            OS_FAMILY="arch"; PKG_MGR="pacman" ;;
      *)
        case "${ID_LIKE:-}" in
          *debian* | *ubuntu*)                   OS_FAMILY="debian"; PKG_MGR="apt" ;;
          *rhel* | *fedora* | *centos*)          OS_FAMILY="rhel"; PKG_MGR="dnf" ;;
          *arch*)                                OS_FAMILY="arch"; PKG_MGR="pacman" ;;
          *)                                     OS_FAMILY="unknown"; PKG_MGR="unknown" ;;
        esac
        ;;
    esac
  fi

  if [ "$PKG_MGR" = "dnf" ] && ! command -v dnf >/dev/null 2>&1; then
    PKG_MGR="yum"
  fi

  if [ "$OS_FAMILY" = "alpine" ] || command -v rc-service >/dev/null 2>&1; then
    INIT_SYS="openrc"
  elif command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    INIT_SYS="systemd"
  else
    INIT_SYS="unknown"
  fi

  if command -v systemd-detect-virt >/dev/null 2>&1; then
    VIRT="$(systemd-detect-virt 2>/dev/null || echo "unknown")"
  elif [ -f /proc/1/cgroup ] && grep -qiE 'docker|lxc|containerd' /proc/1/cgroup; then
    VIRT="container"
  else
    VIRT="unknown"
  fi
}

# Detect physical host routing from main table only; never record dev warp tunnel IPs.
detect_host_network() {
  IPV4_SUPPORT=0
  IPV6_SUPPORT=0
  LAN4=""
  LAN6=""

  local def4 dev4 src4 route4
  def4="$(ip -4 route show table main default 2>/dev/null | awk '!/dev warp/{print; exit}' || true)"
  if [ -n "$def4" ]; then
    IPV4_SUPPORT=1
    dev4="$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$def4")"
    src4="$(awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' <<<"$def4")"
    if [ -n "$src4" ] && is_valid_ipv4 "$src4"; then
      LAN4="$src4"
    elif [ -n "$dev4" ]; then
      src4="$(ip -4 -o addr show dev "$dev4" scope global 2>/dev/null | awk '{print $4; exit}' | cut -d/ -f1 || true)"
      if [ -n "$src4" ] && is_valid_ipv4 "$src4"; then
        LAN4="$src4"
      fi
    fi
  else
    route4="$(ip -4 route get 1.1.1.1 2>/dev/null || true)"
    if [ -n "$route4" ] && [[ "$route4" != *"dev warp"* ]]; then
      IPV4_SUPPORT=1
      src4="$(awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' <<<"$route4")"
      if [ -n "$src4" ] && is_valid_ipv4 "$src4"; then
        LAN4="$src4"
      fi
    fi
  fi

  local def6 dev6 src6 route6
  def6="$(ip -6 route show table main default 2>/dev/null | awk '!/dev warp/{print; exit}' || true)"
  if [ -n "$def6" ]; then
    IPV6_SUPPORT=1
    dev6="$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$def6")"
    src6="$(awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' <<<"$def6")"
    if [ -n "$src6" ] && is_valid_ipv6 "$src6"; then
      LAN6="$src6"
    elif [ -n "$dev6" ]; then
      src6="$(ip -6 -o addr show dev "$dev6" scope global 2>/dev/null | awk '!/temporary/{print $4; exit}' | cut -d/ -f1 || true)"
      if [ -n "$src6" ] && is_valid_ipv6 "$src6"; then
        LAN6="$src6"
      fi
    fi
  else
    route6="$(ip -6 route get 2606:4700:4700::1111 2>/dev/null || true)"
    if [ -n "$route6" ] && [[ "$route6" != *"dev warp"* ]]; then
      IPV6_SUPPORT=1
      src6="$(awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' <<<"$route6")"
      if [ -n "$src6" ] && is_valid_ipv6 "$src6"; then
        LAN6="$src6"
      fi
    fi
  fi
}

# Expand :: into full 8 hextets before formatting the /64 prefix.
ipv6_to_prefix64() {
  local ip="$1"
  awk -v addr="$ip" '
    BEGIN {
      if (index(addr, "::") > 0) {
        split(addr, halves, "::")
        ln = (halves[1] == "") ? 0 : split(halves[1], left, ":")
        rn = (halves[2] == "") ? 0 : split(halves[2], right, ":")
        missing = 8 - ln - rn
        k = 0
        for (i = 1; i <= ln; i++) full[++k] = left[i]
        for (i = 1; i <= missing; i++) full[++k] = "0"
        for (i = 1; i <= rn; i++) full[++k] = right[i]
      } else {
        split(addr, full, ":")
      }
      printf "%s:%s:%s:%s::/64", full[1], full[2], full[3], full[4]
    }'
}

# ====== Account Field Helpers (shared across WG & WireProxy) ======
get_account_private_key() {
  [ -s "$ACCOUNT_FILE" ] || return 0
  awk -F'"' '/"private_key"/{print $4; exit}' "$ACCOUNT_FILE"
}

get_account_peer_pubkey() {
  local pub=""
  if [ -s "$ACCOUNT_FILE" ]; then
    pub="$(awk '/"peers"/{in_p=1} in_p && /"public_key"/{split($0,a,"\""); print a[4]; exit}' "$ACCOUNT_FILE")"
  fi
  printf '%s' "${pub:-$DEFAULT_CF_PUBKEY}"
}

get_account_v4() {
  local v4=""
  if [ -s "$ACCOUNT_FILE" ]; then
    v4="$(awk '/"addresses"/{in_a=1} in_a && /"v4"/{split($0,a,"\""); print a[4]; exit}' "$ACCOUNT_FILE")"
  fi
  printf '%s' "${v4:-172.16.0.2}"
}

get_account_v6() {
  if [ -s "$ACCOUNT_FILE" ]; then
    awk '/"addresses"/{in_a=1} in_a && /"v6"/{split($0,a,"\""); print a[4]; exit}' "$ACCOUNT_FILE"
  fi
}

get_account_endpoint() {
  local ep="" ep4="" ep6=""
  if [ -s "$ACCOUNT_FILE" ]; then
    ep4="$(awk '/"endpoint"/{in_e=1} in_e && /"v4"/{split($0,a,"\""); print a[4]; exit}' "$ACCOUNT_FILE")"
    ep6="$(awk '/"endpoint"/{in_e=1} in_e && /"v6"/{split($0,a,"\""); print a[4]; exit}' "$ACCOUNT_FILE")"
    ep4="${ep4//:0/:2408}"
    # Replace trailing :0 port on bracketed IPv6 endpoint without touching :: zeros.
    ep6="${ep6%\]:0}]:2408"
    if [ "$IPV4_SUPPORT" -eq 0 ] && [ "$IPV6_SUPPORT" -eq 1 ]; then
      [ -n "$ep6" ] && is_valid_endpoint "$ep6" && ep="$ep6"
    else
      if [ -n "$ep4" ] && is_valid_endpoint "$ep4"; then
        ep="$ep4"
      elif [ -n "$ep6" ] && is_valid_endpoint "$ep6"; then
        ep="$ep6"
      fi
    fi
  fi
  printf '%s' "$ep"
}

get_account_reserved() {
  [ -s "$ACCOUNT_FILE" ] || return 0
  awk '
    /"reserved"[[:space:]]*:[[:space:]]*\[/{in_r=1; sub(/.*\[/, "")}
    in_r{
      buf=buf $0
      if ($0 ~ /\]/) {
        sub(/\].*/, "", buf); gsub(/[[:space:]]+/, "", buf); gsub(/,/, ", ", buf)
        print "[" buf "]"; exit
      }
    }' "$ACCOUNT_FILE"
}

get_account_type() {
  if [ ! -s "$ACCOUNT_FILE" ]; then
    printf 'none'
    return
  fi
  local acc_type org warp_plus
  acc_type="$(awk -F'"' '/"account_type"/{print $4; exit}' "$ACCOUNT_FILE")"
  org="$(awk -F'"' '/"organization"/{print $4; exit}' "$ACCOUNT_FILE")"
  if [ "$acc_type" = "team" ] || [ -n "$org" ]; then
    printf 'team'
    return
  fi
  warp_plus="$(awk '/"warp_plus"/{sub(/.*:[[:space:]]*/, ""); sub(/[^a-zA-Z0-9].*/, ""); print; exit}' "$ACCOUNT_FILE")"
  if [ "$acc_type" = "limited" ] || [ "$warp_plus" = "true" ]; then
    printf 'plus'
    return
  fi
  printf 'free'
}

get_account_label() {
  local t
  t="$(get_account_type)"
  case "$t" in
    team)
      local org
      org="$(awk -F'"' '/"organization"/{print $4; exit}' "$ACCOUNT_FILE")"
      if [ -n "$org" ]; then
        printf 'Zero Trust (%s)' "$org"
      else
        printf 'Zero Trust Team'
      fi
      ;;
    plus) printf 'WARP+' ;;
    free) printf '免费账号' ;;
    *)    printf '未注册' ;;
  esac
}

# Match explicit warp-suite marker because stock wg-quick already mentions "wireguard-go".
get_wg_backend() {
  local wg_quick
  wg_quick="$(get_wg_quick_bin)"
  if [ -f "$wg_quick" ] && grep -qF "$WG_GO_MARKER" "$wg_quick"; then
    printf 'wireguard-go'
  else
    printf '内核'
  fi
}

# ====== Unified IPv4 / IPv6 & WARP Probe ======
probe_ip() {
  local family="$1"
  local iface="${2:-}"
  local proxy="${3:-}"
  PROBE_IP=""
  PROBE_TRACE=""
  PROBE_COUNTRY=""
  PROBE_ASN=""
  PROBE_ISP=""

  local -a curl_args=( -fsSL --proto '=https' --proto-redir '=https' --tlsv1.3 --connect-timeout 4 --max-time 6 "-${family}" )
  [ -n "$iface" ] && curl_args+=( --interface "$iface" )
  [ -n "$proxy" ] && curl_args+=( --proxy "$proxy" )

  local trace_out
  trace_out="$(curl "${curl_args[@]}" "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null || true)"
  if [ -n "$trace_out" ]; then
    PROBE_IP="$(awk -F= '/^ip=/{sub(/\r$/, "", $2); print $2; exit}' <<<"$trace_out")"
    PROBE_TRACE="$(awk -F= '/^warp=/{sub(/\r$/, "", $2); print $2; exit}' <<<"$trace_out")"
  fi

  local api_base="${WARP_IP_API%/}"
  if [ -n "$api_base" ] && [ "$api_base" != "$PLACEHOLDER_BASE_URL" ]; then
    case "$api_base" in
      https://*)
        local json_out=""
        json_out="$(curl "${curl_args[@]}" "${api_base}/?lang=zh-CN" 2>/dev/null || true)"
        if [ -n "$json_out" ]; then
          [ -z "$PROBE_IP" ] && PROBE_IP="$(awk -F'"' '/"ip"[[:space:]]*:/{print $4; exit}' <<<"$json_out")"
          [ -z "$PROBE_TRACE" ] && PROBE_TRACE="$(awk -F'"' '/"warp"[[:space:]]*:/{print $4; exit}' <<<"$json_out")"
          PROBE_COUNTRY="$(awk -F'"' '/"country"[[:space:]]*:/{print $4; exit}' <<<"$json_out")"
          PROBE_ASN="$(awk -F'"' '/"asn"[[:space:]]*:/{print $4; exit}' <<<"$json_out")"
          PROBE_ISP="$(awk -F'"' '/"isp"[[:space:]]*:/{print $4; exit}' <<<"$json_out")"
        fi
        ;;
    esac
  fi
}

format_warp_tag() {
  case "${1:-}" in
    plus) printf 'WARP+' ;;
    on)   printf 'WARP' ;;
    off)  printf '普通' ;;
    *)    printf '离线' ;;
  esac
}

format_probe_line() {
  local ip="$1" trace="$2" country="$3" asn="$4" isp="$5"
  local meta=""
  [ -n "$country" ] && meta="${country}"
  if [ -n "$asn" ]; then
    meta+="${meta:+ }${asn}"
  fi
  if [ -n "$isp" ]; then
    meta+="${meta:+ }${isp}"
  fi
  printf '%s [%s]%s\n' "${ip:-不可用}" "$(format_warp_tag "$trace")" "${meta:+ ${meta}}"
}

# ====== IPv4 / IPv6 Outbound Priority (/etc/gai.conf) ======
get_stack_priority() {
  local prio=""
  if [ -r /etc/gai.conf ]; then
    prio="$(awk '/^precedence[[:space:]]+::ffff:0:0\/96[[:space:]]+[0-9]+/{val=$3} END{print val}' /etc/gai.conf)"
  fi

  case "$prio" in
    100) printf 'IPv4 优先' ;;
    10)  printf 'IPv6 优先' ;;
    *)   printf '系统默认' ;;
  esac
}

set_stack_priority() {
  require_root || return 1
  local choice="${1:-}"

  if [ "$OS_FAMILY" = "alpine" ]; then
    yellow "提示: Alpine Linux 使用 musl libc，不读取 glibc 的 /etc/gai.conf。"
  fi

  if [ -z "$choice" ]; then
    read -rp "请选择出站优先级 [4=IPv4优先 / 6=IPv6优先 / d=系统默认]: " choice || return 1
  fi

  case "${choice,,}" in
    4 | 6 | d) ;;
    *) fail "无效选项: ${choice}（仅支持 4 / 6 / d）。"; return 1 ;;
  esac

  touch /etc/gai.conf
  sed -i -E '/^precedence[[:space:]]+::ffff:0:0\/96/d; /^label[[:space:]]+2002::\/16/d' /etc/gai.conf

  case "${choice,,}" in
    4)
      echo "precedence ::ffff:0:0/96  100" >> /etc/gai.conf
      green "已设置为: IPv4 优先"
      ;;
    6)
      # Prefer precedence=10 instead of a lone label line (which overrides glibc's RFC 6724 label table).
      echo "precedence ::ffff:0:0/96  10" >> /etc/gai.conf
      green "已设置为: IPv6 优先"
      ;;
    d)
      green "已恢复系统默认出站优先级。"
      ;;
  esac
}

# ====== Packages & WireGuard Backend (Kernel / wireguard-go) ======
install_packages() {
  local need_wg="${1:-1}"
  yellow "安装系统依赖..."

  case "$PKG_MGR" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y >/dev/null || { fail "apt-get update 失败。"; return 1; }
      local pkgs=( curl ca-certificates iproute2 iptables tar openssl )
      if [ "$need_wg" -eq 1 ]; then
        pkgs+=( wireguard-tools openresolv )
        if [ "$OS_FAMILY" = "ubuntu" ] && [ -r /etc/os-release ]; then
          local ver_id
          ver_id="$(awk -F= '/^VERSION_ID=/{gsub(/"/,"",$2); print substr($2,1,2)}' /etc/os-release)"
          if [[ "$ver_id" =~ ^[0-9]+$ ]] && [ "$ver_id" -ge 24 ]; then
            pkgs=( curl ca-certificates iproute2 iptables tar openssl wireguard-tools resolvconf )
          fi
        fi
      fi
      apt-get install -y --no-install-recommends "${pkgs[@]}" || { fail "依赖安装失败。"; return 1; }
      ;;
    dnf | yum)
      local pkgs=( curl ca-certificates iproute iptables tar openssl )
      if [ "$need_wg" -eq 1 ]; then
        pkgs+=( wireguard-tools )
        yellow "提示: RHEL/Rocky/Alma 8 若提示找不到 wireguard-tools，请先启用 EPEL 源。"
      fi
      "$PKG_MGR" install -y "${pkgs[@]}" || { fail "依赖安装失败。"; return 1; }
      ;;
    apk)
      local pkgs=( bash curl ca-certificates iproute2 iptables ip6tables tar openssl openrc )
      [ "$need_wg" -eq 1 ] && pkgs+=( wireguard-tools openresolv )
      apk add --no-cache "${pkgs[@]}" || { fail "依赖安装失败。"; return 1; }
      ;;
    pacman)
      local pkgs=( curl ca-certificates iproute2 iptables tar openssl )
      [ "$need_wg" -eq 1 ] && pkgs+=( wireguard-tools openresolv )
      pacman -Sy --noconfirm --needed "${pkgs[@]}" || { fail "依赖安装失败。"; return 1; }
      ;;
    *)
      fail "不支持的包管理器，请手动安装 curl/iproute2/iptables/openssl/wireguard-tools。"
      return 1
      ;;
  esac
}

kernel_wg_available() {
  modprobe wireguard >/dev/null 2>&1 || true
  if ip link add dev wgprobe0 type wireguard >/dev/null 2>&1; then
    ip link del dev wgprobe0 >/dev/null 2>&1 || true
    return 0
  fi
  return 1
}

prepare_userspace_wg_bin() {
  if [ ! -e /dev/net/tun ]; then
    fail "未检测到 /dev/net/tun，请在面板开启 TUN。"
    return 1
  fi
  if [ ! -x "$WG_GO_BIN" ]; then
    download_verified "wireguard-go-reserved_linux_${ARCH}" "$WG_GO_BIN" || return 1
    chmod 755 "$WG_GO_BIN"
  fi
}

enable_userspace_wg() {
  prepare_userspace_wg_bin || return 1

  local wg_quick
  wg_quick="$(get_wg_quick_bin)"
  if [ ! -f "$wg_quick" ]; then
    fail "未找到 wg-quick (${wg_quick})，请先安装 wireguard-tools。"
    return 1
  fi
  if [ ! -f "${wg_quick}.origin" ]; then
    cp -f "$wg_quick" "${wg_quick}.origin"
  fi
  if ! grep -qF "$WG_GO_MARKER" "$wg_quick"; then
    local patched
    ensure_tmp || return 1
    patched="${TMP_DIR}/wg-quick.patched"
    awk -v bin="$WG_GO_BIN" -v marker="$WG_GO_MARKER" '
      /^[[:space:]]*add_if$/ {
        print "# " $0
        print "\t" bin " \"$INTERFACE\" " marker
        next
      }
      { print }
    ' "${wg_quick}.origin" >"$patched" || { fail "修补 wg-quick 失败。"; return 1; }
    chmod 755 "$patched"
    mv -f "$patched" "$wg_quick"
  fi
  if ! grep -qF "$WG_GO_MARKER" "$wg_quick"; then
    fail "未能自动修补 ${wg_quick}，请检查其 add_if 函数格式。"
    return 1
  fi
  green "已启用 wireguard-go-reserved 用户态后端。"
}

ensure_wg_backend() {
  if [ "$(get_wg_backend)" = "wireguard-go" ]; then
    enable_userspace_wg || return 1
    return 0
  fi
  if kernel_wg_available; then
    green "检测到内核原生 WireGuard 支持。"
  else
    yellow "内核不支持原生 WireGuard，自动切换至 wireguard-go-reserved..."
    enable_userspace_wg || return 1
  fi
}

toggle_wg_backend() {
  require_root || return 1
  [ -f "$WG_CONF" ] || { fail "尚未安装 WireGuard 模式 (${WG_CONF} 不存在)。"; return 1; }

  local wg_quick
  wg_quick="$(get_wg_quick_bin)"

  if [ "$(get_wg_backend)" = "wireguard-go" ]; then
    if ! kernel_wg_available; then
      fail "当前内核不支持原生 WireGuard，无法从 wireguard-go 切回内核。"
      return 1
    fi
    wg_service_ctl down
    if [ -f "${wg_quick}.origin" ]; then
      cp -f "${wg_quick}.origin" "$wg_quick"
    fi
    wg_service_ctl up || return 1
    green "已切换为: 内核 WireGuard 后端。"
  else
    # Verify /dev/net/tun and download binary BEFORE tearing down working kernel WG.
    prepare_userspace_wg_bin || return 1
    wg_service_ctl down
    enable_userspace_wg || { wg_service_ctl up >/dev/null 2>&1 || true; return 1; }
    wg_service_ctl up || return 1
    green "已切换为: wireguard-go-reserved 后端（支持 #Reserved）。"
  fi
}

# ====== Self-Install & Config Writers ======
install_self_files() {
  mkdir -p "$WARP_DIR"
  chmod 700 "$WARP_DIR"

  local src_script="${BASH_SOURCE[0]:-}"
  local self_path=""
  if [ -n "$src_script" ] && [ -f "$src_script" ] && [ -s "$src_script" ]; then
    self_path="$(readlink -f "$src_script" 2>/dev/null || printf '%s' "$src_script")"
  fi

  if [ -n "$self_path" ] && [ -f "$self_path" ] && [ -s "$self_path" ]; then
    if [ "$self_path" != "${WARP_DIR}/warp.sh" ]; then
      cp -f "$self_path" "${WARP_DIR}/warp.sh"
    fi
  else
    download_verified_url "${WARP_BASE_URL%/}/warp.sh" "warp.sh" "${WARP_DIR}/warp.sh" || return 1
  fi
  chmod 700 "${WARP_DIR}/warp.sh"

  if [ "$API_SCRIPT" != "${WARP_DIR}/api.sh" ]; then
    cp -f "$API_SCRIPT" "${WARP_DIR}/api.sh"
  fi
  chmod 700 "${WARP_DIR}/api.sh"
  API_SCRIPT="${WARP_DIR}/api.sh"

  ln -sf "${WARP_DIR}/warp.sh" "$INSTALL_BIN"
}

ensure_account() {
  if [ -s "$ACCOUNT_FILE" ] && grep -q '"private_key"' "$ACCOUNT_FILE"; then
    return 0
  fi
  yellow "正在通过本地 api.sh 注册免费 WARP 账号..."
  mkdir -p "$WARP_DIR"
  chmod 700 "$WARP_DIR"
  local reg_err=""
  if ! reg_err="$(bash "$API_SCRIPT" --register --file "$ACCOUNT_FILE" 2>&1 >/dev/null)"; then
    [ -n "$reg_err" ] && red "$reg_err" >&2
    fail "WARP 账号注册失败，请检查网络连接。"
    return 1
  fi
  chmod 600 "$ACCOUNT_FILE"
  green "免费 WARP 账号注册成功。"
}

# Probe outer Path MTU and subtract WireGuard overhead (60B IPv4 / 80B IPv6).
probe_mtu() {
  local mtu=1280
  if command -v ping >/dev/null 2>&1; then
    local target="" flag="" overhead=60 header=28
    local -a payloads=( 1452 1412 1372 1332 )
    if [ "$IPV4_SUPPORT" -eq 1 ]; then
      target="162.159.192.1"
      flag="-4"
      header=28
      overhead=60
      payloads=( 1452 1412 1372 1332 )
    elif [ "$IPV6_SUPPORT" -eq 1 ]; then
      target="2606:4700:d0::a29f:c001"
      flag="-6"
      header=48
      overhead=80
      payloads=( 1452 1412 1352 1312 )
    fi
    if [ -n "$target" ]; then
      local payload path_mtu wg_mtu
      for payload in "${payloads[@]}"; do
        if ping "$flag" -c 1 -W 2 -M "do" -s "$payload" "$target" >/dev/null 2>&1; then
          path_mtu=$((payload + header))
          wg_mtu=$((path_mtu - overhead))
          [ "$wg_mtu" -gt 1420 ] && wg_mtu=1420
          [ "$wg_mtu" -lt 1280 ] && wg_mtu=1280
          mtu="$wg_mtu"
          break
        fi
      done
    fi
  fi
  printf '%s' "$mtu"
}

write_nonglobal_script() {
  local tun_v4 tun_v6
  tun_v4="$(get_account_v4)"
  tun_v6="$(get_account_v6)"

  is_valid_ipv4 "$tun_v4" || { fail "账户文件中的隧道 IPv4 非法: ${tun_v4}"; return 1; }
  if [ -n "$tun_v6" ] && ! is_valid_ipv6 "$tun_v6"; then
    fail "账户文件中的隧道 IPv6 非法: ${tun_v6}"
    return 1
  fi

  local v6_start="    ip -6 rule delete oif warp lookup 51820 2>/dev/null || true
    ip -6 rule add oif warp lookup 51820 2>/dev/null || true"
  local v6_stop="    ip -6 rule delete oif warp lookup 51820 2>/dev/null || true"
  if [ -n "$tun_v6" ]; then
    v6_start="    ip -6 rule delete from \"\${TUN_V6}\" lookup 51820 2>/dev/null || true
    ip -6 rule add from \"\${TUN_V6}\" lookup 51820 2>/dev/null || true
${v6_start}"
    v6_stop="    ip -6 rule delete from \"\${TUN_V6}\" lookup 51820 2>/dev/null || true
${v6_stop}"
  fi

  (
    umask 077
    cat > "$NONGLOBAL_SCRIPT" <<EOF
#!/usr/bin/env bash
set -u
TUN_V4='${tun_v4}'
TUN_V6='${tun_v6}'
case "\${1:-}" in
  start)
    ip -4 rule delete from "\${TUN_V4}" lookup 51820 2>/dev/null || true
    ip -4 rule delete table main suppress_prefixlength 0 2>/dev/null || true
    ip -4 rule add from "\${TUN_V4}" lookup 51820 2>/dev/null || true
    ip -4 rule add table main suppress_prefixlength 0 2>/dev/null || true
    ip -4 route replace default dev warp table 51820 2>/dev/null || true
${v6_start}
    ip -6 rule delete table main suppress_prefixlength 0 2>/dev/null || true
    ip -6 rule add table main suppress_prefixlength 0 2>/dev/null || true
    ip -6 route replace default dev warp table 51820 2>/dev/null || true
    ;;
  stop)
    ip -4 rule delete from "\${TUN_V4}" lookup 51820 2>/dev/null || true
    ip -4 rule delete table main suppress_prefixlength 0 2>/dev/null || true
    ip -4 route flush table 51820 2>/dev/null || true
${v6_stop}
    ip -6 rule delete table main suppress_prefixlength 0 2>/dev/null || true
    ip -6 route flush table 51820 2>/dev/null || true
    ;;
esac
EOF
  )
  chmod 700 "$NONGLOBAL_SCRIPT"
}

write_keepalive_script() {
  local safe_interval="5m"
  if [[ "$WARP_KEEPALIVE_INTERVAL" =~ ^[0-9]+[smhd]?$ ]]; then
    safe_interval="$WARP_KEEPALIVE_INTERVAL"
  fi

  (
    umask 077
    cat > "$KEEPALIVE_SCRIPT" <<EOF
#!/usr/bin/env bash
set -u
LOCK="/var/run/warp-keepalive.lock"
PIDFILE="/var/run/warp-keepalive.pid"
INTERVAL="\${WARP_KEEPALIVE_INTERVAL:-${safe_interval}}"
WG_CONF="${WG_CONF}"
WARP_BIN="${INSTALL_BIN}"
HAVE_FLOCK=0
command -v flock >/dev/null 2>&1 && HAVE_FLOCK=1

probe_warp_health() {
  local has_v4=1 has_v6=1
  if [ -r "\$WG_CONF" ]; then
    grep -q '^#AllowedIPs = 0\.0\.0\.0/0' "\$WG_CONF" && has_v4=0
    grep -q '^#AllowedIPs = ::/0' "\$WG_CONF" && has_v6=0
  fi
  [ "\$has_v4" -eq 0 ] && [ "\$has_v6" -eq 0 ] && return 1
  if [ "\$has_v4" -eq 1 ]; then
    curl -fsSL -4 --proto '=https' --proto-redir '=https' --tlsv1.3 --interface warp --connect-timeout 4 --max-time 6 \
      "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null | tr -d '\r' | grep -qE '^warp=(on|plus)\$' || return 1
  fi
  if [ "\$has_v6" -eq 1 ]; then
    curl -fsSL -6 --proto '=https' --proto-redir '=https' --tlsv1.3 --interface warp --connect-timeout 4 --max-time 6 \
      "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null | tr -d '\r' | grep -qE '^warp=(on|plus)\$' || return 1
  fi
  return 0
}

trigger_refresh() {
  if command -v systemd-run >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    # Run outside wg-quick@warp.service cgroup so systemctl stop does not kill the refresher.
    systemctl reset-failed warp-keepalive-refresh.service >/dev/null 2>&1 || true
    systemd-run --setenv=WARP_KEEPALIVE_TRIGGER=1 --unit=warp-keepalive-refresh --no-block "\$WARP_BIN" n >/dev/null 2>&1 || true
  else
    WARP_KEEPALIVE_TRIGGER=1 "\$WARP_BIN" n >/dev/null 2>&1 9>&- &
  fi
}

case "\${1:-}" in
  start)
    if [ "\$HAVE_FLOCK" -eq 1 ]; then
      exec 9>"\$LOCK"
      try_cnt=0
      while ! flock -n 9; do
        try_cnt=\$((try_cnt + 1))
        [ "\$try_cnt" -ge 5 ] && exit 0
        sleep 1
      done
    elif [ -s "\$PIDFILE" ]; then
      old_pid="\$(cat "\$PIDFILE" 2>/dev/null || true)"
      if [ -n "\$old_pid" ] && kill -0 "\$old_pid" 2>/dev/null; then
        exit 0
      fi
    fi
    nohup "\$0" loop >/dev/null 2>&1 &
    echo "\$!" >"\$PIDFILE"
    ;;
  stop)
    if [ -s "\$PIDFILE" ]; then
      pid="\$(cat "\$PIDFILE" 2>/dev/null || true)"
      if [ -n "\$pid" ] && [ "\$pid" != "\$\$" ]; then
        kill "\$pid" 2>/dev/null || true
      fi
      rm -f "\$PIDFILE"
    fi
    for pid in \$(ps -o pid=,args= 2>/dev/null | awk '/[k]eepalive\.sh loop/{print \$1}'); do
      [ "\$pid" != "\$\$" ] && kill "\$pid" 2>/dev/null || true
    done
    ;;
  loop)
    sleep_pid=""
    trap '[ -n "\$sleep_pid" ] && kill "\$sleep_pid" 2>/dev/null || true; rm -f "\$PIDFILE"; exit 0' TERM INT
    echo "\$\$" >"\$PIDFILE"
    fail_cnt=0
    while true; do
      if wg show warp >/dev/null 2>&1 && probe_warp_health; then
        fail_cnt=0
      else
        fail_cnt=\$((fail_cnt + 1))
        if [ "\$fail_cnt" -ge 2 ]; then
          fail_cnt=0
          trigger_refresh
        else
          sleep 5 9>&- &
          sleep_pid=\$!
          wait "\$sleep_pid" 2>/dev/null || true
          sleep_pid=""
          continue
        fi
      fi
      sleep "\$INTERVAL" 9>&- &
      sleep_pid=\$!
      wait "\$sleep_pid" 2>/dev/null || true
      sleep_pid=""
    done
    ;;
esac
EOF
  )
  chmod 700 "$KEEPALIVE_SCRIPT"
}

write_helper_scripts() {
  write_nonglobal_script || return 1
  write_keepalive_script || return 1
}

write_wg_conf() {
  local mode="$1"      # 4 | 6 | d
  local nonglobal="$2" # 0 | 1

  local priv_key addr_v4 addr_v6 peer_pub reserved mtu dns dns_line endpoint
  priv_key="$(get_account_private_key)"
  addr_v4="$(get_account_v4)"
  addr_v6="$(get_account_v6)"
  peer_pub="$(get_account_peer_pubkey)"
  reserved="$(get_account_reserved)"

  is_valid_wg_key "$priv_key" || { fail "账户文件缺少或包含非法 private_key: ${ACCOUNT_FILE}"; return 1; }
  is_valid_wg_key "$peer_pub" || { fail "账户文件包含非法 peer public_key: ${ACCOUNT_FILE}"; return 1; }
  is_valid_ipv4 "$addr_v4" || { fail "账户文件包含非法隧道 IPv4: ${addr_v4}"; return 1; }
  is_valid_ipv6 "$addr_v6" || { fail "账户文件缺少或包含非法 IPv6 地址: ${ACCOUNT_FILE}"; return 1; }
  if [ -n "$reserved" ] && ! is_valid_reserved "$reserved"; then
    fail "账户文件包含非法 reserved 值: ${reserved}"
    return 1
  fi

  mtu="$(probe_mtu)"
  if [ -n "$WARP_ENDPOINT" ]; then
    if is_valid_endpoint "$WARP_ENDPOINT"; then
      endpoint="$WARP_ENDPOINT"
    else
      yellow "提示: WARP_ENDPOINT 格式非法 (${WARP_ENDPOINT})，已回退默认 Endpoint。" >&2
      endpoint=""
    fi
  fi
  if [ -z "${endpoint:-}" ]; then
    endpoint="$(get_account_endpoint)"
  fi
  if [ -z "${endpoint:-}" ]; then
    if [ "$IPV4_SUPPORT" -eq 0 ] && [ "$IPV6_SUPPORT" -eq 1 ]; then
      endpoint="[2606:4700:d0::a29f:c001]:2408"
    else
      endpoint="engage.cloudflareclient.com:2408"
    fi
  fi

  local allow4="AllowedIPs = 0.0.0.0/0"
  local allow6="AllowedIPs = ::/0"
  case "$mode" in
    4) allow6="#${allow6}"; dns="1.1.1.1, 8.8.8.8, 2606:4700:4700::1111" ;;
    6) allow4="#${allow4}"; dns="2606:4700:4700::1111, 2001:4860:4860::8888, 1.1.1.1" ;;
    d) dns="1.1.1.1, 8.8.8.8, 2606:4700:4700::1111" ;;
    *) fail "无效模式: ${mode}"; return 1 ;;
  esac

  if command -v resolvconf >/dev/null 2>&1; then
    dns_line="DNS = ${dns}"
  else
    dns_line="#DNS = ${dns}"
    yellow "提示: 未检测到 resolvconf，已注释 wg-quick DNS 行以避免启动失败。"
  fi

  local rules=""
  if [ -n "$LAN4" ]; then
    rules+="PostUp = ip -4 rule add from ${LAN4} lookup main"$'\n'
    rules+="PostDown = ip -4 rule delete from ${LAN4} lookup main"$'\n'
  fi
  if [ -n "$LAN6" ]; then
    local lan6_cidr
    lan6_cidr="$(ipv6_to_prefix64 "$LAN6")"
    rules+="PostUp = ip -6 rule add from ${lan6_cidr} lookup main"$'\n'
    rules+="PostDown = ip -6 rule delete from ${lan6_cidr} lookup main"$'\n'
  fi

  local cidr
  for cidr in 172.17.0.0/16 172.18.0.0/15 172.20.0.0/14 172.24.0.0/13 192.168.0.0/16; do
    rules+="PostUp = ip -4 rule add from ${cidr} lookup main"$'\n'
    rules+="PostDown = ip -4 rule delete from ${cidr} lookup main"$'\n'
  done

  local table_line="#Table = off"
  local ng_up="#PostUp = ${NONGLOBAL_SCRIPT} start"
  local ng_down="#PostDown = ${NONGLOBAL_SCRIPT} stop"
  if [ "$nonglobal" -eq 1 ]; then
    table_line="Table = off"
    ng_up="PostUp = ${NONGLOBAL_SCRIPT} start"
    ng_down="PostDown = ${NONGLOBAL_SCRIPT} stop"
  fi

  (
    umask 077
    cat > "$WG_CONF" <<EOF
[Interface]
PrivateKey = ${priv_key}
Address = ${addr_v4}/32
Address = ${addr_v6}/128
${dns_line}
MTU = ${mtu}
${rules}#Reserved = ${reserved:-[0, 0, 0]}
${table_line}
${ng_up}
${ng_down}
PostUp = ${KEEPALIVE_SCRIPT} start
PostDown = ${KEEPALIVE_SCRIPT} stop

[Peer]
PublicKey = ${peer_pub}
${allow4}
${allow6}
Endpoint = ${endpoint}
PersistentKeepalive = 30
EOF
  )
  chmod 600 "$WG_CONF"
}

write_proxy_conf() {
  local port="$1"
  local priv_key addr_v4 addr_v6 peer_pub endpoint
  priv_key="$(get_account_private_key)"
  addr_v4="$(get_account_v4)"
  addr_v6="$(get_account_v6)"
  peer_pub="$(get_account_peer_pubkey)"
  endpoint="$(get_account_endpoint)"
  if [ -z "$endpoint" ]; then
    endpoint="$(awk '/"endpoint"/{in_e=1} in_e && /"host"/{split($0,a,"\""); print a[4]; exit}' "$ACCOUNT_FILE")"
    endpoint="${endpoint//:0/:2408}"
  fi
  if [ -n "$WARP_ENDPOINT" ]; then
    if is_valid_endpoint "$WARP_ENDPOINT"; then
      endpoint="$WARP_ENDPOINT"
    else
      yellow "提示: WARP_ENDPOINT 格式非法 (${WARP_ENDPOINT})，已回退默认 Endpoint。" >&2
    fi
  fi
  if [ -z "$endpoint" ] || ! is_valid_endpoint "$endpoint"; then
    if [ "$IPV4_SUPPORT" -eq 0 ] && [ "$IPV6_SUPPORT" -eq 1 ]; then
      endpoint="[2606:4700:d0::a29f:c001]:2408"
    else
      endpoint="engage.cloudflareclient.com:2408"
    fi
  fi

  is_valid_wg_key "$priv_key" || { fail "账户文件缺少或包含非法 private_key: ${ACCOUNT_FILE}"; return 1; }
  is_valid_wg_key "$peer_pub" || { fail "账户文件包含非法 peer public_key: ${ACCOUNT_FILE}"; return 1; }
  is_valid_ipv4 "$addr_v4" || { fail "账户文件包含非法隧道 IPv4: ${addr_v4}"; return 1; }
  is_valid_ipv6 "$addr_v6" || { fail "账户文件缺少或包含非法 IPv6 地址: ${ACCOUNT_FILE}"; return 1; }

  (
    umask 077
    cat > "$PROXY_CONF" <<EOF
[Interface]
Address = ${addr_v4}/32, ${addr_v6}/128
MTU = 1280
PrivateKey = ${priv_key}
DNS = 1.1.1.1, 2606:4700:4700::1111

[Peer]
PublicKey = ${peer_pub}
Endpoint = ${endpoint}
KeepAlive = 25

[Socks5]
BindAddress = 127.0.0.1:${port}

[Resolve]
ResolveStrategy = auto
EOF
  )
  chmod 600 "$PROXY_CONF"
}

reload_active_services() {
  if [ -f "$WG_CONF" ]; then
    local mode="d" nonglobal=0 was_up=0
    grep -q '^#AllowedIPs = ::/0' "$WG_CONF" && mode="4"
    grep -q '^#AllowedIPs = 0.0.0.0/0' "$WG_CONF" && mode="6"
    grep -q '^Table = off' "$WG_CONF" && nonglobal=1
    wg show warp >/dev/null 2>&1 && was_up=1

    # Always tear down using the OLD warp.conf / NonGlobal.sh before rewriting them.
    if [ "$was_up" -eq 1 ]; then
      wg_service_ctl down
    fi
    detect_host_network
    write_helper_scripts || { [ "$was_up" -eq 1 ] && wg_service_ctl up >/dev/null 2>&1 || true; return 1; }
    write_wg_conf "$mode" "$nonglobal" || { [ "$was_up" -eq 1 ] && wg_service_ctl up >/dev/null 2>&1 || true; return 1; }
    if [ "$was_up" -eq 1 ]; then
      wg_service_ctl up || return 1
    fi
  fi

  if [ -f "$PROXY_CONF" ]; then
    local cur_port
    cur_port="$(awk -F: '/^BindAddress/{print $NF; exit}' "$PROXY_CONF")"
    cur_port="${cur_port:-$WARP_SOCKS_PORT}"
    detect_host_network
    write_proxy_conf "$cur_port" || return 1
    wireproxy_service_ctl restart 2>/dev/null || true
  fi
}

# ====== WireGuard Control ======
wg_service_ctl() {
  local action="$1"
  local wg_quick
  wg_quick="$(get_wg_quick_bin)"
  case "$action" in
    up)
      if [ "$INIT_SYS" = "systemd" ]; then
        systemctl start wg-quick@warp
      elif [ "$INIT_SYS" = "openrc" ] && [ -x /etc/init.d/warp ]; then
        rc-service warp start
      else
        "$wg_quick" up warp
      fi
      ;;
    down)
      if [ "$INIT_SYS" = "systemd" ]; then
        systemctl stop wg-quick@warp 2>/dev/null || true
        if wg show warp >/dev/null 2>&1; then
          "$wg_quick" down warp 2>/dev/null || true
        fi
      elif [ "$INIT_SYS" = "openrc" ] && [ -x /etc/init.d/warp ]; then
        rc-service warp stop 2>/dev/null || true
        if wg show warp >/dev/null 2>&1; then
          "$wg_quick" down warp 2>/dev/null || true
        fi
      else
        "$wg_quick" down warp 2>/dev/null || true
      fi
      ;;
    restart)
      wg_service_ctl down
      sleep 1
      wg_service_ctl up
      ;;
    enable)
      if [ "$INIT_SYS" = "systemd" ]; then
        systemctl enable wg-quick@warp >/dev/null 2>&1 || true
      elif [ "$INIT_SYS" = "openrc" ]; then
        cat > /etc/init.d/warp <<'EOF'
#!/sbin/openrc-run
description="Cloudflare WARP WireGuard interface"
depend() {
  need net
}
start() { wg-quick up warp; }
stop()  { wg-quick down warp; }
EOF
        chmod 755 /etc/init.d/warp
        rc-update add warp default >/dev/null 2>&1 || true
      fi
      ;;
  esac
}

install_wg_mode() {
  local mode="$1"
  require_root || return 1
  install_packages 1 || return 1
  resolve_api_script || return 1
  ensure_wg_backend || return 1
  install_self_files || return 1
  ensure_account || return 1

  local nonglobal=0
  if [ -f "$WG_CONF" ]; then
    grep -q '^Table = off' "$WG_CONF" && nonglobal=1
    # Tear down existing tunnel BEFORE re-detecting host network and rewriting configs.
    wg_service_ctl down
  fi

  detect_host_network
  write_helper_scripts || return 1
  write_wg_conf "$mode" "$nonglobal" || return 1
  wg_service_ctl up || return 1
  wg_service_ctl enable
  green "WireGuard WARP（模式: ${mode}）已启动并设为开机自启。"
}

toggle_global_mode() {
  require_root || return 1
  [ -f "$WG_CONF" ] || { fail "尚未安装 WireGuard 模式 (${WG_CONF} 不存在)。"; return 1; }

  local was_up=0 target_nonglobal=0
  wg show warp >/dev/null 2>&1 && was_up=1
  if grep -q '^Table = off' "$WG_CONF"; then
    target_nonglobal=0
  else
    target_nonglobal=1
  fi

  # Always tear down with the PREVIOUS warp.conf / NonGlobal.sh before editing them.
  [ "$was_up" -eq 1 ] && wg_service_ctl down
  write_helper_scripts || { [ "$was_up" -eq 1 ] && wg_service_ctl up >/dev/null 2>&1 || true; return 1; }

  if [ "$target_nonglobal" -eq 0 ]; then
    sed -i "s|^Table = off|#Table = off|; s|^PostUp = ${NONGLOBAL_SCRIPT} start|#PostUp = ${NONGLOBAL_SCRIPT} start|; s|^PostDown = ${NONGLOBAL_SCRIPT} stop|#PostDown = ${NONGLOBAL_SCRIPT} stop|" "$WG_CONF"
    wg_service_ctl up || return 1
    green "已切换为: 全局模式"
  else
    sed -i "s|^#Table = off|Table = off|; s|^#PostUp = ${NONGLOBAL_SCRIPT} start|PostUp = ${NONGLOBAL_SCRIPT} start|; s|^#PostDown = ${NONGLOBAL_SCRIPT} stop|PostDown = ${NONGLOBAL_SCRIPT} stop|" "$WG_CONF"
    wg_service_ctl up || return 1
    green "已切换为: 非全局模式 (Table = off)"
  fi
}

toggle_wg_onoff() {
  require_root || return 1
  [ -f "$WG_CONF" ] || { fail "尚未安装 WireGuard 模式 (${WG_CONF} 不存在)。"; return 1; }
  if wg show warp >/dev/null 2>&1; then
    wg_service_ctl down
    green "已关闭 WireGuard 接口。"
  else
    wg_service_ctl up || return 1
    green "已开启 WireGuard 接口。"
  fi
}

# ====== WireProxy SOCKS5 Control ======
wireproxy_service_ctl() {
  local action="$1"
  if [ "$INIT_SYS" = "systemd" ]; then
    case "$action" in
      start | stop | restart) systemctl "$action" wireproxy ;;
      enable)  systemctl enable --now wireproxy >/dev/null 2>&1 ;;
      disable) systemctl disable --now wireproxy >/dev/null 2>&1 || true ;;
    esac
  elif [ "$INIT_SYS" = "openrc" ]; then
    case "$action" in
      start | stop | restart) rc-service wireproxy "$action" ;;
      enable)  rc-update add wireproxy default >/dev/null 2>&1; rc-service wireproxy start 2>/dev/null || rc-service wireproxy restart ;;
      disable) rc-service wireproxy stop 2>/dev/null || true; rc-update del wireproxy default >/dev/null 2>&1 || true ;;
    esac
  else
    fail "未识别的 init 系统，无法管理 wireproxy 服务。"
    return 1
  fi
}

write_wireproxy_service() {
  if [ "$INIT_SYS" = "systemd" ]; then
    cat > /etc/systemd/system/wireproxy.service <<EOF
[Unit]
Description=WireProxy SOCKS5 for WARP (warp-suite)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/wireproxy -c ${PROXY_CONF}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
  elif [ "$INIT_SYS" = "openrc" ]; then
    cat > /etc/init.d/wireproxy <<EOF
#!/sbin/openrc-run
description="WireProxy SOCKS5 for WARP (warp-suite)"
depend() {
  need net
}
command="/usr/local/bin/wireproxy"
command_args="-c ${PROXY_CONF}"
command_background=true
pidfile="/var/run/wireproxy.pid"
EOF
    chmod 755 /etc/init.d/wireproxy
  fi
}

install_wireproxy() {
  require_root || return 1
  install_packages 0 || return 1
  resolve_api_script || return 1
  install_self_files || return 1
  ensure_account || return 1

  local port="${1:-}"
  if [ -z "$port" ]; then
    read -rp "请输入 WireProxy SOCKS5 端口（回车默认 ${WARP_SOCKS_PORT}）: " port || return 1
    port="${port:-$WARP_SOCKS_PORT}"
  fi
  validate_port "$port" || { fail "无效端口: ${port}"; return 1; }

  ensure_tmp || return 1
  local archive="${TMP_DIR}/wireproxy_linux_${ARCH}.tar.gz"
  download_verified "wireproxy_linux_${ARCH}.tar.gz" "$archive" || return 1
  tar -xzf "$archive" -C "$TMP_DIR" wireproxy || { fail "解压 wireproxy 失败。"; return 1; }

  # Stop running wireproxy before replacing binary so reinstall applies new binary and port.
  wireproxy_service_ctl stop 2>/dev/null || true
  install -m 755 "${TMP_DIR}/wireproxy" /usr/local/bin/wireproxy

  detect_host_network
  write_proxy_conf "$port" || return 1
  write_wireproxy_service
  wireproxy_service_ctl enable || return 1
  wireproxy_service_ctl restart || return 1
  green "WireProxy SOCKS5 已启动: 127.0.0.1:${port}"
}

toggle_wireproxy_onoff() {
  require_root || return 1
  [ -f "$PROXY_CONF" ] || { fail "尚未安装 WireProxy (${PROXY_CONF} 不存在)。"; return 1; }
  if [ "$INIT_SYS" = "systemd" ] && systemctl is-active --quiet wireproxy; then
    wireproxy_service_ctl stop
    green "已停止 WireProxy。"
  elif [ "$INIT_SYS" = "openrc" ] && rc-service wireproxy status >/dev/null 2>&1; then
    wireproxy_service_ctl stop
    green "已停止 WireProxy。"
  else
    wireproxy_service_ctl start || return 1
    green "已启动 WireProxy。"
  fi
}

change_wireproxy_port() {
  require_root || return 1
  [ -f "$PROXY_CONF" ] || { fail "尚未安装 WireProxy (${PROXY_CONF} 不存在)。"; return 1; }

  local new_port="${1:-}"
  if [ -z "$new_port" ]; then
    read -rp "请输入新的 SOCKS5 监听端口 [1-65535]: " new_port || return 1
  fi
  validate_port "$new_port" || { fail "无效端口: ${new_port}"; return 1; }

  sed -i -E "s|^(BindAddress[[:space:]]*=[[:space:]]*127\.0\.0\.1:)[0-9]+|\1${new_port}|" "$PROXY_CONF"
  wireproxy_service_ctl restart || return 1
  green "WireProxy 监听端口已更新为: 127.0.0.1:${new_port}"
}

# ====== Account Management (Refresh / Free / Zero Trust Team / License) ======
commit_account_file() {
  local src_file="$1"
  [ -s "$src_file" ] && grep -q '"private_key"' "$src_file" || return 1
  mkdir -p "$WARP_DIR"
  chmod 700 "$WARP_DIR"
  chmod 600 "$src_file"
  mv -f "$src_file" "$ACCOUNT_FILE"
  chmod 600 "$ACCOUNT_FILE"
}

switch_to_free_account() {
  require_root || return 1
  resolve_api_script || return 1
  ensure_tmp || return 1

  local staging="${TMP_DIR}/account-free.json" reg_err=""
  ( umask 077; : >"$staging" )
  yellow "正在注册全新免费 WARP 账号..."
  if ! reg_err="$(bash "$API_SCRIPT" --register --file "$staging" 2>&1 >/dev/null)"; then
    [ -n "$reg_err" ] && red "$reg_err" >&2
    fail "注册免费账号失败，已保留原配置。"
    return 1
  fi
  commit_account_file "$staging" || { fail "注册结果校验失败，已保留原配置。"; return 1; }

  reload_active_services || return 1
  green "已切换为新免费 WARP 账号并重载服务。"
}

refresh_ip() {
  require_root || return 1
  local acc_type
  acc_type="$(get_account_type)"
  if [ "$acc_type" = "free" ] || [ "$acc_type" = "none" ]; then
    switch_to_free_account || return 1
  else
    yellow "当前为 $(get_account_label) 账号，执行重启重连（不覆盖账号凭证）..."
    if [ -f "$WG_CONF" ] && { wg show warp >/dev/null 2>&1 || [ "${WARP_KEEPALIVE_TRIGGER:-0}" = "1" ]; }; then
      wg_service_ctl restart || return 1
    fi
    if [ -f "$PROXY_CONF" ]; then
      wireproxy_service_ctl restart 2>/dev/null || true
    fi
    green "已重启现有隧道。"
  fi
}

login_zero_trust_team() {
  require_root || return 1
  resolve_api_script || return 1
  ensure_tmp || return 1

  local entry="" dev_name=""
  read -rp "请输入 Zero Trust 组织名（如 your-org），或直接粘贴 Team Token: " entry || return 1
  [ -n "$entry" ] || { fail "输入不能为空。"; return 1; }
  read -rp "自定义设备名（可回车留空）: " dev_name || return 1

  local staging="${TMP_DIR}/account-team.json" ok=0 api_err=""
  ( umask 077; : >"$staging" )
  if [[ "$entry" == com.cloudflare.warp* || "$entry" == eyJ*.*.* ]]; then
    if [ -n "$dev_name" ]; then
      api_err="$(bash "$API_SCRIPT" --register --token "$entry" --name "$dev_name" --file "$staging" 2>&1 >/dev/null)" && ok=1
    else
      api_err="$(bash "$API_SCRIPT" --register --token "$entry" --file "$staging" 2>&1 >/dev/null)" && ok=1
    fi
  else
    local email=""
    read -rp "授权邮箱: " email || return 1
    [ -n "$email" ] || { fail "邮箱不能为空。"; return 1; }
    if [ -n "$dev_name" ]; then
      bash "$API_SCRIPT" -o "$entry" -e "$email" -n "$dev_name" -f "$staging" >/dev/null && ok=1
    else
      bash "$API_SCRIPT" -o "$entry" -e "$email" -f "$staging" >/dev/null && ok=1
    fi
  fi

  if [ "$ok" -ne 1 ] || ! commit_account_file "$staging"; then
    [ -n "$api_err" ] && red "$api_err" >&2
    fail "Zero Trust Team 登录/注册失败，已保留原配置。"
    return 1
  fi

  reload_active_services || return 1
  green "已成功登录 $(get_account_label)（隧道 IPv4: $(get_account_v4)）并重载服务。"
}

apply_warp_license() {
  require_root || return 1
  resolve_api_script || return 1
  [ -s "$ACCOUNT_FILE" ] || { fail "未找到本地账户文件，请先注册或安装。"; return 1; }
  if [ "$(get_account_type)" = "team" ]; then
    fail "Zero Trust Team 账号不支持绑定 WARP+ License。"
    return 1
  fi

  local license=""
  read -rp "请输入 26 位 WARP+ License: " license || return 1
  if [ "${#license}" -ne 26 ]; then
    fail "License 长度应为 26 位。"
    return 1
  fi

  local lic_err=""
  if ! lic_err="$(bash "$API_SCRIPT" --license "$license" --file "$ACCOUNT_FILE" 2>&1 >/dev/null)"; then
    [ -n "$lic_err" ] && red "$lic_err" >&2
    fail "绑定 License 失败，请检查密钥是否有效。"
    return 1
  fi

  ensure_tmp || return 1
  local refreshed="${TMP_DIR}/account-refreshed.json" dev_err=""
  ( umask 077; : >"$refreshed" )
  if dev_err="$(bash "$API_SCRIPT" --device --file "$ACCOUNT_FILE" 2>&1 >"$refreshed")" \
    && grep -q '"private_key"' "$refreshed" && grep -q '"id"' "$refreshed"; then
    commit_account_file "$refreshed" || true
  else
    [ -n "$dev_err" ] && yellow "提示: 刷新账户信息失败: ${dev_err}" >&2
  fi

  reload_active_services || return 1
  green "License 已绑定，当前账号状态: $(get_account_label)"
}

# ====== Status Panel (parallel IPv4/IPv6 probing) & Uninstall ======
show_status_panel() {
  detect_host_network
  local prio acc_label tun_v4="-" tun_v6="" tun_str="-"
  prio="$(get_stack_priority)"
  acc_label="$(get_account_label)"
  if [ -s "$ACCOUNT_FILE" ]; then
    tun_v4="$(get_account_v4)"
    tun_v6="$(get_account_v6)"
    tun_str="$tun_v4"
    [ -n "$tun_v6" ] && tun_str="${tun_v4} / ${tun_v6}"
  fi

  local wg_summary="未安装" wg_up=0 wg_nonglobal=0
  if [ -f "$WG_CONF" ]; then
    local wg_state="已停止" wg_mode="全局"
    if wg show warp >/dev/null 2>&1; then
      wg_state="运行中"
      wg_up=1
    fi
    if grep -q '^Table = off' "$WG_CONF"; then
      wg_mode="非全局"
      wg_nonglobal=1
    fi
    wg_summary="${wg_state} (${wg_mode} / $(get_wg_backend))"
  fi

  local wp_summary="未安装" wp_up=0 wp_port=""
  if [ -f "$PROXY_CONF" ]; then
    local wp_state="已停止"
    wp_port="$(awk -F: '/^BindAddress/{print $NF; exit}' "$PROXY_CONF")"
    if [ "$INIT_SYS" = "systemd" ] && systemctl is-active --quiet wireproxy 2>/dev/null; then
      wp_state="运行中"
      wp_up=1
    elif [ "$INIT_SYS" = "openrc" ] && rc-service wireproxy status >/dev/null 2>&1; then
      wp_state="运行中"
      wp_up=1
    fi
    wp_summary="${wp_state} (127.0.0.1:${wp_port:-?})"
  fi

  ensure_tmp || return 1
  local p4_file="${TMP_DIR}/probe4.txt" p6_file="${TMP_DIR}/probe6.txt"
  local wp4_file="${TMP_DIR}/probe_warp4.txt" wp6_file="${TMP_DIR}/probe_warp6.txt"
  : >"$p4_file"
  : >"$p6_file"
  : >"$wp4_file"
  : >"$wp6_file"

  local pid4="" pid6="" pid_w4="" pid_w6=""
  if [ "$IPV4_SUPPORT" -eq 1 ] || { [ "$wg_up" -eq 1 ] && [ "$wg_nonglobal" -eq 0 ]; }; then
    (
      probe_ip 4
      format_probe_line "$PROBE_IP" "$PROBE_TRACE" "$PROBE_COUNTRY" "$PROBE_ASN" "$PROBE_ISP" >"$p4_file"
    ) &
    pid4="$!"
  else
    printf '无 IPv4 路由 [离线]\n' >"$p4_file"
  fi

  if [ "$IPV6_SUPPORT" -eq 1 ] || { [ "$wg_up" -eq 1 ] && [ "$wg_nonglobal" -eq 0 ]; }; then
    (
      probe_ip 6
      format_probe_line "$PROBE_IP" "$PROBE_TRACE" "$PROBE_COUNTRY" "$PROBE_ASN" "$PROBE_ISP" >"$p6_file"
    ) &
    pid6="$!"
  else
    printf '无 IPv6 路由 [离线]\n' >"$p6_file"
  fi

  if [ "$wg_up" -eq 1 ]; then
    local wg_has_v4=1 wg_has_v6=1
    grep -q '^#AllowedIPs = 0\.0\.0\.0/0' "$WG_CONF" && wg_has_v4=0
    grep -q '^#AllowedIPs = ::/0' "$WG_CONF" && wg_has_v6=0
    if [ "$wg_has_v4" -eq 1 ]; then
      (
        probe_ip 4 "warp"
        format_probe_line "$PROBE_IP" "$PROBE_TRACE" "$PROBE_COUNTRY" "$PROBE_ASN" "$PROBE_ISP" >"$wp4_file"
      ) &
      pid_w4="$!"
    else
      printf '未启用\n' >"$wp4_file"
    fi
    if [ "$wg_has_v6" -eq 1 ]; then
      (
        probe_ip 6 "warp"
        format_probe_line "$PROBE_IP" "$PROBE_TRACE" "$PROBE_COUNTRY" "$PROBE_ASN" "$PROBE_ISP" >"$wp6_file"
      ) &
      pid_w6="$!"
    else
      printf '未启用\n' >"$wp6_file"
    fi
  elif [ "$wp_up" -eq 1 ] && [ -n "$wp_port" ]; then
    (
      probe_ip 4 "" "socks5h://127.0.0.1:${wp_port}"
      format_probe_line "$PROBE_IP" "$PROBE_TRACE" "$PROBE_COUNTRY" "$PROBE_ASN" "$PROBE_ISP" >"$wp4_file"
    ) &
    pid_w4="$!"
    (
      probe_ip 6 "" "socks5h://127.0.0.1:${wp_port}"
      format_probe_line "$PROBE_IP" "$PROBE_TRACE" "$PROBE_COUNTRY" "$PROBE_ASN" "$PROBE_ISP" >"$wp6_file"
    ) &
    pid_w6="$!"
  fi

  [ -n "$pid4" ] && wait "$pid4" 2>/dev/null || true
  [ -n "$pid6" ] && wait "$pid6" 2>/dev/null || true
  [ -n "$pid_w4" ] && wait "$pid_w4" 2>/dev/null || true
  [ -n "$pid_w6" ] && wait "$pid_w6" 2>/dev/null || true

  local ip4_str ip6_str warp4_str warp6_str
  ip4_str="$(cat "$p4_file" 2>/dev/null || echo "不可用 [离线]")"
  ip6_str="$(cat "$p6_file" 2>/dev/null || echo "不可用 [离线]")"
  warp4_str="$(cat "$wp4_file" 2>/dev/null || echo "不可用 [离线]")"
  warp6_str="$(cat "$wp6_file" 2>/dev/null || echo "不可用 [离线]")"

  echo "=========================================================================="
  green " warp-suite v${WARP_SUITE_VERSION} | ${OS_SHORT} (${ARCH}/${VIRT}) | 优先级: ${prio}"
  printf ' 服务: WireGuard %s | WireProxy %s\n' "$wg_summary" "$wp_summary"
  printf ' IPv4: %s\n' "$ip4_str"
  printf ' IPv6: %s\n' "$ip6_str"
  printf ' 账号: %s | 隧道IP: %s\n' "$acc_label" "$tun_str"
  if [ "$wg_up" -eq 1 ] || [ "$wp_up" -eq 1 ]; then
    printf ' WARP IPv4: %s\n' "$warp4_str"
    printf ' WARP IPv6: %s\n' "$warp6_str"
  fi
  echo "=========================================================================="
}

uninstall_all() {
  require_root || return 1
  read -rp "确认彻底卸载 WireGuard WARP 与 WireProxy？[y/N]: " confirm || return 0
  case "${confirm,,}" in
    y | yes) ;;
    *) yellow "已取消。"; return 0 ;;
  esac

  wg_service_ctl down
  if [ "$INIT_SYS" = "systemd" ]; then
    systemctl disable wg-quick@warp >/dev/null 2>&1 || true
    systemctl disable --now wireproxy >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/wireproxy.service
    systemctl daemon-reload
  elif [ "$INIT_SYS" = "openrc" ]; then
    rc-service wireproxy stop 2>/dev/null || true
    rc-update del wireproxy default >/dev/null 2>&1 || true
    rc-update del warp default >/dev/null 2>&1 || true
    rm -f /etc/init.d/wireproxy /etc/init.d/warp
  fi

  [ -x "$KEEPALIVE_SCRIPT" ] && "$KEEPALIVE_SCRIPT" stop 2>/dev/null || true
  [ -x "$NONGLOBAL_SCRIPT" ] && "$NONGLOBAL_SCRIPT" stop 2>/dev/null || true

  local wg_quick
  wg_quick="$(get_wg_quick_bin)"
  if [ -f "${wg_quick}.origin" ]; then
    mv -f "${wg_quick}.origin" "$wg_quick"
  fi

  rm -f /usr/local/bin/wireproxy "$WG_GO_BIN" "$INSTALL_BIN"
  rm -f "$WG_CONF" "$PROXY_CONF" "$ACCOUNT_FILE" "${ACCOUNT_FILE}.bak" "${ACCOUNT_FILE}.new" \
        "$NONGLOBAL_SCRIPT" "$KEEPALIVE_SCRIPT" "${WARP_DIR}/warp.sh" "${WARP_DIR}/api.sh" \
        /var/run/warp-keepalive.lock /var/run/warp-keepalive.pid
  green "WARP 与 WireProxy 已彻底卸载。"
}

# ====== Flat Single-Screen Interactive Menu (0-18, zero submenus) ======
run_menu() {
  IN_MENU=1
  while true; do
    echo ""
    show_status_panel
    echo " [WireGuard]   1. 仅 IPv4      2. 仅 IPv6       3. 双栈 IPv4+IPv6"
    echo "               4. 全局/非全局  5. 开启/关闭     6. 切换内核 / wireguard-go"
    echo " [WireProxy]   7. 安装/重装    8. 开启/关闭     9. 修改监听端口"
    echo " [出站优先级] 10. IPv4 优先   11. IPv6 优先    12. 恢复系统默认"
    echo " [账号与出口] 13. 刷新出口 IP 14. 免费账号     15. 登录 Zero Trust Team"
    echo "              16. 填写 License"
    echo " [系统维护]   17. 刷新状态    18. 卸载          0. 退出"
    echo "--------------------------------------------------------------------------"
    echo " 快捷命令: warp 4|6|d|g|o|b | warp w|p|s [4|6|d] | warp n|team|status|u"
    echo "=========================================================================="
    read -rp "请输入选项 [0-18]: " choice || exit 0
    local rc=0
    case "$choice" in
      1)  install_wg_mode 4 || rc=$? ;;
      2)  install_wg_mode 6 || rc=$? ;;
      3)  install_wg_mode d || rc=$? ;;
      4)  toggle_global_mode || rc=$? ;;
      5)  toggle_wg_onoff || rc=$? ;;
      6)  toggle_wg_backend || rc=$? ;;
      7)  install_wireproxy || rc=$? ;;
      8)  toggle_wireproxy_onoff || rc=$? ;;
      9)  change_wireproxy_port || rc=$? ;;
      10) set_stack_priority 4 || rc=$? ;;
      11) set_stack_priority 6 || rc=$? ;;
      12) set_stack_priority d || rc=$? ;;
      13) refresh_ip || rc=$? ;;
      14) switch_to_free_account || rc=$? ;;
      15) login_zero_trust_team || rc=$? ;;
      16) apply_warp_license || rc=$? ;;
      17) : ;;
      18) uninstall_all || rc=$? ;;
      0)  exit 0 ;;
      *)  yellow "无效选项，请输入 0-18。" ;;
    esac
    if [ "$IN_MENU" -eq 1 ] && [ "$choice" != "17" ] && [ "$rc" -ne 0 ]; then
      read -rp "操作未完成，按回车返回菜单..." _ || exit 0
    fi
  done
}

# ====== Entrypoint ======
main() {
  local cmd="${1:-}"
  case "${cmd,,}" in
    -h | --help | help)       show_help; exit 0 ;;
    -v | --version | version) show_version; exit 0 ;;
  esac

  detect_env

  case "${cmd,,}" in
    "")     run_menu ;;
    4)      install_wg_mode 4 ;;
    6)      install_wg_mode 6 ;;
    d)      install_wg_mode d ;;
    g)      toggle_global_mode ;;
    o)      toggle_wg_onoff ;;
    b)      toggle_wg_backend ;;
    w)      install_wireproxy "${2:-$WARP_SOCKS_PORT}" ;;
    p)      change_wireproxy_port "${2:-}" ;;
    s)      set_stack_priority "${2:-}" ;;
    n)      refresh_ip ;;
    team)   login_zero_trust_team ;;
    status) show_status_panel ;;
    u)      uninstall_all ;;
    *)      red "未知命令: ${cmd}"; show_help; exit 1 ;;
  esac
}

if [ "${WARP_SUITE_LIB:-0}" != "1" ]; then
  main "$@"
fi
