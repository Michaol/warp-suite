#!/usr/bin/env bash
# warp-suite lightweight manager (MIT-NC)
# Single-screen flat menu (0-18) + CLI for WireGuard (IPv4/IPv6/Dual, Global/Non-Global,
# Kernel/wireguard-go switch), WireProxy SOCKS5, IPv4/IPv6 priority, Free/Zero Trust/License.

set -u

VERSION="1.0.0-lite"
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
DEFAULT_CF_PUBKEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="

# Safe allowlisted KEY=VALUE loader (never executes shell code via source)
load_env_file() {
  local env_path="$1"
  [ -r "$env_path" ] && [ -f "$env_path" ] || return 0

  # Skip if group/other writable (best-effort across GNU/BusyBox find)
  if find "$env_path" -maxdepth 0 -perm /022 >/dev/null 2>&1; then
    if [ -n "$(find "$env_path" -maxdepth 0 -perm /022 2>/dev/null)" ]; then
      printf '\033[33;1m提示: %s 存在组/其他用户写权限，已忽略加载。\033[0m\n' "$env_path" >&2
      return 0
    fi
  fi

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
      WARP_BASE_URL)           [ -z "${WARP_BASE_URL:-}" ] && WARP_BASE_URL="$val" ;;
      WARP_IP_API)             [ -z "${WARP_IP_API:-}" ] && WARP_IP_API="$val" ;;
      WARP_ASSETS_BASE)        [ -z "${WARP_ASSETS_BASE:-}" ] && WARP_ASSETS_BASE="$val" ;;
      WARP_SOCKS_PORT)         [ -z "${WARP_SOCKS_PORT:-}" ] && WARP_SOCKS_PORT="$val" ;;
      WARP_KEEPALIVE_INTERVAL) [ -z "${WARP_KEEPALIVE_INTERVAL:-}" ] && WARP_KEEPALIVE_INTERVAL="$val" ;;
    esac
  done <"$env_path"
}

load_env_file "$ENV_FILE"

WARP_BASE_URL="${WARP_BASE_URL:-https://warp.example.com}"
WARP_IP_API="${WARP_IP_API:-${WARP_BASE_URL}}"
WARP_ASSETS_BASE="${WARP_ASSETS_BASE:-${WARP_BASE_URL}/bin}"
WARP_SOCKS_PORT="${WARP_SOCKS_PORT:-40000}"
WARP_KEEPALIVE_INTERVAL="${WARP_KEEPALIVE_INTERVAL:-5m}"

# Runtime state
TMP_DIR=""
SUMS_FILE=""
SCRIPT_DIR=""
if [ -f "${BASH_SOURCE[0]}" ]; then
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
trap cleanup EXIT INT TERM

ensure_tmp() {
  if [ -z "$TMP_DIR" ] || [ ! -d "$TMP_DIR" ]; then
    TMP_DIR="$(mktemp -d)"
  fi
}

require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    fail "此操作需要 root 权限，请使用 sudo 或切换至 root 后重试。"
    return 1
  fi
}

show_version() {
  echo "warp-suite ${VERSION}"
}

show_help() {
  cat <<EOF
用法: warp [命令] [参数]    (版本: ${VERSION})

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
  WARP_BASE_URL          一体化自建服务地址（默认: https://warp.example.com）
  WARP_IP_API            IP 查询 Worker HTTPS 地址（默认同 WARP_BASE_URL）
  WARP_ASSETS_BASE       二进制与 SHA256SUMS 地址（默认: \${WARP_BASE_URL}/bin）
  WARP_SOCKS_PORT        WireProxy 默认端口（默认: 40000）
  WARP_KEEPALIVE_INTERVAL  保活检测间隔（默认: 5m）
EOF
}

