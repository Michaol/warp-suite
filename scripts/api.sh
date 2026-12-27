#!/usr/bin/env bash
# SPDX-License-Identifier: LicenseRef-MITNC-1.0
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
HTTP_BODY=""
HTTP_STATUS=""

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
  curl -sS --proto '=https' --proto-redir '=https' --tlsv1.3 --connect-timeout 10 --max-time 20 "$@"
}

cf_http_req() {
  HTTP_BODY=""
  HTTP_STATUS=""
  local raw rc=0
  raw="$(cf_http -w $'\n%{http_code}' "$@")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    HTTP_BODY="$raw"
    HTTP_STATUS="000"
    return "$rc"
  fi
  HTTP_STATUS="${raw##*$'\n'}"
  HTTP_BODY="${raw%$'\n'*}"
  return 0
}

is_http_2xx() {
  [[ "${1:-}" =~ ^2[0-9]{2}$ ]]
}

api_has_error() {
  local body="${1:-}"
  printf '%s' "$body" | grep -qE '"errors"[[:space:]]*:[[:space:]]*\[[[:space:]]*[^]]|"error"[[:space:]]*:|"success"[[:space:]]*:[[:space:]]*false|error code:'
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
    jq -e 'type == "object" or type == "array"' >/dev/null 2>&1
    return $?
  fi
  awk '
    BEGIN { in_str=0; esc=0; depth=0; saw_root=0; closed_root=0; bad=0 }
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
        if (c == " " || c == "\t" || c == "\r" || c == "\n") continue
        if (!saw_root) {
          if (c == "{" || c == "[") {
            saw_root = 1
            depth = 1
          } else {
            bad = 1
            exit 1
          }
          continue
        }
        if (closed_root) {
          bad = 1
          exit 1
        }
        if (c == "\"") { in_str = 1 }
        else if (c == "{" || c == "[") { depth++ }
        else if (c == "}" || c == "]") {
          depth--
          if (depth < 0) { bad = 1; exit 1 }
          if (depth == 0) closed_root = 1
        }
      }
    }
    END { exit (bad || in_str || !saw_root || !closed_root || depth != 0) ? 1 : 0 }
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

# Extract a top-level string property (depth 1 only; never grabs nested account.id).
json_get_top_str() {
  local key="$1"
  local input="$2"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$input" | jq -r --arg k "$key" 'if type == "object" and (.[$k] | type == "string") then .[$k] else empty end' 2>/dev/null || true
    return 0
  fi
  awk -v target="$key" '
    function skip_ws(s, p, n,    ch) {
      while (p <= n) {
        ch = substr(s, p, 1)
        if (ch != " " && ch != "\t" && ch != "\r" && ch != "\n") break
        p++
      }
      return p
    }
    function read_str(s, p, n,    out, esc, ch) {
      out = ""
      esc = 0
      p++
      while (p <= n) {
        ch = substr(s, p, 1)
        if (esc) { out = out ch; esc = 0 }
        else if (ch == "\\") { esc = 1 }
        else if (ch == "\"") { next_pos = p + 1; return out }
        else { out = out ch }
        p++
      }
      next_pos = n + 1
      return ""
    }
    {
      buf = buf $0 "\n"
    }
    END {
      n = length(buf)
      p = 1
      depth_obj = 0
      depth_arr = 0
      expect_key = 0
      pending_key = ""
      while (p <= n) {
        p = skip_ws(buf, p, n)
        if (p > n) break
        c = substr(buf, p, 1)
        if (c == "{") {
          depth_obj++
          if (depth_obj == 1 && depth_arr == 0) expect_key = 1
          p++
        } else if (c == "}") {
          if (depth_obj == 1 && depth_arr == 0) break
          depth_obj--
          p++
        } else if (c == "[") {
          depth_arr++
          p++
        } else if (c == "]") {
          depth_arr--
          p++
        } else if (c == "," && depth_obj == 1 && depth_arr == 0) {
          expect_key = 1
          pending_key = ""
          p++
        } else if (c == "\"") {
          val = read_str(buf, p, n)
          p = next_pos
          if (depth_obj == 1 && depth_arr == 0 && expect_key) {
            expect_key = 0
            p = skip_ws(buf, p, n)
            if (substr(buf, p, 1) == ":") {
              pending_key = val
              p++
              p = skip_ws(buf, p, n)
              if (substr(buf, p, 1) == "\"") {
                sval = read_str(buf, p, n)
                p = next_pos
                if (pending_key == target) {
                  print sval
                  exit 0
                }
                pending_key = ""
              }
            }
          }
        } else {
          p++
        }
      }
    }
  ' <<<"$input"
}

