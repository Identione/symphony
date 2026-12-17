"""Tests for scripts/auto-upgrade-tools.sh, run against fakes.

`origin` is a local bare git repository. `make`, `mise`, `uv`, `gh` and `ps`
are fake scripts first in PATH. They write one line for each call to a call
log, so a test can check what ran and in which order. No network, no real
daemons: a daemon is a plain `sleep` process with a pid file, and the fake `ps`
says whether it has an agent child.
"""

from __future__ import annotations

import os
import pathlib
import subprocess

import pytest

REPO = pathlib.Path(__file__).resolve().parents[4]
SCRIPT = REPO / "scripts" / "auto-upgrade-tools.sh"

FAKE_MAKE = r"""#!/usr/bin/env bash
dir="$PWD"
if [ "$1" = "-C" ]; then dir="$2"; shift 2; fi
echo "make $* [$dir]" >> "$FAKE_CALLS"
case "$1" in
  upgrade-tools)
    if [ "${FAKE_LOCK_CHANGE:-0}" = 1 ]; then
      perl -pi -e 's/0\.172\.0/0.173.0/' "$dir/mise.lock"
    fi ;;
  python-test) [ "${FAKE_GATE_FAIL:-}" = python ] && exit 1 ;;
  api-state)
    n=$(cat "$FAKE_STATE/api_n" 2>/dev/null || echo 0)
    n=$((n + 1)); echo "$n" > "$FAKE_STATE/api_n"
    if [ -n "${FAKE_API_BUSY_FROM:-}" ] && [ "$n" -ge "$FAKE_API_BUSY_FROM" ]; then
      printf '{\n  "counts": {\n    "running": 1\n  },\n  "running": [{"id": "x"}]\n}\n'
    else
      printf '{\n  "counts": {\n    "running": 0\n  },\n  "running": []\n}\n'
    fi ;;
  upgrade-all)
    if [ "${FAKE_KILL_INSTANCES:-0}" = 1 ]; then
      for pf in "$dir"/instances/*/run/symphony.pid; do kill "$(cat "$pf")" 2>/dev/null; done
      sleep 0.3
    fi ;;
esac
exit 0
"""

FAKE_MISE = r"""#!/usr/bin/env bash
echo "mise $*" >> "$FAKE_CALLS"
[ "$1" = exec ] && shift && [ "$1" = "--" ] && shift
case "$1" in
  codex) [ "${FAKE_GATE_FAIL:-}" = codex ] && exit 1; exit 0 ;;
  uv) shift; exec uv "$@" ;;
esac
exit 0
"""

FAKE_UV = r"""#!/usr/bin/env bash
echo "uv $*" >> "$FAKE_CALLS"
if [ "$1" = run ] && [ "${FAKE_GATE_FAIL:-}" = smoke ]; then exit 1; fi
exit 0
"""

FAKE_GH = r"""#!/usr/bin/env bash
echo "gh $*" >> "$FAKE_CALLS"
if [ "$1 $2" = "pr create" ] && [ "${FAKE_PR_EXISTS:-0}" = 1 ]; then exit 1; fi
if [ "$1 $2" = "pr merge" ]; then
  git --git-dir="$FAKE_ORIGIN" update-ref refs/heads/main "refs/heads/$3"
  git --git-dir="$FAKE_ORIGIN" update-ref -d "refs/heads/$3"
fi
exit 0
"""

# Process list with two lines that are always there:
#  - an unrelated host process (parent 1) that looks like an agent
#  - an agent child of the first pid in FAKE_DAEMON_PIDS, from call number
#    FAKE_BUSY_FROM on (1 = at the first check)
FAKE_PS = r"""#!/usr/bin/env bash
n=$(cat "$FAKE_STATE/ps_n" 2>/dev/null || echo 0)
n=$((n + 1)); echo "$n" > "$FAKE_STATE/ps_n"
echo "ps $n" >> "$FAKE_CALLS"
echo "  900     1 codex app-server --other-project"
echo "  901     1 python -m symphony_claude_agent"
for pid in $FAKE_DAEMON_PIDS; do
  echo "  $pid     1 mise exec -- ./bin/symphony"
  echo "  8$pid  $pid erl_child_setup 1024"
  if [ -n "${FAKE_BUSY_FROM:-}" ] && [ "$n" -ge "$FAKE_BUSY_FROM" ]; then
    echo "  9$pid  8$pid /usr/bin/python -m symphony_claude_agent"
  fi
done
exit 0
"""