# ====== Strict HTTPS + SHA256 Verification (parent-shell safe) ======
fetch_sums_file() {
  local base="${WARP_ASSETS_BASE%/}"
  case "$base" in
    https://*) ;;
    *) fail "WARP_ASSETS_BASE 必须使用 https:// 协议: ${base}"; return 1 ;;
  esac
  ensure_tmp
  SUMS_FILE="${TMP_DIR}/SHA256SUMS"
  if [ ! -s "$SUMS_FILE" ]; then
    yellow "下载校验清单: ${base}/SHA256SUMS" >&2
    curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 \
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

  fetch_sums_file || return 1
  local expected_hash asset_file
  expected_hash="$(awk -v name="$sum_name" '$2 == name || $2 == ("*" name) {print $1; exit}' "$SUMS_FILE")"
  if [ -z "$expected_hash" ]; then
    fail "SHA256SUMS 中未找到 ${sum_name} 的校验值。"
    return 1
  fi

  ensure_tmp
  asset_file="${TMP_DIR}/${sum_name}"
  yellow "下载并校验: ${sum_name}" >&2
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time 120 \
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
  elif command -v systemctl >/dev/null 2>&1; then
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

detect_host_network() {
  IPV4_SUPPORT=0
  IPV6_SUPPORT=0
  LAN4=""
  LAN6=""

  local route4 route6
  route4="$(ip -4 route get 1.1.1.1 2>/dev/null || true)"
  if [ -n "$route4" ]; then
    IPV4_SUPPORT=1
    LAN4="$(awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' <<<"$route4")"
  fi

  route6="$(ip -6 route get 2606:4700:4700::1111 2>/dev/null || true)"
  if [ -n "$route6" ]; then
    IPV6_SUPPORT=1
    LAN6="$(awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' <<<"$route6")"
  fi
}

ipv6_to_prefix64() {
  local ip="$1"
  awk -F: '{
    if ($0 ~ /::/) {
      split($0, p, "::")
      n = split(p[1], h, ":")
      if (n >= 4) {
        printf "%s:%s:%s:%s::/64", h[1], h[2], h[3], h[4]
      } else {
        printf "%s::/64", p[1]
      }
    } else {
      printf "%s:%s:%s:%s::/64", $1, $2, $3, $4
    }
  }' <<<"$ip"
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
  warp_plus="$(awk -F'[:, ]+' '/"warp_plus"/{print $3; exit}' "$ACCOUNT_FILE")"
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
  if [ -f /usr/bin/wg-quick ] && grep -qF "$WG_GO_MARKER" /usr/bin/wg-quick; then
    printf 'wireguard-go'
  else
    printf '内核'
  fi
}

# ====== Unified IPv4 / IPv6 & WARP Probe ======
probe_ip() {
  local family="$1"
  local via="${2:-}"
  PROBE_IP=""
  PROBE_TRACE=""
  PROBE_COUNTRY=""

  local -a curl_args=( -fsSL --proto '=https' --tlsv1.2 --connect-timeout 4 --max-time 6 "-${family}" )
  local is_proxy=0
  if [[ "$via" =~ ^[0-9]+$ ]]; then
    curl_args+=( --proxy "socks5h://127.0.0.1:${via}" )
    is_proxy=1
  elif [ -n "$via" ]; then
    curl_args+=( --interface "$via" )
  fi

  local trace_out
  trace_out="$(curl "${curl_args[@]}" "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null || true)"
  if [ -n "$trace_out" ]; then
    PROBE_IP="$(awk -F= '/^ip=/{print $2; exit}' <<<"$trace_out")"
    PROBE_TRACE="$(awk -F= '/^warp=/{print $2; exit}' <<<"$trace_out")"
  fi

  if [ -n "$WARP_IP_API" ]; then
    case "$WARP_IP_API" in
      https://*)
        local api_base="${WARP_IP_API%/}"
        local json_out=""
        if [ "$is_proxy" -eq 1 ] && [ -n "$PROBE_IP" ]; then
          json_out="$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 4 --max-time 5 "${api_base}/${PROBE_IP}?lang=zh-CN" 2>/dev/null || true)"
        else
          json_out="$(curl "${curl_args[@]}" "${api_base}/?lang=zh-CN" 2>/dev/null || true)"
        fi
        if [ -n "$json_out" ]; then
          [ -z "$PROBE_IP" ] && PROBE_IP="$(awk -F'"' '/"ip"/{print $4; exit}' <<<"$json_out")"
          [ -z "$PROBE_TRACE" ] && PROBE_TRACE="$(awk -F'"' '/"warp"/{print $4; exit}' <<<"$json_out")"
          PROBE_COUNTRY="$(awk -F'"' '/"country"/{print $4; exit}' <<<"$json_out")"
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

