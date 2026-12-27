#!/usr/bin/env bash
# SPDX-License-Identifier: MIT-NC
# warp-suite Cloudflare WARP API CLI (clean-room implementation, pure Bash/awk).
# Supports WireGuard & MASQUE registration, Zero Trust Team OTP login,
# device queries, license binding, renaming, cancellation, and reserved decoding.

set -u

CF_API_BASE="https://api.cloudflareclient.com/v0a5641"
CF_CLIENT_VERSION="a-6.38.9-5641"
CF_USER_AGENT="1.1.1.1/6.38.9-5641 (Android 16.0.0)"
CONSUMER_MASQUE_SNI="consumer-masque.cloudflareclient.com"
ZT_MASQUE_SNI="zt-masque.cloudflareclient.com"

CONFIG_FILE=""
DEVICE_NAME=""
TEAM_TOKEN=""
LICENSE_KEY=""
ORG_NAME=""
EMAIL_ADDR=""
NAME_FLAG=0
CMD=""

show_help() {
  cat <<'EOF'
Usage: bash api.sh [options]

Options:
  -h, --help                 Show this help message
  -f, --file <path>          Account JSON file path (saved with chmod 600)
  -r, --register             Register a WireGuard WARP device
  -m, --masque-register      Register a MASQUE WARP device (single request)
  -t, --token <jwt-or-url>   Zero Trust Team token (com.cloudflare.warp://...)
  -o, --organization <org>   Zero Trust organization name (for OTP login)
  -e, --email <email>        Zero Trust email address (for OTP login)
  -d, --device               Fetch current device info from Cloudflare API
  -n, --name <name>          Set device name (standalone PATCH or with register)
  -p, --device-name <name>   Device name alias for registration
  -l, --license <key>        Bind a WARP+ license key to the device
  -i, --id                   Decode client_id and 3-byte reserved array
  -c, --cancel               Cancel/delete the device (alias: --cancle)
EOF
}

err() {
  printf 'Error: %s\n' "$*" >&2
}

cf_http() {
  if ! command -v curl >/dev/null 2>&1; then
    err "curl is required."
    return 1
  fi
  curl -sS --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time 20 "$@"
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

json_valid() {
  if command -v jq >/dev/null 2>&1; then
    jq -e . >/dev/null 2>&1
    return $?
  fi
  awk '
    BEGIN { in_str=0; esc=0; depth_obj=0; depth_arr=0; saw_root=0 }
    {
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (in_str) {
          if (esc) { esc = 0 }
          else if (c == "\\") { esc = 1 }
          else if (c == "\"") { in_str = 0 }
          continue
        }
        if (c == "\"") { in_str = 1 }
        else if (c == "{") { depth_obj++; saw_root = 1 }
        else if (c == "}") { depth_obj--; if (depth_obj < 0) exit 1 }
        else if (c == "[") { depth_arr++; saw_root = 1 }
        else if (c == "]") { depth_arr--; if (depth_arr < 0) exit 1 }
      }
    }
    END { exit (in_str || depth_obj != 0 || depth_arr != 0 || saw_root == 0) ? 1 : 0 }
  '
}

json_pretty() {
  if command -v jq >/dev/null 2>&1; then
    jq '.'
    return $?
  fi
  awk '
    function indent(lvl,    k, out) {
      out = ""
      for (k = 0; k < lvl; k++) out = out "  "
      return out
    }
    BEGIN { in_str=0; esc=0; lvl=0 }
    {
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (in_str) {
          printf "%s", c
          if (esc) { esc = 0 }
          else if (c == "\\") { esc = 1 }
          else if (c == "\"") { in_str = 0 }
          continue
        }
        if (c == " " || c == "\t" || c == "\r" || c == "\n") continue
        if (c == "\"") { in_str = 1; printf "%s", c }
        else if (c == "{" || c == "[") {
          lvl++
          printf "%s\n%s", c, indent(lvl)
        } else if (c == "}" || c == "]") {
          lvl--; if (lvl < 0) lvl = 0
          printf "\n%s%s", indent(lvl), c
        } else if (c == ",") {
          printf ",\n%s", indent(lvl)
        } else if (c == ":") {
          printf ": "
        } else {
          printf "%s", c
        }
      }
    }
    END { printf "\n" }
  ' | awk 'NF > 0'
}

