defmodule Foyer.WorkspaceTest do
  use ExUnit.Case, async: false

  alias Foyer.FakeRunner
  alias Foyer.Registry
  alias Foyer.Workspace

  setup do
    on_exit(&FakeRunner.stop/0)
    :ok
  end

  describe "add_args/3" do
    test "minimal: name and destination only" do
      assert Workspace.add_args("feat", "/repo-feat", %{}) ==
               ["workspace", "add", "--name", "feat", "/repo-feat"]
    end

    test "includes revision and message when present, destination stays last" do
      args =
        Workspace.add_args("feat", "/repo-feat", %{revision: "@", message: "start feat"})

      assert args ==
               ["workspace", "add", "--name", "feat", "--revision", "@", "--message",
                "start feat", "/repo-feat"]

      assert List.last(args) == "/repo-feat"
    end

    test "omits flags for nil or empty values" do
      assert Workspace.add_args("feat", "/d", %{revision: nil, message: ""}) ==
               ["workspace", "add", "--name", "feat", "/d"]
    end
  end

  describe "resolve_destination/1" do
    test "explicit destination wins and is expanded" do
      dest = Workspace.resolve_destination(%{name: "x", destination: "/tmp/here"})
      assert dest == "/tmp/here"
    end

    test "defaults to sibling <repo>-<name> of the repo root" do
      dest = Workspace.resolve_destination(%{name: "feat", repo_root: "/home/m/proj"})
      assert dest == "/home/m/proj-feat"
    end

    test "nil when neither destination nor repo_root is known" do
      assert Workspace.resolve_destination(%{name: "feat"}) == nil
    end
  end

  describe "create/2 name validation" do
    test "empty name is rejected" do
      FakeRunner.start()
      assert {:error, "workspace name is required"} = Workspace.create(FakeRunner, %{name: ""})
    end

    test "missing name is rejected" do
      FakeRunner.start()
      assert {:error, "workspace name is required"} = Workspace.create(FakeRunner, %{})
    end
  end

  describe "create/2 destination guards" do
    test "refuses when destination cannot be determined" do
      FakeRunner.start()
      assert {:error, msg} = Workspace.create(FakeRunner, %{name: "feat"})
      assert msg =~ "could not determine a destination"
    end

    test "refuses an existing destination without running jj" do
      FakeRunner.start(dirs: ["/repo-feat"])

      assert {:error, msg} =
               Workspace.create(FakeRunner, %{name: "feat", destination: "/repo-feat"})

      assert msg =~ "already exists"
      assert FakeRunner.calls() == []
    end
  end

  describe "create/2 happy path" do
    test "runs jj workspace add with the computed args" do
      FakeRunner.start()

      assert {:ok, result} =
               Workspace.create(FakeRunner, %{name: "feat", repo_root: "/home/m/proj"})

      assert result.destination == "/home/m/proj-feat"

      assert [{"jj", args, _opts}] = FakeRunner.calls()
      assert args == ["workspace", "add", "--name", "feat", "/home/m/proj-feat"]
    end

    test "reports :none when no setup script exists" do
      FakeRunner.start()

      assert {:ok, %{furnish: :none}} =
               Workspace.create(FakeRunner, %{name: "feat", destination: "/dest"})
    end
  end

  describe "create/2 furnishing" do
    test "runs .foyer/setup.sh with cwd, JJ_WORKSPACE_ROOT and FOYER_WORKSPACE set" do
      script = "/dest/.foyer/setup.sh"

      FakeRunner.start(
        files: [script],
        results: %{{"bash", [script]} => {:ok, "ok"}}
      )

      assert {:ok, %{furnish: :ok}} =
               Workspace.create(FakeRunner, %{name: "feat", destination: "/dest"})

      calls = FakeRunner.calls()
      assert {"bash", [^script], opts} = List.last(calls)
      assert opts[:cd] == "/dest"
      assert opts[:env] == [{"JJ_WORKSPACE_ROOT", "/dest"}, {"FOYER_WORKSPACE", "feat"}]
    end

    test "FOYER_WORKSPACE is the workspace name, JJ_WORKSPACE_ROOT the directory — not swapped" do
      script = "/proj-md-test/.foyer/setup.sh"

      FakeRunner.start(
        files: [script],
        results: %{{"bash", [script]} => {:ok, "ok"}}
      )

      assert {:ok, %{furnish: :ok}} =
               Workspace.create(FakeRunner, %{name: "md-test", repo_root: "/proj"})

      assert {"bash", [^script], opts} = List.last(FakeRunner.calls())
      env = opts[:env]
      assert Enum.find_value(env, fn {k, v} -> k == "FOYER_WORKSPACE" && v end) == "md-test"
      assert Enum.find_value(env, fn {k, v} -> k == "JJ_WORKSPACE_ROOT" && v end) == "/proj-md-test"
    end

    test "reports {:failed, msg} when the setup script fails, but the workspace exists" do
      script = "/dest/.foyer/setup.sh"

      FakeRunner.start(
        files: [script],
        results: %{{"bash", [script]} => {:error, {1, "boom\n"}}}
      )

      assert {:ok, %{destination: "/dest", furnish: {:failed, "boom"}}} =
               Workspace.create(FakeRunner, %{name: "feat", destination: "/dest"})
    end

    test "skips furnishing with furnish: false and never checks for the script" do
      FakeRunner.start(files: ["/dest/.foyer/setup.sh"])

      assert {:ok, %{furnish: :skipped}} =
               Workspace.create(FakeRunner, %{
                 name: "feat",
                 destination: "/dest",
                 furnish: false
               })

      # only the jj add ran; no bash call
      assert Enum.all?(FakeRunner.calls(), fn {cmd, _, _} -> cmd == "jj" end)
    end
  end

  describe "create/2 global hooks" do
    test "runs create hooks AFTER the project setup script, with cwd and env set" do
      setup_script = "/dest/.foyer/setup.sh"
      hook = "/cfg/hooks/create/10-a"

      FakeRunner.start(
        files: [setup_script],
        executables: %{"/cfg/hooks/create" => [hook]},
        results: %{{"bash", [setup_script]} => {:ok, ""}, {"bash", [hook]} => {:ok, ""}}
      )

      assert {:ok, %{furnish: :ok, hooks: [{^hook, :ok}]}} =
               Workspace.create(FakeRunner, %{
                 name: "feat",
                 destination: "/dest",
                 hooks_dir: "/cfg/hooks/create"
               })

      # order: jj add, then the project setup.sh, then the global hook
      calls = FakeRunner.calls()

      assert [
               {"jj", ["workspace", "add" | _], _},
               {"bash", [^setup_script], _},
               {"bash", [^hook], hook_opts}
             ] = calls

      assert hook_opts[:cd] == "/dest"
      assert hook_opts[:env] == [{"JJ_WORKSPACE_ROOT", "/dest"}, {"FOYER_WORKSPACE", "feat"}]
    end

    test "runs multiple create hooks in listed order" do
      dir = "/cfg/hooks/create"
      a = "#{dir}/10-a"
      b = "#{dir}/20-b"

      FakeRunner.start(
        executables: %{dir => [a, b]},
        results: %{{"bash", [a]} => {:ok, ""}, {"bash", [b]} => {:ok, ""}}
      )

      assert {:ok, %{hooks: [{^a, :ok}, {^b, :ok}]}} =
               Workspace.create(FakeRunner, %{
                 name: "feat",
                 destination: "/dest",
                 hooks_dir: dir
               })

      # the two hooks run in listed order, after the jj add
      assert [
               {"jj", ["workspace", "add" | _], _},
               {"bash", [^a], _},
               {"bash", [^b], _}
             ] = FakeRunner.calls()
    end

    test "a failing create hook is reported but the create still succeeds" do
      hook = "/cfg/hooks/create/10-a"

      FakeRunner.start(
        executables: %{"/cfg/hooks/create" => [hook]},
        results: %{{"bash", [hook]} => {:error, {1, "nope\n"}}}
      )

      assert {:ok, %{hooks: [{^hook, {:failed, "nope"}}]}} =
               Workspace.create(FakeRunner, %{
                 name: "feat",
                 destination: "/dest",
                 hooks_dir: "/cfg/hooks/create"
               })
    end

    test "hooks is empty when no hooks_dir is given" do
      FakeRunner.start()

      assert {:ok, %{hooks: []}} =
               Workspace.create(FakeRunner, %{name: "feat", destination: "/dest"})
    end
  end

  describe "create/2 jj failure" do
    test "maps a non-zero jj exit to an error and does not furnish" do
      FakeRunner.start(
        files: ["/dest/.foyer/setup.sh"],
        results: %{{"jj", ["workspace", "add", "--name", "feat", "/dest"]} => {:error, {1, "nope"}}}
      )

      assert {:error, msg} =
               Workspace.create(FakeRunner, %{name: "feat", destination: "/dest"})

      assert msg =~ "jj workspace add failed"
      assert msg =~ "nope"
      # furnish must not run after a failed add
      refute Enum.any?(FakeRunner.calls(), fn {cmd, _, _} -> cmd == "bash" end)
    end
  end

  describe "remove/2 name validation" do
    test "empty name is rejected" do
      FakeRunner.start()
      assert {:error, "workspace name is required"} = Workspace.remove(FakeRunner, %{name: ""})
    end

    test "missing name is rejected" do
      FakeRunner.start()
      assert {:error, "workspace name is required"} = Workspace.remove(FakeRunner, %{})
    end
  end

  describe "remove/2 forget-then-teardown order" do
    test "forgets the workspace BEFORE running teardown" do
      script = "/dest/.foyer/teardown.sh"

      FakeRunner.start(
        files: [script],
        results: %{{"bash", [script]} => {:ok, "bye"}}
      )

      assert {:ok, %{name: "feat", directory: "/dest", teardown: :ok}} =
               Workspace.remove(FakeRunner, %{name: "feat", destination: "/dest"})

      # order is load-bearing: jj forget must precede the teardown bash call so
      # the directory is untracked (and self-deletable) when teardown runs.
      calls = FakeRunner.calls()
      assert [{"jj", ["workspace", "forget", "feat"], _}, {"bash", [^script], _}] = calls
    end

    test "teardown runs with cwd, JJ_WORKSPACE_ROOT and FOYER_WORKSPACE set to the directory and name" do
      script = "/dest/.foyer/teardown.sh"

      FakeRunner.start(
        files: [script],
        results: %{{"bash", [script]} => {:ok, "ok"}}
      )

      assert {:ok, %{teardown: :ok}} =
               Workspace.remove(FakeRunner, %{name: "feat", destination: "/dest"})

      assert {"bash", [^script], opts} = List.last(FakeRunner.calls())
      assert opts[:cd] == "/dest"
      assert opts[:env] == [{"JJ_WORKSPACE_ROOT", "/dest"}, {"FOYER_WORKSPACE", "feat"}]
    end

    test "teardown FOYER_WORKSPACE is the name, JJ_WORKSPACE_ROOT the directory — not swapped" do
      script = "/proj-md-test/.foyer/teardown.sh"

      FakeRunner.start(
        files: [script],
        results: %{{"bash", [script]} => {:ok, "ok"}}
      )

      assert {:ok, %{teardown: :ok}} =
               Workspace.remove(FakeRunner, %{name: "md-test", repo_root: "/proj"})

      assert {"bash", [^script], opts} = List.last(FakeRunner.calls())
      env = opts[:env]
      assert Enum.find_value(env, fn {k, v} -> k == "FOYER_WORKSPACE" && v end) == "md-test"
      assert Enum.find_value(env, fn {k, v} -> k == "JJ_WORKSPACE_ROOT" && v end) == "/proj-md-test"
    end
  end

  describe "remove/2 teardown outcomes" do
    test "reports :none when no teardown script exists" do
      FakeRunner.start()

      assert {:ok, %{teardown: :none}} =
               Workspace.remove(FakeRunner, %{name: "feat", destination: "/dest"})

      # forget still ran
      assert [{"jj", ["workspace", "forget", "feat"], _}] = FakeRunner.calls()
    end

    test "reports :none when the directory cannot be resolved, but still forgets" do
      FakeRunner.start()

      assert {:ok, %{directory: nil, teardown: :none}} =
               Workspace.remove(FakeRunner, %{name: "feat"})

      assert [{"jj", ["workspace", "forget", "feat"], _}] = FakeRunner.calls()
    end

    test "reports {:failed, msg} when teardown fails, workspace is still forgotten" do
      script = "/dest/.foyer/teardown.sh"

      FakeRunner.start(
        files: [script],
        results: %{{"bash", [script]} => {:error, {1, "boom\n"}}}
      )

      assert {:ok, %{name: "feat", teardown: {:failed, "boom"}}} =
               Workspace.remove(FakeRunner, %{name: "feat", destination: "/dest"})
    end
  end

  describe "remove/2 global hooks" do
    test "runs remove hooks BEFORE the project teardown script, with cwd and env set" do
      teardown_script = "/dest/.foyer/teardown.sh"
      hook = "/cfg/hooks/remove/10-a"

      FakeRunner.start(
        files: [teardown_script],
        executables: %{"/cfg/hooks/remove" => [hook]},
        results: %{{"bash", [teardown_script]} => {:ok, ""}, {"bash", [hook]} => {:ok, ""}}
      )

      assert {:ok, %{teardown: :ok, hooks: [{^hook, :ok}]}} =
               Workspace.remove(FakeRunner, %{
                 name: "feat",
                 destination: "/dest",
                 hooks_dir: "/cfg/hooks/remove"
               })

      # order is load-bearing: jj forget, then the global hook, THEN teardown.
      # A teardown may self-delete the directory, so hooks run before it.
      calls = FakeRunner.calls()

      assert [
               {"jj", ["workspace", "forget", "feat"], _},
               {"bash", [^hook], hook_opts},
               {"bash", [^teardown_script], _}
             ] = calls

      assert hook_opts[:cd] == "/dest"
      assert hook_opts[:env] == [{"JJ_WORKSPACE_ROOT", "/dest"}, {"FOYER_WORKSPACE", "feat"}]
    end

    test "a failing remove hook is reported but the remove still succeeds" do
      hook = "/cfg/hooks/remove/10-a"

      FakeRunner.start(
        executables: %{"/cfg/hooks/remove" => [hook]},
        results: %{{"bash", [hook]} => {:error, {1, "nope\n"}}}
      )

      assert {:ok, %{hooks: [{^hook, {:failed, "nope"}}]}} =
               Workspace.remove(FakeRunner, %{
                 name: "feat",
                 destination: "/dest",
                 hooks_dir: "/cfg/hooks/remove"
               })
    end

    test "hooks is empty when no hooks_dir is given" do
      FakeRunner.start()

      assert {:ok, %{hooks: []}} =
               Workspace.remove(FakeRunner, %{name: "feat", destination: "/dest"})
    end
  end

  describe "remove/2 jj failure" do
    test "a failed forget aborts and never runs teardown" do
      script = "/dest/.foyer/teardown.sh"

      FakeRunner.start(
        files: [script],
        results: %{{"jj", ["workspace", "forget", "feat"]} => {:error, {1, "no such workspace"}}}
      )

      assert {:error, msg} =
               Workspace.remove(FakeRunner, %{name: "feat", destination: "/dest"})

      assert msg =~ "jj workspace forget failed"
      assert msg =~ "no such workspace"
      refute Enum.any?(FakeRunner.calls(), fn {cmd, _, _} -> cmd == "bash" end)
    end
  end

  @state "/state"

  defp record!(name, path, repo) do
    :ok = Registry.record(FakeRunner, @state, %{name: name, path: path, repo: repo})
  end

  defp registry_names do
    {entries, []} = Registry.read(FakeRunner, @state)
    entries |> Enum.map(& &1.name) |> Enum.sort()
  end

  describe "main_root/2" do
    test "nil root is nil" do
      FakeRunner.start()
      assert Workspace.main_root(FakeRunner, nil) == nil
    end

    test "a main workspace (no .jj/repo file) is its own root" do
      FakeRunner.start()
      assert Workspace.main_root(FakeRunner, "/code/repo") == "/code/repo"
    end

    test "a secondary workspace follows .jj/repo to the main workspace" do
      FakeRunner.start(contents: %{"/code/repo-w1/.jj/repo" => "../../repo/.jj/repo"})
      assert Workspace.main_root(FakeRunner, "/code/repo-w1") == "/code/repo"
    end

    test "an absolute .jj/repo path is followed too" do
      FakeRunner.start(contents: %{"/w/.jj/repo" => "/elsewhere/main/.jj/repo\n"})
      assert Workspace.main_root(FakeRunner, "/w") == "/elsewhere/main"
    end
  end

  describe "create/2 registry" do
    test "records the workspace with the main repo root" do
      FakeRunner.start(contents: %{"/code/repo-w1/.jj/repo" => "../../repo/.jj/repo"})

      assert {:ok, %{registry: :ok}} =
               Workspace.create(FakeRunner, %{name: "feat", repo_root: "/code/repo-w1", state_root: @state})

      assert {[entry], []} = Registry.read(FakeRunner, @state)
      assert %{name: "feat", path: "/code/repo-w1-feat", repo: "/code/repo"} = entry
    end

    test "no state root records nothing and reports :none" do
      FakeRunner.start()

      assert {:ok, %{registry: :none}} =
               Workspace.create(FakeRunner, %{name: "feat", destination: "/dest", state_root: nil})

      assert FakeRunner.contents() == %{}
    end

    test "a write failure is reported and the create still succeeds" do
      FakeRunner.start(fail_paths: %{Registry.entry_file(@state, "/dest") => :eacces})

      assert {:ok, %{registry: {:failed, msg}, furnish: :none}} =
               Workspace.create(FakeRunner, %{name: "feat", destination: "/dest", state_root: @state})

      assert msg =~ "permission denied"
    end

    test "a failed jj add records nothing" do
      FakeRunner.start(results: %{{"jj", ["workspace", "add", "--name", "feat", "/dest"]} => {:error, {1, "no"}}})

      assert {:error, _} = Workspace.create(FakeRunner, %{name: "feat", destination: "/dest", state_root: @state})
      assert FakeRunner.contents() == %{}
    end
  end

  describe "remove/2 registry" do
    test "drops entries with the name in the same repo, not others" do
      FakeRunner.start()
      record!("feat", "/custom", "/code/repo")
      record!("feat", "/other-feat", "/other")
      record!("keep", "/code/repo-keep", "/code/repo")

      assert {:ok, %{registry: :ok}} =
               Workspace.remove(FakeRunner, %{name: "feat", repo_root: "/code/repo", state_root: @state})

      assert {entries, []} = Registry.read(FakeRunner, @state)
      assert entries |> Enum.map(&{&1.name, &1.repo}) |> Enum.sort() == [{"feat", "/other"}, {"keep", "/code/repo"}]
    end

    test "resolves the repo before forget, so a command that deletes .jj cannot hide it" do
      pointer = "/code/repo-w1/.jj/repo"

      FakeRunner.start(
        contents: %{pointer => "../../repo/.jj/repo"},
        deletes: %{{"jj", ["workspace", "forget", "feat"]} => [pointer]}
      )

      record!("feat", "/code/repo-w1", "/code/repo")

      assert {:ok, %{registry: :ok}} =
               Workspace.remove(FakeRunner, %{name: "feat", repo_root: "/code/repo-w1", state_root: @state})

      refute Map.has_key?(FakeRunner.contents(), pointer)
      assert registry_names() == []
    end

    test "with no repo, drops by name and resolved directory" do
      FakeRunner.start()
      record!("feat", "/dest", nil)
      record!("feat", "/elsewhere", nil)

      assert {:ok, %{registry: :ok}} =
               Workspace.remove(FakeRunner, %{name: "feat", destination: "/dest", state_root: @state})

      assert {[%{path: "/elsewhere"}], []} = Registry.read(FakeRunner, @state)
    end

    test "with neither repo nor directory, drops nothing and reports :unknown" do
      FakeRunner.start()
      record!("feat", "/dest", nil)

      assert {:ok, %{registry: :unknown}} = Workspace.remove(FakeRunner, %{name: "feat", state_root: @state})
      assert registry_names() == ["feat"]
    end

    test "no state root reads and drops nothing and reports :none" do
      FakeRunner.start(read_errors: %{"/state/workspaces" => :eacces})

      assert {:ok, %{registry: :none}} =
               Workspace.remove(FakeRunner, %{name: "feat", repo_root: "/code/repo", state_root: nil})
    end

    test "with --to, drops only the entry at that path" do
      FakeRunner.start()
      record!("feat", "/r-feat", "/r")
      record!("feat", "/custom", "/r")

      assert {:ok, %{registry: :ok}} =
               Workspace.remove(FakeRunner, %{name: "feat", destination: "/custom", repo_root: "/r", state_root: @state})

      assert {[%{path: "/r-feat"}], []} = Registry.read(FakeRunner, @state)
    end

    test "a relative --to is expanded before matching" do
      FakeRunner.start()
      record!("feat", Path.expand("rel-feat"), "/r")

      assert {:ok, %{registry: :ok}} =
               Workspace.remove(FakeRunner, %{name: "feat", destination: "rel-feat", repo_root: "/r", state_root: @state})

      assert registry_names() == []
    end

    test "a delete failure is reported and the remove still succeeds" do
      file = Registry.entry_file(@state, "/dest")
      FakeRunner.start(fail_paths: %{file => :eacces}, contents: %{file => JSON.encode!(%{"name" => "feat", "path" => "/dest", "repo" => "/r"})})

      assert {:ok, %{registry: {:failed, [msg]}, teardown: :none}} =
               Workspace.remove(FakeRunner, %{name: "feat", repo_root: "/r", state_root: @state})

      assert msg =~ "could not delete registry entry #{file}"
    end

    test "a failed forget drops nothing" do
      FakeRunner.start(results: %{{"jj", ["workspace", "forget", "feat"]} => {:error, {1, "no such workspace"}}})
      record!("feat", "/r-feat", "/r")

      assert {:error, _} = Workspace.remove(FakeRunner, %{name: "feat", repo_root: "/r", state_root: @state})
      assert registry_names() == ["feat"]
    end
  end

  describe "resume/2" do
    test "runs setup then the create hooks in the recorded workspace, with its env" do
      script = "/r-feat/.foyer/setup.sh"
      hook = "/cfg/hooks/create/10-a"

      FakeRunner.start(dirs: ["/r-feat"], files: [script], executables: %{"/cfg/hooks/create" => [hook]})
      record!("feat", "/r-feat", "/r")

      assert {:ok, %{destination: "/r-feat", furnish: :ok, hooks: [{^hook, :ok}], warnings: []}} =
               Workspace.resume(FakeRunner, %{name: "feat", state_root: @state, hooks_dir: "/cfg/hooks/create"})

      env = [{"JJ_WORKSPACE_ROOT", "/r-feat"}, {"FOYER_WORKSPACE", "feat"}]

      assert [
               {"bash", [^script], [cd: "/r-feat", env: ^env]},
               {"bash", [^hook], [cd: "/r-feat", env: ^env]}
             ] = FakeRunner.calls()
    end

    test "prefers the workspace in the current repo, resolved to the main root" do
      FakeRunner.start(dirs: ["/code/repo-feat", "/other-feat"], contents: %{"/code/repo-w1/.jj/repo" => "../../repo/.jj/repo"})
      record!("feat", "/other-feat", "/other")
      record!("feat", "/code/repo-feat", "/code/repo")

      assert {:ok, %{destination: "/code/repo-feat"}} =
               Workspace.resume(FakeRunner, %{name: "feat", repo_root: "/code/repo-w1", state_root: @state})
    end

    test "--to picks by path, expanded" do
      FakeRunner.start(dirs: ["/a/feat", "/b/feat"])
      record!("feat", "/a/feat", "/a")
      record!("feat", "/b/feat", "/b")

      assert {:ok, %{destination: "/b/feat"}} =
               Workspace.resume(FakeRunner, %{name: "feat", destination: "/b/x/../feat", state_root: @state})
    end

    test "an ambiguous name is an error and runs nothing" do
      FakeRunner.start(dirs: ["/a/feat", "/b/feat"])
      record!("feat", "/a/feat", "/a")
      record!("feat", "/b/feat", "/b")

      assert {:error, msg} = Workspace.resume(FakeRunner, %{name: "feat", state_root: @state})
      assert msg =~ "several foyer workspaces are named feat"
      assert FakeRunner.calls() == []
    end

    test "an unknown name is an error" do
      FakeRunner.start()
      assert {:error, "no foyer workspace named feat (see foyer list)"} =
               Workspace.resume(FakeRunner, %{name: "feat", state_root: @state})
    end

    test "an empty --to counts as no --to" do
      FakeRunner.start(dirs: ["/r-feat"])
      record!("feat", "/r-feat", "/r")

      assert {:ok, %{destination: "/r-feat"}} =
               Workspace.resume(FakeRunner, %{name: "feat", destination: "", state_root: @state})
    end

    test "a failing setup script is reported and the hooks still run" do
      script = "/r-feat/.foyer/setup.sh"
      hook = "/cfg/hooks/create/10-a"

      FakeRunner.start(
        dirs: ["/r-feat"],
        files: [script],
        executables: %{"/cfg/hooks/create" => [hook]},
        results: %{{"bash", [script]} => {:error, {1, "boom\n"}}}
      )

      record!("feat", "/r-feat", "/r")

      assert {:ok, %{furnish: {:failed, "boom"}, hooks: [{^hook, :ok}]}} =
               Workspace.resume(FakeRunner, %{name: "feat", state_root: @state, hooks_dir: "/cfg/hooks/create"})
    end

    test "a missing directory is an error and runs nothing" do
      FakeRunner.start(files: ["/r-feat/.foyer/setup.sh"])
      record!("feat", "/r-feat", "/r")

      assert {:error, "workspace directory is missing: /r-feat"} =
               Workspace.resume(FakeRunner, %{name: "feat", state_root: @state})

      assert FakeRunner.calls() == []
    end

    test "unreadable entries come back as warnings" do
      FakeRunner.start(dirs: ["/r-feat"], contents: %{"/state/workspaces/bad.json" => "x"})
      record!("feat", "/r-feat", "/r")

      assert {:ok, %{warnings: ["skipped unreadable registry entry /state/workspaces/bad.json"]}} =
               Workspace.resume(FakeRunner, %{name: "feat", state_root: @state})
    end

    test "no state root is an error" do
      FakeRunner.start()
      assert {:error, msg} = Workspace.resume(FakeRunner, %{name: "feat", state_root: nil})
      assert msg =~ "no state directory"
    end

    test "an empty name is an error" do
      assert {:error, "workspace name is required"} = Workspace.resume(FakeRunner, %{name: ""})
    end
  end
end
