#!/usr/bin/env bash
# Nightly upgrade of the agent toolchain (codex, claude-agent-sdk) for Symphony.
#
# Steps: lock, busy check, scratch clone, upgrade-tools, gate, publish (PR and
# merge), deploy to this checkout, verify, notify. See SETUP.md for the setup.
#
# Usage: scripts/auto-upgrade-tools.sh [--dry-run]
#
# Env:
#   SYMPHONY_ROOT                      deployed checkout (default: repo of this script)
#   SYMPHONY_AUTO_UPGRADE_NOTIFY_CMD   command that gets a short summary on stdin
#   SYMPHONY_AUTO_UPGRADE_LOCK_DIR     lock folder (default: $TMPDIR/symphony-auto-upgrade.lock)
#   SYMPHONY_AUTO_UPGRADE_BRANCH       base branch (default: main)
#   SYMPHONY_AUTO_UPGRADE_VERIFY_WAIT  seconds to wait for daemons after deploy (default: 60)
set -euo pipefail

DRY_RUN=0
case "${1:-}" in
  "") ;;
  --dry-run) DRY_RUN=1 ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${SYMPHONY_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
BASE="${SYMPHONY_AUTO_UPGRADE_BRANCH:-main}"
LOCK_DIR="${SYMPHONY_AUTO_UPGRADE_LOCK_DIR:-${TMPDIR:-/tmp}/symphony-auto-upgrade.lock}"
NOTIFY_CMD="${SYMPHONY_AUTO_UPGRADE_NOTIFY_CMD:-}"
VERIFY_WAIT="${SYMPHONY_AUTO_UPGRADE_VERIFY_WAIT:-60}"
LOCKFILES=(elixir/mise.lock elixir/priv/claude_agent/uv.lock)
# An agent process below a running instance daemon. Other processes on the host do not count.
BUSY_PATTERN='symphony_claude_agent|(^|[ /])(jai|codex)( |$)'

LOCK_HELD=0
NOTIFIED=0
SCRATCH=""
STEP="start"

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

notify() {
  [ "$DRY_RUN" = 1 ] && return 0
  [ -n "$NOTIFY_CMD" ] || return 0
  printf '%s\n' "$1" | bash -c "$NOTIFY_CMD" >/dev/null 2>&1 || true
}

die() {
  log "failed: $*"
  NOTIFIED=1
  notify "Symphony auto upgrade failed: $*"
  exit 1
}

cleanup() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$NOTIFIED" = 0 ] && [ "$LOCK_HELD" = 1 ]; then
    NOTIFIED=1
    notify "Symphony auto upgrade failed at step: $STEP"
  fi
  [ -z "$SCRATCH" ] || rm -rf "$SCRATCH"
  [ "$LOCK_HELD" = 1 ] && rm -rf "$LOCK_DIR"
  return 0
}
trap cleanup EXIT