json_get_str() {
  local key="$1"
  local input="$2"
  printf '%s' "$input" | tr -d '\r\n' | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"([^\"]*)\".*/\1/p" | head -n 1
}

# Decode base64 client_id into "[b0, b1, b2]" while preserving zero bytes via POSIX od.
decode_client_id_reserved() {
  local cid="$1"
  if [ -z "$cid" ] || [ "$cid" = "null" ]; then
    return 1
  fi
  if ! command -v base64 >/dev/null 2>&1 || ! command -v od >/dev/null 2>&1; then
    err "Decoding reserved bytes requires base64 and od."
    return 1
  fi
  local bytes
  bytes="$(printf '%s' "$cid" | base64 -d 2>/dev/null | od -An -tu1 | awk '{for(i=1;i<=NF;i++) printf "%s%s", (c++?", ":""), $i}')"
  [ -n "$bytes" ] || return 1
  printf '[%s]' "$bytes"
}

rand_base32() {
  local len="$1"
  LC_ALL=C tr -dc 'a-z2-7' </dev/urandom | head -c "$len"
}

gen_wg_keys() {
  if command -v wg >/dev/null 2>&1; then
    PRIVATE_KEY="$(wg genkey)"
    PUBLIC_KEY="$(printf '%s' "$PRIVATE_KEY" | wg pubkey)"
    return 0
  fi
  if command -v openssl >/dev/null 2>&1 && command -v base64 >/dev/null 2>&1; then
    local der
    der="$(openssl genpkey -algorithm X25519 -outform DER 2>/dev/null | base64 | tr -d '\r\n')"
    if [ -n "$der" ]; then
      PRIVATE_KEY="$(printf '%s' "$der" | base64 -d | tail -c 32 | base64 | tr -d '\r\n')"
      PUBLIC_KEY="$(printf '%s' "$der" | base64 -d | openssl pkey -inform DER -pubout -outform DER 2>/dev/null | tail -c 32 | base64 | tr -d '\r\n')"
      [ -n "$PRIVATE_KEY" ] && [ -n "$PUBLIC_KEY" ] && return 0
    fi
  fi
  err "WireGuard key generation requires 'wg' or 'openssl' + 'base64'."
  return 1
}

gen_p256_keys() {
  if ! command -v openssl >/dev/null 2>&1 || ! command -v base64 >/dev/null 2>&1; then
    err "MASQUE key generation requires 'openssl' and 'base64'."
    return 1
  fi
  PRIVATE_KEY="$(openssl ecparam -name prime256v1 -genkey -noout -outform DER 2>/dev/null | base64 | tr -d '\r\n')"
  PUBLIC_KEY="$(printf '%s' "$PRIVATE_KEY" | base64 -d | openssl ec -inform DER -pubout -outform DER 2>/dev/null | base64 | tr -d '\r\n')"
  [ -n "$PRIVATE_KEY" ] && [ -n "$PUBLIC_KEY" ]
}

read_account_creds() {
  DEV_ID=""
  DEV_TOKEN=""
  DEV_CLIENT_ID=""
  DEV_PRIVKEY=""

  if [ -z "$CONFIG_FILE" ] || [ ! -s "$CONFIG_FILE" ]; then
    err "Account file not found or empty: ${CONFIG_FILE:-<unset>}"
    return 1
  fi

  local content
  content="$(cat "$CONFIG_FILE")"
  DEV_ID="$(json_get_str "id" "$content")"
  DEV_TOKEN="$(json_get_str "token" "$content")"
  [ -z "$DEV_TOKEN" ] && DEV_TOKEN="$(json_get_str "access_token" "$content")"
  DEV_CLIENT_ID="$(json_get_str "client_id" "$content")"
  DEV_PRIVKEY="$(json_get_str "private_key" "$content")"

  if [ -z "$DEV_ID" ] && [ -z "$DEV_CLIENT_ID" ]; then
    err "Could not parse device credentials from ${CONFIG_FILE}."
    return 1
  fi
}

is_zt_response() {
  local raw="$1"
  printf '%s' "$raw" | grep -qE '"(managed|organization)"[[:space:]]*:[[:space:]]*"[^"]+"'
}

