# Komodo GitOps — generate a resource-sync TOML from containers/*.yaml.
#
# `ft komodo-sync` scans the consumer repo's containers/ directory and writes
# containers/komodo-sync.toml: one git-backed Komodo Stack per compose file, plus
# a self-managing ResourceSync. Commit the file, then point one ResourceSync in
# Komodo at it (a one-time step) — see NOTES.md "Komodo GitOps".
#
# FT_KOMODO_DIR picks another directory (relative to the repo), so one repo can
# drive several Komodo instances — e.g. `FT_KOMODO_DIR=containers/lyra ft
# komodo-sync` writes containers/lyra/komodo-sync.toml with a ResourceSync named
# <repo>-lyra-stacks. Only top-level compose files of a directory are read, so a
# subdirectory like containers/lyra/ is never picked up by containers/' sync.
# Every recipe below honours it; ft.komodo.autoApply.containersDir and
# ft.komodoApply.<name>.containersDir set it for the auto-apply services.

KOMODO_DIR := env_var_or_default("FT_KOMODO_DIR", "containers")

# Generate containers/komodo-sync.toml from every containers/*.yaml compose file.
#   server:  the Komodo Server resource name Periphery connects as (default
#            "Local", matching ft.ociStack / ft.dockervm's serverName default).
#   account: the git account *alias configured in Komodo* for private-repo
#            access. Default "auto": none if the repo clones anonymously
#            (public), else the repo owner. Pass "" to force none for a public
#            repo — emits no git_account, so Komodo clones anonymously with no
#            token needed.
@komodo-sync server="Local" account="auto":
    #!/usr/bin/env bash
    set -euo pipefail
    # shellcheck source=lib/komodo.sh
    source "{{justfile_directory()}}/lib/komodo.sh"

    dir=$(komodo_normalize_dir "{{KOMODO_DIR}}")
    sync_file="${dir}/komodo-sync.toml"
    if [ ! -d "$dir" ]; then
      echo ":: Error: no ${dir}/ directory here ($(pwd)). ::" >&2
      exit 1
    fi

    remote=$(git remote get-url origin 2>/dev/null || true)
    if [ -z "$remote" ]; then
      echo ":: Error: no 'origin' git remote — Komodo deploys stacks from a git repo. ::" >&2
      exit 1
    fi

    branch=$(git branch --show-current 2>/dev/null || true)
    [ -n "$branch" ] || branch="main"
    slug=$(komodo_git_slug "$remote")
    host=$(komodo_git_host "$remote")
    sync_name=$(komodo_sync_name "$slug" "$dir")

    account="{{account}}"
    # "auto" (the default): no git_account for a repo that clones anonymously
    # (public), else the repo owner. An explicit value, including "", is kept.
    # komodo_emit_* omit git_account when it is empty.
    account=$(komodo_resolve_account "$account" "$host" "$slug")

    komodo_generate "$dir" "$sync_name" "$sync_file" \
      "{{server}}" "$host" "$account" "$slug" "$branch" > "$sync_file"

    count=$(grep -c '^\[\[stack\]\]' "$sync_file" || true)
    echo ":: Wrote ${sync_file} — ${count} stack(s) from ${dir}/*.yaml. ::"
    echo ":: Next: commit + push it, then \`ft komodo-apply\` to reconcile Komodo ::"
    echo "::   (or wire the sync's git webhook — see NOTES.md). ::"