# Busy, part 1: the orchestrator of a running instance reports a running
# session (GET /api/v1/state through "make api-state"). This also covers a
# session that prepares its workspace and has no agent process yet. An instance
# that gives no answer (no server.port, or it starts) counts as not busy here;
# part 2 still checks its processes.
state_busy() {
  local pf pid
  for pf in "$ROOT"/instances/*/run/symphony.pid; do
    [ -f "$pf" ] || continue
    pid="$(cat "$pf" 2>/dev/null || true)"
    if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then continue; fi
    if make -C "$(dirname "$(dirname "$pf")")" api-state 2>/dev/null |
      grep -Eq '"running":[[:space:]]*[1-9]'; then
      return 0
    fi
  done
  return 1
}

# Busy, part 2: a process that matches BUSY_PATTERN is a descendant of a daemon
# pid (pid files instances/<name>/run/*.pid). An idle daemon has no such child.
tree_busy() {
  local pf pid daemons=""
  for pf in "$ROOT"/instances/*/run/*.pid; do
    [ -f "$pf" ] || continue
    pid="$(cat "$pf" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then daemons="$daemons $pid"; fi
  done
  [ -n "$daemons" ] || return 1
  ps -A -o pid= -o ppid= -o command= 2>/dev/null | awk -v daemons="$daemons" -v pat="$BUSY_PATTERN" '
    BEGIN { n = split(daemons, d, " "); for (i = 1; i <= n; i++) isd[d[i]] = 1 }
    {
      pid = $1; ppid[pid] = $2
      cmd = $0; sub(/^ *[0-9]+ +[0-9]+ +/, "", cmd); cmdof[pid] = cmd
    }
    END {
      for (p in cmdof) {
        if (cmdof[p] !~ pat) continue
        q = ppid[p]
        for (depth = 0; q != "" && q > 1 && depth < 64; depth++) {
          if (q in isd) exit 0
          q = ppid[q]
        }
      }
      exit 1
    }'
}

agents_busy() { state_busy || tree_busy; }

sdk_version() {
  awk '/^name = "claude-agent-sdk"$/ {f=1; next} f && /^version = / {gsub(/"/, "", $3); print $3; exit}' "$1/elixir/priv/claude_agent/uv.lock"
}

codex_version() {
  awk '/^\[\[tools\.codex\]\]/ {f=1; next} f && /^version = / {gsub(/"/, "", $3); print $3; exit}' "$1/elixir/mise.lock"
}

running_instances() {
  local pf pid
  for pf in "$ROOT"/instances/*/run/symphony.pid; do
    [ -f "$pf" ] || continue
    pid="$(cat "$pf" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      printf '%s\n' "$pf"
    fi
  done
}

# a. single-run lock
if mkdir "$LOCK_DIR" 2>/dev/null; then
  LOCK_HELD=1
  echo $$ >"$LOCK_DIR/pid"
else
  old="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [ -n "$old" ] && ! kill -0 "$old" 2>/dev/null; then
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null && LOCK_HELD=1 && echo $$ >"$LOCK_DIR/pid"
  fi
  if [ "$LOCK_HELD" = 0 ]; then
    log "skipped: a run is active"
    exit 0
  fi
fi
[ "$DRY_RUN" = 1 ] && log "dry run: no publish, no deploy"

# b. busy check
STEP="busy check"
if agents_busy; then
  log "skipped: agents run"
  exit 0
fi

# c. scratch clone and upgrade
STEP="fetch"
log "fetch origin"
git -C "$ROOT" fetch -q origin || die "git fetch failed"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/symphony-upgrade.XXXXXX")"
CLONE="$SCRATCH/clone"
git clone -q "$(git -C "$ROOT" remote get-url origin)" "$CLONE" || die "scratch clone failed"
git -C "$CLONE" checkout -q --detach "origin/$BASE" || die "no origin/$BASE in scratch clone"
OLD_SDK="$(sdk_version "$CLONE")"
OLD_CODEX="$(codex_version "$CLONE")"
STEP="upgrade-tools"
log "upgrade-tools in scratch clone"
make -C "$CLONE/elixir" upgrade-tools >&2 || die "make upgrade-tools failed"
NEW_SDK="$(sdk_version "$CLONE")"
NEW_CODEX="$(codex_version "$CLONE")"

# d. anything to do?
LOCKS_CHANGED=0
if [ -n "$(git -C "$CLONE" status --porcelain -- "${LOCKFILES[@]}")" ]; then
  LOCKS_CHANGED=1
fi
DEPLOY_PENDING=0
if ! git -C "$ROOT" diff --quiet HEAD "origin/$BASE" -- "${LOCKFILES[@]}"; then
  DEPLOY_PENDING=1
fi
if [ "$LOCKS_CHANGED" = 0 ] && [ "$DEPLOY_PENDING" = 0 ]; then
  log "up to date"
  exit 0
fi

# e. gate, only for a new change
if [ "$LOCKS_CHANGED" = 1 ]; then
  log "changes: claude-agent-sdk $OLD_SDK -> $NEW_SDK, codex $OLD_CODEX -> $NEW_CODEX"
  STEP="gate: python-test"
  log "gate: python-test"
  make -C "$CLONE/elixir" python-test >&2 || die "gate failed: python-test"
  STEP="gate: smoke"
  log "gate: smoke"
  mkdir -p "$SCRATCH/smoke-cwd"
  (cd "$CLONE/elixir/priv/claude_agent" &&
    mise exec -- uv run --frozen python "$SCRIPT_DIR/claude_sdk_smoke.py" "$SCRATCH/smoke-cwd") >&2 ||
    die "gate failed: smoke"
  STEP="gate: codex"
  log "gate: codex version"
  (cd "$CLONE/elixir" && mise exec -- codex --version) >&2 || die "gate failed: codex --version"
