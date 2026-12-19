#!/usr/bin/env bash
set -euo pipefail

ROOT="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
ENV_FILE="${ENV_FILE:-$ROOT/.env}"
CONF_FILE="${CONF_FILE:-$ROOT/scripts/provider-refresh.conf}"
PROVIDERS_DIR="${PROVIDERS_DIR:-$ROOT/mihomo/providers}"
MIHOMO_CONFIG_FILE="${MIHOMO_CONFIG_FILE:-$ROOT/mihomo/config.yaml}"
MIHOMO_CONFIG_PATH="${MIHOMO_CONFIG_PATH:-/root/.config/mihomo/config.yaml}"
MIHOMO_CONTROLLER_URL="${MIHOMO_CONTROLLER_URL:-}"
MIHOMO_CONTAINER="${MIHOMO_CONTAINER:-mihomo}"
REFRESH_SCRIPT="${REFRESH_SCRIPT:-$ROOT/scripts/provider-refresh.sh}"

usage() {
  cat <<'EOF'
Usage: ./proxy.sh <add-sub|remove-sub|list-subs> ...

Commands:
  add-sub <name> <url>   Add a subscription provider, download it and reload mihomo
  remove-sub <name>      Remove a subscription provider and reload mihomo
  list-subs              List configured subscription providers

Direct usage: scripts/provider-manage.sh <add|remove|list> ...
Provider names may contain letters, digits, '_' and '-'.
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

validate_name() {
  local name="$1"
  if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]]; then
    die "invalid provider name '$name' (allowed: letters, digits, '_' and '-')"
  fi
}

