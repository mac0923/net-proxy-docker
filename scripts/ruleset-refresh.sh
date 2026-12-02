#!/usr/bin/env bash
set -euo pipefail

ROOT="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
MIHOMO_DIR="${MIHOMO_DIR:-$ROOT/mihomo}"
MIHOMO_CONFIG_FILE="${MIHOMO_CONFIG_FILE:-$MIHOMO_DIR/config.yaml}"
MIHOMO_CONFIG_PATH="${MIHOMO_CONFIG_PATH:-/root/.config/mihomo/config.yaml}"
MIHOMO_CONTROLLER_URL="${MIHOMO_CONTROLLER_URL:-}"
MIHOMO_API_SECRET="${MIHOMO_API_SECRET:-}"
RULE_PROXY_URL="${RULE_PROXY_URL:-}"
RULE_PROXY_NO_PROXY="${RULE_PROXY_NO_PROXY:-mihomo,127.0.0.1,localhost}"

if [[ ! -f "$MIHOMO_CONFIG_FILE" ]]; then
  echo "Config file not found: $MIHOMO_CONFIG_FILE" >&2
  echo "Copy mihomo/config.example.yaml to mihomo/config.yaml first." >&2
  exit 1
fi

TEMP_FILES=()
TEMP_FILE_COUNT=0
SUCCESS_COUNT=0
FAILED_RULESETS=()
FAILED_COUNT=0

cleanup() {
  local tmp
  if (( TEMP_FILE_COUNT == 0 )); then
    return
  fi

  for tmp in "${TEMP_FILES[@]}"; do
    rm -f "$tmp"
  done
}
trap cleanup EXIT

detect_proxy_url() {
  if [[ -n "$RULE_PROXY_URL" ]]; then
    return 0
  fi

  if [[ -f "/.dockerenv" ]]; then
    if curl -sS --connect-timeout 1 --max-time 2 -o /dev/null http://mihomo:9090/version 2>/dev/null; then
      RULE_PROXY_URL="http://mihomo:7990"
    fi
  else
    if curl -sS --connect-timeout 1 --max-time 2 -o /dev/null http://127.0.0.1:9090/version 2>/dev/null; then
      RULE_PROXY_URL="http://127.0.0.1:7990"
    fi
  fi
}

to_jsdelivr_url() {
  local url="$1"
  if [[ "$url" =~ ^https://raw\.githubusercontent\.com/([^/]+)/([^/]+)/([^/]+)/(.+)$ ]]; then
    printf 'https://testingcf.jsdelivr.net/gh/%s/%s@%s/%s\n' \
      "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"
  fi
}

validate_ruleset_file() {
  local name="$1"
  local file="$2"

  if [[ ! -s "$file" ]]; then
    echo "Downloaded ruleset '$name' is empty; keeping existing file." >&2
    return 1
  fi

  if LC_ALL=C head -c 256 "$file" | LC_ALL=C tr -d '\0' | LC_ALL=C grep -qiE '<!doctype|<html'; then
    echo "Downloaded ruleset '$name' looks like HTML; keeping existing file." >&2
    return 1
  fi

  return 0
}

download_url() {
  local url="$1"
  local tmp_file="$2"
  local proxy_url="${3:-}"
  local connect_timeout="${4:-10}"
  local max_time="${5:-60}"
  local retries="${6:-2}"
  local -a curl_args

  curl_args=(-fsSL --retry "$retries" --retry-all-errors --connect-timeout "$connect_timeout" --max-time "$max_time" "$url" -o "$tmp_file")
  rm -f "$tmp_file"

  if [[ -n "$proxy_url" ]]; then
    HTTP_PROXY="$proxy_url" \
      HTTPS_PROXY="$proxy_url" \
      ALL_PROXY="$proxy_url" \
      http_proxy="$proxy_url" \
      https_proxy="$proxy_url" \
      all_proxy="$proxy_url" \
      NO_PROXY="$RULE_PROXY_NO_PROXY" \
      no_proxy="$RULE_PROXY_NO_PROXY" \
      curl "${curl_args[@]}"
  else
    HTTP_PROXY= HTTPS_PROXY= ALL_PROXY= http_proxy= https_proxy= all_proxy= \
      curl "${curl_args[@]}"
  fi
}

download_ruleset() {
  local name="$1"
  local url="$2"
  local tmp_file="$3"
  local mirror_url

  mirror_url="$(to_jsdelivr_url "$url")"

  # 1. Prefer local mihomo proxy when running (avoids direct GitHub/CDN timeouts).
  if [[ -n "$RULE_PROXY_URL" ]] && download_url "$url" "$tmp_file" "$RULE_PROXY_URL" 10 60 2 && validate_ruleset_file "$name" "$tmp_file"; then
    return 0
  fi

  # 2. Try jsDelivr mirror directly (for first-time setup before mihomo starts).
  if [[ -n "$mirror_url" ]] && download_url "$mirror_url" "$tmp_file" "" 5 30 1 && validate_ruleset_file "$name" "$tmp_file"; then
    return 0
  fi

  # 3. Fallback to direct original URL.
  if download_url "$url" "$tmp_file" "" 5 30 1 && validate_ruleset_file "$name" "$tmp_file"; then
    return 0
  fi

  return 1
}

load_mihomo_api_secret() {
  if [[ -n "$MIHOMO_API_SECRET" ]]; then
    return 0
  fi

  MIHOMO_API_SECRET="$(
    sed -nE 's/^[[:space:]]*secret:[[:space:]]*"?([^"#]+)"?.*$/\1/p' "$MIHOMO_CONFIG_FILE" \
      | head -n 1 \
      | sed -E 's/[[:space:]]+$//'
  )"
}

reload_mihomo_if_running() {
  local controller_url
  local payload
  local -a urls headers

  load_mihomo_api_secret

  urls=()
  if [[ -n "$MIHOMO_CONTROLLER_URL" ]]; then
    urls+=("$MIHOMO_CONTROLLER_URL")
  elif [[ -f "/.dockerenv" ]]; then
    urls+=("http://mihomo:9090" "http://127.0.0.1:9090")
  else
    urls+=("http://127.0.0.1:9090" "http://localhost:9090")
  fi

  headers=(-H "Content-Type: application/json")
  if [[ -n "$MIHOMO_API_SECRET" ]]; then
    headers+=(-H "Authorization: Bearer $MIHOMO_API_SECRET")
  fi

  payload=$(printf '{"path":"%s"}' "$MIHOMO_CONFIG_PATH")

  for controller_url in "${urls[@]}"; do
    if curl -fsS --connect-timeout 2 --max-time 15 -X PUT \
      "${headers[@]}" \
      --data "$payload" \
      "${controller_url%/}/configs?force=true" >/dev/null 2>&1; then
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] reloaded mihomo via API: ${controller_url%/}"
      return 0
    fi
  done

  echo "[$(date '+%Y-%m-%d %H:%M:%S')] mihomo is not running; rulesets cached for next startup."
  return 0
}