def git(*args, cwd=None, check=True):
    env = dict(
        os.environ,
        GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t",
        GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t",
    )
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=check,
                          capture_output=True, text=True)


def write_locks(work, codex="0.172.0", sdk="0.2.159"):
    (work / "elixir/priv/claude_agent").mkdir(parents=True, exist_ok=True)
    (work / "elixir/mise.lock").write_text(
        f'[[tools.codex]]\nversion = "{codex}"\nbackend = "x"\n')
    (work / "elixir/priv/claude_agent/uv.lock").write_text(
        f'[[package]]\nname = "claude-agent-sdk"\nversion = "{sdk}"\n')


class Daemon:
    def __init__(self, pid):
        self.pid = pid

    def poll(self):
        try:
            os.kill(self.pid, 0)
            return None
        except OSError:
            return 0

    def kill(self):
        try:
            os.kill(self.pid, 9)
        except OSError:
            pass


class Env:
    def __init__(self, tmp: pathlib.Path):
        self.tmp = tmp
        self.origin = tmp / "origin.git"
        self.work = tmp / "work"
        self.root = tmp / "deployed"
        self.state = tmp / "state"
        self.fakebin = tmp / "bin"
        self.calls = tmp / "calls.log"
        self.notes = tmp / "notify.log"
        self.procs = []
        self.state.mkdir()
        self.fakebin.mkdir()
        self.calls.write_text("")
        for name, body in [("make", FAKE_MAKE), ("mise", FAKE_MISE), ("uv", FAKE_UV),
                           ("gh", FAKE_GH), ("ps", FAKE_PS)]:
            p = self.fakebin / name
            p.write_text(body)
            p.chmod(0o755)
        git("init", "-q", "--bare", "-b", "main", str(self.origin))
        git("clone", "-q", str(self.origin), str(self.work))
        git("checkout", "-q", "-b", "main", cwd=self.work)
        write_locks(self.work)
        (self.work / "scripts").mkdir()
        (self.work / "scripts/claude_sdk_smoke.py").write_text("")
        git("add", "-A", cwd=self.work)
        git("commit", "-q", "-m", "seed", cwd=self.work)
        git("push", "-q", "origin", "main", cwd=self.work)
        git("clone", "-q", str(self.origin), str(self.root))
        git("checkout", "-q", "--detach", "origin/main", cwd=self.root)

    def advance_origin_locks(self):
        write_locks(self.work, codex="0.180.0", sdk="0.2.170")
        git("commit", "-q", "-am", "newer locks", cwd=self.work)
        git("push", "-q", "origin", "main", cwd=self.work)

    def add_instance(self, name="a"):
        run = self.root / "instances" / name / "run"
        run.mkdir(parents=True)
        # Orphan the process (double fork) so that a killed daemon is gone, not a zombie.
        out = subprocess.run(["sh", "-c", "sleep 120 >/dev/null 2>&1 & echo $!"],
                             capture_output=True, text=True).stdout
        proc = Daemon(int(out))
        self.procs.append(proc)
        (run / "symphony.pid").write_text(str(proc.pid))
        return proc

    def run(self, *args, **extra):
        pids = " ".join(str(p.pid) for p in self.procs)
        env = dict(
            os.environ,
            PATH=f"{self.fakebin}{os.pathsep}{os.environ['PATH']}",
            SYMPHONY_ROOT=str(self.root),
            SYMPHONY_AUTO_UPGRADE_LOCK_DIR=str(self.tmp / "lock"),
            SYMPHONY_AUTO_UPGRADE_NOTIFY_CMD=f"cat >> {self.notes}",
            SYMPHONY_AUTO_UPGRADE_VERIFY_WAIT="1",
            TMPDIR=str(self.tmp),
            FAKE_CALLS=str(self.calls),
            FAKE_STATE=str(self.state),
            FAKE_ORIGIN=str(self.origin),
            FAKE_DAEMON_PIDS=pids,
        )
        env.update({k: str(v) for k, v in extra.items()})
        return subprocess.run([str(SCRIPT), *args], env=env, capture_output=True,
                              text=True, timeout=60)

    def call_lines(self):
        return [l for l in self.calls.read_text().splitlines()
                if not l.startswith("ps ") and not l.startswith("make api-state")]

    def index(self, prefix):
        for i, line in enumerate(self.call_lines()):
            if line.startswith(prefix):
                return i
        return None

    def notified(self):
        return self.notes.read_text() if self.notes.exists() else ""


