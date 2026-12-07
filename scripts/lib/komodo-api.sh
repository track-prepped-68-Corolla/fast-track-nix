# shellcheck shell=bash
# komodo-api.sh — a thin curl+jq driver for the Komodo Core API, used by the
# `komodo-apply` / `komodo-deploy` recipes to reconcile the generated sync from
# containers/ without touching the Komodo UI.
#
# Komodo Core is API-first: the UI is just a client. Requests are POSTs to
# /read, /write or /execute with X-Api-Key / X-Api-Secret headers and a
# {"type": ..., "params": ...} JSON body. Only curl and jq are needed.
#
# All functions take the connection triple explicitly (base url, api key, api
# secret) so nothing here reads global state — it can be sourced and tested with
# curl/jq mocked, like the other lib/ helpers.

# POST a request to a Komodo API module (read|write|execute). Emits the response
# body on stdout; fails (non-zero, message on stderr) on any non-2xx status.
# Usage: komodo_api <base-url> <key> <secret> <module> <json-body>
#
# Komodo refuses to touch a resource while another run on it is in progress
# ("ResourceSync busy" / "Resource is busy", HTTP 500) — e.g. a sync Komodo
# started itself on a git push. Those are retried every KOMODO_BUSY_DELAY
# seconds (default 10) up to KOMODO_BUSY_RETRIES times (default 30, ~5 min);
# every other failure returns at once.
komodo_api() {
  local base="$1" key="$2" secret="$3" module="$4" req="$5" resp code body
  local tries=0 max="${KOMODO_BUSY_RETRIES:-30}" delay="${KOMODO_BUSY_DELAY:-10}"
  while :; do
    resp=$(curl -sS --max-time 120 -w $'\n%{http_code}' -X POST "${base%/}/${module}" \
      -H "Content-Type: application/json" \
      -H "X-Api-Key: ${key}" \
      -H "X-Api-Secret: ${secret}" \
      -d "${req}") || return 1
    code=${resp##*$'\n'}
    body=${resp%$'\n'*}
    if [ "${code:-0}" -ge 200 ] && [ "${code:-0}" -lt 300 ]; then
      printf '%s' "$body"
      return 0
    fi
    if printf '%s' "$body" | grep -qi 'busy' && [ "$tries" -lt "$max" ]; then
      tries=$((tries + 1))
      echo ":: Komodo is busy with that resource — retry ${tries}/${max} in ${delay}s ::" >&2
      sleep "$delay"
      continue
    fi
    echo ":: Komodo API /${module} failed (HTTP ${code}): ${body} ::" >&2
    return 1
  done
}

# Fill KOMODO_URL / KOMODO_API_KEY / KOMODO_API_SECRET when they are not already
# set, from the descriptor ft.komodoApply installs per microVM at
# /etc/ft/komodo/<instance>.env (DESC_KOMODO_URL + DESC_KOMODO_API_ENV_FILE,
# both non-secret; prefixed so sourcing it never clobbers the caller's vars). The API env-file itself is a root-only sops secret, so it is
# read through sudo when the caller can't read it directly. With several
# instances, pick one with KOMODO_INSTANCE=<name>. Variables already in the
# environment always win.
# Usage: komodo_load_env [descriptor-dir]
komodo_load_env() {
  local dir="${1:-/etc/ft/komodo}" desc api_file line
  if [ -n "${KOMODO_URL:-}" ] && [ -n "${KOMODO_API_KEY:-}" ] && [ -n "${KOMODO_API_SECRET:-}" ]; then
    return 0
  fi
  if [ -n "${KOMODO_INSTANCE:-}" ]; then
    desc="${dir}/${KOMODO_INSTANCE}.env"
  else
    shopt -s nullglob
    local all=("${dir}"/*.env)
    shopt -u nullglob
    if [ "${#all[@]}" -eq 1 ]; then
      desc="${all[0]}"
    elif [ "${#all[@]}" -gt 1 ]; then
      echo ":: Several Komodo instances in ${dir} — set KOMODO_INSTANCE to one of: $(cd "$dir" && ls -- *.env | sed 's/\.env$//' | tr '\n' ' ')::" >&2
      return 1
    fi
  fi
  [ -n "${desc:-}" ] && [ -r "$desc" ] || return 0
  # shellcheck disable=SC1090
  . "$desc"
  : "${KOMODO_URL:=${DESC_KOMODO_URL:-}}"
  api_file="${DESC_KOMODO_API_ENV_FILE:-}"
  [ -n "$api_file" ] || return 0
  if [ -z "${KOMODO_API_KEY:-}" ] || [ -z "${KOMODO_API_SECRET:-}" ]; then
    local content
    if [ -r "$api_file" ]; then
      content=$(cat -- "$api_file")
    else
      content=$(sudo cat -- "$api_file") || return 1
    fi
    while IFS= read -r line; do
      case "$line" in
        KOMODO_API_KEY=*) : "${KOMODO_API_KEY:=${line#KOMODO_API_KEY=}}" ;;
        KOMODO_API_SECRET=*) : "${KOMODO_API_SECRET:=${line#KOMODO_API_SECRET=}}" ;;
      esac
    done <<<"$content"
  fi
  export KOMODO_URL KOMODO_API_KEY KOMODO_API_SECRET
}

# Look up a ResourceSync id by name; emits the id (empty if none exists).
# Usage: komodo_find_sync_id <base> <key> <secret> <name>
komodo_find_sync_id() {
  local base="$1" key="$2" secret="$3" name="$4" resp
  resp=$(komodo_api "$base" "$key" "$secret" read '{"type":"ListResourceSyncs","params":{}}') || return 1
  printf '%s' "$resp" | jq -r --arg n "$name" 'first(.[]? | select(.name == $n) | .id) // empty'
}

# Create the ResourceSync if absent, otherwise update its config in place. Emits
# the sync id. `config` is a JSON object matching Komodo's ResourceSync config
# (git_provider, git_account, repo, branch, resource_path, managed).
# Usage: komodo_ensure_sync <base> <key> <secret> <name> <config-json>
komodo_ensure_sync() {
  local base="$1" key="$2" secret="$3" name="$4" config="$5" id body resp
  id=$(komodo_find_sync_id "$base" "$key" "$secret" "$name") || return 1
  if [ -n "$id" ]; then
    body=$(jq -nc --arg id "$id" --argjson cfg "$config" \
      '{type:"UpdateResourceSync",params:{id:$id,config:$cfg}}')
    komodo_api "$base" "$key" "$secret" write "$body" >/dev/null || return 1
  else
    body=$(jq -nc --arg name "$name" --argjson cfg "$config" \
      '{type:"CreateResourceSync",params:{name:$name,config:$cfg}}')
    resp=$(komodo_api "$base" "$key" "$secret" write "$body") || return 1
    id=$(printf '%s' "$resp" | jq -r '.id // empty')
  fi
  printf '%s' "$id"
}

# Execute a ResourceSync (pull latest from git + apply the diff). `sync` is the
# sync id or name.
# Usage: komodo_run_sync <base> <key> <secret> <sync>
komodo_run_sync() {
  local base="$1" key="$2" secret="$3" sync="$4" body update
  body=$(jq -nc --arg s "$sync" '{type:"RunSync",params:{sync:$s}}')
  update=$(komodo_api "$base" "$key" "$secret" execute "$body") || return 1
  # RunSync is asynchronous: wait for it, so a deploy right after it (or the
  # caller's exit) never races a sync that hasn't written the new config yet.
  komodo_wait_update "$base" "$key" "$secret" "$update"
}

# Wait for the Update an /execute call returned to finish. Fails if it finished
# unsuccessfully or is still running after the timeout; returns at once if the
# response carries no update id.
# Usage: komodo_wait_update <base> <key> <secret> <update-json>
komodo_wait_update() {
  local base="$1" key="$2" secret="$3" update="$4" id body status success
  local tries=0 max="${KOMODO_WAIT_TRIES:-60}" delay="${KOMODO_WAIT_DELAY:-5}"
  id=$(printf '%s' "$update" | jq -r '._id."$oid" // .id // empty' 2>/dev/null) || id=""
  [ -n "$id" ] || return 0
  body=$(jq -nc --arg i "$id" '{type:"GetUpdate",params:{id:$i}}')
  while :; do
    status=$(printf '%s' "$update" | jq -r '.status // empty')
    if [ "$status" = "Complete" ]; then
      success=$(printf '%s' "$update" | jq -r '.success')
      [ "$success" != "false" ] && return 0
      echo ":: Komodo update ${id} failed — see Komodo's Updates page. ::" >&2
      return 1
    fi
    if [ "$tries" -ge "$max" ]; then
      echo ":: Komodo update ${id} still ${status:-pending} after $((max * delay))s. ::" >&2
      return 1
    fi
    tries=$((tries + 1))
    sleep "$delay"
    update=$(komodo_api "$base" "$key" "$secret" read "$body") || return 1
  done
}

# Deploy a single Stack by name (or id). Used to force a redeploy that a sync's
# `deploy = true` does not always trigger (Komodo #1120).
# Usage: komodo_deploy_stack <base> <key> <secret> <stack>
komodo_deploy_stack() {
  local base="$1" key="$2" secret="$3" stack="$4" body
  body=$(jq -nc --arg s "$stack" '{type:"DeployStack",params:{stack:$s}}')
  komodo_api "$base" "$key" "$secret" execute "$body" >/dev/null
}