# ====== IPv4 / IPv6 Outbound Priority (/etc/gai.conf) ======
get_stack_priority() {
  local p4=0 p6=0
  if [ -r /etc/gai.conf ]; then
    grep -qE '^precedence[[:space:]]+::ffff:0:0/96[[:space:]]+100' /etc/gai.conf && p4=1
    grep -qE '^label[[:space:]]+2002::/16[[:space:]]+2' /etc/gai.conf && p6=1
  fi

  if [ "$p4" -eq 1 ] && [ "$p6" -eq 0 ]; then
    printf 'IPv4 优先'
  elif [ "$p6" -eq 1 ] && [ "$p4" -eq 0 ]; then
    printf 'IPv6 优先'
  else
    printf '系统默认'
  fi
}

set_stack_priority() {
  require_root || return 1
  local choice="${1:-}"

  if [ "$OS_FAMILY" = "alpine" ]; then
    yellow "提示: Alpine Linux 使用 musl libc，不读取 glibc 的 /etc/gai.conf。"
  fi

  if [ -z "$choice" ]; then
    read -rp "请选择出站优先级 [4=IPv4优先 / 6=IPv6优先 / d=系统默认]: " choice
  fi

  case "${choice,,}" in
    4 | 6 | d) ;;
    *) fail "无效选项: ${choice}（仅支持 4 / 6 / d）。"; return 1 ;;
  esac

  touch /etc/gai.conf
  sed -i '/^precedence ::ffff:0:0/d; /^label 2002::\/16/d' /etc/gai.conf

  case "${choice,,}" in
    4)
      echo "precedence ::ffff:0:0/96  100" >> /etc/gai.conf
      green "已设置为: IPv4 优先"
      ;;
    6)
      echo "label 2002::/16   2" >> /etc/gai.conf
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
      [ "$need_wg" -eq 1 ] && pkgs+=( wireguard-tools )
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

enable_userspace_wg() {
  if [ ! -e /dev/net/tun ]; then
    fail "未检测到 /dev/net/tun，请在面板开启 TUN。"
    return 1
  fi

  if [ ! -x "$WG_GO_BIN" ]; then
    download_verified "wireguard-go-reserved_linux_${ARCH}" "$WG_GO_BIN" || return 1
    chmod 755 "$WG_GO_BIN"
  fi

  if [ ! -f /usr/bin/wg-quick ]; then
    fail "未找到 /usr/bin/wg-quick，请先安装 wireguard-tools。"
    return 1
  fi
  if [ ! -f /usr/bin/wg-quick.origin ]; then
    cp -f /usr/bin/wg-quick /usr/bin/wg-quick.origin
  fi
  if ! grep -qF "$WG_GO_MARKER" /usr/bin/wg-quick; then
    cp -f /usr/bin/wg-quick.origin /usr/bin/wg-quick
    sed -i "/^[[:space:]]*add_if$/ {s/^/# /; a\\\t${WG_GO_BIN} \"\$INTERFACE\" ${WG_GO_MARKER}
}" /usr/bin/wg-quick
  fi
  if ! grep -qF "$WG_GO_MARKER" /usr/bin/wg-quick; then
    fail "未能自动修补 /usr/bin/wg-quick，请检查其 add_if 函数格式。"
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

  if [ "$(get_wg_backend)" = "wireguard-go" ]; then
    if ! kernel_wg_available; then
      fail "当前内核不支持原生 WireGuard，无法从 wireguard-go 切回内核。"
      return 1
    fi
    wg_service_ctl down
    if [ -f /usr/bin/wg-quick.origin ]; then
      cp -f /usr/bin/wg-quick.origin /usr/bin/wg-quick
    fi
    wg_service_ctl up || return 1
    green "已切换为: 内核 WireGuard 后端。"
  else
    wg_service_ctl down
    enable_userspace_wg || return 1
    wg_service_ctl up || return 1
    green "已切换为: wireguard-go-reserved 后端（支持 #Reserved）。"
  fi
}