inject_fields_and_save() {
  local compact="$1"
  local priv_key="$2"
  local extra_token="${3:-}"
  local add_sni="${4:-0}"

  compact="$(printf '%s' "$compact" | tr -d '\r\n')"

  if [ -n "$priv_key" ] && ! printf '%s' "$compact" | grep -q '"private_key"'; then
    compact="$(printf '%s' "$compact" | sed -E "s|(\"key\"[[:space:]]*:[[:space:]]*\"[^\"]*\")|\1,\"private_key\":\"${priv_key}\"|")"
  fi

  if [ -n "$extra_token" ] && ! printf '%s' "$compact" | grep -q '"token"'; then
    compact="$(printf '%s' "$compact" | sed -E "s|(\"id\"[[:space:]]*:[[:space:]]*\"[^\"]*\")|\1,\"token\":\"${extra_token}\"|")"
  fi

  local cid reserved
  cid="$(json_get_str "client_id" "$compact")"
  if [ -n "$cid" ] && ! printf '%s' "$compact" | grep -q '"reserved"'; then
    reserved="$(decode_client_id_reserved "$cid" || true)"
    if [ -n "$reserved" ]; then
      compact="$(printf '%s' "$compact" | sed -E "s|(\"client_id\"[[:space:]]*:[[:space:]]*\"[^\"]*\")|\1,\"reserved\":${reserved}|")"
    fi
  fi

  if [ "$add_sni" -eq 1 ] && ! printf '%s' "$compact" | grep -q '"sni"'; then
    local sni="$CONSUMER_MASQUE_SNI"
    is_zt_response "$compact" && sni="$ZT_MASQUE_SNI"
    compact="${compact%\}},\"sni\":\"${sni}\"}"
  fi

  local formatted
  formatted="$(printf '%s' "$compact" | json_pretty)" || return 1

  if [ -n "$CONFIG_FILE" ]; then
    local dir
    dir="$(dirname "$CONFIG_FILE")"
    [ -d "$dir" ] || mkdir -p "$dir"
    umask 077
    printf '%s\n' "$formatted" >"$CONFIG_FILE"
    chmod 600 "$CONFIG_FILE"
  fi
  printf '%s\n' "$formatted"
}

register_common() {
  local tunnel_type="$1" # wireguard | masque
  local key_type="$2"    # curve25519 | secp256r1
  local add_sni="$3"     # 0 | 1

  local install_id fcm_token tos payload resp attempt=0 max_attempts=5
  install_id="$(rand_base32 22)"
  fcm_token="${install_id}:APA91b$(rand_base32 134)"
  tos="$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')"

  payload="{\"key\":\"${PUBLIC_KEY}\",\"install_id\":\"${install_id}\",\"fcm_token\":\"${fcm_token}\",\"tos\":\"${tos}\",\"locale\":\"en-US\",\"os_version\":\"16.0.0\",\"key_type\":\"${key_type}\",\"tunnel_type\":\"${tunnel_type}\""
  if [ "$tunnel_type" = "wireguard" ]; then
    payload+=",\"model\":\"PC\",\"serial_number\":\"${install_id}\""
  else
    payload+=",\"type\":\"Android\""
  fi
  # Managed Zero Trust devices do not accept device-level warp_enabled.
  if [ -z "$TEAM_TOKEN" ]; then
    payload+=",\"warp_enabled\":true"
  fi
  if [ -n "$DEVICE_NAME" ]; then
    payload+=",\"name\":\"$(json_escape "$DEVICE_NAME")\""
  fi
  payload+="}"

  local -a auth_hdr=()
  if [ -n "$TEAM_TOKEN" ]; then
    auth_hdr=( -H "Cf-Access-Jwt-Assertion: ${TEAM_TOKEN}" )
  fi

  resp=""
  while true; do
    attempt=$((attempt + 1))
    if [ "$attempt" -gt "$max_attempts" ]; then
      err "Registration failed after ${max_attempts} attempts."
      [ -n "$resp" ] && printf '%s\n' "$resp" >&2
      return 1
    fi
    resp="$(cf_http -X POST "${CF_API_BASE}/reg" \
      -H "User-Agent: ${CF_USER_AGENT}" \
      -H "CF-Client-Version: ${CF_CLIENT_VERSION}" \
      -H "Content-Type: application/json" \
      "${auth_hdr[@]}" \
      --data "$payload")" || resp=""

    if [ -n "$resp" ] && printf '%s' "$resp" | json_valid && printf '%s' "$resp" | grep -q '"account"'; then
      break
    fi
    if printf '%s' "$resp" | grep -qE '"error"|error code:'; then
      if printf '%s' "$resp" | grep -q '1015'; then
        sleep 10
        continue
      fi
      err "API returned error during registration:"
      printf '%s\n' "$resp" >&2
      return 1
    fi
    [ "$attempt" -lt "$max_attempts" ] && sleep 5
  done

  inject_fields_and_save "$resp" "$PRIVATE_KEY" "" "$add_sni"
}