@pytest.fixture
def env(tmp_path):
    e = Env(tmp_path)
    yield e
    for p in e.procs:
        p.kill()


def test_busy_at_start_skips_everything(env):
    env.add_instance()
    r = env.run(FAKE_BUSY_FROM=1)
    assert r.returncode == 0
    assert "skipped: agents run" in r.stdout
    assert env.call_lines() == []
    assert env.notified() == ""


def test_unrelated_host_process_is_not_busy(env):
    # The fake process list has a codex and a symphony_claude_agent process that
    # are not below any daemon. With an idle daemon the run goes on.
    env.add_instance()
    r = env.run()
    assert "skipped: agents run" not in r.stdout
    assert "up to date" in r.stdout
    # same with no daemon at all
    r = env.run()
    assert "up to date" in r.stdout


def test_second_run_skips_when_lock_is_held(env):
    (env.tmp / "lock").mkdir()
    (env.tmp / "lock" / "pid").write_text(str(os.getpid()))
    r = env.run()
    assert r.returncode == 0
    assert "skipped: a run is active" in r.stdout
    assert env.call_lines() == []
    assert (env.tmp / "lock").exists()  # the other run keeps its lock


def test_lock_is_removed_after_a_run(env):
    env.run()
    assert not (env.tmp / "lock").exists()


def test_no_lockfile_change_means_no_publish_no_deploy(env):
    r = env.run()
    assert r.returncode == 0
    assert "up to date" in r.stdout
    assert env.index("make upgrade-tools") is not None
    assert env.index("gh ") is None
    assert env.index("make upgrade-all") is None
    assert env.notified() == ""


def test_change_and_gate_pass_publish_then_deploy(env):
    proc = env.add_instance()
    r = env.run(FAKE_LOCK_CHANGE=1)
    assert r.returncode == 0, r.stdout + r.stderr
    lines = env.call_lines()
    order = [env.index(p) for p in (
        "make upgrade-tools", "make python-test", "uv run --frozen python",
        "mise exec -- codex", "gh pr create", "gh pr merge", "make resync-bodies",
        "uv sync --frozen", "make upgrade-all", "make check-bodies")]
    assert None not in order, lines
    assert order == sorted(order), lines
    log = git("log", "-1", "--format=%B", "origin/main", cwd=env.root).stdout
    assert "chore(tools): upgrade agent toolchain" in log
    assert "codex: 0.172.0 -> 0.173.0" in log
    assert "claude-agent-sdk: 0.2.159 -> 0.2.159" in log
    head = git("rev-parse", "HEAD", cwd=env.root).stdout
    assert head == git("rev-parse", "origin/main", cwd=env.root).stdout
    assert "0.173.0" in (env.root / "elixir/mise.lock").read_text()
    assert proc.poll() is None
    assert "Symphony auto upgrade done" in env.notified()