# ====== Self-Install & Config Writers ======
install_self_files() {
  mkdir -p "$WARP_DIR"
  chmod 700 "$WARP_DIR"

  local src_script="${BASH_SOURCE[0]}"
  local self_path=""
  if [ -f "$src_script" ] && [ -s "$src_script" ]; then
    self_path="$(readlink -f "$src_script" 2>/dev/null || printf '%s' "$src_script")"
  fi

  if [ -n "$self_path" ] && [ -f "$self_path" ] && [ -s "$self_path" ]; then
    if [ "$self_path" != "${WARP_DIR}/warp.sh" ]; then
      cp -f "$self_path" "${WARP_DIR}/warp.sh"
    fi
  else
    # Process substitution execution: bash <(curl -fsSL https://.../warp.sh)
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
  local reg_err=""
  if ! reg_err="$(bash "$API_SCRIPT" --register --file "$ACCOUNT_FILE" 2>&1 >/dev/null)"; then
    [ -n "$reg_err" ] && red "$reg_err" >&2
    fail "WARP 账号注册失败，请检查网络连接。"
    return 1
  fi
  chmod 600 "$ACCOUNT_FILE"
  green "免费 WARP 账号注册成功。"
}

probe_mtu() {
  local mtu=1280
  if command -v ping >/dev/null 2>&1; then
    local target="" flag=""
    if [ "$IPV4_SUPPORT" -eq 1 ]; then
      target="162.159.192.1"
      flag="-4"
    elif [ "$IPV6_SUPPORT" -eq 1 ]; then
      target="2606:4700:d0::a29f:c001"
      flag="-6"
    fi
    if [ -n "$target" ]; then
      local payload
      for payload in 1392 1352 1292 1252; do
        if ping "$flag" -c 1 -W 2 -M "do" -s "$payload" "$target" >/dev/null 2>&1; then
          mtu=$((payload + 28))
          [ "$flag" = "-6" ] && mtu=$((payload + 48))
          [ "$mtu" -gt 1420 ] && mtu=1420
          break
        fi
      done
    fi
  fi
  printf '%s' "$mtu"
}

write_nonglobal_script() {
  local tun_v4
  tun_v4="$(get_account_v4)"

  cat > "$NONGLOBAL_SCRIPT" <<EOF
#!/usr/bin/env bash
set -u
TUN_V4="${tun_v4}"
case "\${1:-}" in
  start)
    ip -4 rule add from "\${TUN_V4}" lookup 51820 2>/dev/null || true
    ip -4 rule add table main suppress_prefixlength 0 2>/dev/null || true
    ip -4 route replace default dev warp table 51820 2>/dev/null || true
    ip -6 rule add oif warp lookup 51820 2>/dev/null || true
    ip -6 rule add table main suppress_prefixlength 0 2>/dev/null || true
    ip -6 route replace default dev warp table 51820 2>/dev/null || true
    ;;
  stop)
    ip -4 rule delete from "\${TUN_V4}" lookup 51820 2>/dev/null || true
    ip -4 rule delete table main suppress_prefixlength 0 2>/dev/null || true
    ip -4 route flush table 51820 2>/dev/null || true
    ip -6 rule delete oif warp lookup 51820 2>/dev/null || true
    ip -6 rule delete table main suppress_prefixlength 0 2>/dev/null || true
    ip -6 route flush table 51820 2>/dev/null || true
    ;;
esac
EOF
  chmod 700 "$NONGLOBAL_SCRIPT"
}

write_keepalive_script() {
  cat > "$KEEPALIVE_SCRIPT" <<EOF
#!/usr/bin/env bash
set -u
LOCK="/var/run/warp-keepalive.lock"
INTERVAL="\${WARP_KEEPALIVE_INTERVAL:-5m}"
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
  if [ "\$has_v4" -eq 1 ]; then
    curl -fsSL -4 --proto '=https' --tlsv1.2 --interface warp --connect-timeout 4 --max-time 6 \
      "https://www.cloudflare.com/cdn-cgi/trace" >/dev/null 2>&1 && return 0
  fi
  if [ "\$has_v6" -eq 1 ]; then
    curl -fsSL -6 --proto '=https' --tlsv1.2 --interface warp --connect-timeout 4 --max-time 6 \
      "https://www.cloudflare.com/cdn-cgi/trace" >/dev/null 2>&1 && return 0
  fi
  return 1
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
    else
      ps -ef 2>/dev/null | grep -q '[k]eepalive.sh loop' && exit 0
    fi
    nohup "\$0" loop >/dev/null 2>&1 &
    ;;
  stop)
    for pid in \$(ps -ef 2>/dev/null | grep '[k]eepalive.sh loop' | awk '{print (\$2 ~ /^[0-9]+$/ ? \$2 : \$1)}'); do
      [ "\$pid" != "\$\$" ] && kill "\$pid" 2>/dev/null || true
    done
    ;;
  loop)
    trap 'exit 0' TERM INT
    while true; do
      if wg show warp >/dev/null 2>&1; then
        if ! probe_warp_health; then
          "\$WARP_BIN" n >/dev/null 2>&1 9>&- &
        fi
      fi
      sleep "\$INTERVAL" 9>&- &
      wait 2>/dev/null || true
    done
    ;;
