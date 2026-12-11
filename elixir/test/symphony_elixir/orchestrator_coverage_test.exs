defmodule SymphonyElixir.OrchestratorCoverageTest do
  @moduledoc """
  Targeted behavioral coverage for `SymphonyElixir.Orchestrator` (IDE-116).

  Drives the GenServer through worker-host dispatch, reconciliation of
  running/blocked issues, retry scheduling and its rate-limit/error edges,
  Linear-fetch failure clauses, and the defensive no-op message handlers.

  Most tests configure the in-memory tracker (`kind: "memory"`) so the
  orchestrator's `Tracker.*` round-trips land as messages on the test process
  or can be steered via the `:memory_tracker_*_response` injection knobs.

  ## Residually-uncovered lines (provably dead)

  Two `orchestrator.ex` lines remain uncovered and are provably unreachable:
  the `(_value, result) -> {:halt, result}` clauses of the two `reduce_while`
  callbacks in `rate_limit_payloads/1`. `reduce_while` only re-invokes the
  callback while it returns `{:cont, nil}`, and the first match immediately
  returns `{:halt, rate_limits}`, so the accumulator is never non-`nil` when
  the callback runs — the "accumulator already set" clause can never be
  selected. It exists only because the compiler keeps the literal function
  clause.

  These tests drive the orchestrator GenServer end-to-end via real messages
  and the in-memory tracker — they do not reach into the module through
  test-only backdoors. `Orchestrator` therefore stays on the coverage
  `ignore_modules` list (see `mix.exs`); the suite exists for behavioral
  regression safety, not to chase a literal 100% (IDE-116).
  """
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.{Orchestrator, ProviderQuota}

  # ── helpers ───────────────────────────────────────────────────────────────

  defp use_memory_tracker(overrides \\ []) do
    write_workflow_file!(
      Workflow.workflow_file_path(),
      Keyword.merge([tracker_kind: "memory", tracker_api_token: nil], overrides)
    )

    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [])

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
      Application.delete_env(:symphony_elixir, :memory_tracker_fetch_candidate_issues_response)
      Application.delete_env(:symphony_elixir, :memory_tracker_fetch_issue_states_by_ids_response)
      Application.delete_env(:symphony_elixir, :memory_tracker_fetch_issues_by_states_response)
    end)

    :ok
  end

  defp start_orchestrator(label) do
    name = Module.concat(__MODULE__, label)
    # Suppress the initial auto-poll so its reconcile can't race the post-start
    # seed and wipe running/claimed before the test drives its own event
    # (IDE-131). Tests that exercise the poll cycle send :tick / :run_poll_cycle
    # (or request_refresh) explicitly.
    {:ok, pid} = Orchestrator.start_link(name: name, poll_on_start: false)

    on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    pid
  end

  defp issue(id, identifier, opts \\ []) do
    %Issue{
      id: id,
      identifier: identifier,
      title: Keyword.get(opts, :title, "Title #{identifier}"),
      state: Keyword.get(opts, :state, "In Progress"),
      url: "https://example.org/issues/#{identifier}",
      labels: Keyword.get(opts, :labels, []),
      blocked_by: Keyword.get(opts, :blocked_by, []),
      assigned_to_worker: Keyword.get(opts, :assigned_to_worker, true),
      assignee_id: Keyword.get(opts, :assignee_id, nil),
      priority: Keyword.get(opts, :priority, nil),
      created_at: Keyword.get(opts, :created_at, nil)
    }
  end

  # A harmless, killable stand-in process so `terminate_running_issue` can
  # exit it without taking the test process down. The orchestrator only ever
  # `Process.exit/2`s it via `terminate_task/1`'s `:not_found` fallback.
  defp dummy_worker do
    spawn(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  defp running_entry(issue, opts) do
    %{
      pid: Keyword.get(opts, :pid, dummy_worker()),
      ref: Keyword.get(opts, :ref),
      identifier: issue.identifier,
      issue: issue,
      worker_host: Keyword.get(opts, :worker_host),
      workspace_path: Keyword.get(opts, :workspace_path),
      session_id: Keyword.get(opts, :session_id),
      retry_attempt: Keyword.get(opts, :retry_attempt, 0),
      agent_kind: Keyword.get(opts, :agent_kind, :codex),
      last_codex_message: nil,
      last_codex_timestamp: nil,
      last_codex_event: nil,
      started_at: Keyword.get(opts, :started_at, DateTime.utc_now())
    }
  end

  defp replace_state(pid, fun), do: :sys.replace_state(pid, fun)

  defp wait_for_state(pid, predicate, timeout_ms \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_state(pid, predicate, deadline)
  end

  # ── provider quota dispatch gate ──────────────────────────────────────────

  test "fresh exhausted Codex quota prevents new dispatch" do
    use_memory_tracker(codex_quota: %{enabled: true})

    now_ms = System.monotonic_time(:millisecond)

    quota =
      ProviderQuota.normalize_codex(
        %{"limit_id" => "codex", "primary" => %{"usedPercent" => 96.0}},
        now_ms: now_ms
      )

    state = %Orchestrator.State{
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      max_concurrent_agents: 10,
      provider_quotas: %{codex: quota, claude: nil}
    }

    refute Orchestrator.should_dispatch_issue_for_test(issue("iss-quota", "QUOTA-1"), state)
  end

  test "exhausted quota does not gate dispatch when pausing is disabled (the default)" do
    use_memory_tracker()

    quota =
      ProviderQuota.normalize_codex(
        %{"limit_id" => "codex", "primary" => %{"usedPercent" => 99.0}},
        now_ms: System.monotonic_time(:millisecond)
      )

    state = %Orchestrator.State{
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      max_concurrent_agents: 10,
      provider_quotas: %{codex: quota, claude: nil}
    }

    assert Orchestrator.should_dispatch_issue_for_test(issue("iss-quota-off", "QUOTA-OFF"), state)
  end

  test "stale exhausted Codex quota does not prevent new dispatch" do
    use_memory_tracker(codex_quota: %{enabled: true})

    quota =
      ProviderQuota.normalize_codex(
        %{"limit_id" => "codex", "primary" => %{"usedPercent" => 100.0}},
        now_ms: System.monotonic_time(:millisecond) - 1_000,
        stale_after_ms: 10
      )

    state = %Orchestrator.State{
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      max_concurrent_agents: 10,
      provider_quotas: %{codex: quota, claude: nil}
    }

    assert Orchestrator.should_dispatch_issue_for_test(issue("iss-quota-stale", "QUOTA-2"), state)
  end

  test "Claude quota only gates when Claude is the active provider" do
    use_memory_tracker(agent_kind: "claude", claude_quota: %{enabled: true})

    quota =
      ProviderQuota.normalize_claude(
        %{"five_hour" => %{"utilization" => 96.0}},
        now_ms: System.monotonic_time(:millisecond)
      )

    state = %Orchestrator.State{
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      max_concurrent_agents: 10,
      provider_quotas: %{codex: nil, claude: quota}
    }

    refute Orchestrator.should_dispatch_issue_for_test(issue("iss-claude-quota", "CQUOTA-1"), state)
  end

  test "Codex dispatch honors a configured codex.quota.dispatch_pause_percent threshold" do
    use_memory_tracker(codex_quota: %{enabled: true, dispatch_pause_percent: 80})

    now_ms = System.monotonic_time(:millisecond)

    # 85% is over the configured 80% threshold but under the 95% default — it
    # must gate only because the configured threshold was read.
    quota =
      ProviderQuota.normalize_codex(
        %{"limit_id" => "codex", "primary" => %{"usedPercent" => 85.0}},
        now_ms: now_ms
      )

    state = %Orchestrator.State{
      running: %{},
      claimed: MapSet.new(),
      blocked: %{},
      max_concurrent_agents: 10,
      provider_quotas: %{codex: quota, claude: nil}
    }

    refute Orchestrator.should_dispatch_issue_for_test(issue("iss-codex-cfg", "CFG-1"), state)
  end

  defp do_wait_for_state(pid, predicate, deadline) do
    state = :sys.get_state(pid)

    cond do
      predicate.(state) ->
        state

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("timed out waiting for orchestrator state: #{inspect(state)}")

      true ->
        Process.sleep(5)
        do_wait_for_state(pid, predicate, deadline)
    end
  end

  defp seed(pid, fields) do
    replace_state(pid, fn state ->
      Enum.reduce(fields, state, fn {k, v}, acc -> Map.put(acc, k, v) end)
    end)
  end

  # ── maybe_dispatch: Linear fetch failure clauses ──────────────────────────

  test "run_poll_cycle logs and keeps state when candidate fetch is rate limited" do
    use_memory_tracker()
    pid = start_orchestrator(:CandidateRateLimited)

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:error, :rate_limited}
    )

    before = :sys.get_state(pid)
    send(pid, :run_poll_cycle)

    # Nothing dispatched; running stays empty across the cycle.
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end)
    assert state.running == before.running
    assert map_size(state.running) == 0
  end

  test "maybe_dispatch surfaces a missing-linear-token config error without dispatching" do
    # Real linear tracker with no api key forces Config.validate!/0 to fail
    # with :missing_linear_api_token inside maybe_dispatch. The api_key falls
    # back to $LINEAR_API_KEY, so unset it for the duration of this test.
    prev = System.get_env("LINEAR_API_KEY")
    System.delete_env("LINEAR_API_KEY")
    on_exit(fn -> restore_env("LINEAR_API_KEY", prev) end)

    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "linear", tracker_api_token: nil)
    pid = start_orchestrator(:MissingToken)

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end)
    assert map_size(state.running) == 0
  end

  # ── reconcile_running_issues / reconcile_blocked_issues fetch errors ──────

  test "reconcile keeps running workers when the running-state refresh errors" do
    use_memory_tracker()
    pid = start_orchestrator(:ReconcileRunningError)

    iss = issue("iss-recon-run", "REC-1")
    entry = running_entry(iss, ref: make_ref())
    seed(pid, running: %{iss.id => entry}, claimed: MapSet.new([iss.id]))

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:error, :boom}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end)
    assert Map.has_key?(state.running, iss.id), "running worker preserved on refresh error"
  end

  # ── reconcile_blocked_issue_state cond branches ───────────────────────────

  test "blocked issue moving to terminal state releases the block and cleans workspace" do
    use_memory_tracker(tracker_terminal_states: ["Done"])
    pid = start_orchestrator(:BlockedTerminal)

    iss = issue("iss-blk-term", "BLK-1", state: "Done")

    blocked_entry = %{
      issue_id: iss.id,
      identifier: iss.identifier,
      issue: %{iss | state: "In Progress"},
      worker_host: nil,
      error: "stuck",
      blocked_at: DateTime.utc_now()
    }

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])
    seed(pid, blocked: %{iss.id => blocked_entry}, claimed: MapSet.new([iss.id]))

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> not Map.has_key?(s.blocked, iss.id) end)
    refute MapSet.member?(state.claimed, iss.id)
  end

  # ── reconcile_missing_running_issue_ids ───────────────────────────────────

  test "running issue no longer visible during refresh stops the agent" do
    use_memory_tracker()
    pid = start_orchestrator(:RunningMissing)

    visible = issue("iss-visible", "VIS-1")
    missing = issue("iss-missing", "MISS-1")

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [visible])

    seed(pid,
      running: %{
        visible.id => running_entry(visible, ref: make_ref()),
        missing.id => running_entry(missing, ref: make_ref())
      },
      claimed: MapSet.new([visible.id, missing.id])
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> not Map.has_key?(s.running, missing.id) end)
    assert Map.has_key?(state.running, visible.id)
    refute MapSet.member?(state.claimed, missing.id)
  end

  # ── refresh_running_issue_state active branch ─────────────────────────────

  # ── dispatch via :retry_issue with a worker host (spawn path) ──────────────

  test "retry_issue dispatches an active issue onto a worker host and records a running entry" do
    use_memory_tracker(worker_ssh_hosts: ["worker-a"], worker_max_concurrent_agents_per_host: 5)
    pid = start_orchestrator(:RetryDispatchWorker)

    iss = issue("iss-retry-dispatch", "RD-1", state: "In Progress")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])

    retry_token = make_ref()

    seed(pid,
      retry_attempts: %{
        iss.id => %{
          attempt: 2,
          timer_ref: nil,
          retry_token: retry_token,
          due_at_ms: System.monotonic_time(:millisecond),
          identifier: iss.identifier,
          error: "agent exited",
          worker_host: "worker-a",
          workspace_path: nil
        }
      }
    )

    send(pid, {:retry_issue, iss.id, retry_token})

    state = wait_for_state(pid, fn s -> Map.has_key?(s.running, iss.id) end)
    assert state.running[iss.id].worker_host == "worker-a"
    assert MapSet.member?(state.claimed, iss.id)
  end

  test "retry_issue with a stale token is a no-op" do
    use_memory_tracker()
    pid = start_orchestrator(:RetryStaleToken)

    iss = issue("iss-stale-token", "ST-1")

    seed(pid,
      retry_attempts: %{
        iss.id => %{
          attempt: 1,
          timer_ref: nil,
          retry_token: make_ref(),
          due_at_ms: System.monotonic_time(:millisecond),
          identifier: iss.identifier
        }
      }
    )

    before = :sys.get_state(pid)
    send(pid, {:retry_issue, iss.id, make_ref()})
    Process.sleep(30)
    assert :sys.get_state(pid).retry_attempts == before.retry_attempts
  end

  # ── handle_retry_issue: terminal, left-active, missing, rate-limited, error ─

  test "retry_issue removes the claim when the issue is now terminal" do
    use_memory_tracker(tracker_terminal_states: ["Done"])
    pid = start_orchestrator(:RetryTerminal)

    iss = issue("iss-retry-terminal", "RT-1", state: "Done")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])

    retry_token = make_ref()

    seed(pid,
      claimed: MapSet.new([iss.id]),
      retry_attempts: %{
        iss.id => %{
          attempt: 1,
          timer_ref: nil,
          retry_token: retry_token,
          due_at_ms: System.monotonic_time(:millisecond),
          identifier: iss.identifier
        }
      }
    )

    send(pid, {:retry_issue, iss.id, retry_token})
    state = wait_for_state(pid, fn s -> not Map.has_key?(s.retry_attempts, iss.id) end)
    refute MapSet.member?(state.claimed, iss.id)
  end

  # ── spawn_issue_on_worker_host: spawn failure → retry ─────────────────────

  test "do_dispatch reports no worker capacity and leaves state unchanged" do
    use_memory_tracker(worker_ssh_hosts: ["worker-a"], worker_max_concurrent_agents_per_host: 1)
    pid = start_orchestrator(:DispatchNoCapacity)

    iss = issue("iss-no-cap", "NC-1", state: "In Progress")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])

    busy = issue("iss-busy", "NC-0", state: "In Progress")

    retry_token = make_ref()

    seed(pid,
      running: %{busy.id => running_entry(busy, ref: make_ref(), worker_host: "worker-a")},
      claimed: MapSet.new([busy.id, iss.id]),
      retry_attempts: %{
        iss.id => %{
          attempt: 1,
          timer_ref: nil,
          retry_token: retry_token,
          due_at_ms: System.monotonic_time(:millisecond),
          identifier: iss.identifier,
          worker_host: "worker-a"
        }
      }
    )

    # worker-a full → handle_active_retry's worker_slots_available?/2 is false,
    # so it reschedules rather than dispatching.
    send(pid, {:retry_issue, iss.id, retry_token})

    state =
      wait_for_state(pid, fn s ->
        match?(%{attempt: 2}, s.retry_attempts[iss.id])
      end)

    refute Map.has_key?(state.running, iss.id)
  end

  # ── continuation retry delay (normal exit) ────────────────────────────────

  test "normal agent exit completes the issue and schedules a continuation retry" do
    use_memory_tracker()
    pid = start_orchestrator(:NormalContinuation)

    iss = issue("iss-normal", "NM-1", state: "In Progress")
    ref = make_ref()
    seed(pid, running: %{iss.id => running_entry(iss, ref: ref)}, claimed: MapSet.new([iss.id]))

    send(pid, {:DOWN, ref, :process, self(), :normal})

    state = wait_for_state(pid, fn s -> Map.has_key?(s.retry_attempts, iss.id) end)
    assert MapSet.member?(state.completed, iss.id)
    # Continuation retry uses the 1s delay at attempt 1.
    retry = state.retry_attempts[iss.id]
    assert retry.attempt == 1
    remaining = retry.due_at_ms - System.monotonic_time(:millisecond)
    assert remaining <= 1_000 and remaining > 0
  end

  test "abnormal agent exit with a non-classified reason schedules a failure retry" do
    use_memory_tracker()
    pid = start_orchestrator(:AbnormalRetry)

    iss = issue("iss-abnormal", "AB-1", state: "In Progress")
    ref = make_ref()

    seed(pid,
      running: %{iss.id => running_entry(iss, ref: ref, retry_attempt: 1)},
      claimed: MapSet.new([iss.id])
    )

    send(pid, {:DOWN, ref, :process, self(), :killed})

    state = wait_for_state(pid, fn s -> Map.has_key?(s.retry_attempts, iss.id) end)
    refute Map.has_key?(state.running, iss.id)
    assert state.retry_attempts[iss.id].error =~ "agent exited"
  end

  # ── DOWN for an unknown ref is a no-op ────────────────────────────────────

  # ── worker_runtime_info handler ───────────────────────────────────────────

  # ── codex_worker_update for an unknown issue / malformed ──────────────────

  # ── unknown info message ──────────────────────────────────────────────────

  # ── stale tick token ──────────────────────────────────────────────────────

  # ── deterministic_failure_result with stale token (debug branch) ──────────

  # ── request_refresh / snapshot helpers ────────────────────────────────────

  test "request_refresh on a live server queues a poll and coalesces when already in progress" do
    use_memory_tracker()
    name = Module.concat(__MODULE__, :RefreshLive)
    {:ok, pid} = Orchestrator.start_link(name: name, poll_on_start: false)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    # Force a not-in-progress, not-due state so the first refresh schedules a tick.
    replace_state(pid, fn s ->
      %{s | poll_check_in_progress: false, next_poll_due_at_ms: System.monotonic_time(:millisecond) + 60_000}
    end)

    assert %{queued: true, coalesced: false} = Orchestrator.request_refresh(name)

    # Now mark a check in progress → the next refresh coalesces.
    replace_state(pid, fn s -> %{s | poll_check_in_progress: true} end)
    assert %{queued: true, coalesced: true} = Orchestrator.request_refresh(name)
  end

  # ── refresh_runtime_config picks up reloaded config ───────────────────────

  test "tick refreshes poll interval and max concurrent agents from reloaded config" do
    use_memory_tracker(poll_interval_ms: 1234, max_concurrent_agents: 7)
    pid = start_orchestrator(:RefreshConfig)

    # Mangle in-memory config values, then send a tick to force a refresh.
    replace_state(pid, fn s -> %{s | poll_interval_ms: 1, max_concurrent_agents: 1} end)
    send(pid, :tick)

    state = wait_for_state(pid, fn s -> s.poll_interval_ms == 1234 end)
    assert state.max_concurrent_agents == 7
  end

  # ── record_session_completion_totals: claude branch ───────────────────────

  # ── start_link/0 default opts ─────────────────────────────────────────────

  # ── maybe_dispatch: semantic config validation errors ─────────────────────

  # ── startup terminal workspace cleanup (init) ─────────────────────────────

  defp startup_cleanup_root(label) do
    root = Path.join(System.tmp_dir!(), "symphony-startup-cleanup-#{label}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  # Regression: a project with more terminal issues than the paginator cap
  # (20 pages x 50) made the full terminal-state scan fail with
  # `:linear_pagination_exhausted`, so startup cleanup was skipped on every
  # restart. Cleanup must only look up the workspaces that exist on disk.
  test "startup cleanup removes a terminal issue's workspace even when the full terminal-state scan fails" do
    root = startup_cleanup_root("cap")
    use_memory_tracker(workspace_root: root)

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issues_by_states_response,
      {:error, :linear_pagination_exhausted}
    )

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [
      issue("iss-done", "SC-1", state: "Done"),
      issue("iss-active", "SC-2", state: "In Progress")
    ])

    for name <- ["SC-1", "SC-2", "not-an-issue"], do: File.mkdir_p!(Path.join(root, name))

    start_orchestrator(:StartupCleanupCap)

    refute File.exists?(Path.join(root, "SC-1"))
    assert File.dir?(Path.join(root, "SC-2"))
    assert File.dir?(Path.join(root, "not-an-issue"))

    assert_receive {:memory_tracker_fetch_issues_by_identifiers, identifiers, states}
    assert Enum.sort(identifiers) == ["SC-1", "SC-2", "not-an-issue"]
    assert "Done" in states
  end

  test "startup cleanup does not query the tracker when no workspace exists" do
    root = startup_cleanup_root("empty")
    use_memory_tracker(workspace_root: root)

    start_orchestrator(:StartupCleanupEmpty)

    refute_receive {:memory_tracker_fetch_issues_by_identifiers, _identifiers, _states}, 50
  end

  test "startup cleanup keeps every workspace when the tracker lookup fails" do
    root = startup_cleanup_root("error")
    use_memory_tracker(workspace_root: root)

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue("iss-done", "SC-9", state: "Done")])
    Application.put_env(:symphony_elixir, :memory_tracker_fetch_issues_by_identifiers_response, {:error, :boom})
    on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_fetch_issues_by_identifiers_response) end)

    File.mkdir_p!(Path.join(root, "SC-9"))

    log =
      capture_log(fn ->
        start_orchestrator(:StartupCleanupError)
      end)

    assert File.dir?(Path.join(root, "SC-9"))
    assert log =~ "Skipping startup terminal workspace cleanup"
    assert log =~ ":boom"
  end

  # ── codex_worker_update: pid coercion + session_started turn counting ──────

  # ── claude_worker_update: pid coercion + non-token event + string usage ────

  defp seed_claude_running(pid, iss, extra \\ %{}) do
    base =
      running_entry(iss, ref: make_ref(), agent_kind: :claude)
      |> Map.merge(%{
        turn_count: 0,
        claude_input_tokens: 0,
        claude_output_tokens: 0,
        claude_total_tokens: 0,
        claude_cache_creation_input_tokens: 0,
        claude_cache_read_input_tokens: 0,
        claude_turn_provisional_input_tokens: 0,
        claude_turn_provisional_output_tokens: 0,
        claude_turn_provisional_total_tokens: 0,
        claude_turn_provisional_cache_creation_input_tokens: 0,
        claude_turn_provisional_cache_read_input_tokens: 0
      })
      |> Map.merge(extra)

    seed(pid, running: %{iss.id => base})
  end

  test "a claude token_usage event with string usage keys and integer pid is integrated" do
    use_memory_tracker()
    pid = start_orchestrator(:ClaudeStringUsage)

    iss = issue("iss-claude-strusage", "CSU-1")
    seed_claude_running(pid, iss)

    send(
      pid,
      {:codex_worker_update, iss.id,
       %{
         agent_kind: :claude,
         event: :token_usage,
         timestamp: DateTime.utc_now(),
         claude_app_server_pid: 4242,
         payload: %{"usage" => %{"input_tokens" => 11, "output_tokens" => 7}}
       }}
    )

    state =
      wait_for_state(pid, fn s -> s.running[iss.id][:claude_input_tokens] == 11 end)

    assert state.running[iss.id].claude_output_tokens == 7
    assert state.running[iss.id].claude_total_tokens == 18
    assert state.running[iss.id].claude_app_server_pid == "4242"
  end

  # ── apply_codex_rate_limits: top-level :rate_limits and list shapes ────────

  defp seed_codex_running(pid, iss) do
    seed(pid,
      running: %{
        iss.id =>
          running_entry(iss, ref: make_ref())
          |> Map.merge(%{
            codex_input_tokens: 0,
            codex_output_tokens: 0,
            codex_total_tokens: 0,
            codex_last_reported_input_tokens: 0,
            codex_last_reported_output_tokens: 0,
            codex_last_reported_total_tokens: 0,
            turn_count: 0
          })
      }
    )
  end

  test "codex rate limits supplied at the top-level :rate_limits key are captured" do
    use_memory_tracker()
    pid = start_orchestrator(:RateLimitTopLevel)

    iss = issue("iss-rl-top", "RLT-1")
    seed_codex_running(pid, iss)

    rate_limits = %{
      "limit_id" => "codex",
      "primary" => %{"remaining" => 5, "limit" => 100}
    }

    send(
      pid,
      {:codex_worker_update, iss.id,
       %{
         event: :notification,
         timestamp: DateTime.utc_now(),
         rate_limits: rate_limits,
         payload: %{method: "noise"}
       }}
    )

    state =
      wait_for_state(pid, fn s ->
        get_in(s.provider_quotas, [:codex, :raw]) == rate_limits
      end)

    assert get_in(state.provider_quotas, [:codex, :raw]) == rate_limits
  end

  # ── find_issue_by_id miss via retry path that finds the wrong issues ───────

  # ── blocker_error: approval_required variants ─────────────────────────────

  test "an agent that exits while awaiting approval is blocked with the approval error" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", tracker_api_token: nil)
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [])

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
    end)

    pid = start_orchestrator(:ApprovalBlock)

    iss = issue("iss-approval", "AP-1", state: "In Progress")
    ref = make_ref()

    entry =
      running_entry(iss, ref: ref)
      |> Map.merge(%{last_codex_event: :approval_required})

    seed(pid, running: %{iss.id => entry}, claimed: MapSet.new([iss.id]))

    send(pid, {:DOWN, ref, :process, self(), {:shutdown, :approval_required}})

    state = wait_for_state(pid, fn s -> Map.has_key?(s.blocked, iss.id) end)
    assert state.blocked[iss.id].error == "codex turn requires approval"
  end

  # ── snapshot/0 + snapshot abnormal exit ───────────────────────────────────

  # ── dispatch_issue skip/error branches (via retry → handle_active_retry) ───

  defp seed_retry(pid, iss, extra \\ %{}) do
    retry_token = make_ref()

    entry =
      Map.merge(
        %{
          attempt: 1,
          timer_ref: nil,
          retry_token: retry_token,
          due_at_ms: System.monotonic_time(:millisecond),
          identifier: iss.identifier
        },
        extra
      )

    seed(pid, claimed: MapSet.new([iss.id]), retry_attempts: %{iss.id => entry})
    retry_token
  end

  test "dispatch skips a retry whose revalidation shows the issue is missing" do
    use_memory_tracker()
    pid = start_orchestrator(:DispatchSkipMissing)

    iss = issue("iss-skip-missing", "DSM-1", state: "In Progress")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])
    # Candidate fetch finds it; revalidation by-ids fetch returns empty.
    Application.put_env(:symphony_elixir, :memory_tracker_fetch_issue_states_by_ids_response, {:ok, []})

    token = seed_retry(pid, iss)
    send(pid, {:retry_issue, iss.id, token})

    state = wait_for_state(pid, fn s -> not Map.has_key?(s.retry_attempts, iss.id) end)
    refute Map.has_key?(state.running, iss.id)
  end

  test "dispatch skips a retry whose revalidation errors generically" do
    use_memory_tracker()
    pid = start_orchestrator(:DispatchSkipError)

    iss = issue("iss-skip-err", "DSE-1", state: "In Progress")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])

    token = seed_retry(pid, iss)

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:error, :transport_down}
    )

    send(pid, {:retry_issue, iss.id, token})
    Process.sleep(40)
    state = :sys.get_state(pid)
    refute Map.has_key?(state.running, iss.id)
  end

  # ── extract_claude_token_delta: token_usage with no usage payload ─────────

  # ── codex turn/completed usage: direct "usage" and atom params/usage ──────

  # ── cancel_retry_timer with a live timer (escalation drop) ────────────────

  test "escalation cancels a live retry timer when dropping the issue" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", tracker_api_token: nil)
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    Application.put_env(:symphony_elixir, :memory_tracker_comments, %{
      "iss-esc-timer" => [
        %{id: "wp-esc-timer", body: "## Symphony Workpad\n\n### Plan\n\n- [ ] do", resolved_at: nil}
      ]
    })

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
      Application.delete_env(:symphony_elixir, :memory_tracker_comments)
    end)

    pid = start_orchestrator(:EscalationCancelTimer)

    iss = issue("iss-esc-timer", "ET-1", state: "In Progress")
    ref = make_ref()

    # Seed a running entry AND a live retry timer so escalate_running_issue/3
    # exercises cancel_retry_timer's Process.cancel_timer branch.
    live_timer = Process.send_after(pid, :noop_timer_msg, 60_000)

    seed(pid,
      running: %{iss.id => running_entry(iss, ref: ref)},
      claimed: MapSet.new([iss.id]),
      retry_attempts: %{iss.id => %{attempt: 1, timer_ref: live_timer, retry_token: make_ref()}},
      deterministic_failures: %{
        iss.id => %{code: :quota_exceeded, count: 4, notified_alert?: true, notified_escalation?: false}
      }
    )

    send(pid, {:DOWN, ref, :process, self(), {:agent_run_failed, :quota_exceeded, :anything}})

    state =
      wait_for_state(
        pid,
        fn s -> not MapSet.member?(s.claimed, iss.id) and not Map.has_key?(s.pending_escalations, iss.id) end,
        2_000
      )

    refute Map.has_key?(state.retry_attempts, iss.id)
  end

  # ── running_entry_issue_fallback (alert with no embedded issue) ───────────

  # ── spawn failure on dispatch schedules a retry ───────────────────────────

  test "a failed agent spawn during dispatch schedules a retry with an incremented attempt" do
    use_memory_tracker()

    # Cap the agent-dispatch Task.Supervisor at zero so start_child returns
    # {:error, :max_children}, forcing the spawn-failure retry fallback.
    {:ok, full_sup} = Task.Supervisor.start_link(max_children: 0)
    Application.put_env(:symphony_elixir, :agent_task_supervisor, full_sup)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :agent_task_supervisor)
      # Race-safe: on_exit runs after the test process (which the capped
      # supervisor is linked to) starts tearing down. :kill is a no-op on an
      # already-dead pid, avoiding the GenServer.stop "no process" exit.
      Process.exit(full_sup, :kill)
    end)

    pid = start_orchestrator(:SpawnFailureDispatch)

    iss = issue("iss-spawn-fail", "SF-1", state: "In Progress")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])

    token = seed_retry(pid, iss, %{worker_host: nil})
    send(pid, {:retry_issue, iss.id, token})

    # Spawn fails → a fresh retry is scheduled (attempt incremented to 2) and
    # the issue never enters `running`.
    state =
      wait_for_state(pid, fn s ->
        case s.retry_attempts[iss.id] do
          %{attempt: 2, error: err} -> err =~ "failed to spawn agent"
          _ -> false
        end
      end)

    refute Map.has_key?(state.running, iss.id)
  end

  # ── choose_issues happy dispatch (local) via run_poll_cycle ───────────────

  test "run_poll_cycle dispatches a fresh local candidate and records it as running" do
    use_memory_tracker()
    pid = start_orchestrator(:ChooseDispatchLocal)

    iss = issue("iss-fresh-dispatch", "FD-1", state: "In Progress")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])

    send(pid, :run_poll_cycle)

    # The dispatched AgentRunner task will fail/exit against the throwaway
    # workspace, but choose_issues + spawn_issue_on_worker_host run first and
    # register the issue in `running` (then it's later retried/cleaned up).
    state = wait_for_state(pid, fn s -> MapSet.member?(s.claimed, iss.id) end, 2_000)
    assert MapSet.member?(state.claimed, iss.id)
  end

  # ── worker_runtime_info with a nil value leaves the field untouched ───────

  # ── claude app-server pid as a binary string ──────────────────────────────

  # ── running_seconds with a missing started_at; integer_like parse failure ─

  test "codex token usage with a non-numeric string value is ignored" do
    use_memory_tracker()
    pid = start_orchestrator(:NonNumericTokens)

    iss = issue("iss-nonnumeric", "NN-1")
    seed_codex_running(pid, iss)

    send(
      pid,
      {:codex_worker_update, iss.id,
       %{
         event: :notification,
         timestamp: DateTime.utc_now(),
         payload: %{
           "method" => "thread/tokenUsage/updated",
           "params" => %{"tokenUsage" => %{"total" => %{"input_tokens" => "not-a-number"}}}
         }
       }}
    )

    state =
      wait_for_state(pid, fn s -> s.running[iss.id][:last_codex_event] == :notification end)

    assert state.running[iss.id].codex_input_tokens == 0
  end

  # ── reconcile_missing: id-less issue in the fetched list ──────────────────

  # ── log_missing_running_issue without an identifier ───────────────────────

  # ── refresh_running/blocked_issue_state with entries lacking :issue ────────

  # ── stall path: no activity timestamp → skipped; string-keyed mcp message ──

  test "a stalled entry whose mcp elicitation message uses an unwrapped string method is blocked" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "memory",
      tracker_api_token: nil,
      codex_stall_timeout_ms: 1
    )

    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [])

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
    end)

    pid = start_orchestrator(:StallUnwrappedMcp)

    iss = issue("iss-unwrapped-mcp", "UM-1", state: "In Progress")
    stale = DateTime.add(DateTime.utc_now(), -5, :second)

    entry = %{
      pid: dummy_worker(),
      ref: make_ref(),
      identifier: iss.identifier,
      issue: iss,
      session_id: nil,
      # Unwrapped %{"method" => ...} shape exercises codex_message_method/1's
      # third clause.
      last_codex_message: %{"method" => "mcpServer/elicitation/request"},
      last_codex_event: :notification,
      last_codex_timestamp: stale,
      started_at: stale
    }

    seed(pid, running: %{iss.id => entry}, claimed: MapSet.new([iss.id]))
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])

    send(pid, :run_poll_cycle)

    state = wait_for_state(pid, fn s -> Map.has_key?(s.blocked, iss.id) end)
    assert state.blocked[iss.id].error == "codex MCP elicitation requires operator input"
  end

  # ── completion outcome strings: input_required + unknown ──────────────────

  # ── issue_routable_to_worker? default clause (nil assigned_to_worker) ──────

  # ── cleanup_issue_workspace with a nil identifier (blocked terminal) ───────

  # ── snapshot of a blocked entry lacking an embedded issue ─────────────────

  # ── terminate_task :ok branch via a real supervised dispatch ──────────────

  # ── deterministic action side-effect crash (catch in spawn task) ──────────

  test "a deterministic action whose tracker round-trip crashes surfaces an :error result" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", tracker_api_token: nil)
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    # A non-list comments value makes find_workpad_comment's Enum.find raise,
    # which the spawn task's try/catch turns into {:error, {:task_crashed, ...}}.
    Application.put_env(:symphony_elixir, :memory_tracker_comments, %{"iss-crash" => "not-a-list"})

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
      Application.delete_env(:symphony_elixir, :memory_tracker_comments)
    end)

    pid = start_orchestrator(:DetActionCrash)

    iss = issue("iss-crash", "CR-1", state: "In Progress")
    ref = make_ref()

    # `:port_exit` is deterministic (counter advances) AND retryable under the
    # IDE-72 policy, so the retry below is actually scheduled; `:quota_exceeded`
    # would block on first failure and never reach the retry path.
    seed(pid,
      running: %{iss.id => running_entry(iss, ref: ref)},
      claimed: MapSet.new([iss.id]),
      deterministic_failures: %{
        iss.id => %{code: :port_exit, count: 2, notified_alert?: false, notified_escalation?: false}
      }
    )

    send(pid, {:DOWN, ref, :process, self(), {:agent_run_failed, :port_exit, :anything}})

    # The crash surfaces as an :error result → flags stay clear and a retry is
    # scheduled (IDE-73 retry contract preserved across the async hop).
    state =
      wait_for_state(
        pid,
        fn s ->
          match?(%{count: 3, notified_alert?: false}, s.deterministic_failures[iss.id]) and
            Map.has_key?(s.retry_attempts, iss.id)
        end,
        2_000
      )

    assert state.deterministic_failures[iss.id].count == 3
  end

  # ── stall reconcile disabled (timeout <= 0) ───────────────────────────────

  test "stall reconciliation is skipped entirely when the stall timeout is zero" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "memory",
      tracker_api_token: nil,
      codex_stall_timeout_ms: 0
    )

    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [])

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
    end)

    pid = start_orchestrator(:StallDisabled)

    iss = issue("iss-stall-disabled", "SD2-1", state: "In Progress")
    stale = DateTime.add(DateTime.utc_now(), -60, :second)
    entry = running_entry(iss, ref: make_ref(), started_at: stale) |> Map.put(:last_codex_timestamp, stale)

    seed(pid, running: %{iss.id => entry}, claimed: MapSet.new([iss.id]))
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end)
    # Stall disabled → the long-idle issue is left running untouched.
    assert Map.has_key?(state.running, iss.id)
  end

  # ── needs_input string completion outcome ─────────────────────────────────

  # ── codex_message_method with an unwrapped atom-key method ─────────────────

  # ── revalidate_issue_for_dispatch second clause (id-less issue) ───────────

  # ── maybe_dispatch: no available slots (false branch) ─────────────────────

  test "maybe_dispatch stops at the slot check when no agent slots are free" do
    use_memory_tracker(max_concurrent_agents: 1)
    pid = start_orchestrator(:NoSlotsDispatch)

    busy = issue("iss-busy-slot", "BS-1", state: "In Progress")
    candidate = issue("iss-waiting-slot", "WS-1", state: "In Progress")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [busy, candidate])

    # One running agent saturates the single slot; the candidate must not be
    # dispatched because available_slots/1 returns 0.
    seed(pid, running: %{busy.id => running_entry(busy, ref: make_ref())}, claimed: MapSet.new([busy.id]))

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end)
    refute Map.has_key?(state.running, candidate.id)
    refute MapSet.member?(state.claimed, candidate.id)
  end

  # ── terminate_running_issue nil branch (reconcile of a non-running id) ─────

  test "reconciling a terminal issue that is not in running releases its claim" do
    use_memory_tracker(tracker_terminal_states: ["Done"])
    pid = start_orchestrator(:TerminateNotRunning)

    # A real running issue keeps the running map non-empty so reconcile runs;
    # the by-ids fetch additionally returns a *terminal* issue whose id is NOT
    # in running, driving terminate_running_issue's nil branch.
    running_iss = issue("iss-still-running", "SR-1", state: "In Progress")
    extra_terminal = %Issue{id: "iss-extra-terminal", identifier: "XT-1", title: "x", state: "Done"}

    seed(pid,
      running: %{running_iss.id => running_entry(running_iss, ref: nil)},
      claimed: MapSet.new([running_iss.id, "iss-extra-terminal"])
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, [running_iss, extra_terminal]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> not MapSet.member?(s.claimed, "iss-extra-terminal") end)
    # The genuine running issue is untouched (still active); only the stray
    # terminal id's claim is released.
    assert Map.has_key?(state.running, running_iss.id)
  end

  # ── reconcile_blocked_issue_state non-Issue element ───────────────────────

  test "blocked reconciliation tolerates a non-Issue element in the fetched list" do
    use_memory_tracker()
    pid = start_orchestrator(:BlockedNonIssue)

    iss = issue("iss-blk-nonissue", "BNI2-1", state: "In Progress")

    blocked_entry = %{
      issue_id: iss.id,
      identifier: iss.identifier,
      issue: iss,
      worker_host: nil,
      error: "stuck",
      blocked_at: DateTime.utc_now()
    }

    seed(pid, blocked: %{iss.id => blocked_entry}, claimed: MapSet.new([iss.id]))

    # The by-ids refresh returns a non-Issue plus no matching Issue, so the
    # blocked id is treated as "missing" (released) and the junk element routes
    # through reconcile_blocked_issue_state's catch-all clause.
    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, [:junk]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> not Map.has_key?(s.blocked, iss.id) end)
    refute MapSet.member?(state.claimed, iss.id)
  end

  # ── stall reconcile tolerates a non-map running entry value ───────────────

  # ── choose_issues tolerates a non-Issue candidate ─────────────────────────

  test "a non-Issue candidate is sorted to the back and never dispatched" do
    use_memory_tracker()
    pid = start_orchestrator(:JunkCandidate)

    valid = issue("iss-valid-candidate", "VC-1", state: "In Progress")
    # The by-ids revalidation reads issue_entries/0, so the valid issue must be
    # present there for dispatch to proceed past the freshness check.
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [valid])

    # The junk element exercises sort_issues_for_dispatch's catch-all and
    # should_dispatch_issue?'s non-Issue clause.
    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [:not_an_issue, valid]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> MapSet.member?(s.claimed, valid.id) end, 2_000)
    # The valid issue is dispatched; the junk element is silently ignored.
    assert MapSet.member?(state.claimed, valid.id)
  end

  # ── issue_blocked_by_non_terminal? with a non-list blocked_by ─────────────

  # ── dependency_blocked + dependency_graph observability ───────────────────

  test "dependency_blocked records active issues held back by a non-terminal blocker" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyBlockedActive)

    blocker_ref = %{id: "iss-blocker", identifier: "BLK-1", state: "In Progress"}
    in_progress = issue("iss-ip-1", "IP-1", state: "In Progress", blocked_by: [blocker_ref])

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [in_progress]}
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, []}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> map_size(s.dependency_blocked) > 0 end, 2_000)

    assert Map.has_key?(state.dependency_blocked, in_progress.id)
    refute MapSet.member?(state.claimed, in_progress.id)
    refute Map.has_key?(state.running, in_progress.id)

    entry = state.dependency_blocked[in_progress.id]
    assert entry.identifier == "IP-1"
    assert entry.title =~ "IP-1"
    assert entry.blocked_by == [blocker_ref]
    assert %DateTime{} = entry.observed_at

    snapshot = GenServer.call(pid, :snapshot)
    assert [%{issue_id: "iss-ip-1", identifier: "IP-1"}] = snapshot.dependency_blocked
  end

  test "dependency_blocked excludes active issues whose blocker is already terminal" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyTerminalBlocker)

    blocker_ref = %{id: "iss-done", identifier: "DONE-1", state: "Done"}
    in_progress = issue("iss-ip-ok", "IP-OK", state: "In Progress", blocked_by: [blocker_ref])

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [in_progress]}
    )

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [in_progress])

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end, 2_000)

    assert state.dependency_blocked == %{}
  end

  test "dependency_graph groups a candidate's siblings under a parent container with manageability" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyGraphContainer)

    # An unmanaged sibling: `Backlog` is neither active nor terminal, so it is
    # not a dispatch candidate and the graph must explain what to change.
    sibling = %Issue{
      id: "iss-sibling",
      identifier: "SUB-2",
      title: "Sibling",
      state: "Backlog",
      state_type: "backlog",
      labels: [],
      parent_id: "parent-1"
    }

    # The managed child is held by a non-terminal blocker so the poll does not
    # dispatch it, but it stays a candidate (managed) and anchors the container.
    blocker_ref = %{id: "iss-blocker", identifier: "BLK-1", state: "In Progress"}

    managed_child = %Issue{
      id: "iss-child",
      identifier: "SUB-1",
      title: "Managed child",
      state: "In Progress",
      state_type: "started",
      labels: [],
      parent_id: "parent-1",
      blocked_by: [blocker_ref]
    }

    parent = %Issue{
      id: "parent-1",
      identifier: "UMB-1",
      title: "Umbrella",
      state: "In Progress",
      state_type: "started",
      has_children: true,
      children: [managed_child, sibling]
    }

    candidate = %{managed_child | parent: parent}

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [candidate]}
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, []}
    )

    send(pid, :run_poll_cycle)

    state =
      wait_for_state(
        pid,
        fn s -> Map.has_key?(s.dependency_graph, "parent-1") end,
        2_000
      )

    container = state.dependency_graph["parent-1"]
    assert container.kind == :container
    assert container.child_total == 2
    # Only the In Progress child is terminal-or-active... neither is terminal.
    assert container.child_done == 0

    child_node = state.dependency_graph["iss-child"]
    assert child_node.kind == :issue
    assert child_node.parent == "parent-1"
    assert child_node.managed == true
    assert child_node.requirements == []

    sibling_node = state.dependency_graph["iss-sibling"]
    assert sibling_node.kind == :issue
    assert sibling_node.parent == "parent-1"
    assert sibling_node.managed == false
    assert Enum.any?(sibling_node.requirements, &(&1 =~ "active state"))
  end

  test "dependency_graph omits an active parent assigned elsewhere with no managed children" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyGraphActiveParentAbsent)

    # The child is handled by another worker, so it is not a managed leaf and
    # cannot anchor the parent container.
    child = %Issue{
      id: "iss-elsewhere-child",
      identifier: "ELS-2",
      title: "Child handled elsewhere",
      state: "In Progress",
      state_type: "started",
      labels: [],
      parent_id: "parent-elsewhere",
      assigned_to_worker: false
    }

    # An active umbrella issue Linear's poll returns. It is a tracker, not a work
    # unit, and is assigned elsewhere; it must not anchor a container on its own.
    parent = %Issue{
      id: "parent-elsewhere",
      identifier: "ELS-1",
      title: "Active umbrella owned elsewhere",
      state: "In Progress",
      state_type: "started",
      has_children: true,
      children: [child],
      assigned_to_worker: false
    }

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [parent]}
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, []}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end, 2_000)

    refute Map.has_key?(state.dependency_graph, "parent-elsewhere")
    refute Map.has_key?(state.dependency_graph, "iss-elsewhere-child")
  end

  test "dependency_graph omits an active leaf that fails the assignee filter" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyGraphAssigneeAbsent)

    leaf = issue("iss-other-worker", "OTH-1", state: "In Progress", assigned_to_worker: false)

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [leaf]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end, 2_000)

    refute Map.has_key?(state.dependency_graph, "iss-other-worker")
  end

  test "dependency_graph omits an active leaf that fails the required-label filter" do
    use_memory_tracker(tracker_required_labels: ["agent"])
    pid = start_orchestrator(:DependencyGraphLabelAbsent)

    leaf = issue("iss-unlabeled", "LBL-1", state: "In Progress", labels: ["other"])

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [leaf]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end, 2_000)

    refute Map.has_key?(state.dependency_graph, "iss-unlabeled")
  end

  test "dependency_graph keeps an unmanaged blocker of a managed candidate visible" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyGraphUnmanagedBlocker)

    blocker_ref = %{id: "iss-unmanaged-blk", identifier: "UNM-1", state: "In Progress"}
    candidate = issue("iss-managed-cand", "MAN-1", state: "In Progress", blocked_by: [blocker_ref])

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [candidate]}
    )

    # The blocker is not managed by this instance; expansion cannot fetch it, so
    # it must still surface as a placeholder anchored by the managed candidate.
    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:error, :rate_limited}
    )

    send(pid, :run_poll_cycle)

    state =
      wait_for_state(
        pid,
        fn s -> Map.has_key?(s.dependency_graph, "iss-unmanaged-blk") end,
        2_000
      )

    blocker_node = state.dependency_graph["iss-unmanaged-blk"]
    assert blocker_node.placeholder == true
    assert blocker_node.identifier == "UNM-1"
    assert blocker_node.state == "In Progress"

    assert Map.has_key?(state.dependency_graph, "iss-managed-cand")
    assert Map.has_key?(state.dependency_blocked, "iss-managed-cand")
  end

  test "dependency_blocked self-heals when an upstream blocker flips terminal between polls" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencySelfHeal)

    open_blocker = %{id: "iss-blk-flip", identifier: "BLK-FLIP", state: "In Progress"}
    todo = issue("iss-todo-flip", "TODO-FLIP", state: "Todo", blocked_by: [open_blocker])

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [todo]}
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, []}
    )

    send(pid, :run_poll_cycle)
    wait_for_state(pid, fn s -> Map.has_key?(s.dependency_blocked, todo.id) end, 2_000)

    done_blocker = %{open_blocker | state: "Done"}
    healed = %{todo | blocked_by: [done_blocker]}

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [healed]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.dependency_blocked == %{} end, 2_000)
    assert state.dependency_blocked == %{}
  end

  test "running issue is paused when it gains a non-terminal blocker" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyBlocksRunning)

    open_blocker = %{id: "iss-blk-ip", identifier: "BLK-IP", state: "In Progress"}
    original = issue("iss-ip-running", "IP-RUN", state: "In Progress")
    blocked = %{original | blocked_by: [open_blocker]}
    worker = dummy_worker()

    seed(pid,
      running: %{original.id => running_entry(original, pid: worker, ref: make_ref())},
      claimed: MapSet.new([original.id])
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_issues,
      [blocked]
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> Map.has_key?(s.dependency_blocked, original.id) end, 2_000)

    refute Map.has_key?(state.running, original.id)
    refute MapSet.member?(state.claimed, original.id)
    refute Map.has_key?(state.retry_attempts, original.id)
    refute Map.has_key?(state.deterministic_failures, original.id)
    refute Process.alive?(worker)

    # The paused session is marked for a rebase-on-resume so that, once the
    # blocker lands and it is re-dispatched, it integrates the merged base
    # before continuing. The blocker ref (identifier + PR URL) is captured for
    # the directive; pr_url is nil here since the open_blocker carries none.
    assert %{blockers: [%{identifier: "BLK-IP", pr_url: nil}]} =
             Map.get(state.rebase_pending, original.id)
  end

  test "dependency-blocked running issue moved to review is restored to its active state" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyBlockedReviewRepair)

    open_blocker = %{id: "iss-blk-review", identifier: "BLK-REVIEW", state: "In Progress"}
    original = issue("iss-review-repair", "REPAIR-1", state: "In Progress")
    human_review = %{original | state: "Human Review", blocked_by: [open_blocker]}

    seed(pid,
      running: %{original.id => running_entry(original, ref: make_ref())},
      claimed: MapSet.new([original.id])
    )

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [human_review])

    send(pid, :run_poll_cycle)

    assert_receive {:memory_tracker_state_update, "iss-review-repair", "In Progress"}, 2_000

    state =
      wait_for_state(
        pid,
        fn s ->
          not Map.has_key?(s.running, original.id) and
            not MapSet.member?(s.claimed, original.id)
        end,
        2_000
      )

    refute Map.has_key?(state.retry_attempts, original.id)
  end

  test "dependency_blocked excludes issues already claimed or operator-blocked" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyAlreadyClaimed)

    blocker_ref = %{id: "iss-blk-claimed", identifier: "BLK-CL", state: "In Progress"}
    todo = issue("iss-todo-claim", "TODO-CLAIM", state: "Todo", blocked_by: [blocker_ref])

    seed(pid, claimed: MapSet.new([todo.id]))

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [todo]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end, 2_000)
    assert state.dependency_blocked == %{}
  end

  test "dependency_blocked still refreshes when all dispatch slots are taken" do
    use_memory_tracker(max_concurrent_agents: 1)
    pid = start_orchestrator(:DependencyAtCap)

    running = issue("iss-running-cap", "RUN-CAP", state: "In Progress")

    seed(pid,
      running: %{running.id => running_entry(running, ref: make_ref())},
      claimed: MapSet.new([running.id])
    )

    blocker_ref = %{id: "iss-blk-cap", identifier: "BLK-CAP", state: "In Progress"}
    todo = issue("iss-todo-cap", "TODO-CAP", state: "Todo", blocked_by: [blocker_ref])

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [todo]}
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, [running]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> Map.has_key?(s.dependency_blocked, todo.id) end, 2_000)

    assert Map.has_key?(state.dependency_blocked, todo.id)
    assert map_size(state.running) == 1
  end

  test "dependency_blocked keeps last-known-good when the candidate fetch fails" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyLastKnownGood)

    blocker_ref = %{id: "iss-blk-lg", identifier: "BLK-LG", state: "In Progress"}

    seed(pid,
      dependency_blocked: %{
        "iss-todo-lg" => %{
          identifier: "TODO-LG",
          title: "stale entry",
          state: "Todo",
          blocked_by: [blocker_ref],
          observed_at: DateTime.utc_now()
        }
      }
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:error, :rate_limited}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end, 2_000)
    assert Map.has_key?(state.dependency_blocked, "iss-todo-lg")
  end

  test "dependency_blocked observed_at is stable across consecutive polls" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyStableObservedAt)

    blocker_ref = %{id: "iss-blk-stable", identifier: "BLK-S", state: "In Progress"}
    todo = issue("iss-todo-stable", "TODO-S", state: "Todo", blocked_by: [blocker_ref])

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [todo]}
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, []}
    )

    send(pid, :run_poll_cycle)
    first = wait_for_state(pid, fn s -> Map.has_key?(s.dependency_blocked, todo.id) end, 2_000)
    initial_observed_at = first.dependency_blocked[todo.id].observed_at

    send(pid, :run_poll_cycle)
    Process.sleep(20)
    send(pid, :run_poll_cycle)
    second = wait_for_state(pid, fn s -> s.poll_check_in_progress == false end, 2_000)

    assert second.dependency_blocked[todo.id].observed_at == initial_observed_at
  end

  test "dependency_graph expands transitive blockers via fetch_issue_states_by_ids" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyGraphExpansion)

    blocker_b_ref = %{id: "iss-b", identifier: "B-1", state: "In Progress"}
    blocker_c_ref = %{id: "iss-c", identifier: "C-1", state: "Done"}
    issue_a = issue("iss-a", "A-1", state: "Todo", blocked_by: [blocker_b_ref])
    issue_b = issue("iss-b", "B-1", state: "In Progress", blocked_by: [blocker_c_ref])
    issue_c = issue("iss-c", "C-1", state: "Done")

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [issue_a, issue_b]}
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, [issue_c]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> Map.has_key?(s.dependency_graph, "iss-c") end, 2_000)

    assert map_size(state.dependency_graph) == 3
    assert state.dependency_graph["iss-a"].placeholder == false
    assert state.dependency_graph["iss-b"].placeholder == false
    assert state.dependency_graph["iss-c"].placeholder == false
    assert state.dependency_graph["iss-c"].identifier == "C-1"
  end

  test "dependency_graph synthesizes a placeholder when expansion fetch errors" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyGraphFetchError)

    blocker_b_ref = %{id: "iss-b-err", identifier: "B-ERR", state: "In Progress"}
    blocker_c_ref = %{id: "iss-c-err", identifier: "C-ERR", state: "In Progress"}
    issue_a = issue("iss-a-err", "A-ERR", state: "Todo", blocked_by: [blocker_b_ref])
    issue_b = issue("iss-b-err", "B-ERR", state: "In Progress", blocked_by: [blocker_c_ref])

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [issue_a, issue_b]}
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:error, :rate_limited}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> Map.has_key?(s.dependency_graph, "iss-c-err") end, 2_000)

    placeholder = state.dependency_graph["iss-c-err"]
    assert placeholder.placeholder == true
    assert placeholder.identifier == "C-ERR"
    assert placeholder.state == "In Progress"
    assert placeholder.title == nil
  end

  test "dependency_graph expansion terminates on cycles" do
    use_memory_tracker()
    pid = start_orchestrator(:DependencyGraphCycle)

    a_ref = %{id: "iss-cycle-a", identifier: "CYC-A", state: "Todo"}
    b_ref = %{id: "iss-cycle-b", identifier: "CYC-B", state: "Todo"}
    issue_a = issue("iss-cycle-a", "CYC-A", state: "Todo", blocked_by: [b_ref])
    issue_b = issue("iss-cycle-b", "CYC-B", state: "Todo", blocked_by: [a_ref])

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_candidate_issues_response,
      {:ok, [issue_a, issue_b]}
    )

    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, [issue_a, issue_b]}
    )

    send(pid, :run_poll_cycle)
    state = wait_for_state(pid, fn s -> map_size(s.dependency_graph) >= 2 end, 2_000)

    assert Map.has_key?(state.dependency_graph, "iss-cycle-a")
    assert Map.has_key?(state.dependency_graph, "iss-cycle-b")
  end

  # ── non-destructive cutoff: preserve uncommitted work (IDE-189) ───────────

  # A real git workspace with one committed file plus a brand-new *untracked*
  # file — exactly the IDE-189 shape (the stranded work was a new file). Returns
  # the absolute workspace path.
  defp dirty_workspace! do
    dir = Path.join(System.tmp_dir!(), "symphony-orch-preserve-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir, stderr_to_stdout: true)
    {_, 0} = System.cmd("git", ["config", "user.email", "t@example.com"], cd: dir)
    {_, 0} = System.cmd("git", ["config", "user.name", "T"], cd: dir)
    File.write!(Path.join(dir, "tracked.txt"), "v1\n")
    {_, 0} = System.cmd("git", ["add", "tracked.txt"], cd: dir)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "init"], cd: dir)
    # Untracked new work that a stash-based snapshot would silently lose.
    File.write!(Path.join(dir, "new_work.txt"), "stranded\n")

    dir
  end

  defp git_out(dir, args) do
    {out, _status} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  test "max_turns_reached DOWN preserves the dirty workspace to a WIP ref (IDE-189)" do
    use_memory_tracker()
    pid = start_orchestrator(:PreserveMaxTurns)

    workspace = dirty_workspace!()
    iss = issue("iss-preserve-mt", "PRES-1", state: "In Progress")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [iss])

    ref = make_ref()

    seed(pid,
      running: %{iss.id => running_entry(iss, ref: ref, workspace_path: workspace)},
      claimed: MapSet.new([iss.id])
    )

    send(pid, {:DOWN, ref, :process, self(), {:agent_run_failed, :max_turns_reached, :max_turns_reached}})

    # The retry is scheduled only after preservation has run synchronously.
    wait_for_state(pid, fn s -> Map.has_key?(s.retry_attempts, iss.id) end, 2_000)

    # Work preserved to a durable ref pointing at a commit that contains the
    # untracked file, and the working tree is left untouched (non-destructive).
    wip_sha = git_out(workspace, ["rev-parse", "refs/symphony/wip/pres-1"])
    assert wip_sha =~ ~r/^[0-9a-f]{40}$/
    assert git_out(workspace, ["ls-tree", "-r", "--name-only", wip_sha]) =~ "new_work.txt"
    refute git_out(workspace, ["status", "--porcelain"]) == ""
  end

  test "non-active stop preserves work without deleting the workspace (IDE-189 regression)" do
    use_memory_tracker()
    pid = start_orchestrator(:PreserveNonActive)

    workspace = dirty_workspace!()
    iss = issue("iss-preserve-na", "PRES-2", state: "In Progress")

    seed(pid,
      running: %{iss.id => running_entry(iss, ref: make_ref(), workspace_path: workspace)},
      claimed: MapSet.new([iss.id])
    )

    # Issue refreshes to a non-active, non-terminal state: the agent is stopped
    # but the workspace is kept (cleanup_workspace=false) — the exact case where
    # IDE-189 lost the work. Preservation must still capture it first.
    Application.put_env(
      :symphony_elixir,
      :memory_tracker_fetch_issue_states_by_ids_response,
      {:ok, [%{iss | state: "Backlog"}]}
    )

    send(pid, :run_poll_cycle)
    wait_for_state(pid, fn s -> not Map.has_key?(s.running, iss.id) end, 2_000)

    # Workspace still on disk and dirty, with the WIP ref capturing the work.
    assert File.dir?(workspace)
    wip_sha = git_out(workspace, ["rev-parse", "refs/symphony/wip/pres-2"])
    assert wip_sha =~ ~r/^[0-9a-f]{40}$/
    assert git_out(workspace, ["ls-tree", "-r", "--name-only", wip_sha]) =~ "new_work.txt"
    refute git_out(workspace, ["status", "--porcelain"]) == ""
  end

  # ── continuation context (re-run prompt facts) ────────────────────────
  # An agent re-run otherwise burns 5-10 tool calls re-deriving the PR URL and
  # workpad comment id (docs/investigations/claude-session-token-optimization.md,
  # finding 5). The orchestrator caches what it already knows and hands it to
  # AgentRunner at dispatch.

  test "handle_cast {:note_workpad_comment, ...} stores the comment id per issue" do
    {:noreply, state} =
      Orchestrator.handle_cast(
        {:note_workpad_comment, "iss-wc", "comment-9"},
        %Orchestrator.State{}
      )

    assert state.workpad_comments == %{"iss-wc" => "comment-9"}
  end

  test "continuation context is nil on the first run when Symphony knows nothing" do
    assert Orchestrator.continuation_context_for_test(
             %Orchestrator.State{},
             issue("iss-first", "CONT-1")
           ) == nil
  end

  test "continuation context still hands over a known PR URL on a fresh episode" do
    # Live gap found in the IDE-278 smoke test: the agent moves the issue to
    # Human Review (episode closes, run counter resets), then a human moves it
    # to Merging — the land run counted as run #1 and got no facts, even
    # though the PR URL is poll-fresh from the issue's attachments. Any known
    # fact must be handed over regardless of episode boundaries.
    iss = %{issue("iss-fresh", "CONT-3") | pr_url: "https://github.com/acme/repo/pull/9"}

    assert %{
             run_number: 1,
             pr_url: "https://github.com/acme/repo/pull/9",
             workpad_comment_id: nil
           } = Orchestrator.continuation_context_for_test(%Orchestrator.State{}, iss)
  end

  test "continuation context carries run number, pr_url and workpad comment id on a re-run" do
    state = %Orchestrator.State{
      session_counts: %{"iss-rerun" => %{generation: 0, count: 2}},
      workpad_comments: %{"iss-rerun" => "comment-9"}
    }

    iss = %{issue("iss-rerun", "CONT-2") | pr_url: "https://github.com/acme/repo/pull/7"}

    assert %{
             run_number: 3,
             pr_url: "https://github.com/acme/repo/pull/7",
             workpad_comment_id: "comment-9"
           } = Orchestrator.continuation_context_for_test(state, iss)
  end

  test "closing a session episode drops the cached workpad comment id" do
    state = %Orchestrator.State{
      session_counts: %{"iss-close" => %{generation: 0, count: 1}},
      workpad_comments: %{"iss-close" => "comment-9", "iss-other" => "comment-1"}
    }

    closed = Orchestrator.close_session_episode_for_test(state, "iss-close")

    assert closed.workpad_comments == %{"iss-other" => "comment-1"}
    assert %{generation: 1, count: 0} = closed.session_counts["iss-close"]
  end
end
