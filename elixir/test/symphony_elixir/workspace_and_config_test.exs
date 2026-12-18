defmodule SymphonyElixir.WorkspaceAndConfigTest do
  use SymphonyElixir.TestSupport
  alias Ecto.Changeset
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Config.Schema.{Codex, StringOrMap}
  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.Linear.Pagination
  alias SymphonyElixir.Linear.RateLimit

  # Shared by the after_create-hook-bootstrap test and the skills-provisioning
  # tests below: initializes `path` as a git repo, writes `files`
  # (`%{relative_path => content}`), and commits them all.
  defp init_git_repo!(path, files) do
    File.mkdir_p!(path)

    Enum.each(files, fn {relative_path, content} ->
      full_path = Path.join(path, relative_path)
      File.mkdir_p!(Path.dirname(full_path))
      File.write!(full_path, content)
    end)

    System.cmd("git", ["-C", path, "init", "-b", "main"])
    System.cmd("git", ["-C", path, "config", "user.name", "Test User"])
    System.cmd("git", ["-C", path, "config", "user.email", "test@example.com"])
    System.cmd("git", ["-C", path, "add" | Map.keys(files)])
    System.cmd("git", ["-C", path, "commit", "-m", "initial"])
  end

  test "claude quota config defaults to disabled and validates opt-in values" do
    assert {:ok, settings} =
             Schema.parse(%{
               "tracker" => %{"kind" => "memory"},
               "agent" => %{
                 "kind" => "claude",
                 "claude" => %{
                   "quota" => %{
                     "enabled" => true,
                     "refresh_ms" => 15_000,
                     "stale_after_ms" => 45_000,
                     "dispatch_pause_percent" => 90
                   }
                 }
               }
             })

    assert settings.agent.claude.quota.enabled == true
    assert settings.agent.claude.quota.refresh_ms == 15_000
    assert settings.agent.claude.quota.stale_after_ms == 45_000
    assert settings.agent.claude.quota.dispatch_pause_percent == 90.0
    assert settings.agent.claude.quota.token_source == "credentials_file"

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{
               "agent" => %{
                 "claude" => %{
                   "quota" => %{"dispatch_pause_percent" => 101}
                 }
               }
             })

    assert message =~ "agent.claude.quota.dispatch_pause_percent"
  end

  test "claude quota token_source accepts claude_cli_refresh with CLI-refresh defaults" do
    assert {:ok, settings} =
             Schema.parse(%{
               "tracker" => %{"kind" => "memory"},
               "agent" => %{
                 "kind" => "claude",
                 "claude" => %{"quota" => %{"token_source" => "claude_cli_refresh"}}
               }
             })

    quota = settings.agent.claude.quota
    assert quota.token_source == "claude_cli_refresh"
    assert quota.cli_refresh_command == "claude -p /exit"
    assert quota.cli_refresh_margin_ms == 300_000

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{"agent" => %{"claude" => %{"quota" => %{"token_source" => "carrier_pigeon"}}}})

    assert message =~ "agent.claude.quota.token_source"
  end

  test "codex quota config defaults to disabled and mirrors onto agent.codex" do
    assert {:ok, settings} =
             Schema.parse(%{
               "tracker" => %{"kind" => "memory"},
               "codex" => %{
                 "quota" => %{
                   "enabled" => true,
                   "stale_after_ms" => 30_000,
                   "dispatch_pause_percent" => 80
                 }
               }
             })

    # Canonical top-level codex block carries the quota...
    assert settings.codex.quota.enabled == true
    assert settings.codex.quota.stale_after_ms == 30_000
    assert settings.codex.quota.dispatch_pause_percent == 80.0
    # ...and the legacy alias keeps agent.codex in sync.
    assert settings.agent.codex.quota.dispatch_pause_percent == 80.0

    # Default (unset) quota is a disabled struct, not nil.
    assert {:ok, defaults} = Schema.parse(%{"tracker" => %{"kind" => "memory"}})
    assert defaults.codex.quota.enabled == false
    assert defaults.codex.quota.dispatch_pause_percent == 95.0

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{
               "codex" => %{"quota" => %{"dispatch_pause_percent" => -1}}
             })

    assert message =~ "codex.quota.dispatch_pause_percent"
  end

  test "schema accepts the prompt-shaping repo.gate_command / repo.worker_notes and defaults them to nil" do
    assert {:ok, settings} =
             Schema.parse(%{
               repo: %{
                 url: "git@github.com:org/repo.git",
                 gate_command: "cd elixir && make all",
                 worker_notes: "no Swift here\nsecond line"
               }
             })

    assert settings.repo.gate_command == "cd elixir && make all"
    assert settings.repo.worker_notes == "no Swift here\nsecond line"

    assert {:ok, defaulted} = Schema.parse(%{repo: %{url: "git@github.com:org/repo.git"}})
    assert defaulted.repo.gate_command == nil
    assert defaulted.repo.worker_notes == nil
  end

  test "schema accepts repo.delegation_mode package|workflow, defaults it to nil and rejects other values" do
    for mode <- ["package", "workflow"] do
      assert {:ok, settings} =
               Schema.parse(%{repo: %{url: "git@github.com:org/repo.git", delegation_mode: mode}})

      assert settings.repo.delegation_mode == mode
    end

    assert {:ok, defaulted} = Schema.parse(%{repo: %{url: "git@github.com:org/repo.git"}})
    assert defaulted.repo.delegation_mode == nil

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{repo: %{url: "git@github.com:org/repo.git", delegation_mode: "swarm"}})

    assert message =~ "repo.delegation_mode"
  end

  test "schema parses repo.base_branch and defaults it to nil" do
    assert {:ok, settings} =
             Schema.parse(%{repo: %{url: "git@github.com:org/repo.git", base_branch: "develop"}})

    assert settings.repo.base_branch == "develop"

    assert {:ok, defaulted} = Schema.parse(%{repo: %{url: "git@github.com:org/repo.git"}})
    assert defaulted.repo.base_branch == nil
  end

  test "workspace bootstrap can be implemented in after_create hook" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-hook-bootstrap-#{System.unique_integer([:positive])}"
      )

    try do
      template_repo = Path.join(test_root, "source")
      workspace_root = Path.join(test_root, "workspaces")

      init_git_repo!(template_repo, %{
        "README.md" => "hook clone\n",
        "keep/file.txt" => "keep me"
      })

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_after_create: "git clone --depth 1 #{template_repo} ."
      )

      assert {:ok, workspace} = Workspace.create_for_issue("S-1")
      assert File.exists?(Path.join(workspace, ".git"))
      assert File.read!(Path.join(workspace, "README.md")) == "hook clone\n"
      assert File.read!(Path.join([workspace, "keep", "file.txt"])) == "keep me"
    after
      File.rm_rf(test_root)
    end
  end

  test "workspace path is deterministic per issue identifier" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-deterministic-#{System.unique_integer([:positive])}"
      )

    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

    assert {:ok, first_workspace} = Workspace.create_for_issue("MT/Det")
    assert {:ok, second_workspace} = Workspace.create_for_issue("MT/Det")

    assert first_workspace == second_workspace
    assert Path.basename(first_workspace) == "MT_Det"
  end

  test "workspace reuses existing issue directory without deleting local changes" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-reuse-#{System.unique_integer([:positive])}"
      )

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_after_create: "echo first > README.md"
      )

      assert {:ok, first_workspace} = Workspace.create_for_issue("MT-REUSE")

      File.write!(Path.join(first_workspace, "README.md"), "changed\n")
      File.write!(Path.join(first_workspace, "local-progress.txt"), "in progress\n")
      File.mkdir_p!(Path.join(first_workspace, "deps"))
      File.mkdir_p!(Path.join(first_workspace, "_build"))
      File.mkdir_p!(Path.join(first_workspace, "tmp"))
      File.write!(Path.join([first_workspace, "deps", "cache.txt"]), "cached deps\n")
      File.write!(Path.join([first_workspace, "_build", "artifact.txt"]), "compiled artifact\n")
      File.write!(Path.join([first_workspace, "tmp", "scratch.txt"]), "remove me\n")

      assert {:ok, second_workspace} = Workspace.create_for_issue("MT-REUSE")
      assert second_workspace == first_workspace
      assert File.read!(Path.join(second_workspace, "README.md")) == "changed\n"
      assert File.read!(Path.join(second_workspace, "local-progress.txt")) == "in progress\n"
      assert File.read!(Path.join([second_workspace, "deps", "cache.txt"])) == "cached deps\n"
      assert File.read!(Path.join([second_workspace, "_build", "artifact.txt"])) == "compiled artifact\n"
      assert File.read!(Path.join([second_workspace, "tmp", "scratch.txt"])) == "remove me\n"
    after
      File.rm_rf(workspace_root)
    end
  end

  test "workspace bootstraps stale empty issue directory when after_create is configured" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-empty-bootstrap-#{System.unique_integer([:positive])}"
      )

    try do
      stale_workspace = Path.join(workspace_root, "MT-EMPTY")
      File.mkdir_p!(stale_workspace)

      # Workspace.create_for_issue returns a symlink-resolved path, so compare
      # against the canonicalized root (e.g. macOS /tmp -> /private/tmp).
      {:ok, canonical_root} = SymphonyElixir.PathSafety.canonicalize(workspace_root)
      canonical_stale = Path.join(canonical_root, "MT-EMPTY")

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_after_create: "echo bootstrapped > README.md"
      )

      assert {:ok, workspace} = Workspace.create_for_issue("MT-EMPTY")
      assert workspace == canonical_stale
      assert File.read!(Path.join(workspace, "README.md")) == "bootstrapped\n"
    after
      File.rm_rf(workspace_root)
    end
  end

  test "workspace replaces stale non-directory paths" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-stale-path-#{System.unique_integer([:positive])}"
      )

    try do
      stale_workspace = Path.join(workspace_root, "MT-STALE")
      File.mkdir_p!(workspace_root)
      File.write!(stale_workspace, "old state\n")

      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

      assert {:ok, canonical_workspace} = SymphonyElixir.PathSafety.canonicalize(stale_workspace)
      assert {:ok, workspace} = Workspace.create_for_issue("MT-STALE")
      assert workspace == canonical_workspace
      assert File.dir?(workspace)
    after
      File.rm_rf(workspace_root)
    end
  end

  test "workspace rejects symlink escapes under the configured root" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-symlink-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      outside_root = Path.join(test_root, "outside")
      symlink_path = Path.join(workspace_root, "MT-SYM")

      File.mkdir_p!(workspace_root)
      File.mkdir_p!(outside_root)
      File.ln_s!(outside_root, symlink_path)

      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

      assert {:ok, canonical_outside_root} = SymphonyElixir.PathSafety.canonicalize(outside_root)
      assert {:ok, canonical_workspace_root} = SymphonyElixir.PathSafety.canonicalize(workspace_root)

      assert {:error, {:workspace_outside_root, ^canonical_outside_root, ^canonical_workspace_root}} =
               Workspace.create_for_issue("MT-SYM")
    after
      File.rm_rf(test_root)
    end
  end

  test "workspace rejects dot-only issue identifiers on worker hosts without invoking ssh" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-dotdot-#{System.unique_integer([:positive])}"
      )

    previous_path = System.get_env("PATH")
    previous_trace = System.get_env("SYMP_TEST_SSH_TRACE")

    on_exit(fn ->
      restore_env("PATH", previous_path)
      restore_env("SYMP_TEST_SSH_TRACE", previous_trace)
    end)

    try do
      trace_file = Path.join(test_root, "ssh.trace")
      fake_ssh = Path.join(test_root, "ssh")

      File.mkdir_p!(test_root)
      System.put_env("SYMP_TEST_SSH_TRACE", trace_file)
      System.put_env("PATH", test_root <> ":" <> (previous_path || ""))

      # This fake ssh would happily "succeed" at anything asked of it — the
      # point of the test is that it must never be invoked at all for a
      # dot-only identifier, because that would mean Symphony constructed a
      # remote `rm -rf`/`mkdir` command against a path outside the configured
      # workspace root (e.g. `<root>/..`).
      File.write!(fake_ssh, """
      #!/bin/sh
      trace_file="${SYMP_TEST_SSH_TRACE:-/tmp/symphony-fake-ssh.trace}"
      printf 'ARGV:%s\\n' "$*" >> "$trace_file"
      printf '%s\\t%s\\t%s\\n' '__SYMPHONY_WORKSPACE__' '1' '/remote/home/.symphony-remote-workspaces/UNSAFE'
      exit 0
      """)

      File.chmod!(fake_ssh, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: "/remote/home/.symphony-remote-workspaces",
        worker_ssh_hosts: ["worker-01:2200"]
      )

      for identifier <- ["..", "."] do
        assert {:error, {:unsafe_workspace_identifier, _safe_id}} =
                 Workspace.create_for_issue(identifier, "worker-01:2200")
      end

      refute File.exists?(trace_file),
             "expected no ssh command to be constructed for a dot-only identifier, but ssh was invoked"
    after
      File.rm_rf(test_root)
    end
  end

  test "workspace canonicalizes symlinked workspace roots before creating issue directories" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-root-symlink-#{System.unique_integer([:positive])}"
      )

    try do
      actual_root = Path.join(test_root, "actual-workspaces")
      linked_root = Path.join(test_root, "linked-workspaces")

      File.mkdir_p!(actual_root)
      File.ln_s!(actual_root, linked_root)

      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: linked_root)

      assert {:ok, canonical_workspace} =
               SymphonyElixir.PathSafety.canonicalize(Path.join(actual_root, "MT-LINK"))

      assert {:ok, workspace} = Workspace.create_for_issue("MT-LINK")
      assert workspace == canonical_workspace
      assert File.dir?(workspace)
    after
      File.rm_rf(test_root)
    end
  end

  test "workspace remove rejects the workspace root itself with a distinct error" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-root-remove-#{System.unique_integer([:positive])}"
      )

    try do
      File.mkdir_p!(workspace_root)
      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

      assert {:ok, canonical_workspace_root} =
               SymphonyElixir.PathSafety.canonicalize(workspace_root)

      assert {:error, {:workspace_equals_root, ^canonical_workspace_root, ^canonical_workspace_root}, ""} =
               Workspace.remove(workspace_root)
    after
      File.rm_rf(workspace_root)
    end
  end

  test "workspace surfaces after_create hook failures" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-hook-failure-#{System.unique_integer([:positive])}"
      )

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_after_create: "echo nope && exit 17"
      )

      assert {:error, {:workspace_hook_failed, "after_create", 17, _output}} =
               Workspace.create_for_issue("MT-FAIL")

      refute File.exists?(Path.join(workspace_root, "MT-FAIL"))
    after
      File.rm_rf(workspace_root)
    end
  end

  test "workspace surfaces after_create hook timeouts" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-hook-timeout-#{System.unique_integer([:positive])}"
      )

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_timeout_ms: 10,
        hook_after_create: "sleep 1"
      )

      assert {:error, {:workspace_hook_timeout, "after_create", 10}} =
               Workspace.create_for_issue("MT-TIMEOUT")

      refute File.exists?(Path.join(workspace_root, "MT-TIMEOUT"))
    after
      File.rm_rf(workspace_root)
    end
  end

  test "after_create hook timeout kills the hook's child processes" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-hook-kill-#{System.unique_integer([:positive])}"
      )

    marker = workspace_root <> "-late-write"

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_timeout_ms: 200,
        # A background child (like the `git clone` that outlived a timed-out
        # hook) writes after the deadline unless the whole group is killed.
        hook_after_create: "(sleep 1; touch '#{marker}') & sleep 1; touch '#{marker}'"
      )

      assert {:error, {:workspace_hook_timeout, "after_create", 200}} =
               Workspace.create_for_issue("MT-HOOK-KILL")

      Process.sleep(1_500)

      refute File.exists?(marker)
      refute File.exists?(Path.join(workspace_root, "MT-HOOK-KILL"))
    after
      File.rm_rf(workspace_root)
      File.rm(marker)
    end
  end

  test "workspace creates an empty directory when no bootstrap hook is configured" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-workspace-empty-#{System.unique_integer([:positive])}"
      )

    try do
      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

      workspace = Path.join(workspace_root, "MT-608")
      assert {:ok, canonical_workspace} = SymphonyElixir.PathSafety.canonicalize(workspace)

      assert {:ok, ^canonical_workspace} = Workspace.create_for_issue("MT-608")
      assert File.dir?(workspace)
      assert {:ok, []} = File.ls(workspace)
    after
      File.rm_rf(workspace_root)
    end
  end

  test "workspace removes all workspaces for a closed issue identifier" do
    workspace_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-issue-workspace-cleanup-#{System.unique_integer([:positive])}"
      )

    try do
      target_workspace = Path.join(workspace_root, "S_1")
      untouched_workspace = Path.join(workspace_root, "OTHER-#{System.unique_integer([:positive])}")

      File.mkdir_p!(target_workspace)
      File.mkdir_p!(untouched_workspace)
      File.write!(Path.join(target_workspace, "marker.txt"), "stale")
      File.write!(Path.join(untouched_workspace, "marker.txt"), "keep")

      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

      assert :ok = Workspace.remove_issue_workspaces("S_1")
      refute File.exists?(target_workspace)
      assert File.exists?(untouched_workspace)
    after
      File.rm_rf(workspace_root)
    end
  end

  test "workspace cleanup handles missing workspace root" do
    missing_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-missing-workspaces-#{System.unique_integer([:positive])}"
      )

    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: missing_root)

    assert :ok = Workspace.remove_issue_workspaces("S-2")
  end

  test "workspace cleanup ignores non-binary identifier" do
    assert :ok = Workspace.remove_issue_workspaces(nil)
  end

  test "linear issue helpers" do
    issue = %Issue{
      id: "abc",
      labels: ["frontend", "infra"],
      assigned_to_worker: false
    }

    assert Issue.label_names(issue) == ["frontend", "infra"]
    assert issue.labels == ["frontend", "infra"]
    refute issue.assigned_to_worker
  end

  test "linear client normalizes blockers from inverse relations" do
    raw_issue = %{
      "id" => "issue-1",
      "identifier" => "MT-1",
      "title" => "Blocked todo",
      "description" => "Needs dependency",
      "priority" => 2,
      "state" => %{"name" => "Todo"},
      "branchName" => "mt-1",
      "url" => "https://example.org/issues/MT-1",
      "assignee" => %{
        "id" => "user-1"
      },
      "labels" => %{"nodes" => [%{"name" => "Backend"}]},
      "inverseRelations" => %{
        "nodes" => [
          %{
            "type" => "blocks",
            "issue" => %{
              "id" => "issue-2",
              "identifier" => "MT-2",
              "state" => %{"name" => "In Progress"}
            }
          },
          %{
            "type" => "relatesTo",
            "issue" => %{
              "id" => "issue-3",
              "identifier" => "MT-3",
              "state" => %{"name" => "Done"}
            }
          }
        ]
      },
      "createdAt" => "2026-01-01T00:00:00Z",
      "updatedAt" => "2026-01-02T00:00:00Z"
    }

    issue = Client.normalize_issue_for_test(raw_issue, "user-1")

    assert issue.blocked_by == [
             %{id: "issue-2", identifier: "MT-2", state: "In Progress", pr_url: nil, relation: "blocks"}
           ]

    assert issue.labels == ["backend"]
    assert issue.priority == 2
    assert issue.state == "Todo"
    assert issue.assignee_id == "user-1"
    assert issue.assigned_to_worker
    refute issue.has_children
  end

  test "linear client flags issues that have sub-issues as parents" do
    raw_issue = %{
      "id" => "parent-1",
      "identifier" => "MT-100",
      "title" => "Umbrella refactor",
      "state" => %{"name" => "Todo"},
      "children" => %{"nodes" => [%{"id" => "child-1"}]}
    }

    issue = Client.normalize_issue_for_test(raw_issue, "user-1")

    assert issue.has_children
  end

  test "linear client treats issues without sub-issues as non-parents" do
    raw_issue = %{
      "id" => "leaf-1",
      "identifier" => "MT-101",
      "title" => "Leaf task",
      "state" => %{"name" => "Todo"},
      "children" => %{"nodes" => []}
    }

    issue = Client.normalize_issue_for_test(raw_issue, "user-1")

    refute issue.has_children
  end

  test "linear client marks explicitly unassigned issues as not routed to worker" do
    raw_issue = %{
      "id" => "issue-99",
      "identifier" => "MT-99",
      "title" => "Someone else's task",
      "state" => %{"name" => "Todo"},
      "assignee" => %{
        "id" => "user-2"
      }
    }

    issue = Client.normalize_issue_for_test(raw_issue, "user-1")

    refute issue.assigned_to_worker
  end

  test "linear client pagination merge helper preserves issue ordering" do
    issue_page_1 = [
      %Issue{id: "issue-1", identifier: "MT-1"},
      %Issue{id: "issue-2", identifier: "MT-2"}
    ]

    issue_page_2 = [
      %Issue{id: "issue-3", identifier: "MT-3"}
    ]

    merged = Client.merge_issue_pages_for_test([issue_page_1, issue_page_2])

    assert Enum.map(merged, & &1.identifier) == ["MT-1", "MT-2", "MT-3"]
  end

  test "linear client paginates issue state fetches by id beyond one page" do
    issue_ids = Enum.map(1..55, &"issue-#{&1}")
    first_batch_ids = Enum.take(issue_ids, 50)
    second_batch_ids = Enum.drop(issue_ids, 50)

    raw_issue = fn issue_id ->
      suffix = String.replace_prefix(issue_id, "issue-", "")

      %{
        "id" => issue_id,
        "identifier" => "MT-#{suffix}",
        "title" => "Issue #{suffix}",
        "description" => "Description #{suffix}",
        "state" => %{"name" => "In Progress"},
        "labels" => %{"nodes" => []},
        "inverseRelations" => %{"nodes" => []}
      }
    end

    graphql_fun = fn query, variables ->
      send(self(), {:fetch_issue_states_page, query, variables})

      body = %{
        "data" => %{
          "issues" => %{
            "nodes" => Enum.map(variables.ids, raw_issue)
          }
        }
      }

      {:ok, body}
    end

    assert {:ok, issues} = Client.fetch_issue_states_by_ids_for_test(issue_ids, graphql_fun)

    assert Enum.map(issues, & &1.id) == issue_ids

    assert_receive {:fetch_issue_states_page, query, %{ids: ^first_batch_ids, first: 50, relationFirst: 50}}
    assert query =~ "SymphonyLinearIssuesById"

    assert_receive {:fetch_issue_states_page, ^query, %{ids: ^second_batch_ids, first: 5, relationFirst: 50}}
  end

  test "linear client looks up issues by identifier with one number-filtered query per 50 identifiers" do
    parent = self()

    # 120 real identifiers, two names that are not issue identifiers, and a
    # duplicate. Linear matches by number, so it may also return a same-number
    # issue from another team (OTHER-7); only exact identifiers are kept.
    identifiers = Enum.map(1..120, &"IDE-#{&1}") ++ [".cache", "notes", "IDE-7"]

    graphql_fun = fn query, variables ->
      send(parent, {:by_identifier_call, query, variables})

      nodes =
        Enum.flat_map(variables.numbers, fn
          7 ->
            [
              %{"id" => "id-7", "identifier" => "IDE-7", "state" => %{"name" => "Done", "type" => "completed"}},
              %{"id" => "other-7", "identifier" => "OTHER-7", "state" => %{"name" => "Done", "type" => "completed"}}
            ]

          110 ->
            [%{"id" => "id-110", "identifier" => "IDE-110", "state" => %{"name" => "Canceled", "type" => "canceled"}}]

          _number ->
            []
        end)

      {:ok, %{"data" => %{"issues" => %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}}}}}
    end

    assert {:ok, issues} =
             Client.fetch_issues_by_identifiers_for_test("proj", identifiers, ["Done", "Canceled"], graphql_fun)

    assert issues |> Enum.map(& &1.identifier) |> Enum.sort() == ["IDE-110", "IDE-7"]
    assert Enum.find(issues, &(&1.identifier == "IDE-110")).state == "Canceled"

    assert_receive {:by_identifier_call, query, %{numbers: first_numbers} = first_vars}
    assert query =~ "SymphonyLinearIssuesByNumber"
    assert query =~ "number: {in: $numbers}"
    assert first_vars.projectSlug == "proj"
    assert first_vars.stateNames == ["Done", "Canceled"]
    assert first_numbers == Enum.to_list(1..50)

    assert_receive {:by_identifier_call, _query, %{numbers: second_numbers}}
    assert second_numbers == Enum.to_list(51..100)

    assert_receive {:by_identifier_call, _query, %{numbers: third_numbers}}
    assert third_numbers == Enum.to_list(101..120)

    refute_receive {:by_identifier_call, _query, _variables}, 50
  end

  test "linear client skips the identifier lookup when nothing looks like an issue identifier" do
    graphql_fun = fn _query, _variables -> flunk("no request expected") end

    assert {:ok, []} = Client.fetch_issues_by_identifiers_for_test("proj", [], ["Done"], graphql_fun)
    assert {:ok, []} = Client.fetch_issues_by_identifiers_for_test("proj", [".cache", "tmp", "IDE-"], ["Done"], graphql_fun)
    assert {:ok, []} = Client.fetch_issues_by_identifiers_for_test("proj", ["IDE-1"], [], graphql_fun)
  end

  test "linear client identifier lookup surfaces a request error" do
    graphql_fun = fn _query, _variables -> {:error, {:linear_api_request, :timeout}} end

    assert {:error, {:linear_api_request, :timeout}} =
             Client.fetch_issues_by_identifiers_for_test("proj", ["IDE-1"], ["Done"], graphql_fun)
  end

  test "linear client caps state-pagination at @max_pages and surfaces a stuck cursor" do
    max_pages = Pagination.max_pages()
    parent = self()

    raw_issue = fn cursor ->
      %{
        "id" => "issue-#{cursor || "first"}",
        "identifier" => "MT-#{cursor || "first"}",
        "title" => "Issue",
        "state" => %{"name" => "Todo"},
        "labels" => %{"nodes" => []},
        "inverseRelations" => %{"nodes" => []}
      }
    end

    # Server keeps returning a *new* end cursor each call -> cap path. The
    # paginator must stop after exactly `@max_pages` GraphQL round-trips even
    # though the server keeps claiming `hasNextPage: true` (IDE-104).
    cap_call_count = :counters.new(1, [:atomics])

    cap_graphql_fun = fn _query, variables ->
      :counters.add(cap_call_count, 1, 1)
      n = :counters.get(cap_call_count, 1)
      send(parent, {:cap_call, variables.after})

      {:ok,
       %{
         "data" => %{
           "issues" => %{
             "nodes" => [raw_issue.(variables.after)],
             "pageInfo" => %{"hasNextPage" => true, "endCursor" => "fresh-cursor-#{n}"}
           }
         }
       }}
    end

    assert {:error, :linear_pagination_exhausted} =
             Client.do_fetch_by_states_for_test("proj", ["Todo"], nil, cap_graphql_fun)

    assert :counters.get(cap_call_count, 1) == max_pages

    for _ <- 1..max_pages, do: assert_receive({:cap_call, _})
    refute_receive {:cap_call, _}, 50

    # Stuck end_cursor must short-circuit ahead of the cap with a more
    # diagnostic error (IDE-104).
    stuck_call_count = :counters.new(1, [:atomics])

    stuck_graphql_fun = fn _query, variables ->
      :counters.add(stuck_call_count, 1, 1)
      send(parent, {:stuck_call, variables.after})

      {:ok,
       %{
         "data" => %{
           "issues" => %{
             "nodes" => [raw_issue.(variables.after)],
             "pageInfo" => %{"hasNextPage" => true, "endCursor" => "STUCK"}
           }
         }
       }}
    end

    assert {:error, :linear_stuck_cursor} =
             Client.do_fetch_by_states_for_test("proj", ["Todo"], nil, stuck_graphql_fun)

    assert :counters.get(stuck_call_count, 1) == 2

    assert_receive {:stuck_call, nil}
    assert_receive {:stuck_call, "STUCK"}
    refute_receive {:stuck_call, _}, 50
  end

  test "linear client retries a query after a closed transport error" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    request_fun = fn _payload, _headers ->
      case Agent.get_and_update(counter, &{&1 + 1, &1 + 1}) do
        1 -> {:error, %Req.TransportError{reason: :closed}}
        _ -> {:ok, %{status: 200, body: %{"data" => %{"viewer" => %{"id" => "u1"}}}}}
      end
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{"data" => %{"viewer" => %{"id" => "u1"}}}} =
                 Client.graphql("query Viewer { viewer { id } }", %{}, request_fun: request_fun)
      end)

    assert Agent.get(counter, & &1) == 2
    assert log =~ "[warning]"
    assert log =~ "retrying"
  end

  test "linear client gives up after the retry limit for a query" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    request_fun = fn _payload, _headers ->
      Agent.update(counter, &(&1 + 1))
      {:error, %Req.TransportError{reason: :closed}}
    end

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, {:linear_api_request, %Req.TransportError{reason: :closed}}} =
               Client.graphql("query Viewer { viewer { id } }", %{}, request_fun: request_fun)
    end)

    assert Agent.get(counter, & &1) == 3
  end

  test "linear client does not retry a mutation after a transport error" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    request_fun = fn _payload, _headers ->
      Agent.update(counter, &(&1 + 1))
      {:error, %Req.TransportError{reason: :closed}}
    end

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, {:linear_api_request, _}} =
               Client.graphql("mutation M { x }", %{}, request_fun: request_fun)
    end)

    assert Agent.get(counter, & &1) == 1
  end

  for {label, doc} <- [
        {"fragment before mutation", "fragment F on Issue { id } mutation M { x }"},
        {"query then mutation", "query Q { a } mutation M { b }"},
        {"comma before mutation", ",mutation M { x }"},
        {"BOM before mutation", "\uFEFFmutation M { x }"},
        {"comment before mutation", "# note\nmutation M { x }"},
        {"subscription", "subscription S { x }"}
      ] do
    test "linear client does not retry a document with #{label}" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      request_fun = fn _payload, _headers ->
        Agent.update(counter, &(&1 + 1))
        {:error, %Req.TransportError{reason: :closed}}
      end

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:linear_api_request, _}} =
                 Client.graphql(unquote(doc), %{}, request_fun: request_fun, retry_delay_ms: 0)
      end)

      assert Agent.get(counter, & &1) == 1
    end
  end

  for reason <- [:timeout, :nxdomain, :econnrefused] do
    test "linear client does not retry a #{reason} transport error" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      request_fun = fn _payload, _headers ->
        Agent.update(counter, &(&1 + 1))
        {:error, %Req.TransportError{reason: unquote(reason)}}
      end

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:linear_api_request, _}} =
                 Client.graphql("query Viewer { viewer { id } }", %{}, request_fun: request_fun, retry_delay_ms: 0)
      end)

      assert Agent.get(counter, & &1) == 1
    end
  end

  test "linear client does not retry a non-transport error" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    request_fun = fn _payload, _headers ->
      Agent.update(counter, &(&1 + 1))
      {:error, :boom}
    end

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, {:linear_api_request, :boom}} =
               Client.graphql("query Viewer { viewer { id } }", %{}, request_fun: request_fun, retry_delay_ms: 0)
    end)

    assert Agent.get(counter, & &1) == 1
  end

  test "linear client retries a plain query with a comment after a closed error" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    request_fun = fn _payload, _headers ->
      case Agent.get_and_update(counter, &{&1 + 1, &1 + 1}) do
        1 -> {:error, %Req.TransportError{reason: :econnreset}}
        _ -> {:ok, %{status: 200, body: %{"data" => %{}}}}
      end
    end

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:ok, _} = Client.graphql("# hi\nquery Q { a }", %{}, request_fun: request_fun, retry_delay_ms: 0)
    end)

    assert Agent.get(counter, & &1) == 2
  end

  test "linear client does not retry while the rate-limit window is active" do
    RateLimit.clear()
    on_exit(fn -> RateLimit.clear() end)
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    request_fun = fn _payload, _headers ->
      Agent.update(counter, &(&1 + 1))
      RateLimit.maybe_record_response(%{"errors" => [%{"extensions" => %{"code" => "RATELIMITED"}}]})
      {:error, %Req.TransportError{reason: :closed}}
    end

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, {:linear_api_request, %Req.TransportError{reason: :closed}}} =
               Client.graphql("query Viewer { viewer { id } }", %{}, request_fun: request_fun, retry_delay_ms: 0)
    end)

    assert Agent.get(counter, & &1) == 1
  end

  test "linear client logs response bodies for non-200 graphql responses" do
    body = %{
      "errors" => [
        %{
          "message" => "Variable \"$ids\" got invalid value",
          "extensions" => %{"code" => "BAD_USER_INPUT"}
        }
      ]
    }

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # The error tuple now carries the parsed body so the agent (via
        # Codex.DynamicTool) can surface the GraphQL `errors[]` array to
        # Claude/Codex for self-correction. Bug fix 2026-05-07.
        assert {:error, {:linear_api_status, 400, ^body}} =
                 Client.graphql(
                   "query Viewer { viewer { id } }",
                   %{},
                   request_fun: fn _payload, _headers ->
                     {:ok, %{status: 400, body: body}}
                   end
                 )
      end)

    assert log =~ "Linear GraphQL request failed status=400"
    assert log =~ ~s(body=%{"errors" => [%{"extensions" => %{"code" => "BAD_USER_INPUT"})
    assert log =~ "Variable \\\"$ids\\\" got invalid value"
  end

  test "linear client records a RATELIMITED response and short-circuits subsequent requests" do
    RateLimit.clear()
    on_exit(fn -> RateLimit.clear() end)

    rate_limited_body = %{
      "errors" => [
        %{
          "message" => "Rate limit exceeded.",
          "extensions" => %{"code" => "RATELIMITED"}
        }
      ],
      "meta" => %{
        "rateLimitResult" => %{
          "remaining" => 0,
          "duration" => 3_600_000,
          "limit" => 2500
        }
      }
    }

    parent = self()

    request_fun = fn _payload, _headers ->
      send(parent, :linear_http_request)
      {:ok, %{status: 400, body: rate_limited_body}}
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :rate_limited} =
                 Client.graphql("query Viewer { viewer { id } }", %{}, request_fun: request_fun)
      end)

    assert_received :linear_http_request
    assert log =~ "Linear API RATELIMITED"

    # Subsequent calls skip the HTTP request entirely until the window resets.
    assert {:error, :rate_limited} =
             Client.graphql(
               "query Viewer { viewer { id } }",
               %{},
               request_fun: fn _payload, _headers ->
                 flunk("HTTP request should not have been made while rate-limited")
               end
             )

    refute_received :linear_http_request

    refute RateLimit.allowed?()
  end

  test "linear client arms the breaker on a bare 429 with no RATELIMITED envelope" do
    RateLimit.clear()
    on_exit(fn -> RateLimit.clear() end)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :rate_limited} =
               Client.graphql(
                 "query Viewer { viewer { id } }",
                 %{},
                 request_fun: fn _payload, _headers ->
                   {:ok, %{status: 429, body: "Too Many Requests"}}
                 end
               )
    end)

    refute RateLimit.allowed?()
  end

  test "rate-limited 400 logs the breaker-armed warning and not the generic request-failed error" do
    RateLimit.clear()
    on_exit(fn -> RateLimit.clear() end)

    body = %{
      "errors" => [
        %{
          "message" => "Rate limit exceeded.",
          "extensions" => %{
            "code" => "RATELIMITED",
            "meta" => %{"rateLimitResult" => %{"remaining" => 0, "duration" => 3_600_000}}
          }
        }
      ]
    }

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :rate_limited} =
                 Client.graphql(
                   "query Viewer { viewer { id } }",
                   %{},
                   request_fun: fn _payload, _headers -> {:ok, %{status: 400, body: body}} end
                 )
      end)

    assert log =~ "Linear API RATELIMITED"
    refute log =~ "Linear GraphQL request failed status="
  end

  test "linear client successful response does not trip the rate-limit gate" do
    RateLimit.clear()
    on_exit(fn -> RateLimit.clear() end)

    body = %{
      "data" => %{"viewer" => %{"id" => "user-1"}},
      "meta" => %{"rateLimitResult" => %{"remaining" => 2400, "duration" => 3_600_000, "limit" => 2500}}
    }

    request_fun = fn _payload, _headers -> {:ok, %{status: 200, body: body}} end

    assert {:ok, ^body} =
             Client.graphql("query Viewer { viewer { id } }", %{}, request_fun: request_fun)

    assert RateLimit.allowed?()
    assert RateLimit.retry_after_ms() == nil
  end

  # BUG E: the "me" assignee sentinel must resolve the viewer regardless of
  # case (WORKFLOW.md `assignee: Me`, `LINEAR_ASSIGNEE=ME` env passthrough,
  # etc.) — only trimming (no case folding) let "Me"/"ME" fall through to a
  # literal (and therefore always-empty) assignee filter instead.
  test "\"me\" assignee sentinel resolves the viewer case-insensitively" do
    Client.reset_viewer_cache()
    on_exit(fn -> Client.reset_viewer_cache() end)

    graphql_fun = fn _query, _variables ->
      {:ok, %{"data" => %{"viewer" => %{"id" => "viewer-case-test"}}}}
    end

    for sentinel <- ["me", "Me", "ME", " me "] do
      Client.reset_viewer_cache()

      assert {:ok, %{configured_assignee: "me", match_values: match_values}} =
               Client.resolve_assignee_filter_for_test(sentinel, graphql_fun)

      assert MapSet.to_list(match_values) == ["viewer-case-test"]
    end

    # "meeting" merely starts with "me" — it must not be treated as the
    # sentinel, so no viewer query fires and the literal string is kept.
    flunking_graphql_fun = fn _query, _variables ->
      flunk("viewer query should not be issued for a non-sentinel assignee like \"meeting\"")
    end

    assert {:ok, %{configured_assignee: "meeting", match_values: match_values}} =
             Client.resolve_assignee_filter_for_test("meeting", flunking_graphql_fun)

    assert MapSet.to_list(match_values) == ["meeting"]
  end

  test "a non-sentinel assignee value stays a byte-exact literal match" do
    Client.reset_viewer_cache()
    on_exit(fn -> Client.reset_viewer_cache() end)

    graphql_fun = fn _query, _variables ->
      flunk("viewer query should not be issued for a literal (non-\"me\") assignee")
    end

    assert {:ok, %{configured_assignee: "dev@example.com", match_values: match_values}} =
             Client.resolve_assignee_filter_for_test("dev@example.com", graphql_fun)

    assert MapSet.to_list(match_values) == ["dev@example.com"]
  end

  # BUG F: resolving the "me" sentinel fires a fresh `viewer` GraphQL query on
  # every call. Viewer identity is immutable for a given API token, so it
  # should be resolved once and cached.
  test "resolve_viewer_assignee_filter caches the viewer id across calls" do
    Client.reset_viewer_cache()
    on_exit(fn -> Client.reset_viewer_cache() end)

    call_count = :counters.new(1, [:atomics])

    graphql_fun = fn _query, _variables ->
      :counters.add(call_count, 1, 1)
      {:ok, %{"data" => %{"viewer" => %{"id" => "viewer-cached"}}}}
    end

    assert {:ok, %{match_values: match_values_1}} =
             Client.resolve_assignee_filter_for_test("me", graphql_fun)

    assert {:ok, %{match_values: match_values_2}} =
             Client.resolve_assignee_filter_for_test("me", graphql_fun)

    assert MapSet.to_list(match_values_1) == ["viewer-cached"]
    assert MapSet.to_list(match_values_2) == ["viewer-cached"]

    assert :counters.get(call_count, 1) == 1
  end

  test "a failed viewer resolution is not cached and is retried on the next call" do
    Client.reset_viewer_cache()
    on_exit(fn -> Client.reset_viewer_cache() end)

    call_count = :counters.new(1, [:atomics])

    graphql_fun = fn _query, _variables ->
      case :counters.get(call_count, 1) do
        0 ->
          :counters.add(call_count, 1, 1)
          {:error, :boom}

        _ ->
          :counters.add(call_count, 1, 1)
          {:ok, %{"data" => %{"viewer" => %{"id" => "viewer-retry"}}}}
      end
    end

    assert {:error, :boom} = Client.resolve_assignee_filter_for_test("me", graphql_fun)

    assert {:ok, %{match_values: match_values}} =
             Client.resolve_assignee_filter_for_test("me", graphql_fun)

    assert MapSet.to_list(match_values) == ["viewer-retry"]
    assert :counters.get(call_count, 1) == 2
  end

  test "orchestrator sorts dispatch by priority then oldest created_at" do
    issue_same_priority_older = %Issue{
      id: "issue-old-high",
      identifier: "MT-200",
      title: "Old high priority",
      state: "Todo",
      priority: 1,
      created_at: ~U[2026-01-01 00:00:00Z]
    }

    issue_same_priority_newer = %Issue{
      id: "issue-new-high",
      identifier: "MT-201",
      title: "New high priority",
      state: "Todo",
      priority: 1,
      created_at: ~U[2026-01-02 00:00:00Z]
    }

    issue_lower_priority_older = %Issue{
      id: "issue-old-low",
      identifier: "MT-199",
      title: "Old lower priority",
      state: "Todo",
      priority: 2,
      created_at: ~U[2025-12-01 00:00:00Z]
    }

    sorted =
      Orchestrator.sort_issues_for_dispatch_for_test([
        issue_lower_priority_older,
        issue_same_priority_newer,
        issue_same_priority_older
      ])

    assert Enum.map(sorted, & &1.identifier) == ["MT-200", "MT-201", "MT-199"]
  end

  test "todo issue with non-terminal blocker is not dispatch-eligible" do
    state = %Orchestrator.State{
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    issue = %Issue{
      id: "blocked-1",
      identifier: "MT-1001",
      title: "Blocked work",
      state: "Todo",
      blocked_by: [%{id: "blocker-1", identifier: "MT-1002", state: "In Progress"}]
    }

    refute Orchestrator.should_dispatch_issue_for_test(issue, state)
  end

  test "issue assigned to another worker is not dispatch-eligible" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_assignee: "dev@example.com")

    state = %Orchestrator.State{
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    issue = %Issue{
      id: "assigned-away-1",
      identifier: "MT-1007",
      title: "Owned elsewhere",
      state: "Todo",
      assigned_to_worker: false
    }

    refute Orchestrator.should_dispatch_issue_for_test(issue, state)
  end

  test "issue missing a required label is not dispatch-eligible" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_required_labels: ["symphony"])

    state = %Orchestrator.State{
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    issue = %Issue{
      id: "unlabeled-1",
      identifier: "MT-1008",
      title: "Missing the gate label",
      state: "Todo",
      labels: ["backend"]
    }

    refute Orchestrator.should_dispatch_issue_for_test(issue, state)
  end

  test "required_labels requires ALL listed labels (case-insensitive)" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_required_labels: ["Symphony", "ready"])

    state = %Orchestrator.State{
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    only_one = %Issue{
      id: "labeled-partial",
      identifier: "MT-1009",
      title: "Only one of the required labels",
      state: "Todo",
      labels: ["symphony"]
    }

    has_both = %Issue{
      id: "labeled-both",
      identifier: "MT-1010",
      title: "Carries both required labels plus extras",
      state: "Todo",
      labels: ["symphony", "ready", "backend"]
    }

    refute Orchestrator.should_dispatch_issue_for_test(only_one, state)
    assert Orchestrator.should_dispatch_issue_for_test(has_both, state)
  end

  test "issue carrying an excluded label is not dispatch-eligible" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_excluded_labels: ["blocked"])

    state = %Orchestrator.State{
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    excluded = %Issue{
      id: "excluded-1",
      identifier: "MT-1011",
      title: "Carries a forbidden label",
      state: "Todo",
      labels: ["ready", "blocked"]
    }

    clean = %Issue{
      id: "excluded-clean",
      identifier: "MT-1012",
      title: "No forbidden labels",
      state: "Todo",
      labels: ["ready"]
    }

    refute Orchestrator.should_dispatch_issue_for_test(excluded, state)
    assert Orchestrator.should_dispatch_issue_for_test(clean, state)
  end

  test "parent issue with sub-issues is not dispatch-eligible" do
    state = %Orchestrator.State{
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    issue = %Issue{
      id: "parent-1000",
      identifier: "MT-1010",
      title: "Umbrella tracker",
      state: "Todo",
      has_children: true
    }

    refute Orchestrator.should_dispatch_issue_for_test(issue, state)
  end

  test "todo issue with terminal blockers remains dispatch-eligible" do
    state = %Orchestrator.State{
      max_concurrent_agents: 3,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }

    issue = %Issue{
      id: "ready-1",
      identifier: "MT-1003",
      title: "Ready work",
      state: "Todo",
      blocked_by: [%{id: "blocker-2", identifier: "MT-1004", state: "Closed"}]
    }

    assert Orchestrator.should_dispatch_issue_for_test(issue, state)
  end

  test "dispatch revalidation skips stale todo issue once a non-terminal blocker appears" do
    stale_issue = %Issue{
      id: "blocked-2",
      identifier: "MT-1005",
      title: "Stale blocked work",
      state: "Todo",
      blocked_by: []
    }

    refreshed_issue = %Issue{
      id: "blocked-2",
      identifier: "MT-1005",
      title: "Stale blocked work",
      state: "Todo",
      blocked_by: [%{id: "blocker-3", identifier: "MT-1006", state: "In Progress"}]
    }

    fetcher = fn ["blocked-2"] -> {:ok, [refreshed_issue]} end

    assert {:skip, %Issue{} = skipped_issue} =
             Orchestrator.revalidate_issue_for_dispatch_for_test(stale_issue, fetcher)

    assert skipped_issue.identifier == "MT-1005"
    assert skipped_issue.blocked_by == [%{id: "blocker-3", identifier: "MT-1006", state: "In Progress"}]
  end

  test "dispatch revalidation surfaces rate_limited errors without classifying as skip" do
    issue = %Issue{
      id: "rate-limited-1",
      identifier: "MT-1100",
      title: "Throttled refresh",
      state: "Todo",
      blocked_by: []
    }

    fetcher = fn ["rate-limited-1"] -> {:error, :rate_limited} end

    assert {:error, :rate_limited} =
             Orchestrator.revalidate_issue_for_dispatch_for_test(issue, fetcher)
  end

  test "workspace remove returns error information for missing directory" do
    random_path =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-missing-#{System.unique_integer([:positive])}"
      )

    assert {:ok, []} = Workspace.remove(random_path)
  end

  test "workspace hooks support multiline YAML scripts and run at lifecycle boundaries" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-hooks-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      before_remove_marker = Path.join(test_root, "before_remove.log")
      after_create_counter = Path.join(test_root, "after_create.count")

      File.mkdir_p!(workspace_root)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_after_create: "echo after_create > after_create.log\necho call >> \"#{after_create_counter}\"",
        hook_before_remove: "echo before_remove > \"#{before_remove_marker}\""
      )

      config = Config.settings!()
      assert config.hooks.after_create =~ "echo after_create > after_create.log"
      assert config.hooks.before_remove =~ "echo before_remove >"

      assert {:ok, workspace} = Workspace.create_for_issue("MT-HOOKS")
      assert File.read!(Path.join(workspace, "after_create.log")) == "after_create\n"

      assert {:ok, _workspace} = Workspace.create_for_issue("MT-HOOKS")
      assert length(String.split(String.trim(File.read!(after_create_counter)), "\n")) == 1

      assert :ok = Workspace.remove_issue_workspaces("MT-HOOKS")
      assert File.read!(before_remove_marker) == "before_remove\n"
      refute File.exists?(workspace)
    after
      File.rm_rf(test_root)
    end
  end

  test "workspace remove continues when before_remove hook fails" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-hooks-fail-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")

      File.mkdir_p!(workspace_root)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_before_remove: "echo failure && exit 17"
      )

      assert {:ok, workspace} = Workspace.create_for_issue("MT-HOOKS-FAIL")
      assert :ok = Workspace.remove_issue_workspaces("MT-HOOKS-FAIL")
      refute File.exists?(workspace)
    after
      File.rm_rf(test_root)
    end
  end

  test "workspace remove continues when before_remove hook fails with large output" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-hooks-large-fail-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")

      File.mkdir_p!(workspace_root)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_before_remove: "i=0; while [ $i -lt 3000 ]; do printf a; i=$((i+1)); done; exit 17"
      )

      assert {:ok, workspace} = Workspace.create_for_issue("MT-HOOKS-LARGE-FAIL")
      assert :ok = Workspace.remove_issue_workspaces("MT-HOOKS-LARGE-FAIL")
      refute File.exists?(workspace)
    after
      File.rm_rf(test_root)
    end
  end

  test "workspace remove continues when before_remove hook times out" do
    previous_timeout = Application.get_env(:symphony_elixir, :workspace_hook_timeout_ms)

    on_exit(fn ->
      if is_nil(previous_timeout) do
        Application.delete_env(:symphony_elixir, :workspace_hook_timeout_ms)
      else
        Application.put_env(:symphony_elixir, :workspace_hook_timeout_ms, previous_timeout)
      end
    end)

    Application.put_env(:symphony_elixir, :workspace_hook_timeout_ms, 10)

    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-workspace-hooks-timeout-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")

      File.mkdir_p!(workspace_root)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        hook_before_remove: "sleep 1"
      )

      assert {:ok, workspace} = Workspace.create_for_issue("MT-HOOKS-TIMEOUT")
      assert :ok = Workspace.remove_issue_workspaces("MT-HOOKS-TIMEOUT")
      refute File.exists?(workspace)
    after
      File.rm_rf(test_root)
    end
  end

  test "config reads defaults for optional settings" do
    previous_linear_api_key = System.get_env("LINEAR_API_KEY")
    on_exit(fn -> restore_env("LINEAR_API_KEY", previous_linear_api_key) end)
    System.delete_env("LINEAR_API_KEY")

    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: nil,
      max_concurrent_agents: nil,
      codex_approval_policy: nil,
      codex_thread_sandbox: nil,
      codex_turn_sandbox_policy: nil,
      codex_turn_timeout_ms: nil,
      codex_read_timeout_ms: nil,
      codex_stall_timeout_ms: nil,
      tracker_api_token: nil,
      tracker_project_slug: nil
    )

    config = Config.settings!()
    assert config.tracker.endpoint == "https://api.linear.app/graphql"
    assert config.tracker.api_key == nil
    assert config.tracker.project_slug == nil
    assert config.workspace.root == Path.join(System.tmp_dir!(), "symphony_workspaces")
    assert config.worker.max_concurrent_agents_per_host == nil
    assert config.agent.max_concurrent_agents == 10
    assert config.codex.command == "codex app-server"

    assert config.codex.approval_policy == %{
             "reject" => %{
               "sandbox_approval" => true,
               "rules" => true,
               "mcp_elicitations" => true
             }
           }

    assert config.codex.thread_sandbox == "workspace-write"
    assert config.codex.use_configured_permissions == false

    assert {:ok, canonical_default_workspace_root} =
             SymphonyElixir.PathSafety.canonicalize(Path.join(System.tmp_dir!(), "symphony_workspaces"))

    assert Config.codex_turn_sandbox_policy() == %{
             "type" => "workspaceWrite",
             "writableRoots" => [canonical_default_workspace_root],
             "readOnlyAccess" => %{"type" => "fullAccess"},
             "networkAccess" => false,
             "excludeTmpdirEnvVar" => false,
             "excludeSlashTmp" => false
           }

    assert config.codex.turn_timeout_ms == 3_600_000
    assert config.codex.read_timeout_ms == 5_000
    assert config.codex.stall_timeout_ms == 300_000

    write_workflow_file!(Workflow.workflow_file_path(),
      codex_use_configured_permissions: true,
      codex_thread_sandbox: "workspace-write",
      codex_turn_sandbox_policy: %{type: "workspaceWrite", networkAccess: true}
    )

    assert {:ok, runtime_settings} = Config.codex_runtime_settings("/tmp/symphony-workspace")
    assert Config.settings!().codex.use_configured_permissions == true
    assert runtime_settings.thread_sandbox == nil
    assert runtime_settings.turn_sandbox_policy == nil

    write_workflow_file!(Workflow.workflow_file_path(),
      codex_command: "codex --config 'model=\"gpt-5.5\"' app-server"
    )

    assert Config.settings!().codex.command ==
             "codex --config 'model=\"gpt-5.5\"' app-server"

    explicit_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-explicit-sandbox-root-#{System.unique_integer([:positive])}"
      )

    explicit_workspace = Path.join(explicit_root, "MT-EXPLICIT")
    explicit_cache = Path.join(explicit_workspace, "cache")
    File.mkdir_p!(explicit_cache)

    on_exit(fn -> File.rm_rf(explicit_root) end)

    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: explicit_root,
      codex_approval_policy: "on-request",
      codex_thread_sandbox: "workspace-write",
      codex_turn_sandbox_policy: %{
        type: "workspaceWrite",
        writableRoots: [explicit_cache]
      }
    )

    config = Config.settings!()
    assert config.codex.approval_policy == "on-request"
    assert config.codex.thread_sandbox == "workspace-write"

    assert Config.codex_turn_sandbox_policy(explicit_workspace) == %{
             "type" => "workspaceWrite",
             "writableRoots" => [explicit_workspace, explicit_cache]
           }

    write_workflow_file!(Workflow.workflow_file_path(), tracker_active_states: ",")
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "tracker.active_states"

    write_workflow_file!(Workflow.workflow_file_path(), max_concurrent_agents: "bad")
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "agent.max_concurrent_agents"

    write_workflow_file!(Workflow.workflow_file_path(), worker_max_concurrent_agents_per_host: 0)
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "worker.max_concurrent_agents_per_host"

    write_workflow_file!(Workflow.workflow_file_path(), codex_turn_timeout_ms: "bad")
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "codex.turn_timeout_ms"

    write_workflow_file!(Workflow.workflow_file_path(), codex_read_timeout_ms: "bad")
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "codex.read_timeout_ms"

    write_workflow_file!(Workflow.workflow_file_path(), codex_stall_timeout_ms: "bad")
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "codex.stall_timeout_ms"

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_active_states: %{todo: true},
      tracker_terminal_states: %{done: true},
      poll_interval_ms: %{bad: true},
      workspace_root: 123,
      max_retry_backoff_ms: 0,
      max_concurrent_agents_by_state: %{"Todo" => "1", "Review" => 0, "Done" => "bad"},
      hook_timeout_ms: 0,
      observability_enabled: "maybe",
      observability_refresh_ms: %{bad: true},
      observability_render_interval_ms: %{bad: true},
      server_port: -1,
      server_host: 123
    )

    assert {:error, {:invalid_workflow_config, _message}} = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(), codex_approval_policy: "")
    assert :ok = Config.validate!()
    assert Config.settings!().codex.approval_policy == ""

    write_workflow_file!(Workflow.workflow_file_path(), codex_thread_sandbox: "")
    assert :ok = Config.validate!()
    assert Config.settings!().codex.thread_sandbox == ""

    write_workflow_file!(Workflow.workflow_file_path(), codex_turn_sandbox_policy: "bad")
    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "codex.turn_sandbox_policy"

    write_workflow_file!(Workflow.workflow_file_path(),
      codex_approval_policy: "future-policy",
      codex_thread_sandbox: "future-sandbox",
      codex_turn_sandbox_policy: %{
        type: "futureSandbox",
        nested: %{flag: true}
      }
    )

    config = Config.settings!()
    assert config.codex.approval_policy == "future-policy"
    assert config.codex.thread_sandbox == "future-sandbox"

    assert :ok = Config.validate!()

    assert Config.codex_turn_sandbox_policy() == %{
             "type" => "futureSandbox",
             "nested" => %{"flag" => true}
           }

    write_workflow_file!(Workflow.workflow_file_path(), codex_command: "codex app-server")
    assert Config.settings!().codex.command == "codex app-server"
  end

  test "config default workspace.root tracks runtime TMPDIR, not compile-time value" do
    previous_tmpdir = System.get_env("TMPDIR")
    on_exit(fn -> restore_env("TMPDIR", previous_tmpdir) end)

    runtime_tmpdir =
      Path.join(
        previous_tmpdir || "/tmp",
        "symphony-elixir-tmpdir-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(runtime_tmpdir)
    on_exit(fn -> File.rm_rf(runtime_tmpdir) end)

    System.put_env("TMPDIR", runtime_tmpdir)

    assert System.tmp_dir!() == runtime_tmpdir

    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: nil)

    assert Config.settings!().workspace.root ==
             Path.join(System.tmp_dir!(), "symphony_workspaces")
  end

  test "config resolves $VAR references for env-backed secret and path values" do
    workspace_env_var = "SYMP_WORKSPACE_ROOT_#{System.unique_integer([:positive])}"
    api_key_env_var = "SYMP_LINEAR_API_KEY_#{System.unique_integer([:positive])}"
    workspace_root = Path.join("/tmp", "symphony-workspace-root")
    api_key = "resolved-secret"
    codex_bin = Path.join(["~", "bin", "codex"])

    previous_workspace_root = System.get_env(workspace_env_var)
    previous_api_key = System.get_env(api_key_env_var)

    System.put_env(workspace_env_var, workspace_root)
    System.put_env(api_key_env_var, api_key)

    on_exit(fn ->
      restore_env(workspace_env_var, previous_workspace_root)
      restore_env(api_key_env_var, previous_api_key)
    end)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_api_token: "$#{api_key_env_var}",
      workspace_root: "$#{workspace_env_var}",
      codex_command: "#{codex_bin} app-server"
    )

    config = Config.settings!()
    assert config.tracker.api_key == api_key
    assert config.workspace.root == Path.expand(workspace_root)
    assert config.codex.command == "#{codex_bin} app-server"
  end

  test "overseer config defaults to on-but-dormant-without-a-key (IDE-212 / IDE-230)" do
    # Clear the ambient `$ANTHROPIC_API_KEY` so the default-on overseer stays
    # dormant (no resolved key) for a deterministic assertion.
    previous_anthropic = System.get_env("ANTHROPIC_API_KEY")
    System.delete_env("ANTHROPIC_API_KEY")
    on_exit(fn -> restore_env("ANTHROPIC_API_KEY", previous_anthropic) end)

    write_workflow_file!(Workflow.workflow_file_path(), [])

    overseer = Config.overseer()
    # IDE-230: on by default, but dormant until a key resolves.
    assert overseer.enabled == true
    assert overseer.engine == "api"
    assert overseer.streak_to_llm == 5
    assert overseer.mandatory_llm_every == 40
    assert overseer.absolute_max_turns == 500
    assert overseer.max_calls_per_session == 25
    refute Config.overseer_enabled?()
  end

  test "overseer api_key resolves from $ANTHROPIC_API_KEY and gates enablement (IDE-212)" do
    api_key_env_var = "SYMP_ANTHROPIC_KEY_#{System.unique_integer([:positive])}"
    previous = System.get_env(api_key_env_var)
    System.put_env(api_key_env_var, "resolved-anthropic-key")
    on_exit(fn -> restore_env(api_key_env_var, previous) end)

    write_workflow_file!(Workflow.workflow_file_path(),
      overseer_enabled: true,
      overseer_api_key: "$#{api_key_env_var}"
    )

    overseer = Config.overseer()
    assert overseer.enabled == true
    assert overseer.api_key == "resolved-anthropic-key"
    assert Config.overseer_enabled?()
  end

  test "an enabled overseer with an unresolvable key is treated as disabled (IDE-212)" do
    missing_env = "SYMP_ANTHROPIC_MISSING_#{System.unique_integer([:positive])}"
    System.delete_env(missing_env)

    # Clear the `$ANTHROPIC_API_KEY` fallback so an ambient key in the dev shell
    # can't accidentally resolve the unresolvable reference under test.
    previous_anthropic = System.get_env("ANTHROPIC_API_KEY")
    System.delete_env("ANTHROPIC_API_KEY")
    on_exit(fn -> restore_env("ANTHROPIC_API_KEY", previous_anthropic) end)

    write_workflow_file!(Workflow.workflow_file_path(),
      overseer_enabled: true,
      overseer_api_key: "$#{missing_env}"
    )

    # enabled flag is true, but the absent key downgrades the effective gate.
    assert Config.overseer().enabled == true
    refute Config.overseer_enabled?()
  end

  test "the sidecar engine is enabled without an API key (OAuth reuse, IDE-230 Path B)" do
    # Clear any ambient $ANTHROPIC_API_KEY so the only thing that could enable
    # the overseer here is the sidecar engine's keyless path.
    previous_anthropic = System.get_env("ANTHROPIC_API_KEY")
    System.delete_env("ANTHROPIC_API_KEY")
    on_exit(fn -> restore_env("ANTHROPIC_API_KEY", previous_anthropic) end)

    write_workflow_file!(Workflow.workflow_file_path(),
      overseer_enabled: true,
      overseer_engine: "sidecar",
      overseer_api_key: "$SYMP_DEFINITELY_MISSING_KEY"
    )

    assert Config.overseer().engine == "sidecar"
    assert Config.overseer_enabled?()
  end

  test "config no longer resolves legacy env: references" do
    workspace_env_var = "SYMP_WORKSPACE_ROOT_#{System.unique_integer([:positive])}"
    api_key_env_var = "SYMP_LINEAR_API_KEY_#{System.unique_integer([:positive])}"
    workspace_root = Path.join("/tmp", "symphony-workspace-root")
    api_key = "resolved-secret"

    previous_workspace_root = System.get_env(workspace_env_var)
    previous_api_key = System.get_env(api_key_env_var)

    System.put_env(workspace_env_var, workspace_root)
    System.put_env(api_key_env_var, api_key)

    on_exit(fn ->
      restore_env(workspace_env_var, previous_workspace_root)
      restore_env(api_key_env_var, previous_api_key)
    end)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_api_token: "env:#{api_key_env_var}",
      workspace_root: "env:#{workspace_env_var}"
    )

    config = Config.settings!()
    assert config.tracker.api_key == "env:#{api_key_env_var}"
    assert config.workspace.root == "env:#{workspace_env_var}"
  end

  test "config supports per-state max concurrent agent overrides" do
    workflow = """
    ---
    agent:
      max_concurrent_agents: 10
      max_concurrent_agents_by_state:
        todo: 1
        "In Progress": 4
        "In Review": 2
    ---
    """

    File.write!(Workflow.workflow_file_path(), workflow)

    assert Config.settings!().agent.max_concurrent_agents == 10
    assert Config.max_concurrent_agents_for_state("Todo") == 1
    assert Config.max_concurrent_agents_for_state("In Progress") == 4
    assert Config.max_concurrent_agents_for_state("In Review") == 2
    assert Config.max_concurrent_agents_for_state("Closed") == 10
    assert Config.max_concurrent_agents_for_state(:not_a_string) == 10

    write_workflow_file!(Workflow.workflow_file_path(), worker_max_concurrent_agents_per_host: 2)
    assert :ok = Config.validate!()
    assert Config.settings!().worker.max_concurrent_agents_per_host == 2
  end

  test "schema rejects deterministic_failure_escalation_threshold below the alert threshold" do
    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{
               agent: %{
                 deterministic_failure_alert_threshold: 5,
                 deterministic_failure_escalation_threshold: 3
               }
             })

    assert message =~ "deterministic_failure_escalation_threshold"
    assert message =~ "must be >= deterministic_failure_alert_threshold"
  end

  test "schema rejects non-positive deterministic_failure thresholds" do
    assert {:error, {:invalid_workflow_config, alert_message}} =
             Schema.parse(%{
               agent: %{deterministic_failure_alert_threshold: 0}
             })

    assert alert_message =~ "deterministic_failure_alert_threshold"

    assert {:error, {:invalid_workflow_config, escalate_message}} =
             Schema.parse(%{
               agent: %{deterministic_failure_escalation_threshold: 0}
             })

    assert escalate_message =~ "deterministic_failure_escalation_threshold"
  end

  test "schema rejects deterministic_failure_escalation_state that overlaps tracker.active_states" do
    # Operator misconfigures the escalation state to a value that's still in
    # the polling-active set → the loop would just re-claim the issue. IDE-73
    # rework #2 surfaces this at parse time.
    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{
               tracker: %{active_states: ["Todo", "In Progress"]},
               agent: %{deterministic_failure_escalation_state: "In Progress"}
             })

    assert message =~ "deterministic_failure_escalation_state"
    assert message =~ "must not appear in tracker.active_states"

    # Comparison is case-insensitive (matches `normalize_issue_state/1`).
    assert {:error, {:invalid_workflow_config, lowercase_message}} =
             Schema.parse(%{
               tracker: %{active_states: ["in progress"]},
               agent: %{deterministic_failure_escalation_state: "In Progress"}
             })

    assert lowercase_message =~ "deterministic_failure_escalation_state"

    # Disjoint config validates clean (defaults: "Human Review" vs ["Todo","In Progress"]).
    assert {:ok, settings} =
             Schema.parse(%{
               tracker: %{active_states: ["Todo", "In Progress"]},
               agent: %{deterministic_failure_escalation_state: "Human Review"}
             })

    assert settings.agent.deterministic_failure_escalation_state == "Human Review"
  end

  test "schema helpers cover custom type and state limit validation" do
    assert StringOrMap.type() == :map
    assert StringOrMap.embed_as(:json) == :self
    assert StringOrMap.equal?(%{"a" => 1}, %{"a" => 1})
    refute StringOrMap.equal?(%{"a" => 1}, %{"a" => 2})

    assert {:ok, "value"} = StringOrMap.cast("value")
    assert {:ok, %{"a" => 1}} = StringOrMap.cast(%{"a" => 1})
    assert :error = StringOrMap.cast(123)

    assert {:ok, "value"} = StringOrMap.load("value")
    assert :error = StringOrMap.load(123)

    assert {:ok, %{"a" => 1}} = StringOrMap.dump(%{"a" => 1})
    assert :error = StringOrMap.dump(123)

    assert Schema.normalize_state_limits(nil) == %{}

    assert Schema.normalize_state_limits(%{"In Progress" => 2, todo: 1}) == %{
             "todo" => 1,
             "in progress" => 2
           }

    changeset =
      {%{}, %{limits: :map}}
      |> Changeset.cast(%{limits: %{"" => 1, "todo" => 0}}, [:limits])
      |> Schema.validate_state_limits(:limits)

    assert changeset.errors == [
             limits: {"state names must not be blank", []},
             limits: {"limits must be positive integers", []}
           ]
  end

  test "schema parse normalizes policy keys and env-backed fallbacks" do
    missing_workspace_env = "SYMP_MISSING_WORKSPACE_#{System.unique_integer([:positive])}"
    empty_secret_env = "SYMP_EMPTY_SECRET_#{System.unique_integer([:positive])}"
    missing_secret_env = "SYMP_MISSING_SECRET_#{System.unique_integer([:positive])}"

    previous_missing_workspace_env = System.get_env(missing_workspace_env)
    previous_empty_secret_env = System.get_env(empty_secret_env)
    previous_missing_secret_env = System.get_env(missing_secret_env)
    previous_linear_api_key = System.get_env("LINEAR_API_KEY")

    System.delete_env(missing_workspace_env)
    System.put_env(empty_secret_env, "")
    System.delete_env(missing_secret_env)
    System.put_env("LINEAR_API_KEY", "fallback-linear-token")

    on_exit(fn ->
      restore_env(missing_workspace_env, previous_missing_workspace_env)
      restore_env(empty_secret_env, previous_empty_secret_env)
      restore_env(missing_secret_env, previous_missing_secret_env)
      restore_env("LINEAR_API_KEY", previous_linear_api_key)
    end)

    assert {:ok, settings} =
             Schema.parse(%{
               tracker: %{api_key: "$#{empty_secret_env}"},
               workspace: %{root: "$#{missing_workspace_env}"},
               codex: %{approval_policy: %{reject: %{sandbox_approval: true}}}
             })

    assert settings.tracker.api_key == nil
    assert settings.workspace.root == Path.join(System.tmp_dir!(), "symphony_workspaces")

    assert settings.codex.approval_policy == %{
             "reject" => %{"sandbox_approval" => true}
           }

    assert {:ok, settings} =
             Schema.parse(%{
               tracker: %{api_key: "$#{missing_secret_env}"},
               workspace: %{root: ""}
             })

    assert settings.tracker.api_key == "fallback-linear-token"
    assert settings.workspace.root == Path.join(System.tmp_dir!(), "symphony_workspaces")
  end

  test "schema resolves sandbox policies from explicit and default workspaces" do
    explicit_policy = %{"type" => "workspaceWrite", "writableRoots" => ["/tmp/explicit"]}

    assert Schema.resolve_turn_sandbox_policy(%Schema{
             codex: %Codex{turn_sandbox_policy: explicit_policy},
             workspace: %Schema.Workspace{root: "/tmp/ignored"}
           }) == explicit_policy

    assert Schema.resolve_turn_sandbox_policy(%Schema{
             codex: %Codex{turn_sandbox_policy: nil},
             workspace: %Schema.Workspace{root: ""}
           }) == %{
             "type" => "workspaceWrite",
             "writableRoots" => [Path.expand(Path.join(System.tmp_dir!(), "symphony_workspaces"))],
             "readOnlyAccess" => %{"type" => "fullAccess"},
             "networkAccess" => false,
             "excludeTmpdirEnvVar" => false,
             "excludeSlashTmp" => false
           }

    assert Schema.resolve_turn_sandbox_policy(
             %Schema{
               codex: %Codex{turn_sandbox_policy: nil},
               workspace: %Schema.Workspace{root: "/tmp/ignored"}
             },
             "/tmp/workspace"
           ) == %{
             "type" => "workspaceWrite",
             "writableRoots" => [Path.expand("/tmp/workspace")],
             "readOnlyAccess" => %{"type" => "fullAccess"},
             "networkAccess" => false,
             "excludeTmpdirEnvVar" => false,
             "excludeSlashTmp" => false
           }
  end

  test "schema keeps workspace roots raw while sandbox helpers expand only for local use" do
    assert {:ok, settings} =
             Schema.parse(%{
               workspace: %{root: "~/.symphony-workspaces"},
               codex: %{}
             })

    assert settings.workspace.root == "~/.symphony-workspaces"

    assert Schema.resolve_turn_sandbox_policy(settings) == %{
             "type" => "workspaceWrite",
             "writableRoots" => [Path.expand("~/.symphony-workspaces")],
             "readOnlyAccess" => %{"type" => "fullAccess"},
             "networkAccess" => false,
             "excludeTmpdirEnvVar" => false,
             "excludeSlashTmp" => false
           }

    assert {:ok, remote_policy} =
             Schema.resolve_runtime_turn_sandbox_policy(settings, nil, remote: true)

    assert remote_policy == %{
             "type" => "workspaceWrite",
             "writableRoots" => ["~/.symphony-workspaces"],
             "readOnlyAccess" => %{"type" => "fullAccess"},
             "networkAccess" => false,
             "excludeTmpdirEnvVar" => false,
             "excludeSlashTmp" => false
           }
  end

  test "runtime sandbox policy resolution passes explicit policies through unchanged" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-runtime-sandbox-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      issue_workspace = Path.join(workspace_root, "MT-100")
      File.mkdir_p!(issue_workspace)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        codex_turn_sandbox_policy: %{
          type: "workspaceWrite",
          writableRoots: ["relative/path"],
          networkAccess: true
        }
      )

      assert {:ok, runtime_settings} = Config.codex_runtime_settings(issue_workspace)

      assert runtime_settings.turn_sandbox_policy == %{
               "type" => "workspaceWrite",
               "writableRoots" => [issue_workspace, "relative/path"],
               "networkAccess" => true
             }

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        codex_turn_sandbox_policy: %{
          type: "futureSandbox",
          nested: %{flag: true}
        }
      )

      assert {:ok, runtime_settings} = Config.codex_runtime_settings(issue_workspace)

      assert runtime_settings.turn_sandbox_policy == %{
               "type" => "futureSandbox",
               "nested" => %{"flag" => true}
             }
    after
      File.rm_rf(test_root)
    end
  end

  test "runtime sandbox policy resolution leaves explicit workspaceWrite roots unchanged without a workspace" do
    settings = %Schema{
      codex: %Codex{
        turn_sandbox_policy: %{
          "type" => "workspaceWrite",
          "writableRoots" => "not-a-list",
          "networkAccess" => true
        }
      },
      workspace: %Schema.Workspace{root: "/tmp/ignored"}
    }

    assert {:ok, policy} = Schema.resolve_runtime_turn_sandbox_policy(settings, nil)

    assert policy == %{
             "type" => "workspaceWrite",
             "writableRoots" => "not-a-list",
             "networkAccess" => true
           }
  end

  test "runtime sandbox policy resolution normalizes explicit workspaceWrite roots when needed" do
    issue_workspace = "/tmp/MT-201"

    settings = %Schema{
      codex: %Codex{
        turn_sandbox_policy: %{
          "type" => "workspaceWrite",
          "writableRoots" => "not-a-list",
          "networkAccess" => true
        }
      },
      workspace: %Schema.Workspace{root: "/tmp/ignored"}
    }

    assert {:ok, policy} = Schema.resolve_runtime_turn_sandbox_policy(settings, issue_workspace)

    assert policy == %{
             "type" => "workspaceWrite",
             "writableRoots" => [issue_workspace],
             "networkAccess" => true
           }
  end

  test "runtime sandbox policy resolution preserves explicit workspaceWrite roots for remote workers" do
    remote_workspace = "/remote/workspaces/MT-200"

    settings = %Schema{
      codex: %Codex{
        turn_sandbox_policy: %{
          "type" => "workspaceWrite",
          "writableRoots" => ["relative/path"],
          "networkAccess" => true
        }
      },
      workspace: %Schema.Workspace{root: "/tmp/ignored"}
    }

    assert {:ok, policy} =
             Schema.resolve_runtime_turn_sandbox_policy(settings, remote_workspace, remote: true)

    assert policy == %{
             "type" => "workspaceWrite",
             "writableRoots" => [remote_workspace, "relative/path"],
             "networkAccess" => true
           }
  end

  test "path safety returns errors for invalid path segments" do
    invalid_segment = String.duplicate("a", 300)
    path = Path.join(System.tmp_dir!(), invalid_segment)
    expanded_path = Path.expand(path)

    assert {:error, {:path_canonicalize_failed, ^expanded_path, :enametoolong}} =
             SymphonyElixir.PathSafety.canonicalize(path)
  end

  test "runtime sandbox policy resolution defaults when omitted and ignores workspace for explicit policies" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-runtime-sandbox-branches-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      issue_workspace = Path.join(workspace_root, "MT-101")

      File.mkdir_p!(issue_workspace)

      write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

      settings = Config.settings!()

      assert {:ok, canonical_workspace_root} =
               SymphonyElixir.PathSafety.canonicalize(workspace_root)

      assert {:ok, default_policy} = Schema.resolve_runtime_turn_sandbox_policy(settings)
      assert default_policy["type"] == "workspaceWrite"
      assert default_policy["writableRoots"] == [canonical_workspace_root]

      assert {:ok, blank_workspace_policy} =
               Schema.resolve_runtime_turn_sandbox_policy(settings, "")

      assert blank_workspace_policy == default_policy

      read_only_settings = %{
        settings
        | codex: %{settings.codex | turn_sandbox_policy: %{"type" => "readOnly", "networkAccess" => true}}
      }

      assert {:ok, %{"type" => "readOnly", "networkAccess" => true}} =
               Schema.resolve_runtime_turn_sandbox_policy(read_only_settings, 123)

      future_settings = %{
        settings
        | codex: %{settings.codex | turn_sandbox_policy: %{"type" => "futureSandbox", "nested" => %{"flag" => true}}}
      }

      assert {:ok, %{"type" => "futureSandbox", "nested" => %{"flag" => true}}} =
               Schema.resolve_runtime_turn_sandbox_policy(future_settings, 123)

      assert {:error, {:unsafe_turn_sandbox_policy, {:invalid_workspace_root, 123}}} =
               Schema.resolve_runtime_turn_sandbox_policy(settings, 123)
    after
      File.rm_rf(test_root)
    end
  end

  test "workflow prompt is used when building base prompt" do
    workflow_prompt = "Workflow prompt body used as codex instruction."

    write_workflow_file!(Workflow.workflow_file_path(), prompt: workflow_prompt)
    assert Config.workflow_prompt() == workflow_prompt
  end

  test "remote workspace lifecycle uses ssh host aliases from worker config" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-remote-workspace-#{System.unique_integer([:positive])}"
      )

    previous_path = System.get_env("PATH")
    previous_trace = System.get_env("SYMP_TEST_SSH_TRACE")

    on_exit(fn ->
      restore_env("PATH", previous_path)
      restore_env("SYMP_TEST_SSH_TRACE", previous_trace)
    end)

    try do
      trace_file = Path.join(test_root, "ssh.trace")
      fake_ssh = Path.join(test_root, "ssh")
      workspace_root = "~/.symphony-remote-workspaces"
      workspace_path = "/remote/home/.symphony-remote-workspaces/MT-SSH-WS"

      File.mkdir_p!(test_root)
      System.put_env("SYMP_TEST_SSH_TRACE", trace_file)
      System.put_env("PATH", test_root <> ":" <> (previous_path || ""))

      File.write!(fake_ssh, """
      #!/bin/sh
      trace_file="${SYMP_TEST_SSH_TRACE:-/tmp/symphony-fake-ssh.trace}"
      printf 'ARGV:%s\\n' "$*" >> "$trace_file"

      case "$*" in
        *"__SYMPHONY_WORKSPACE__"*)
          printf '%s\\t%s\\t%s\\n' '__SYMPHONY_WORKSPACE__' '1' '#{workspace_path}'
          ;;
      esac

      exit 0
      """)

      File.chmod!(fake_ssh, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        worker_ssh_hosts: ["worker-01:2200"],
        hook_before_run: "echo before-run",
        hook_after_run: "echo after-run",
        hook_before_remove: "echo before-remove"
      )

      assert Config.settings!().worker.ssh_hosts == ["worker-01:2200"]
      assert Config.settings!().workspace.root == workspace_root
      assert {:ok, ^workspace_path} = Workspace.create_for_issue("MT-SSH-WS", "worker-01:2200")
      assert :ok = Workspace.run_before_run_hook(workspace_path, "MT-SSH-WS", "worker-01:2200")
      assert :ok = Workspace.run_after_run_hook(workspace_path, "MT-SSH-WS", "worker-01:2200")
      assert :ok = Workspace.remove_issue_workspaces("MT-SSH-WS", "worker-01:2200")

      trace = File.read!(trace_file)
      assert trace =~ "-p 2200 worker-01 bash -lc"
      assert trace =~ "__SYMPHONY_WORKSPACE__"
      assert trace =~ "~/.symphony-remote-workspaces/MT-SSH-WS"
      assert trace =~ "${workspace#~/}"
      assert trace =~ "echo before-run"
      assert trace =~ "echo after-run"
      assert trace =~ "echo before-remove"
      assert trace =~ "rm -rf"
      assert trace =~ workspace_path
    after
      File.rm_rf(test_root)
    end
  end

  describe "workspace.skills_source auto-provisioning" do
    defp build_skills_source(root, content) do
      skills_source = Path.join(root, "skills-source")
      File.mkdir_p!(Path.join(skills_source, "commit"))
      File.write!(Path.join([skills_source, "commit", "SKILL.md"]), content)
      skills_source
    end

    defp count_occurrences(haystack, needle) do
      haystack |> String.split(needle) |> length() |> Kernel.-(1)
    end

    # Shared tail for after_create hooks that need a real git commit to test
    # repo-wins precedence against: `setup_lines` is prepended verbatim, then
    # `git init -b main -q` / `git add -A` / commit everything.
    defp commit_all_hook(setup_lines) do
      """
      #{setup_lines}
      git init -b main -q
      git add -A
      git -c user.name=t -c user.email=t@t commit -q -m initial
      """
    end

    test "fresh create with clone hook copies skills into default targets and excludes them from git" do
      test_root =
        Path.join(
          System.tmp_dir!(),
          "symphony-elixir-workspace-skills-fresh-#{System.unique_integer([:positive])}"
        )

      try do
        template_repo = Path.join(test_root, "source")
        workspace_root = Path.join(test_root, "workspaces")
        skills_source = build_skills_source(test_root, "commit skill v1")

        init_git_repo!(template_repo, %{"README.md" => "hello\n"})

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          hook_after_create: "git clone --depth 1 #{template_repo} .",
          workspace_skills_source: skills_source
        )

        assert {:ok, workspace} = Workspace.create_for_issue("SK-1")

        assert File.read!(Path.join([workspace, ".codex", "skills", "commit", "SKILL.md"])) ==
                 "commit skill v1"

        assert File.read!(Path.join([workspace, ".claude", "skills", "commit", "SKILL.md"])) ==
                 "commit skill v1"

        exclude = File.read!(Path.join([workspace, ".git", "info", "exclude"]))
        assert count_occurrences(exclude, "/.codex/skills/") == 1
        assert count_occurrences(exclude, "/.claude/skills/") == 1
      after
        File.rm_rf(test_root)
      end
    end

    test "reuse refreshes skills content and keeps exclude entries and unrelated files intact" do
      test_root =
        Path.join(
          System.tmp_dir!(),
          "symphony-elixir-workspace-skills-reuse-#{System.unique_integer([:positive])}"
        )

      try do
        workspace_root = Path.join(test_root, "workspaces")
        skills_source = build_skills_source(test_root, "commit skill v1")

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          hook_after_create: "git init -b main -q",
          workspace_skills_source: skills_source
        )

        assert {:ok, first_workspace} = Workspace.create_for_issue("SK-REUSE")

        assert File.read!(Path.join([first_workspace, ".codex", "skills", "commit", "SKILL.md"])) ==
                 "commit skill v1"

        # Sanity check: the copied skill is untracked (the hook only ran `git
        # init`, nothing was ever added/committed) — proving that a later
        # refresh below exercises the untracked-refresh path, not the
        # repo-wins skip path.
        assert {"", 0} =
                 System.cmd("git", ["-C", first_workspace, "ls-files", "--", ".codex/skills"], stderr_to_stdout: true)

        File.write!(Path.join(first_workspace, "local-progress.txt"), "in progress\n")

        # Refresh the source skill content between the two creates.
        File.write!(Path.join([skills_source, "commit", "SKILL.md"]), "commit skill v2")

        assert {:ok, second_workspace} = Workspace.create_for_issue("SK-REUSE")
        assert second_workspace == first_workspace

        assert File.read!(Path.join([second_workspace, ".codex", "skills", "commit", "SKILL.md"])) ==
                 "commit skill v2"

        assert File.read!(Path.join(second_workspace, "local-progress.txt")) == "in progress\n"

        exclude = File.read!(Path.join([second_workspace, ".git", "info", "exclude"]))
        assert count_occurrences(exclude, "/.codex/skills/") == 1
        assert count_occurrences(exclude, "/.claude/skills/") == 1
      after
        File.rm_rf(test_root)
      end
    end

    test "repo-tracked skill dirs win over skills_source" do
      test_root =
        Path.join(
          System.tmp_dir!(),
          "symphony-elixir-workspace-skills-repo-wins-#{System.unique_integer([:positive])}"
        )

      try do
        workspace_root = Path.join(test_root, "workspaces")
        skills_source = build_skills_source(test_root, "operator version")
        File.mkdir_p!(Path.join(skills_source, "extra"))
        File.write!(Path.join([skills_source, "extra", "SKILL.md"]), "extra skill")

        hook =
          commit_all_hook("""
          mkdir -p .codex/skills/commit
          printf 'repo version' > .codex/skills/commit/SKILL.md
          """)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          hook_after_create: hook,
          workspace_skills_source: skills_source
        )

        assert {:ok, workspace} = Workspace.create_for_issue("SK-REPO-WINS")

        # The repo's own tracked commit skill is untouched by the operator's
        # skills_source...
        assert File.read!(Path.join([workspace, ".codex", "skills", "commit", "SKILL.md"])) ==
                 "repo version"

        # ...while entries the repo doesn't track are still copied in
        # additively.
        assert File.read!(Path.join([workspace, ".codex", "skills", "extra", "SKILL.md"])) ==
                 "extra skill"

        assert {status, 0} =
                 System.cmd("git", ["-C", workspace, "status", "--porcelain"], stderr_to_stdout: true)

        assert String.trim(status) == ""
      after
        File.rm_rf(test_root)
      end
    end

    test "tracked symlink target is skipped entirely" do
      test_root =
        Path.join(
          System.tmp_dir!(),
          "symphony-elixir-workspace-skills-symlink-target-#{System.unique_integer([:positive])}"
        )

      try do
        workspace_root = Path.join(test_root, "workspaces")
        skills_source = build_skills_source(test_root, "operator version")
        File.mkdir_p!(Path.join(skills_source, "extra"))
        File.write!(Path.join([skills_source, "extra", "SKILL.md"]), "extra skill")

        hook =
          commit_all_hook("""
          mkdir -p .codex/skills/commit .claude
          printf 'repo version' > .codex/skills/commit/SKILL.md
          ln -s ../.codex/skills .claude/skills
          """)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          hook_after_create: hook,
          workspace_skills_source: skills_source
        )

        assert {:ok, workspace} = Workspace.create_for_issue("SK-SYMLINK-TARGET")

        # Nothing was written through the `.claude/skills` symlink — its
        # resolved directory (`.codex/skills`) still only has what the repo
        # committed plus the additive `extra/` copy from (a) above.
        assert File.read!(Path.join([workspace, ".claude", "skills", "commit", "SKILL.md"])) ==
                 "repo version"

        assert File.read!(Path.join([workspace, ".codex", "skills", "extra", "SKILL.md"])) ==
                 "extra skill"

        # The `.claude/skills` symlink itself was never touched: nothing was
        # ever written to it directly (writes only ever went through
        # `.codex/skills`), confirmed by it still resolving as the exact
        # same symlink git committed.
        assert {:ok, "../.codex/skills"} =
                 File.read_link(Path.join([workspace, ".claude", "skills"]))

        exclude = File.read!(Path.join([workspace, ".git", "info", "exclude"]))
        assert exclude =~ "/.codex/skills/"
        refute exclude =~ "/.claude/skills/"

        assert {status, 0} =
                 System.cmd("git", ["-C", workspace, "status", "--porcelain"], stderr_to_stdout: true)

        assert String.trim(status) == ""
      after
        File.rm_rf(test_root)
      end
    end

    test "exclude hygiene works when .git is a file (worktree / --separate-git-dir)" do
      test_root =
        Path.join(
          System.tmp_dir!(),
          "symphony-elixir-workspace-skills-gitdir-file-#{System.unique_integer([:positive])}"
        )

      try do
        workspace_root = Path.join(test_root, "workspaces")
        skills_source = build_skills_source(test_root, "commit skill v1")

        # `--separate-git-dir` makes `.git` a *file* pointing at the real git
        # directory instead of a directory — the layout `git worktree` and
        # `--separate-git-dir` clones use, and the regression this test
        # guards: exclude lines must land in the *real* `info/exclude`, not a
        # hand-built `<workspace>/.git/info/exclude`. The hook's cwd is the
        # workspace itself, so `$PWD-gitdir` is a sibling path that still
        # lands under `test_root` for cleanup.
        hook =
          commit_all_hook("""
          git init --separate-git-dir "$PWD-gitdir" -b main -q
          printf 'hello' > README.md
          """)

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          hook_after_create: hook,
          workspace_skills_source: skills_source
        )

        assert {:ok, workspace} = Workspace.create_for_issue("SK-GITDIR-FILE")

        refute File.dir?(Path.join(workspace, ".git"))
        assert File.regular?(Path.join(workspace, ".git"))

        assert File.read!(Path.join([workspace, ".codex", "skills", "commit", "SKILL.md"])) ==
                 "commit skill v1"

        assert {status, 0} =
                 System.cmd("git", ["-C", workspace, "status", "--porcelain"], stderr_to_stdout: true)

        assert String.trim(status) == ""

        assert {real_exclude_path, 0} =
                 System.cmd("git", ["-C", workspace, "rev-parse", "--git-path", "info/exclude"], stderr_to_stdout: true)

        exclude = real_exclude_path |> String.trim() |> Path.expand(workspace) |> File.read!()
        assert count_occurrences(exclude, "/.codex/skills/") == 1
        assert count_occurrences(exclude, "/.claude/skills/") == 1
      after
        File.rm_rf(test_root)
      end
    end

    test "missing skills_source on fresh create returns an error and removes the created workspace" do
      test_root =
        Path.join(
          System.tmp_dir!(),
          "symphony-elixir-workspace-skills-missing-#{System.unique_integer([:positive])}"
        )

      try do
        workspace_root = Path.join(test_root, "workspaces")
        missing_source = Path.join(test_root, "does-not-exist")

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          workspace_skills_source: missing_source
        )

        expanded_missing_source = Path.expand(missing_source)

        assert {:error, {:workspace_skills_source_missing, ^expanded_missing_source}} =
                 Workspace.create_for_issue("SK-MISSING")

        refute File.exists?(Path.join(workspace_root, "SK-MISSING"))
      after
        File.rm_rf(test_root)
      end
    end

    test "custom skills_targets only populates the configured target" do
      test_root =
        Path.join(
          System.tmp_dir!(),
          "symphony-elixir-workspace-skills-custom-target-#{System.unique_integer([:positive])}"
        )

      try do
        workspace_root = Path.join(test_root, "workspaces")
        skills_source = build_skills_source(test_root, "commit skill v1")

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          workspace_skills_source: skills_source,
          workspace_skills_targets: [".codex/skills"]
        )

        assert {:ok, workspace} = Workspace.create_for_issue("SK-CUSTOM")

        assert File.read!(Path.join([workspace, ".codex", "skills", "commit", "SKILL.md"])) ==
                 "commit skill v1"

        refute File.exists?(Path.join(workspace, ".claude"))
      after
        File.rm_rf(test_root)
      end
    end

    test "schema rejects skills_targets entries that escape the workspace" do
      assert {:error, {:invalid_workflow_config, escape_message}} =
               Schema.parse(%{
                 tracker: %{kind: "memory"},
                 workspace: %{skills_targets: ["../escape"]}
               })

      assert escape_message =~ "skills_targets"

      assert {:error, {:invalid_workflow_config, absolute_message}} =
               Schema.parse(%{
                 tracker: %{kind: "memory"},
                 workspace: %{skills_targets: ["/abs"]}
               })

      assert absolute_message =~ "skills_targets"
    end

    test "schema rejects workspace.skills_source combined with worker.ssh_hosts" do
      assert {:error, {:invalid_workflow_config, message}} =
               Schema.parse(%{
                 tracker: %{kind: "memory"},
                 workspace: %{skills_source: "/opt/skills"},
                 worker: %{ssh_hosts: ["alice@host"]}
               })

      assert message =~ "workspace.skills_source"
      assert message =~ "worker.ssh_hosts"
    end

    test "no skills_source configured leaves workspaces untouched" do
      workspace_root =
        Path.join(
          System.tmp_dir!(),
          "symphony-elixir-workspace-skills-unset-#{System.unique_integer([:positive])}"
        )

      try do
        write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace_root)

        assert {:ok, workspace} = Workspace.create_for_issue("SK-UNSET")
        refute File.exists?(Path.join(workspace, ".codex"))
        refute File.exists?(Path.join(workspace, ".claude"))
      after
        File.rm_rf(workspace_root)
      end
    end

    test "non-git workspace still receives copied skills without an exclude file" do
      test_root =
        Path.join(
          System.tmp_dir!(),
          "symphony-elixir-workspace-skills-nongit-#{System.unique_integer([:positive])}"
        )

      try do
        workspace_root = Path.join(test_root, "workspaces")
        skills_source = build_skills_source(test_root, "commit skill v1")

        write_workflow_file!(Workflow.workflow_file_path(),
          workspace_root: workspace_root,
          workspace_skills_source: skills_source
        )

        assert {:ok, workspace} = Workspace.create_for_issue("SK-NONGIT")

        assert File.read!(Path.join([workspace, ".codex", "skills", "commit", "SKILL.md"])) ==
                 "commit skill v1"

        refute File.exists?(Path.join(workspace, ".git"))
      after
        File.rm_rf(test_root)
      end
    end
  end
end