esac
EOF
  chmod 700 "$KEEPALIVE_SCRIPT"
}

write_helper_scripts() {
  write_nonglobal_script
  write_keepalive_script
}

write_wg_conf() {
  local mode="$1"      # 4 | 6 | d
  local nonglobal="$2" # 0 | 1

  local priv_key addr_v4 addr_v6 peer_pub reserved mtu dns dns_line
  priv_key="$(get_account_private_key)"
  addr_v4="$(get_account_v4)"
  addr_v6="$(get_account_v6)"
  peer_pub="$(get_account_peer_pubkey)"
  reserved="$(get_account_reserved)"

  if [ -z "$priv_key" ] || [ -z "$addr_v6" ]; then
    fail "账户文件缺少 private_key 或 IPv6 地址: ${ACCOUNT_FILE}"
    return 1
  fi
  mtu="$(probe_mtu)"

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
Endpoint = engage.cloudflareclient.com:2408
PersistentKeepalive = 30
EOF
  chmod 600 "$WG_CONF"
}

write_proxy_conf() {
  local port="$1"
  local priv_key addr_v4 addr_v6 peer_pub endpoint
  priv_key="$(get_account_private_key)"
  addr_v4="$(get_account_v4)"
  addr_v6="$(get_account_v6)"
  peer_pub="$(get_account_peer_pubkey)"
  endpoint="$(awk '/"endpoint"/{in_e=1} in_e && /"host"/{split($0,a,"\""); print a[4]; exit}' "$ACCOUNT_FILE")"
  endpoint="${endpoint//:0/:2408}"
  [ -z "$endpoint" ] && endpoint="engage.cloudflareclient.com:2408"

  if [ -z "$priv_key" ] || [ -z "$addr_v6" ]; then
    fail "账户文件缺少 private_key 或 IPv6 地址: ${ACCOUNT_FILE}"
    return 1
  fi

  cat > "$PROXY_CONF" <<EOF
[Interface]
Address = ${addr_v4}/32, ${addr_v6}/128
MTU = 1280
PrivateKey = ${priv_key}
DNS = 1.1.1.1, 2606:4700:4700::1111

[Peer]
PublicKey = ${peer_pub}
Endpoint = ${endpoint}

[Socks5]
BindAddress = 127.0.0.1:${port}

[Resolve]
ResolveStrategy = auto
EOF
  chmod 600 "$PROXY_CONF"
}

reload_active_services() {
  if [ -f "$WG_CONF" ]; then
    local mode="d" nonglobal=0
    grep -q '^#AllowedIPs = ::/0' "$WG_CONF" && mode="4"
    grep -q '^#AllowedIPs = 0.0.0.0/0' "$WG_CONF" && mode="6"
    grep -q '^Table = off' "$WG_CONF" && nonglobal=1
    detect_host_network
    write_helper_scripts
    write_wg_conf "$mode" "$nonglobal" || return 1
    wg show warp >/dev/null 2>&1 && { wg_service_ctl restart || return 1; }
  fi

  if [ -f "$PROXY_CONF" ]; then
    local cur_port
    cur_port="$(awk -F: '/^BindAddress/{print $NF; exit}' "$PROXY_CONF")"
    cur_port="${cur_port:-$WARP_SOCKS_PORT}"
    write_proxy_conf "$cur_port" || return 1
    wireproxy_service_ctl restart 2>/dev/null || true
  fi
}