validate_url() {
  local url="$1"
  case "$url" in
    *\"*|*\'*|*\\*|*'$'*|*$'\x60'*|*$'\n'*|*' '*)
      die "invalid subscription URL (cannot contain quotes, backslashes, \$ or spaces)"
      ;;
  esac
  if [[ ! "$url" =~ ^https?://[^[:space:]]+$ ]]; then
    die "invalid subscription URL '$url' (must start with http:// or https://)"
  fi
}

require_config() {
  if [[ ! -f "$MIHOMO_CONFIG_FILE" ]]; then
    die "config file not found: $MIHOMO_CONFIG_FILE"
  fi
}

config_has_provider() {
  local key="$1"
  awk -v key="$key" '
    /^proxy-providers:[[:space:]]*$/ { in_pp = 1; next }
    in_pp && /^[^[:space:]#]/ { in_pp = 0 }
    in_pp && $0 == "  " key ":" { found = 1; exit }
    END { exit(found ? 0 : 1) }
  ' "$MIHOMO_CONFIG_FILE"
}

config_has_group() {
  local upper="$1"
  awk -v upper="$upper" '
    /^proxy-groups:[[:space:]]*$/ { in_pg = 1; next }
    in_pg && /^[^[:space:]#]/ { in_pg = 0 }
    in_pg && $0 ~ ("^  - name:[[:space:]]*\"?" upper "\"?[[:space:]]*$") { found = 1; exit }
    END { exit(found ? 0 : 1) }
  ' "$MIHOMO_CONFIG_FILE"
}

config_provider_keys() {
  awk '
    /^proxy-providers:[[:space:]]*$/ { in_pp = 1; next }
    in_pp && /^[^[:space:]#]/ { in_pp = 0 }
    in_pp && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
      line = $0
      sub(/^  /, "", line)
      sub(/:.*$/, "", line)
      print line
    }
  ' "$MIHOMO_CONFIG_FILE"
}

select_config_file() {
  if [[ -n "${PROVIDER_CONFIG_FILE:-}" ]]; then
    printf '%s\n' "$PROVIDER_CONFIG_FILE"
  elif [[ -s "$ENV_FILE" ]]; then
    printf '%s\n' "$ENV_FILE"
  elif [[ -f "$CONF_FILE" ]]; then
    printf '%s\n' "$CONF_FILE"
  else
    printf '%s\n' "$ENV_FILE"
  fi
}

load_effective_var() {
  local var="$1"
  (
    unset PROVIDER_LIST
    if [[ -f "$CONF_FILE" ]]; then
      # shellcheck disable=SC1090
      source "$CONF_FILE"
    fi
    if [[ -f "$ENV_FILE" ]]; then
      # shellcheck disable=SC1090
      source "$ENV_FILE"
    fi
    eval "printf '%s' \"\${$var:-}\""
  )
}

trim() {
  printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

list_without() {
  local list="$1" target="$2" item out="" i
  local IFS=','
  for item in $list; do
    item="$(trim "$item")"
    [[ -z "$item" ]] && continue
    if [[ "$(printf '%s' "$item" | tr '[:upper:]' '[:lower:]')" == "$target" ]]; then
      continue
    fi
    if [[ -n "$out" ]]; then
      out="$out,$item"
    else
      out="$item"
    fi
  done
  printf '%s' "$out"
}

list_with() {
  local list="$1" target="$2" base
  base="$(list_without "$list" "$target")"
  if [[ -n "$base" ]]; then
    printf '%s,%s' "$base" "$target"
  else
    printf '%s' "$target"
  fi
}

file_has_var() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 1
  grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=" "$file"
}

set_conf_var() {
  local file="$1" key="$2" value="$3" tmp
  touch "$file"
  tmp="$(mktemp "${file}.tmp.XXXXXX")"
  awk -v key="$key" -v value="$value" '
    BEGIN { found = 0 }
    $0 ~ ("^[[:space:]]*(export[[:space:]]+)?" key "=") {
      if (!found) {
        print key "=\"" value "\""
        found = 1
      }
      next
    }
    { print }
    END {
      if (!found) {
        print key "=\"" value "\""
      }
    }
  ' "$file" > "$tmp"
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

remove_conf_var() {
  local file="$1" key="$2" tmp
  [[ -f "$file" ]] || return 0
  tmp="$(mktemp "${file}.tmp.XXXXXX")"
  awk -v key="$key" '
    $0 ~ ("^[[:space:]]*(export[[:space:]]+)?" key "=") { next }
    { print }
  ' "$file" > "$tmp"
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

update_provider_list_in_file() {
  local file="$1" new_list="$2"
  if file_has_var "$file" PROVIDER_LIST; then
    set_conf_var "$file" PROVIDER_LIST "$new_list"
  fi
}

replace_config_with_awk() {
  local tmp
  tmp="$(mktemp "${MIHOMO_CONFIG_FILE}.tmp.XXXXXX")"
  awk "$@" "$MIHOMO_CONFIG_FILE" > "$tmp"
  cat "$tmp" > "$MIHOMO_CONFIG_FILE"
  rm -f "$tmp"
}

add_provider_block() {
  local key="$1" upper="$2"
  replace_config_with_awk -v key="$key" -v upper="$upper" '
    BEGIN { inserted = 0 }
    !inserted && /^proxies:/ {
      print "  " key ":"
      print "    type: file"
      print "    path: ./providers/" key ".yaml"
      print "    override:"
      print "      additional-prefix: \"[" upper "] \""
      print "    health-check:"
      print "      enable: true"
      print "      interval: 600"
      print "      url: https://cp.cloudflare.com/generate_204"
      print ""
      inserted = 1
    }
    { print }
  '
}

remove_provider_block() {
  local key="$1"
  replace_config_with_awk -v key="$key" '
    BEGIN { in_pp = 0; skipping = 0 }
    /^proxy-providers:[[:space:]]*$/ { in_pp = 1; print; next }
    in_pp && /^[^[:space:]#]/ { in_pp = 0 }
    in_pp && !skipping && $0 == "  " key ":" { skipping = 1; next }
    skipping {
      if (/^[[:space:]]*$/ || /^    /) next
      skipping = 0
    }
    { print }
  '
}

add_group_block() {
  local key="$1" upper="$2"
  replace_config_with_awk -v key="$key" -v upper="$upper" '
    BEGIN { in_pg = 0; n = 0; inserted = 0 }
    /^proxy-groups:[[:space:]]*$/ { in_pg = 1; print; next }
    in_pg {
      if (/^[[:space:]]*$/ || /^[[:space:]]*#/) {
        n = n + 1
        buf[n] = $0
        next
      }
      if (/^[^[:space:]]/) {
        if (!inserted) {
          print ""
          print "  - name: \"" upper "\""
          print "    type: select"
          print "    use:"
          print "      - " key
          inserted = 1
        }
        for (i = 1; i <= n; i++) print buf[i]
        n = 0
        in_pg = 0
        print
        next
      }
      for (i = 1; i <= n; i++) print buf[i]
      n = 0
      print
      next
    }
    { print }
    END {
      if (in_pg && !inserted) {
        for (i = 1; i <= n; i++) print buf[i]
        print ""
        print "  - name: \"" upper "\""
        print "    type: select"
        print "    use:"
        print "      - " key
      }
    }
  '
}

remove_group_block() {
  local upper="$1"
  replace_config_with_awk -v upper="$upper" '
    BEGIN { in_pg = 0; skipping = 0 }
    /^proxy-groups:[[:space:]]*$/ { in_pg = 1; print; next }
    in_pg && /^[^[:space:]#]/ { in_pg = 0 }
    in_pg && !skipping && $0 ~ ("^  - name:[[:space:]]*\"?" upper "\"?[[:space:]]*$") { skipping = 1; next }
    skipping {
      if (/^[[:space:]]*$/ || /^    /) next
      skipping = 0
    }
    { print }
  '
}

add_group_to_proxy_group() {
  local upper="$1"
  replace_config_with_awk -v upper="$upper" -v entry="      - $upper" '
    function clean(s) {
      sub(/^  - name:[[:space:]]*/, "", s)
      sub(/^"/, "", s)
      sub(/"[[:space:]]*$/, "", s)
      sub(/[[:space:]]+$/, "", s)
      return s
    }
    BEGIN { in_pg = 0; in_proxy = 0; in_list = 0; inserted = 0 }
    /^proxy-groups:[[:space:]]*$/ { in_pg = 1; print; next }
    in_pg && /^[^[:space:]#]/ {
      if (in_list && !inserted) { print entry; inserted = 1 }
      in_list = 0; in_pg = 0; in_proxy = 0
    }
    in_pg && /^  - name:/ {
      if (in_list && !inserted) { print entry; inserted = 1; in_list = 0 }
      in_proxy = (clean($0) == "PROXY")
    }
    in_pg && in_proxy && /^    proxies:[[:space:]]*$/ {
      in_list = 1
      print
      next
    }
    in_pg && in_list && /^      - / {
      print
      next
    }
    in_pg && in_list {
      if (!inserted) { print entry; inserted = 1 }
      in_list = 0
    }
    { print }
    END {
      if (in_list && !inserted) print entry
    }
  '
}

remove_group_from_proxy_group() {
  local upper="$1"
  replace_config_with_awk -v upper="$upper" '
    function clean(s) {
      sub(/^  - name:[[:space:]]*/, "", s)
      sub(/^"/, "", s)
      sub(/"[[:space:]]*$/, "", s)
      sub(/[[:space:]]+$/, "", s)
      return s
    }
    BEGIN { in_pg = 0; in_proxy = 0 }
    /^proxy-groups:[[:space:]]*$/ { in_pg = 1; print; next }
    in_pg && /^[^[:space:]#]/ { in_pg = 0; in_proxy = 0 }
    in_pg && /^  - name:/ { in_proxy = (clean($0) == "PROXY") }
    in_pg && in_proxy && $0 == "      - " upper { next }
    { print }
  '
}

controller_urls() {
  if [[ -n "$MIHOMO_CONTROLLER_URL" ]]; then
    printf '%s\n' "$MIHOMO_CONTROLLER_URL"
  else
    printf '%s\n' "http://127.0.0.1:9090" "http://mihomo:9090"
  fi
}

mihomo_reachable() {
  local url
  while IFS= read -r url; do
    [[ -n "$url" ]] || continue
    if curl -fsS --connect-timeout 1 --max-time 2 "${url%/}/version" >/dev/null 2>&1; then
      return 0
    fi
  done <<< "$(controller_urls)"
  return 1
}

load_mihomo_api_secret() {
  if [[ -n "${MIHOMO_API_SECRET:-}" ]]; then
    return 0
  fi
  if [[ -f "$MIHOMO_CONFIG_FILE" ]]; then
    MIHOMO_API_SECRET="$(
      sed -nE 's/^[[:space:]]*secret:[[:space:]]*"?([^"#]+)"?.*$/\1/p' "$MIHOMO_CONFIG_FILE" \
        | head -n 1 \
        | sed -E 's/[[:space:]]+$//'
    )"
  fi
}

reload_mihomo_via_api() {
  local url payload
  local -a headers
  load_mihomo_api_secret
  headers=(-H "Content-Type: application/json")
  if [[ -n "${MIHOMO_API_SECRET:-}" ]]; then
    headers+=(-H "Authorization: Bearer $MIHOMO_API_SECRET")
  fi
  payload=$(printf '{"path":"%s"}' "$MIHOMO_CONFIG_PATH")
  while IFS= read -r url; do
    [[ -n "$url" ]] || continue
    if curl -fsS --connect-timeout 3 --max-time 15 -X PUT \
      "${headers[@]}" \
      --data "$payload" \
      "${url%/}/configs?force=true" >/dev/null; then
      echo "Reloaded mihomo via API: ${url%/}"
      return 0
    fi
  done <<< "$(controller_urls)"
  return 1
}

restart_mihomo_via_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    return 1
  fi
  if docker restart "$MIHOMO_CONTAINER" >/dev/null 2>&1; then
    echo "Restarted mihomo container: $MIHOMO_CONTAINER"
    return 0
  fi
  return 1
}

add_sub() {
  local input_name="$1" url="$2"
  local key upper target provider_file list new_list
  local config_backup target_backup provider_backup
  local had_target=0 had_provider_file=0 skip_reload=0 sub_proxy_url=""
  local rc

  validate_name "$input_name"
  validate_url "$url"
  require_config

  key="$(printf '%s' "$input_name" | tr '[:upper:]' '[:lower:]')"
  upper="$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"

  if config_has_provider "$key" || config_has_group "$upper"; then
    die "subscription provider '$key' already exists in $MIHOMO_CONFIG_FILE"
  fi

  target="$(select_config_file)"
  provider_file="$PROVIDERS_DIR/$key.yaml"
  list="$(load_effective_var PROVIDER_LIST)"
  new_list="$(list_with "$list" "$key")"

  config_backup="$(mktemp "${TMPDIR:-/tmp}/mihomo-config.XXXXXX")"
  cp -p "$MIHOMO_CONFIG_FILE" "$config_backup"
  if [[ -f "$target" ]]; then
    had_target=1
    target_backup="$(mktemp "${TMPDIR:-/tmp}/provider-config.XXXXXX")"
    cp -p "$target" "$target_backup"
  else
    target_backup=""
  fi
  if [[ -f "$provider_file" ]]; then
    had_provider_file=1
    provider_backup="$(mktemp "${TMPDIR:-/tmp}/provider-file.XXXXXX")"
    cp -p "$provider_file" "$provider_backup"
  else
    provider_backup=""
  fi

  rollback_add() {
    cp "$config_backup" "$MIHOMO_CONFIG_FILE"
    if [[ "$had_target" -eq 1 ]]; then
      cp "$target_backup" "$target"
    else
      rm -f "$target"
    fi
    if [[ "$had_provider_file" -eq 1 ]]; then
      cp "$provider_backup" "$provider_file"
    else
      rm -f "$provider_file"
    fi
    rm -f "$config_backup" "$target_backup" "$provider_backup"
  }

  echo "[1/3] Updating $MIHOMO_CONFIG_FILE..."
  add_provider_block "$key" "$upper"
  add_group_to_proxy_group "$upper"
  add_group_block "$key" "$upper"

  echo "[2/3] Updating provider settings in $target..."
  set_conf_var "$target" "${upper}_SUB_URL" "$url"
  set_conf_var "$target" PROVIDER_LIST "$new_list"

  echo "[3/3] Downloading subscription '$key'..."
  if mihomo_reachable; then
    skip_reload=0
    if [[ -z "${SUB_PROXY_URL:-}" ]]; then
      sub_proxy_url="http://127.0.0.1:7990"
    fi
  else
    skip_reload=1
  fi

  set +e
  ROOT_DIR="$ROOT" \
  PROVIDER_NAME="$key" \
  SKIP_RELOAD="$skip_reload" \
  SUB_PROXY_URL="${SUB_PROXY_URL:-$sub_proxy_url}" \
    bash "$REFRESH_SCRIPT"
  rc=$?
  set -e

  if [[ "$rc" -ne 0 ]]; then
    rollback_add
    die "failed to add subscription '$key'; rolled back config changes"
  fi

  rm -f "$config_backup" "$target_backup" "$provider_backup"
  echo "Added subscription '$key' (group '$upper'). Select '$upper' in the PROXY group if needed."
}

remove_sub() {
  local input_name="$1"
  local key upper provider_file list new_list
  local config_backup env_backup conf_backup
  local had_env=0 had_conf=0 reloaded=0

  validate_name "$input_name"
  require_config

  key="$(printf '%s' "$input_name" | tr '[:upper:]' '[:lower:]')"
  upper="$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"

  if ! config_has_provider "$key"; then
    die "subscription provider '$key' not found in $MIHOMO_CONFIG_FILE"
  fi

  provider_file="$PROVIDERS_DIR/$key.yaml"
  list="$(load_effective_var PROVIDER_LIST)"
  new_list="$(list_without "$list" "$key")"

  config_backup="$(mktemp "${TMPDIR:-/tmp}/mihomo-config.XXXXXX")"
  cp -p "$MIHOMO_CONFIG_FILE" "$config_backup"
  env_backup=""
  conf_backup=""
  if [[ -f "$ENV_FILE" ]]; then
    had_env=1
    env_backup="$(mktemp "${TMPDIR:-/tmp}/provider-env.XXXXXX")"
    cp -p "$ENV_FILE" "$env_backup"
  fi
  if [[ -f "$CONF_FILE" ]]; then
    had_conf=1
    conf_backup="$(mktemp "${TMPDIR:-/tmp}/provider-conf.XXXXXX")"
    cp -p "$CONF_FILE" "$conf_backup"
  fi

  rollback_remove() {
    cp "$config_backup" "$MIHOMO_CONFIG_FILE"
    if [[ "$had_env" -eq 1 ]]; then cp "$env_backup" "$ENV_FILE"; else rm -f "$ENV_FILE"; fi
    if [[ "$had_conf" -eq 1 ]]; then cp "$conf_backup" "$CONF_FILE"; else rm -f "$CONF_FILE"; fi
    rm -f "$config_backup" "$env_backup" "$conf_backup"
  }

  echo "[1/3] Updating $MIHOMO_CONFIG_FILE..."
  remove_group_from_proxy_group "$upper"
  remove_group_block "$upper"
  remove_provider_block "$key"

  echo "[2/3] Removing provider settings..."
  remove_conf_var "$ENV_FILE" "${upper}_SUB_URL"
  remove_conf_var "$CONF_FILE" "${upper}_SUB_URL"
  update_provider_list_in_file "$ENV_FILE" "$new_list"
  update_provider_list_in_file "$CONF_FILE" "$new_list"

  echo "[3/3] Reloading mihomo..."
  if mihomo_reachable; then
    if reload_mihomo_via_api || restart_mihomo_via_docker; then
      reloaded=1
    else
      rollback_remove
      die "failed to reload mihomo; rolled back removal of '$key'"
    fi
  else
    echo "mihomo is not running; changes will take effect on next start."
  fi

  rm -f "$provider_file"
  rm -f "$config_backup" "$env_backup" "$conf_backup"
  if [[ "$reloaded" -eq 1 ]]; then
    echo "Removed subscription '$key' and reloaded mihomo."
  else
    echo "Removed subscription '$key'."
  fi
}

list_subs() {
  require_config
  local keys key upper url_var url file_state
  keys="$(config_provider_keys)"
  if [[ -z "$keys" ]]; then
    echo "No subscription providers configured in $MIHOMO_CONFIG_FILE."
    return 0
  fi
  echo "Configured subscription providers:"
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    upper="$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"
    url_var="${upper}_SUB_URL"
    url="$(load_effective_var "$url_var")"
    if [[ -n "$url" ]]; then
      url="set"
    else
      url="missing"
    fi
    if [[ -f "$PROVIDERS_DIR/$key.yaml" ]]; then
      file_state="cached"
    else
      file_state="missing"
    fi
    printf '  %-12s group=%-12s url=%-8s file=%s\n' "$key" "$upper" "$url" "$file_state"
  done <<< "$keys"
}

command="${1:-help}"
if [[ $# -gt 0 ]]; then
  shift
fi

case "$command" in
  add)
    if [[ $# -ne 2 ]]; then
      usage >&2
      exit 2
    fi
    add_sub "$1" "$2"
    ;;
  remove|rm|del)
    if [[ $# -ne 1 ]]; then
      usage >&2
      exit 2
    fi
    remove_sub "$1"
    ;;
  list|ls)
    list_subs
    ;;
  help|-h|--help)
    usage
    ;;
  *)
    echo "Unknown command: $command" >&2
    usage >&2
    exit 2
    ;;
esac