cmd_register_wg() {
  PRIVATE_KEY=""
  PUBLIC_KEY=""
  gen_wg_keys || return 1
  register_common "wireguard" "curve25519" 0
}

cmd_register_masque() {
  PRIVATE_KEY=""
  PUBLIC_KEY=""
  gen_p256_keys || return 1
  register_common "masque" "secp256r1" 1
}

require_dev_token() {
  if [ -z "$DEV_ID" ] || [ -z "$DEV_TOKEN" ] || [ "$DEV_TOKEN" = "null" ]; then
    err "Missing device id or access token in ${CONFIG_FILE}."
    return 1
  fi
}

cmd_device_info() {
  read_account_creds || return 1
  require_dev_token || return 1
  local resp
  resp="$(cf_http -X GET "${CF_API_BASE}/reg/${DEV_ID}" \
    -H "User-Agent: ${CF_USER_AGENT}" \
    -H "CF-Client-Version: ${CF_CLIENT_VERSION}" \
    -H "Authorization: Bearer ${DEV_TOKEN}")" || return 1

  if ! printf '%s' "$resp" | json_valid || printf '%s' "$resp" | grep -q '"error"'; then
    err "Failed to fetch device info."
    printf '%s\n' "$resp" >&2
    return 1
  fi

  local saved_cfg="$CONFIG_FILE"
  CONFIG_FILE=""
  inject_fields_and_save "$resp" "$DEV_PRIVKEY" "$DEV_TOKEN" 0
  CONFIG_FILE="$saved_cfg"
}

cmd_change_name() {
  read_account_creds || return 1
  require_dev_token || return 1
  local resp
  resp="$(cf_http -X PATCH "${CF_API_BASE}/reg/${DEV_ID}" \
    -H "User-Agent: ${CF_USER_AGENT}" \
    -H "CF-Client-Version: ${CF_CLIENT_VERSION}" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${DEV_TOKEN}" \
    --data "{\"name\":\"$(json_escape "$DEVICE_NAME")\"}")" || return 1

  if ! printf '%s' "$resp" | json_valid || printf '%s' "$resp" | grep -q '"error"'; then
    err "Failed to rename device."
    printf '%s\n' "$resp" >&2
    return 1
  fi
  printf '%s' "$resp" | json_pretty
}

cmd_change_license() {
  read_account_creds || return 1
  require_dev_token || return 1
  local resp
  resp="$(cf_http -X PUT "${CF_API_BASE}/reg/${DEV_ID}/account" \
    -H "User-Agent: ${CF_USER_AGENT}" \
    -H "CF-Client-Version: ${CF_CLIENT_VERSION}" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${DEV_TOKEN}" \
    --data "{\"license\":\"$(json_escape "$LICENSE_KEY")\"}")" || return 1

  if ! printf '%s' "$resp" | json_valid || printf '%s' "$resp" | grep -qE '"error"|"success"[[:space:]]*:[[:space:]]*false'; then
    err "Failed to update license."
    printf '%s\n' "$resp" >&2
    return 1
  fi
  printf '%s' "$resp" | json_pretty
}

cmd_cancel() {
  read_account_creds || return 1
  require_dev_token || return 1
  local status
  status="$(cf_http -X DELETE -o /dev/null -w '%{http_code}' "${CF_API_BASE}/reg/${DEV_ID}" \
    -H "User-Agent: ${CF_USER_AGENT}" \
    -H "CF-Client-Version: ${CF_CLIENT_VERSION}" \
    -H "Authorization: Bearer ${DEV_TOKEN}")" || return 1

  if [ "$status" = "204" ]; then
    echo "Success: device cancelled."
    return 0
  fi
  err "Cancel request returned HTTP ${status}."
  return 1
}

cmd_show_id() {
  read_account_creds || return 1
  if [ -z "$DEV_CLIENT_ID" ]; then
    err "client_id not found in ${CONFIG_FILE}."
    return 1
  fi
  local reserved
  reserved="$(decode_client_id_reserved "$DEV_CLIENT_ID")" || return 1
  printf 'client id: %s\nreserved : %s\n' "$DEV_CLIENT_ID" "$reserved"
}