# Extract the first string property matching key at any nesting depth (e.g., client_id).
json_get_any_str() {
  local key="$1"
  local input="$2"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$input" | jq -r --arg k "$key" 'first(.. | objects | select(has($k) and (.[$k] | type == "string")) | .[$k]) // empty' 2>/dev/null || true
    return 0
  fi
  awk -v target="$key" '
    function skip_ws(s, p, n,    ch) {
      while (p <= n) {
        ch = substr(s, p, 1)
        if (ch != " " && ch != "\t" && ch != "\r" && ch != "\n") break
        p++
      }
      return p
    }
    function read_str(s, p, n,    out, esc, ch) {
      out = ""
      esc = 0
      p++
      while (p <= n) {
        ch = substr(s, p, 1)
        if (esc) { out = out ch; esc = 0 }
        else if (ch == "\\") { esc = 1 }
        else if (ch == "\"") { next_pos = p + 1; return out }
        else { out = out ch }
        p++
      }
      next_pos = n + 1
      return ""
    }
    {
      buf = buf $0 "\n"
    }
    END {
      n = length(buf)
      p = 1
      while (p <= n) {
        c = substr(buf, p, 1)
        if (c == "\"") {
          k = read_str(buf, p, n)
          p = next_pos
          q = skip_ws(buf, p, n)
          if (substr(buf, q, 1) == ":" && k == target) {
            q = skip_ws(buf, q + 1, n)
            if (substr(buf, q, 1) == "\"") {
              print read_str(buf, q, n)
              exit 0
            }
          }
        } else {
          p++
        }
      }
    }
  ' <<<"$input"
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
    PRIVATE_KEY="$(wg genkey)" || return 1
    PUBLIC_KEY="$(printf '%s' "$PRIVATE_KEY" | wg pubkey)" || return 1
    if [ -n "$PRIVATE_KEY" ] && [ -n "$PUBLIC_KEY" ]; then
      return 0
    fi
    err "Failed to generate WireGuard keypair via wg."
    return 1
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
  DEV_ID="$(json_get_top_str "id" "$content")"
  DEV_TOKEN="$(json_get_top_str "token" "$content")"
  [ -z "$DEV_TOKEN" ] && DEV_TOKEN="$(json_get_top_str "access_token" "$content")"
  DEV_CLIENT_ID="$(json_get_any_str "client_id" "$content")"
  DEV_PRIVKEY="$(json_get_top_str "private_key" "$content")"

  if [ -z "$DEV_ID" ] && [ -z "$DEV_CLIENT_ID" ]; then
    err "Could not parse device credentials from ${CONFIG_FILE}."
    return 1
  fi
}

is_zt_response() {
  local raw="$1"
  printf '%s' "$raw" | grep -qE '"organization"[[:space:]]*:[[:space:]]*"[^"]+"|"account_type"[[:space:]]*:[[:space:]]*"team"|"managed"[[:space:]]*:[[:space:]]*true'
}

save_file_atomic_600() {
  local dest="$1"
  local content="$2"
  local dir
  dir="$(dirname "$dest")"
  [ -d "$dir" ] || mkdir -p "$dir"
  (
    umask 077
    local tmp
    tmp="$(mktemp "${dir}/.warp-api.XXXXXX")" || exit 1
    if ! printf '%s\n' "$content" >"$tmp"; then
      rm -f "$tmp"
      exit 1
    fi
    chmod 600 "$tmp" || { rm -f "$tmp"; exit 1; }
    mv -f "$tmp" "$dest" || { rm -f "$tmp"; exit 1; }
  )
}