@pytest.mark.parametrize("which", ["python", "smoke", "codex"])
def test_gate_failure_stops_before_publish(env, which):
    r = env.run(FAKE_LOCK_CHANGE=1, FAKE_GATE_FAIL=which)
    assert r.returncode != 0
    assert "failed: gate failed" in r.stdout
    assert env.index("gh ") is None
    assert env.index("make upgrade-all") is None
    assert env.index("make resync-bodies") is None
    assert "auto/" not in git("branch", "-a", cwd=env.origin).stdout
    assert "failed" in env.notified()


def test_dirty_deployed_checkout_is_refused(env):
    env.add_instance()
    (env.root / "elixir/mise.lock").write_text("dirty\n")
    r = env.run(FAKE_LOCK_CHANGE=1)
    assert r.returncode != 0
    assert "uncommitted changes" in r.stdout
    assert env.index("make upgrade-all") is None
    assert env.index("make resync-bodies") is None
    assert "uncommitted" in env.notified()


def test_dry_run_publishes_and_deploys_nothing(env):
    before = git("rev-parse", "HEAD", cwd=env.root).stdout
    r = env.run("--dry-run", FAKE_LOCK_CHANGE=1)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "would publish" in r.stdout and "would deploy" in r.stdout
    assert env.index("make python-test") is not None  # steps a to e are real
    assert env.index("gh ") is None
    assert env.index("make upgrade-all") is None
    assert git("rev-parse", "HEAD", cwd=env.root).stdout == before
    assert "auto/" not in git("branch", "-a", cwd=env.origin).stdout
    assert env.notified() == ""


def test_pending_deploy_deploys_only(env):
    env.advance_origin_locks()
    env.add_instance()
    r = env.run()
    assert r.returncode == 0, r.stdout + r.stderr
    assert env.index("gh ") is None
    assert env.index("make python-test") is None  # no new change, no gate
    assert env.index("make upgrade-all") is not None
    assert "0.180.0" in (env.root / "elixir/mise.lock").read_text()


def test_busy_at_deploy_time_skips_deploy_after_publish(env):
    env.add_instance()
    # call 1 = start check (idle), call 2 = deploy check (busy)
    r = env.run(FAKE_LOCK_CHANGE=1, FAKE_BUSY_FROM=2)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "deploy skipped: agents run" in r.stdout
    assert env.index("gh pr merge") is not None
    assert env.index("make upgrade-all") is None
    assert env.index("make resync-bodies") is None


def test_instance_that_does_not_come_back_fails_the_run(env):
    env.add_instance()
    r = env.run(FAKE_LOCK_CHANGE=1, FAKE_KILL_INSTANCES=1)
    assert r.returncode != 0
    assert "instances not running after deploy" in r.stdout
    assert "failed" in env.notified()


def test_smoke_script_exits_non_zero_on_failure_result():
    src = (REPO / "scripts" / "claude_sdk_smoke.py").read_text()
    assert "sys.exit(asyncio.run(main()))" in src
    assert 'm.subtype == "success" and not m.is_error' in src


def test_orchestrator_running_session_is_busy(env):
    """The orchestrator reports a running session, and no agent process exists yet."""
    env.add_instance()
    r = env.run(FAKE_LOCK_CHANGE=1, FAKE_API_BUSY_FROM=1)
    assert r.returncode == 0, r.stderr
    assert "skipped: agents run" in r.stdout
    assert env.call_lines() == []


def test_existing_pr_of_the_same_day_is_merged(env):
    """A second run on one day finds its PR open: it does not fail, it merges."""
    env.add_instance()
    r = env.run(FAKE_LOCK_CHANGE=1, FAKE_PR_EXISTS=1)
    assert r.returncode == 0, r.stdout + r.stderr
    assert env.index("gh pr view") is not None
    assert env.index("gh pr merge") is not None
    assert "upgrade done" in r.stdout


def test_codex_gate_runs_in_the_scratch_clone():
    """The codex check must use the lockfile of the scratch clone, not of the caller's folder."""
    src = SCRIPT.read_text()
    assert '(cd "$CLONE/elixir" && mise exec -- codex --version)' in src