# POSIX-portable Cloudflare Access OTP login (HTTP/1.1 & HTTP/2, preserves full kid+meta).
fetch_team_token() {
  local d1="" login_url="" kid_tail="" app_sess="" sess="" nonce=""
  local email_enc="" code="" d2="" cf_auth="" cf_dev="" d3="" tries=0

  while true; do
    tries=$((tries + 1))
    if [ "$tries" -gt 5 ]; then
      err "Unable to initialize login for organization '${ORG_NAME}'."
      return 1
    fi
    [ -z "$ORG_NAME" ] && read -rp "Organization: " ORG_NAME
    [ -z "$EMAIL_ADDR" ] && read -rp "Email: " EMAIL_ADDR
    d1="$(cf_http -I "https://${ORG_NAME}.cloudflareaccess.com/warp" | tr -d '\r')" || d1=""
    if printf '%s\n' "$d1" | grep -qE '^HTTP/[0-9.]+[[:space:]]+302'; then
      break
    fi
    read -rp "Invalid organization, re-enter: " ORG_NAME
  done

  login_url="$(awk 'tolower($0) ~ /^location:/ {sub(/^[^:]+:[[:space:]]*/, ""); print; exit}' <<<"$d1")"
  kid_tail="${login_url#*kid=}"
  app_sess="$(awk -F'[=;]' 'tolower($0) ~ /^set-cookie:[[:space:]]*cf_appsession=/ {print $2; exit}' <<<"$d1")"
  if [ -z "$login_url" ] || [ -z "$app_sess" ] || [ "$kid_tail" = "$login_url" ]; then
    err "Failed to parse Cloudflare Access login redirect."
    return 1
  fi

  sess="$(cf_http -I "$login_url" \
    -H "cookie: CF_AppSession=${app_sess}" \
    -H 'user-agent: okhttp/3.12.1' | tr -d '\r' | \
    awk -F'[=;]' 'tolower($0) ~ /^set-cookie:[[:space:]]*cf_session=/ {print $2; exit}')"

  email_enc="${EMAIL_ADDR//@/%40}"
  nonce="$(cf_http -i "https://${ORG_NAME}.cloudflareaccess.com/cdn-cgi/access/verify-code/${ORG_NAME}.cloudflareaccess.com?kid=${kid_tail}" \
    -H 'content-type: application/x-www-form-urlencoded' \
    -H "cookie: CF_AppSession=${app_sess}; CF_Session=${sess}" \
    -H "origin: https://${ORG_NAME}.cloudflareaccess.com" \
    -H "referer: ${login_url}" \
    -H 'user-agent: okhttp/3.12.1' \
    --data-raw "email=${email_enc}&client_id=&connector_id=&connector_type=&redirect_url=" | tr -d '\r' | \
    awk 'tolower($0) ~ /^location:/ {sub(/^[^:]+:[[:space:]]*/, ""); print; exit}' | \
    sed -nE 's/.*[?&]nonce=([^&]+).*/\1/p')"

  if [ -z "$nonce" ]; then
    err "Failed to request OTP verification code for ${EMAIL_ADDR}."
    return 1
  fi

  tries=0
  until [ -n "$cf_auth" ] && [ -n "$cf_dev" ]; do
    tries=$((tries + 1))
    if [ "$tries" -gt 5 ]; then
      err "Too many failed verification attempts."
      return 1
    fi
    read -rp "Enter 6-digit code (or [r] to resend): " code
    if [[ "$code" =~ ^[0-9]{6}$ ]]; then
      d2="$(cf_http -i "https://${ORG_NAME}.cloudflareaccess.com/cdn-cgi/access/callback" \
        -H 'content-type: application/x-www-form-urlencoded' \
        -H "cookie: CF_AppSession=${app_sess}; CF_Session=${sess}" \
        -H "origin: https://${ORG_NAME}.cloudflareaccess.com" \
        -H "referer: https://${ORG_NAME}.cloudflareaccess.com/cdn-cgi/access/verify-code/${ORG_NAME}.cloudflareaccess.com?kid=${kid_tail}&nonce=${nonce}" \
        -H 'user-agent: okhttp/3.12.1' \
        --data-raw "code=${code}&nonce=${nonce}" | tr -d '\r')" || d2=""
      cf_auth="$(awk -F'[=;]' 'tolower($0) ~ /^set-cookie:[[:space:]]*cf_authorization=/ {print $2; exit}' <<<"$d2")"
      cf_dev="$(awk -F'[=;]' 'tolower($0) ~ /^set-cookie:[[:space:]]*cf_device=/ {print $2; exit}' <<<"$d2")"
    elif [[ "$code" =~ ^[Rr]$ ]]; then
      cf_http "https://${ORG_NAME}.cloudflareaccess.com/cdn-cgi/access/resend-code?nonce=${nonce}" \
        -H "cookie: CF_AppSession=${app_sess}; CF_Session=${sess}" \
        -H "referer: https://${ORG_NAME}.cloudflareaccess.com/cdn-cgi/access/verify-code/${ORG_NAME}.cloudflareaccess.com?kid=${kid_tail}&nonce=${nonce}" \
        -H 'user-agent: okhttp/3.12.1' >/dev/null 2>&1 || true
    fi
  done

  d3="$(cf_http -i "https://${ORG_NAME}.cloudflareaccess.com/warp" \
    -H "cookie: CF_AppSession=${app_sess}; CF_Authorization=${cf_auth}; CF_Device=${cf_dev}" \
    -H "referer: https://${ORG_NAME}.cloudflareaccess.com/cdn-cgi/access/verify-code/${ORG_NAME}.cloudflareaccess.com?kid=${kid_tail}" \
    -H 'user-agent: okhttp/3.12.1' | tr -d '\r')" || return 1

  TEAM_TOKEN="$(printf '%s\n' "$d3" | grep -oE 'com\.cloudflare\.warp://[^"'"'"'<> ]+' | head -n 1 || true)"
  if [ -z "$TEAM_TOKEN" ]; then
    err "Failed to extract Zero Trust Team token."
    return 1
  fi
  TEAM_TOKEN="${TEAM_TOKEN#*token=}"
}

