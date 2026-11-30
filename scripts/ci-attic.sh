#!/usr/bin/env bash
# Push what a CI job builds to the self-hosted attic cache (cache.gapul.net/dotfiles).
#
# This replaces cachix-action, which pushed each path as it was built through a post-build hook
# and flushed in a post step. A composite action has no post step, so the same thing is spelled
# out in three calls:
#
#   start     log in, record which store paths already exist, and start `attic watch-store`
#             so new paths go up while the job is still building (ci-build-each.sh collects
#             garbage mid-run, and a path collected before it is pushed is just gone)
#   push-new  push every path that appeared since `start` and still exists. Idempotent: attic
#             skips what the cache already has, so paths the watcher already sent cost one query
#   finish    push-new, then stop the watcher. Run it with `if: always()`
#
# A push problem never fails the job: the build result is what CI reports, and a missed upload
# is only a cache miss next time. It shows up as a ::warning:: instead.
#
# The token comes in as ATTIC_TOKEN (start only) and is written nowhere but attic's own config
# file under RUNNER_TEMP. The macmini runner is a real user whose ~/.config/attic/config.toml is a
# sops symlink, so attic always runs with XDG_CONFIG_HOME pointing at the temporary directory.
#
# Paths from cache.nixos.org are not re-hosted: the cache lists cache.nixos.org-1 as an upstream
# key, so attic leaves those out of every push.
set -euo pipefail

cache=homelab:dotfiles
endpoint=https://cache.gapul.net

warn() { echo "::warning::attic: $*"; }

# Everything below `start` only acts when start succeeded and recorded its directory.
dir=${CI_ATTIC_DIR:-}

run_attic() { XDG_CONFIG_HOME="$dir/config" "$dir/bin/attic" "$@"; }

store_paths() { nix path-info --all | sort; }

push_new() {
  [ -n "$dir" ] || return 0
  local new
  new=$(comm -13 "$dir/before" <(store_paths)) || true
  if [ -z "$new" ]; then
    echo "attic: nothing new to push"
    return 0
  fi
  echo "attic: pushing $(wc -l <<<"$new" | tr -d ' ') new paths"
  # xargs splits a long list into several pushes; each one is a complete attic invocation.
  if ! xargs env XDG_CONFIG_HOME="$dir/config" "$dir/bin/attic" push "$cache" <<<"$new"; then
    warn "push failed (next run will miss these paths)"
  fi
}

case ${1:-} in
start)
  : "${ATTIC_TOKEN:?ATTIC_TOKEN is not set}"
  : "${RUNNER_TEMP:?RUNNER_TEMP is not set}"
  dir="$RUNNER_TEMP/attic"
  mkdir -p "$dir/config" "$dir/bin"
  chmod 700 "$dir/config"

  # Declared on the macmini (hosts/macmini.nix); elsewhere build it from the flake's own nixpkgs.
  if attic=$(command -v attic); then
    :
  elif out=$(nix build --inputs-from ./nix nixpkgs#attic-client --no-link --print-out-paths); then
    attic="$out/bin/attic"
  else
    warn "could not get attic-client, not pushing"
    exit 0
  fi
  ln -sfn "$attic" "$dir/bin/attic"

  if ! run_attic login homelab "$endpoint" "$ATTIC_TOKEN" >/dev/null; then
    warn "login to $endpoint failed, not pushing"
    exit 0
  fi
  store_paths >"$dir/before"
  # The runner kills leftover processes when the job ends; finish stops it earlier.
  nohup env XDG_CONFIG_HOME="$dir/config" "$dir/bin/attic" watch-store "$cache" \
    >"$dir/watch.log" 2>&1 &
  echo $! >"$dir/watch.pid"
  echo "CI_ATTIC_DIR=$dir" >>"$GITHUB_ENV"
  echo "attic: watching the store, pushing to $endpoint ($cache)"
  ;;
push-new)
  push_new
  ;;
finish)
  [ -n "$dir" ] || exit 0
  push_new
  if [ -s "$dir/watch.pid" ]; then
    kill "$(cat "$dir/watch.pid")" 2>/dev/null || true
  fi
  echo "::group::attic watch-store log (tail)"
  tail -n 30 "$dir/watch.log" 2>/dev/null || true
  echo "::endgroup::"
  ;;
*)
  echo "usage: $0 start|push-new|finish" >&2
  exit 2
  ;;
esac
