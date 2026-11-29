#!/usr/bin/env bash
# `npm ci`, reusing node_modules across jobs on self-hosted runners that export
# NODE_MODULES_CACHE_DIR (homelab-infra runbook 25). Anywhere else, plain `npm ci`.
#
# Restores are hardlinks (`cp -al`), so the cache must be on the same mount as
# the job workspace. Hardlinked files are shared with the cache: a tool that edits
# a file inside node_modules in place would change it for every later job. npm
# never does; new files (e.g. node_modules/.vite) land in the job's own dirs. The
# same applies to the project's own install scripts, which re-run on a restore.
set -euo pipefail

root="${NODE_MODULES_CACHE_DIR:-}"
if [[ -z "$root" || ! -d "$root" || ! -w "$root" ]]; then
  echo "No local node_modules cache on this runner; running npm ci."
  exec npm ci
fi
if [[ ! -f package-lock.json ]]; then
  echo "::error::npm-ci-cached needs a package-lock.json in $(pwd)"
  exit 1
fi

# Everything `npm ci` reads. package.json is included because `npm ci` fails when
# it disagrees with the lock, and a lock-only key would hide that failure.
inputs_hash=$(
  {
    find . -path ./.git -prune -o -name node_modules -prune -o \
      \( -name package.json -o -name .npmrc \) -type f -print
    echo ./package-lock.json
  } | LC_ALL=C sort -u | xargs -d '\n' sha256sum | sha256sum | cut -c1-16
)
key="${GITHUB_REPOSITORY:-local}"
key="${key//\//_}-$(node -p process.version)-$(node -p process.arch)-npm$(npm -v)-${inputs_hash}"
entry="$root/$key"
echo "node_modules cache key: $key"

restore() {
  local rel
  while IFS= read -r rel; do
    rm -rf -- "$rel" || return 1
    mkdir -p -- "$(dirname -- "$rel")" || return 1
    cp -al -- "$entry/tree/$rel" "$rel" || return 1
  done <"$entry/.dirs"
}

if [[ -f "$entry/.complete" ]]; then
  touch "$entry/.last-used" 2>/dev/null || true
  if restore; then
    echo "Restored node_modules from the runner cache ($(wc -l <"$entry/.dirs") dirs)."
    # npm ci also runs the root's and each workspace's own install scripts, and
    # those can write outside node_modules (pointd-pal's site runs `astro sync`
    # to generate the types eslint needs). A restore has to run them too.
    scope=()
    if [[ "$(node -p 'Boolean(require("./package.json").workspaces)')" == true ]]; then
      scope=(--workspaces --include-workspace-root)
    fi
    for event in preinstall install postinstall prepare; do
      npm run "$event" --if-present "${scope[@]}"
    done
    exit 0
  fi
  echo "::warning::node_modules cache restore failed; falling back to npm ci"
fi

npm ci

# One writer per key; readers only ever see an entry once it is complete,
# because it appears by rename. A failed publish never fails the job.
publish() {
  local tmp rel
  local -a dirs
  mapfile -t dirs < <(find . -path ./.git -prune -o -name node_modules -type d -prune -printf '%P\n' | LC_ALL=C sort)
  ((${#dirs[@]})) || return 0
  exec 9>"$root/.$key.lock" || return 1
  flock -n 9 || return 0
  [[ -e "$entry" ]] && return 0
  tmp=$(mktemp -d "$root/.tmp.$key.XXXXXX") || return 1
  chmod 0755 "$tmp" || return 1
  for rel in "${dirs[@]}"; do
    mkdir -p -- "$tmp/tree/$(dirname -- "$rel")" || { rm -rf -- "$tmp"; return 1; }
    cp -al -- "$rel" "$tmp/tree/$rel" || { rm -rf -- "$tmp"; return 1; }
  done
  printf '%s\n' "${dirs[@]}" >"$tmp/.dirs"
  touch "$tmp/.last-used" "$tmp/.complete"
  mv -T -- "$tmp" "$entry" || { rm -rf -- "$tmp"; return 1; }
  echo "Published node_modules to the runner cache."
}
publish || echo "::warning::could not publish node_modules to the runner cache"