main() {
  if [ "$#" -eq 0 ]; then
    show_help
    exit 0
  fi

  while [ "$#" -gt 0 ]; do
    case "${1,,}" in
      -h | --help)            show_help; exit 0 ;;
      -f | --file)            shift; CONFIG_FILE="${1:-}"; shift || true ;;
      -r | --register)        CMD="register_wg"; shift ;;
      -m | --masque-register) CMD="register_masque"; shift ;;
      -t | --token)           shift; TEAM_TOKEN="${1:-}"; TEAM_TOKEN="${TEAM_TOKEN#*token=}"; shift || true ;;
      -o | --organization)    shift; ORG_NAME="${1:-}"; shift || true ;;
      -e | --email)           shift; EMAIL_ADDR="${1:-}"; shift || true ;;
      -d | --device)          CMD="device"; shift ;;
      -n | --name)            shift; DEVICE_NAME="${1:-}"; NAME_FLAG=1; shift || true ;;
      -p | --device-name)     shift; DEVICE_NAME="${1:-}"; shift || true ;;
      -l | --license)         shift; LICENSE_KEY="${1:-}"; CMD="license"; shift || true ;;
      -i | --id)              CMD="id"; shift ;;
      -c | --cancel | --cancle) CMD="cancel"; shift ;;
      *)                      err "Unknown option: $1"; show_help; exit 1 ;;
    esac
  done

  if [ "$NAME_FLAG" -eq 1 ] && [ -z "$CMD" ] && [ -z "$ORG_NAME" ] && [ -z "$EMAIL_ADDR" ]; then
    CMD="rename"
  fi

  if [ -n "$ORG_NAME" ] || [ -n "$EMAIL_ADDR" ]; then
    fetch_team_token || exit 1
    if [ -n "$CONFIG_FILE" ]; then
      CMD="register_wg"
    else
      printf 'com.cloudflare.warp://auth?token=%s\n' "$TEAM_TOKEN"
      exit 0
    fi
  fi

  case "$CMD" in
    register_wg)     cmd_register_wg ;;
    register_masque) cmd_register_masque ;;
    device)          cmd_device_info ;;
    rename)          cmd_change_name ;;
    license)         cmd_change_license ;;
    id)              cmd_show_id ;;
    cancel)          cmd_cancel ;;
    *)               show_help; exit 1 ;;
  esac
}

main "$@"