inject_fields_and_save() {
  local compact="$1"
  local priv_key="$2"
  local extra_token="${3:-}"
  local add_sni="${4:-0}"

  compact="$(printf '%s' "$compact" | tr -d '\r\n')"
  compact="${compact%"${compact##*[![:space:]]}"}"

  local cid reserved="" sni=""
  cid="$(json_get_any_str "client_id" "$compact")"
  if [ -n "$cid" ] && ! printf '%s' "$compact" | grep -q '"reserved"'; then
    reserved="$(decode_client_id_reserved "$cid" || true)"
  fi
  if [ "$add_sni" -eq 1 ] && ! printf '%s' "$compact" | grep -q '"sni"'; then
    sni="$CONSUMER_MASQUE_SNI"
    is_zt_response "$compact" && sni="$ZT_MASQUE_SNI"
  fi

  local formatted=""
  if command -v jq >/dev/null 2>&1; then
    local -a jq_args=()
    local jq_expr="."
    if [ -n "$priv_key" ]; then
      jq_args+=( --arg pk "$priv_key" )
      jq_expr="${jq_expr} | if has(\"private_key\") then . else .private_key = \$pk end"
    fi
    if [ -n "$extra_token" ]; then
      jq_args+=( --arg tok "$extra_token" )
      jq_expr="${jq_expr} | if has(\"token\") then . else .token = \$tok end"
    fi
    if [ -n "$reserved" ]; then
      jq_args+=( --argjson res "$reserved" )
      jq_expr="${jq_expr} | if (.config? | type == \"object\") and (.config | has(\"reserved\") | not) then .config.reserved = \$res elif has(\"reserved\") then . else .reserved = \$res end"
    fi
    if [ -n "$sni" ]; then
      jq_args+=( --arg sni "$sni" )
      jq_expr="${jq_expr} | if has(\"sni\") then . else .sni = \$sni end"
    fi
    formatted="$(printf '%s' "$compact" | jq ${jq_args[@]+"${jq_args[@]}"} "$jq_expr")" || return 1
  else
    # Pure-awk injection reading values from ENVIRON (immune to sed &, \, | metacharacters).
    local injected
    injected="$(
      INJ_PK="$priv_key" \
      INJ_TOK="$extra_token" \
      INJ_RES="$reserved" \
      INJ_SNI="$sni" \
      awk '
        function json_esc(s,    out, i, ch) {
          out = ""
          for (i = 1; i <= length(s); i++) {
            ch = substr(s, i, 1)
            if (ch == "\\" || ch == "\"") out = out "\\" ch
            else if (ch == "\n") out = out "\\n"
            else if (ch == "\r") out = out "\\r"
            else if (ch == "\t") out = out "\\t"
            else out = out ch
          }
          return out
        }
        { buf = buf $0 }
        END {
          pk = ENVIRON["INJ_PK"]
          tok = ENVIRON["INJ_TOK"]
          res = ENVIRON["INJ_RES"]
          sni = ENVIRON["INJ_SNI"]

          if (res != "" && buf !~ /"reserved"[[:space:]]*:/) {
            if (match(buf, /"client_id"[[:space:]]*:[[:space:]]*"[^"]*"/)) {
              pos = RSTART + RLENGTH
              buf = substr(buf, 1, pos - 1) ",\"reserved\":" res substr(buf, pos)
            }
          }

          extras = ""
          if (pk != "" && buf !~ /"private_key"[[:space:]]*:/) {
            extras = extras ",\"private_key\":\"" json_esc(pk) "\""
          }
          if (tok != "" && buf !~ /"token"[[:space:]]*:/) {
            extras = extras ",\"token\":\"" json_esc(tok) "\""
          }
          if (sni != "" && buf !~ /"sni"[[:space:]]*:/) {
            extras = extras ",\"sni\":\"" json_esc(sni) "\""
          }

          if (extras != "" && substr(buf, length(buf), 1) == "}") {
            buf = substr(buf, 1, length(buf) - 1) extras "}"
          }
          print buf
        }
      ' <<<"$compact"
    )" || return 1
    formatted="$(printf '%s' "$injected" | json_pretty)" || return 1
  fi

  if [ -n "$CONFIG_FILE" ]; then
    save_file_atomic_600 "$CONFIG_FILE" "$formatted" || return 1
  fi
  printf '%s\n' "$formatted"
}