# Reconcile Komodo with the generated sync over the API — no UI. Creates the
# ResourceSync (git-backed, from `git remote`) if absent, then executes it so
# Komodo pulls containers/komodo-sync.toml and applies the diff. Requires
# KOMODO_URL, KOMODO_API_KEY and KOMODO_API_SECRET — taken from the environment
# if set, otherwise from the /etc/ft/komodo/<instance>.env descriptor that
# ft.komodoApply installs (the API key is read via sudo from its sops secret;
# KOMODO_INSTANCE=<name> picks one when there are several).
#   account: git account alias configured in Komodo. Default "auto": none if
#            the repo clones anonymously (public), else the repo owner. Pass ""
#            to force none (positional: `ft komodo-apply ""`).
@komodo-apply account="auto":
    #!/usr/bin/env bash
    set -euo pipefail
    # shellcheck source=lib/komodo.sh
    source "{{justfile_directory()}}/lib/komodo.sh"
    # shellcheck source=lib/komodo-api.sh
    source "{{justfile_directory()}}/lib/komodo-api.sh"

    komodo_load_env
    : "${KOMODO_URL:?set KOMODO_URL (e.g. http://localhost:9120)}"
    : "${KOMODO_API_KEY:?set KOMODO_API_KEY}"
    : "${KOMODO_API_SECRET:?set KOMODO_API_SECRET}"

    dir=$(komodo_normalize_dir "{{KOMODO_DIR}}")
    sync_file="${dir}/komodo-sync.toml"
    remote=$(git remote get-url origin 2>/dev/null || true)
    [ -n "$remote" ] || { echo ":: Error: no 'origin' git remote. ::" >&2; exit 1; }
    branch=$(git branch --show-current 2>/dev/null || true)
    [ -n "$branch" ] || branch="main"
    slug=$(komodo_git_slug "$remote")
    host=$(komodo_git_host "$remote")
    sync_name=$(komodo_sync_name "$slug" "$dir")
    account="{{account}}"
    # "auto" (the default): no git_account for a repo that clones anonymously
    # (public), else the repo owner. An explicit value, including "", is kept.
    # komodo_emit_* omit git_account when it is empty.
    account=$(komodo_resolve_account "$account" "$host" "$slug")

    config=$(jq -nc \
      --arg gp "$host" --arg ga "$account" --arg repo "$slug" --arg br "$branch" --arg rp "$sync_file" \
      '{git_provider:$gp, git_account:$ga, repo:$repo, branch:$br, resource_path:[$rp], managed:false}')

    echo ":: Ensuring ResourceSync '${sync_name}' on ${KOMODO_URL} ::"
    id=$(komodo_ensure_sync "$KOMODO_URL" "$KOMODO_API_KEY" "$KOMODO_API_SECRET" "$sync_name" "$config")
    echo ":: Executing sync (${id:-$sync_name}) — Komodo pulls + applies ${sync_file}. ::"
    komodo_run_sync "$KOMODO_URL" "$KOMODO_API_KEY" "$KOMODO_API_SECRET" "${id:-$sync_name}"
    echo ":: Done. If a changed stack did not redeploy, run \`ft komodo-deploy\` (Komodo #1120). ::"

# Force a Komodo Stack deploy over the API — the reliable path when a sync's
# `deploy = true` does not redeploy a changed stack (Komodo #1120). With no
# argument, deploys every stack named after a containers/*.yaml file (or the
# FT_KOMODO_DIR directory's).
# Runs komodo-apply first: a deploy uses the stack config Komodo already holds,
# so without the sync a merged containers/ change (e.g. a new env var) would be
# deployed stale. Credentials as for komodo-apply (environment, else the
# ft.komodoApply descriptor + sudo).
@komodo-deploy stack="": komodo-apply
    #!/usr/bin/env bash
    set -euo pipefail
    # shellcheck source=lib/komodo.sh
    source "{{justfile_directory()}}/lib/komodo.sh"
    # shellcheck source=lib/komodo-api.sh
    source "{{justfile_directory()}}/lib/komodo-api.sh"

    komodo_load_env
    : "${KOMODO_URL:?set KOMODO_URL}"
    : "${KOMODO_API_KEY:?set KOMODO_API_KEY}"
    : "${KOMODO_API_SECRET:?set KOMODO_API_SECRET}"

    if [ -n "{{stack}}" ]; then
      echo ":: Deploying stack '{{stack}}' ::"
      komodo_deploy_stack "$KOMODO_URL" "$KOMODO_API_KEY" "$KOMODO_API_SECRET" "{{stack}}"
    else
      dir=$(komodo_normalize_dir "{{KOMODO_DIR}}")
      shopt -s nullglob
      for f in "$dir"/*.yaml "$dir"/*.yml; do
        name=$(komodo_stack_name "$f")
        echo ":: Deploying stack '${name}' ::"
        komodo_deploy_stack "$KOMODO_URL" "$KOMODO_API_KEY" "$KOMODO_API_SECRET" "$name"
      done
    fi