# ====== WireGuard Control ======
wg_service_ctl() {
  local action="$1"
  case "$action" in
    up)
      if [ "$INIT_SYS" = "systemd" ]; then
        systemctl start wg-quick@warp
      else
        wg-quick up warp
      fi
      ;;
    down)
      if [ "$INIT_SYS" = "systemd" ]; then
        systemctl stop wg-quick@warp 2>/dev/null || wg-quick down warp 2>/dev/null || true
      else
        wg-quick down warp 2>/dev/null || true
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
        # Inline OpenRC init script (not a warp.sh function)
        cat > /etc/init.d/warp <<'EOF'
#!/sbin/openrc-run
description="Cloudflare WARP WireGuard interface"
need net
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
  resolve_api_script || return 1
  install_packages 1 || return 1
  detect_host_network
  ensure_wg_backend || return 1
  install_self_files || return 1
  ensure_account || return 1
  write_helper_scripts

  local nonglobal=0
  if [ -f "$WG_CONF" ] && grep -q '^Table = off' "$WG_CONF"; then
    nonglobal=1
  fi

  write_wg_conf "$mode" "$nonglobal" || return 1
  wg_service_ctl restart || return 1
  wg_service_ctl enable
  green "WireGuard WARP（模式: ${mode}）已启动并设为开机自启。"
}

toggle_global_mode() {
  require_root || return 1
  [ -f "$WG_CONF" ] || { fail "尚未安装 WireGuard 模式 (${WG_CONF} 不存在)。"; return 1; }
  write_helper_scripts

  if grep -q '^Table = off' "$WG_CONF"; then
    sed -i "s|^Table = off|#Table = off|; s|^PostUp = ${NONGLOBAL_SCRIPT} start|#PostUp = ${NONGLOBAL_SCRIPT} start|; s|^PostDown = ${NONGLOBAL_SCRIPT} stop|#PostDown = ${NONGLOBAL_SCRIPT} stop|" "$WG_CONF"
    wg_service_ctl restart || return 1
    green "已切换为: 全局模式"
  else
    sed -i "s|^#Table = off|Table = off|; s|^#PostUp = ${NONGLOBAL_SCRIPT} start|PostUp = ${NONGLOBAL_SCRIPT} start|; s|^#PostDown = ${NONGLOBAL_SCRIPT} stop|PostDown = ${NONGLOBAL_SCRIPT} stop|" "$WG_CONF"
    wg_service_ctl restart || return 1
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
validate_port() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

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
      enable)  rc-update add wireproxy default >/dev/null 2>&1; rc-service wireproxy start ;;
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
  resolve_api_script || return 1
  install_packages 0 || return 1
  install_self_files || return 1
  ensure_account || return 1

  local port="${1:-}"
  if [ -z "$port" ]; then
    read -rp "请输入 WireProxy SOCKS5 端口（回车默认 ${WARP_SOCKS_PORT}）: " port
    port="${port:-$WARP_SOCKS_PORT}"
  fi
  validate_port "$port" || { fail "无效端口: ${port}"; return 1; }

  ensure_tmp
  local archive="${TMP_DIR}/wireproxy_linux_${ARCH}.tar.gz"
  download_verified "wireproxy_linux_${ARCH}.tar.gz" "$archive" || return 1
  tar -xzf "$archive" -C "$TMP_DIR" wireproxy || { fail "解压 wireproxy 失败。"; return 1; }
  install -m 755 "${TMP_DIR}/wireproxy" /usr/local/bin/wireproxy

  write_proxy_conf "$port" || return 1
  write_wireproxy_service
  wireproxy_service_ctl enable || return 1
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
    read -rp "请输入新的 SOCKS5 监听端口 [1-65535]: " new_port
  fi
  validate_port "$new_port" || { fail "无效端口: ${new_port}"; return 1; }

  sed -i -E "s|^(BindAddress[[:space:]]*=[[:space:]]*127\.0\.0\.1:)[0-9]+|\1${new_port}|" "$PROXY_CONF"
  wireproxy_service_ctl restart || return 1
  green "WireProxy 监听端口已更新为: 127.0.0.1:${new_port}"
}