register_common() {
  local tunnel_type="$1" # wireguard | masque
  local key_type="$2"    # curve25519 | secp256r1
  local add_sni="$3"     # 0 | 1

  local install_id fcm_token tos payload attempt=0 max_attempts=5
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

  HTTP_BODY=""
  HTTP_STATUS=""
  while true; do
    attempt=$((attempt + 1))
    if [ "$attempt" -gt "$max_attempts" ]; then
      err "Registration failed after ${max_attempts} attempts (last HTTP ${HTTP_STATUS:-000})."
      [ -n "$HTTP_BODY" ] && printf '%s\n' "$HTTP_BODY" >&2
      return 1
    fi
    cf_http_req -X POST "${CF_API_BASE}/reg" \
      -H "User-Agent: ${CF_USER_AGENT}" \
      -H "CF-Client-Version: ${CF_CLIENT_VERSION}" \
      -H "Content-Type: application/json" \
      ${auth_hdr[@]+"${auth_hdr[@]}"} \
      --data "$payload" || true

    if is_http_2xx "$HTTP_STATUS" \
      && printf '%s' "$HTTP_BODY" | json_valid \
      && ! api_has_error "$HTTP_BODY" \
      && printf '%s' "$HTTP_BODY" | grep -q '"account"'; then
      break
    fi

    if printf '%s' "$HTTP_BODY" | grep -q '1015'; then
      sleep 10
      continue
    fi
    if [ "$HTTP_STATUS" = "429" ] || [[ "$HTTP_STATUS" =~ ^5[0-9]{2}$ ]] || [ "$HTTP_STATUS" = "000" ] || [ -z "$HTTP_STATUS" ]; then
      [ "$attempt" -lt "$max_attempts" ] && sleep 5
      continue
    fi

    err "API returned HTTP ${HTTP_STATUS} during registration:"
    [ -n "$HTTP_BODY" ] && printf '%s\n' "$HTTP_BODY" >&2
    return 1
  done

  inject_fields_and_save "$HTTP_BODY" "$PRIVATE_KEY" "" "$add_sni"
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
  cf_http_req -X GET "${CF_API_BASE}/reg/${DEV_ID}" \
    -H "User-Agent: ${CF_USER_AGENT}" \
    -H "CF-Client-Version: ${CF_CLIENT_VERSION}" \
    -H "Authorization: Bearer ${DEV_TOKEN}" || return 1

  if ! is_http_2xx "$HTTP_STATUS" || ! printf '%s' "$HTTP_BODY" | json_valid || api_has_error "$HTTP_BODY"; then
    err "Failed to fetch device info (HTTP ${HTTP_STATUS})."
    [ -n "$HTTP_BODY" ] && printf '%s\n' "$HTTP_BODY" >&2
    return 1
  fi

  local saved_cfg="$CONFIG_FILE"
  CONFIG_FILE=""
  inject_fields_and_save "$HTTP_BODY" "$DEV_PRIVKEY" "$DEV_TOKEN" 0
  CONFIG_FILE="$saved_cfg"
}