fi

# f. publish
if [ "$LOCKS_CHANGED" = 1 ]; then
  BRANCH="auto/upgrade-tools-$(date -u +%Y%m%d)"
  if [ "$DRY_RUN" = 1 ]; then
    log "would publish branch $BRANCH, open a PR and merge it"
  else
    STEP="publish"
    log "publish $BRANCH"
    BODY="claude-agent-sdk: $OLD_SDK -> $NEW_SDK
codex: $OLD_CODEX -> $NEW_CODEX"
    # Use the git identity of the host. Set one only when the host has none.
    if [ -z "$(git -C "$CLONE" config user.email || true)" ] && [ -z "${GIT_AUTHOR_EMAIL:-}" ]; then
      export GIT_AUTHOR_NAME="Symphony auto upgrade" GIT_AUTHOR_EMAIL="symphony-auto-upgrade@localhost"
      export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
    fi
    git -C "$CLONE" checkout -q -b "$BRANCH" || die "branch failed"
    git -C "$CLONE" add -- "${LOCKFILES[@]}"
    git -C "$CLONE" commit -q -m "chore(tools): upgrade agent toolchain" -m "$BODY" || die "commit failed"
    git -C "$CLONE" push -q --force origin "$BRANCH" || die "push failed"
    (cd "$CLONE" &&
      gh pr create --base "$BASE" --head "$BRANCH" \
        --title "chore(tools): upgrade agent toolchain" --body "$BODY" ||
        gh pr view "$BRANCH" --json number) >&2 || die "gh pr create failed"
    (cd "$CLONE" && gh pr merge "$BRANCH" --squash --delete-branch) >&2 || die "gh pr merge failed"
    log "merged $BRANCH"
    git -C "$ROOT" fetch -q origin || die "git fetch failed after merge"
  fi
fi

# g. deploy
if [ "$LOCKS_CHANGED" = 1 ] || [ "$DEPLOY_PENDING" = 1 ]; then
  if [ "$DRY_RUN" = 1 ]; then
    log "would deploy origin/$BASE: checkout, resync-bodies, uv sync, upgrade-all"
    exit 0
  fi
  STEP="deploy"
  if agents_busy; then
    log "deploy skipped: agents run"
    exit 0
  fi
  if [ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ]; then
    die "deployed checkout has uncommitted changes: $ROOT"
  fi
  BEFORE="$(running_instances)"
  log "deploy origin/$BASE in $ROOT"
  git -C "$ROOT" checkout -q --detach "origin/$BASE" || die "checkout failed"
  make -C "$ROOT" resync-bodies >&2 || die "make resync-bodies failed"
  (cd "$ROOT/elixir/priv/claude_agent" && mise exec -- uv sync --frozen) >&2 || die "uv sync failed"
  make -C "$ROOT" upgrade-all >&2 || die "make upgrade-all failed"

  # h. verify
  STEP="verify"
  log "verify"
  make -C "$ROOT" check-bodies >&2 || die "make check-bodies failed"
  waited=0
  while :; do
    missing=""
    while IFS= read -r pf; do
      [ -n "$pf" ] || continue
      pid="$(cat "$pf" 2>/dev/null || true)"
      if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then missing="$missing $pf"; fi
    done <<<"$BEFORE"
    [ -z "$missing" ] && break
    if [ "$waited" -ge "$VERIFY_WAIT" ]; then
      die "instances not running after deploy:$missing"
    fi
    sleep 1
    waited=$((waited + 1))
  done
  log "upgrade done"
  notify "Symphony auto upgrade done: claude-agent-sdk $NEW_SDK, codex $NEW_CODEX, deployed origin/$BASE"
  exit 0
fi

log "done"