# ====== Account Management (Refresh / Free / Zero Trust Team / License) ======
switch_to_free_account() {
  require_root || return 1
  resolve_api_script || return 1
  mkdir -p "$WARP_DIR"

  local backup="" reg_err=""
  [ -f "$ACCOUNT_FILE" ] && backup="${ACCOUNT_FILE}.bak" && cp -f "$ACCOUNT_FILE" "$backup"

  yellow "正在注册全新免费 WARP 账号..."
  if ! reg_err="$(bash "$API_SCRIPT" --register --file "$ACCOUNT_FILE" 2>&1 >/dev/null)"; then
    [ -n "$backup" ] && mv -f "$backup" "$ACCOUNT_FILE"
    [ -n "$reg_err" ] && red "$reg_err" >&2
    fail "注册免费账号失败，已保留原配置。"
    return 1
  fi
  chmod 600 "$ACCOUNT_FILE"
  [ -n "$backup" ] && rm -f "$backup"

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
    [ -f "$WG_CONF" ] && wg show warp >/dev/null 2>&1 && wg_service_ctl restart
    [ -f "$PROXY_CONF" ] && wireproxy_service_ctl restart 2>/dev/null || true
    green "已重启现有隧道。"
  fi
}

login_zero_trust_team() {
  require_root || return 1
  resolve_api_script || return 1
  mkdir -p "$WARP_DIR"

  local entry="" dev_name="" backup=""
  read -rp "请输入 Zero Trust 组织名（如 your-org），或直接粘贴 Team Token: " entry
  [ -n "$entry" ] || { fail "输入不能为空。"; return 1; }
  read -rp "自定义设备名（可回车留空）: " dev_name

  [ -f "$ACCOUNT_FILE" ] && backup="${ACCOUNT_FILE}.bak" && cp -f "$ACCOUNT_FILE" "$backup"

  local ok=0 api_err=""
  if [[ "$entry" == com.cloudflare.warp* ]]; then
    if [ -n "$dev_name" ]; then
      api_err="$(bash "$API_SCRIPT" --register --token "$entry" --name "$dev_name" --file "$ACCOUNT_FILE" 2>&1 >/dev/null)" && ok=1
    else
      api_err="$(bash "$API_SCRIPT" --register --token "$entry" --file "$ACCOUNT_FILE" 2>&1 >/dev/null)" && ok=1
    fi
  else
    local email=""
    read -rp "授权邮箱: " email
    if [ -z "$email" ]; then
      [ -n "$backup" ] && rm -f "$backup"
      fail "邮箱不能为空。"
      return 1
    fi
    if [ -n "$dev_name" ]; then
      bash "$API_SCRIPT" -o "$entry" -e "$email" -n "$dev_name" -f "$ACCOUNT_FILE" >/dev/null && ok=1
    else
      bash "$API_SCRIPT" -o "$entry" -e "$email" -f "$ACCOUNT_FILE" >/dev/null && ok=1
    fi
  fi

  if [ "$ok" -ne 1 ] || [ ! -s "$ACCOUNT_FILE" ]; then
    [ -n "$backup" ] && mv -f "$backup" "$ACCOUNT_FILE"
    [ -n "$api_err" ] && red "$api_err" >&2
    fail "Zero Trust Team 登录/注册失败，已保留原配置。"
    return 1
  fi
  chmod 600 "$ACCOUNT_FILE"
  [ -n "$backup" ] && rm -f "$backup"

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
  read -rp "请输入 26 位 WARP+ License: " license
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

  # Refresh and atomically persist updated account info (warp_plus / account_type)
  local refreshed="${ACCOUNT_FILE}.new" dev_err=""
  if dev_err="$(bash "$API_SCRIPT" --device --file "$ACCOUNT_FILE" 2>&1 >"$refreshed")" \
    && grep -q '"private_key"' "$refreshed" && grep -q '"id"' "$refreshed"; then
    chmod 600 "$refreshed"
    mv -f "$refreshed" "$ACCOUNT_FILE"
  else
    rm -f "$refreshed"
    [ -n "$dev_err" ] && yellow "提示: 刷新账户信息失败: ${dev_err}" >&2
  fi

  reload_active_services || return 1
  green "License 已绑定，当前账号状态: $(get_account_label)"
}