cmd_change_name() {
  read_account_creds || return 1
  require_dev_token || return 1
  cf_http_req -X PATCH "${CF_API_BASE}/reg/${DEV_ID}" \
    -H "User-Agent: ${CF_USER_AGENT}" \
    -H "CF-Client-Version: ${CF_CLIENT_VERSION}" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${DEV_TOKEN}" \
    --data "{\"name\":\"$(json_escape "$DEVICE_NAME")\"}" || return 1

  if ! is_http_2xx "$HTTP_STATUS" || ! printf '%s' "$HTTP_BODY" | json_valid || api_has_error "$HTTP_BODY"; then
    err "Failed to rename device (HTTP ${HTTP_STATUS})."
    [ -n "$HTTP_BODY" ] && printf '%s\n' "$HTTP_BODY" >&2
    return 1
  fi
  printf '%s' "$HTTP_BODY" | json_pretty
}

cmd_change_license() {
  read_account_creds || return 1
  require_dev_token || return 1
  cf_http_req -X PUT "${CF_API_BASE}/reg/${DEV_ID}/account" \
    -H "User-Agent: ${CF_USER_AGENT}" \
    -H "CF-Client-Version: ${CF_CLIENT_VERSION}" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${DEV_TOKEN}" \
    --data "{\"license\":\"$(json_escape "$LICENSE_KEY")\"}" || return 1

  if ! is_http_2xx "$HTTP_STATUS" || ! printf '%s' "$HTTP_BODY" | json_valid || api_has_error "$HTTP_BODY"; then
    err "Failed to update license (HTTP ${HTTP_STATUS})."
    [ -n "$HTTP_BODY" ] && printf '%s\n' "$HTTP_BODY" >&2
    return 1
  fi
  printf '%s' "$HTTP_BODY" | json_pretty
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

normalize_org_name() {
  local org="$1"
  org="${org#https://}"
  org="${org#http://}"
  org="${org%%.cloudflareaccess.com*}"
  org="${org%%/*}"
  printf '%s' "$org"
}

is_valid_org_name() {
  [[ "${1:-}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}

extract_cookie_value() {
  local cookie_name="$1"
  awk -F';' -v name="$cookie_name" '
    {
      low = tolower($1)
      prefix = "set-cookie:[[:space:]]*" tolower(name) "="
      if (low ~ ("^" prefix)) {
        val = $1
        sub(/^[^=]*=/, "", val)
        print val
        exit
      }
    }
  '
}

# POSIX-portable Cloudflare Access OTP login (HTTP/1.1 & HTTP/2, preserves full kid+meta).
fetch_team_token() {
  local d1="" login_url="" origin="" kid_tail="" app_sess="" sess="" nonce=""
  local code="" d2="" cf_auth="" cf_dev="" d3="" tries=0

  while true; do
    tries=$((tries + 1))
    if [ "$tries" -gt 5 ]; then
      err "Unable to initialize login for organization '${ORG_NAME}'."
      return 1
    fi
    if [ -z "$ORG_NAME" ]; then
      read -rp "Organization: " ORG_NAME || return 1
    fi
    ORG_NAME="$(normalize_org_name "$ORG_NAME")"
    if ! is_valid_org_name "$ORG_NAME"; then
      err "Invalid organization name: ${ORG_NAME}"
      ORG_NAME=""
      continue
    fi
    if [ -z "$EMAIL_ADDR" ]; then
      read -rp "Email: " EMAIL_ADDR || return 1
    fi
    d1="$(cf_http -I "https://${ORG_NAME}.cloudflareaccess.com/warp" | tr -d '\r')" || d1=""
    if printf '%s\n' "$d1" | grep -qE '^HTTP/[0-9.]+[[:space:]]+302'; then
      break
    fi
    read -rp "Invalid organization, re-enter: " ORG_NAME || return 1
  done

  origin="https://${ORG_NAME}.cloudflareaccess.com"
  login_url="$(awk 'tolower($0) ~ /^location:/ {sub(/^[^:]+:[[:space:]]*/, ""); print; exit}' <<<"$d1")"
  case "$login_url" in
    /*) login_url="${origin}${login_url}" ;;
  esac
  if [[ "$login_url" != "${origin}/"* ]]; then
    err "Unexpected Cloudflare Access redirect target."
    return 1
  fi

  kid_tail="${login_url#*kid=}"
  app_sess="$(extract_cookie_value "CF_AppSession" <<<"$d1")"
  if [ -z "$app_sess" ] || [ "$kid_tail" = "$login_url" ]; then
    err "Failed to parse Cloudflare Access login redirect."
    return 1
  fi

  sess="$(cf_http -I "$login_url" \
    -H "cookie: CF_AppSession=${app_sess}" \
    -H 'user-agent: okhttp/3.12.1' | tr -d '\r' | \
    extract_cookie_value "CF_Session")"
  if [ -z "$sess" ]; then
    err "Failed to obtain Cloudflare Access session cookie."
    return 1
  fi

  nonce="$(cf_http -i "${origin}/cdn-cgi/access/verify-code/${ORG_NAME}.cloudflareaccess.com?kid=${kid_tail}" \
    -H 'content-type: application/x-www-form-urlencoded' \
    -H "cookie: CF_AppSession=${app_sess}; CF_Session=${sess}" \
    -H "origin: ${origin}" \
    -H "referer: ${login_url}" \
    -H 'user-agent: okhttp/3.12.1' \
    --data-urlencode "email=${EMAIL_ADDR}" \
    --data-raw "client_id=&connector_id=&connector_type=&redirect_url=" | tr -d '\r' | \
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
    read -rp "Enter 6-digit code (or [r] to resend): " code || return 1
    if [[ "$code" =~ ^[0-9]{6}$ ]]; then
      d2="$(cf_http -i "${origin}/cdn-cgi/access/callback" \
        -H 'content-type: application/x-www-form-urlencoded' \
        -H "cookie: CF_AppSession=${app_sess}; CF_Session=${sess}" \
        -H "origin: ${origin}" \
        -H "referer: ${origin}/cdn-cgi/access/verify-code/${ORG_NAME}.cloudflareaccess.com?kid=${kid_tail}&nonce=${nonce}" \
        -H 'user-agent: okhttp/3.12.1' \
        --data-raw "code=${code}&nonce=${nonce}" | tr -d '\r')" || d2=""
      cf_auth="$(extract_cookie_value "CF_Authorization" <<<"$d2")"
      cf_dev="$(extract_cookie_value "CF_Device" <<<"$d2")"
    elif [[ "$code" =~ ^[Rr]$ ]]; then
      cf_http "${origin}/cdn-cgi/access/resend-code?nonce=${nonce}" \
        -H "cookie: CF_AppSession=${app_sess}; CF_Session=${sess}" \
        -H "referer: ${origin}/cdn-cgi/access/verify-code/${ORG_NAME}.cloudflareaccess.com?kid=${kid_tail}&nonce=${nonce}" \
        -H 'user-agent: okhttp/3.12.1' >/dev/null 2>&1 || true
    fi
  done

  d3="$(cf_http -i "${origin}/warp" \
    -H "cookie: CF_AppSession=${app_sess}; CF_Authorization=${cf_auth}; CF_Device=${cf_dev}" \
    -H "referer: ${origin}/cdn-cgi/access/verify-code/${ORG_NAME}.cloudflareaccess.com?kid=${kid_tail}" \
    -H 'user-agent: okhttp/3.12.1' | tr -d '\r')" || return 1

  TEAM_TOKEN="$(printf '%s\n' "$d3" | grep -oE 'com\.cloudflare\.warp://[^"'"'"'<> ]+' | head -n 1 || true)"
  if [ -z "$TEAM_TOKEN" ]; then
    err "Failed to extract Zero Trust Team token."
    return 1
  fi
  TEAM_TOKEN="${TEAM_TOKEN#*token=}"
}

require_arg() {
  local flag="$1"
  local argc="$2"
  if [ "$argc" -lt 2 ]; then
    err "Option ${flag} requires an argument."
    exit 1
  fi
}

main() {
  if [ "$#" -eq 0 ]; then
    show_help
    exit 0
  fi

  while [ "$#" -gt 0 ]; do
    case "${1,,}" in
      -h | --help)              show_help; exit 0 ;;
      -f | --file)              require_arg "$1" "$#"; CONFIG_FILE="$2"; shift 2 ;;
      -r | --register)          CMD="register_wg"; shift ;;
      -m | --masque-register)   CMD="register_masque"; shift ;;
      -t | --token)             require_arg "$1" "$#"; TEAM_TOKEN="${2#*token=}"; shift 2 ;;
      -o | --organization)      require_arg "$1" "$#"; ORG_NAME="$2"; shift 2 ;;
      -e | --email)             require_arg "$1" "$#"; EMAIL_ADDR="$2"; shift 2 ;;
      -d | --device)            CMD="device"; shift ;;
      -n | --name)              require_arg "$1" "$#"; DEVICE_NAME="$2"; NAME_FLAG=1; shift 2 ;;
      -p | --device-name)       require_arg "$1" "$#"; DEVICE_NAME="$2"; shift 2 ;;
      -l | --license)           require_arg "$1" "$#"; LICENSE_KEY="$2"; CMD="license"; shift 2 ;;
      -i | --id)                CMD="id"; shift ;;
      -c | --cancel | --cancle) CMD="cancel"; shift ;;
      *)                        err "Unknown option: $1"; show_help; exit 1 ;;
    esac
  done

  if [ "$NAME_FLAG" -eq 1 ] && [ -z "$CMD" ] && [ -z "$ORG_NAME" ] && [ -z "$EMAIL_ADDR" ]; then
    CMD="rename"
  fi

  if [ -n "$ORG_NAME" ] || [ -n "$EMAIL_ADDR" ]; then
    fetch_team_token || exit 1
    if [ -z "$CMD" ]; then
      if [ -n "$CONFIG_FILE" ]; then
        CMD="register_wg"
      else
        printf 'com.cloudflare.warp://auth?token=%s\n' "$TEAM_TOKEN"
        exit 0
      fi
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

if [ "${WARP_API_LIB:-0}" != "1" ] && [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