parse_rule_providers() {
  awk '
    /^rule-providers:[[:space:]]*($|#)/ { in_rp = 1; next }
    in_rp && /^[^[:space:]#]/ { in_rp = 0 }
    !in_rp { next }
    /^[[:space:]]{2}[A-Za-z0-9_.-]+:[[:space:]]*($|#)/ {
      if (name != "" && url != "" && path != "") {
        print name "\t" url "\t" path
      }
      name = $1
      sub(/:$/, "", name)
      url = ""
      path = ""
      next
    }
    /^[[:space:]]+url:[[:space:]]*/ {
      val = $0
      sub(/^[[:space:]]+url:[[:space:]]*/, "", val)
      gsub(/^["'\'']|["'\'']$/, "", val)
      sub(/[[:space:]]+#.*$/, "", val)
      gsub(/[[:space:]]+$/, "", val)
      url = val
      next
    }
    /^[[:space:]]+path:[[:space:]]*/ {
      val = $0
      sub(/^[[:space:]]+path:[[:space:]]*/, "", val)
      gsub(/^["'\'']|["'\'']$/, "", val)
      sub(/[[:space:]]+#.*$/, "", val)
      gsub(/[[:space:]]+$/, "", val)
      path = val
      next
    }
    END {
      if (name != "" && url != "" && path != "") {
        print name "\t" url "\t" path
      }
    }
  ' "$MIHOMO_CONFIG_FILE"
}

detect_proxy_url

while IFS=$'\t' read -r name url rel_path; do
  [[ -n "$name" ]] || continue

  if [[ "$rel_path" == /* ]]; then
    out_file="$rel_path"
  else
    out_file="$MIHOMO_DIR/${rel_path#./}"
  fi

  mkdir -p "$(dirname "$out_file")"
  tmp_file="${out_file}.tmp"
  TEMP_FILES+=("$tmp_file")
  ((TEMP_FILE_COUNT += 1))

  if ! download_ruleset "$name" "$url" "$tmp_file"; then
    echo "Failed to refresh ruleset '$name'." >&2
    FAILED_RULESETS+=("$name")
    ((FAILED_COUNT += 1))
    continue
  fi

  mv "$tmp_file" "$out_file"
  ((SUCCESS_COUNT += 1))
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] refreshed ruleset '$name' -> $out_file"
done < <(parse_rule_providers)

if (( SUCCESS_COUNT > 0 )); then
  reload_mihomo_if_running
fi

if (( FAILED_COUNT > 0 )); then
  echo "Failed rulesets: ${FAILED_RULESETS[*]}" >&2
  exit 1
fi

if (( SUCCESS_COUNT == 0 )); then
  echo "No HTTP rule-providers found in $MIHOMO_CONFIG_FILE." >&2
  exit 1
fi