# ====== Status Panel (parallel IPv4/IPv6 probing) & Uninstall ======
show_status_panel() {
  detect_host_network
  local prio acc_label tun_v4
  prio="$(get_stack_priority)"
  acc_label="$(get_account_label)"
  tun_v4="$(get_account_v4)"

  local wg_summary="未安装" wg_up=0
  if [ -f "$WG_CONF" ]; then
    local wg_state="已停止" wg_mode="全局"
    if wg show warp >/dev/null 2>&1; then
      wg_state="运行中"
      wg_up=1
    fi
    grep -q '^Table = off' "$WG_CONF" && wg_mode="非全局"
    wg_summary="${wg_state} (${wg_mode} / $(get_wg_backend))"
  fi

  local wp_summary="未安装"
  if [ -f "$PROXY_CONF" ]; then
    local wp_port wp_state="已停止"
    wp_port="$(awk -F: '/^BindAddress/{print $NF; exit}' "$PROXY_CONF")"
    if [ "$INIT_SYS" = "systemd" ] && systemctl is-active --quiet wireproxy 2>/dev/null; then
      wp_state="运行中"
    elif [ "$INIT_SYS" = "openrc" ] && rc-service wireproxy status >/dev/null 2>&1; then
      wp_state="运行中"
    fi
    wp_summary="${wp_state} (127.0.0.1:${wp_port:-?})"
  fi

  ensure_tmp
  local p4_file="${TMP_DIR}/probe4.txt" p6_file="${TMP_DIR}/probe6.txt"
  : >"$p4_file"
  : >"$p6_file"

  local pid4="" pid6=""
  if [ "$IPV4_SUPPORT" -eq 1 ] || [ "$wg_up" -eq 1 ]; then
    (
      probe_ip 4
      printf '%s\n' "${PROBE_IP:-不可用} [$(format_warp_tag "$PROBE_TRACE")] ${PROBE_COUNTRY}" >"$p4_file"
    ) &
    pid4="$!"
  else
    printf '无 IPv4 路由 [离线]\n' >"$p4_file"
  fi

  if [ "$IPV6_SUPPORT" -eq 1 ] || [ "$wg_up" -eq 1 ]; then
    (
      probe_ip 6
      printf '%s\n' "${PROBE_IP:-不可用} [$(format_warp_tag "$PROBE_TRACE")] ${PROBE_COUNTRY}" >"$p6_file"
    ) &
    pid6="$!"
  else
    printf '无 IPv6 路由 [离线]\n' >"$p6_file"
  fi

  [ -n "$pid4" ] && wait "$pid4" 2>/dev/null || true
  [ -n "$pid6" ] && wait "$pid6" 2>/dev/null || true

  local ip4_str ip6_str
  ip4_str="$(cat "$p4_file" 2>/dev/null || echo "不可用 [离线]")"
  ip6_str="$(cat "$p6_file" 2>/dev/null || echo "不可用 [离线]")"

  echo "=========================================================================="
  green " warp-suite v${VERSION} | ${OS_SHORT} (${ARCH}/${VIRT}) | 优先级: ${prio}"
  printf ' IPv4: %-32s | WireGuard: %s\n' "$ip4_str" "$wg_summary"
  printf ' IPv6: %-32s | WireProxy: %s\n' "$ip6_str" "$wp_summary"
  printf ' 账号: %-32s | 隧道IPv4: %s\n' "$acc_label" "$tun_v4"
  echo "=========================================================================="
}

uninstall_all() {
  require_root || return 1
  read -rp "确认彻底卸载 WireGuard WARP 与 WireProxy？[y/N]: " confirm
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

  if [ -f /usr/bin/wg-quick.origin ]; then
    mv -f /usr/bin/wg-quick.origin /usr/bin/wg-quick
  fi

  rm -f /usr/local/bin/wireproxy "$WG_GO_BIN" "$INSTALL_BIN"
  rm -f "$WG_CONF" "$PROXY_CONF" "$ACCOUNT_FILE" "$NONGLOBAL_SCRIPT" "$KEEPALIVE_SCRIPT" \
        "${WARP_DIR}/warp.sh" "${WARP_DIR}/api.sh"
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

main "$@"
