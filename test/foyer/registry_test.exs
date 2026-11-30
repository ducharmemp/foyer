defmodule Foyer.RegistryTest do
  use ExUnit.Case, async: false

  alias Foyer.FakeRunner
  alias Foyer.Registry

  @root "/state"

  setup do
    saved = Map.new(["FOYER_STATE_HOME", "XDG_STATE_HOME", "HOME"], fn k -> {k, System.get_env(k)} end)

    on_exit(fn ->
      FakeRunner.stop()

      for {k, v} <- saved do
        if v, do: System.put_env(k, v), else: System.delete_env(k)
      end
    end)

    :ok
  end

  defp entry_json(fields), do: JSON.encode!(fields)

  describe "state_root/0" do
    test "FOYER_STATE_HOME wins" do
      System.put_env("FOYER_STATE_HOME", "/override")
      System.put_env("XDG_STATE_HOME", "/xdg")
      assert Registry.state_root() == "/override"
    end

    test "falls back to XDG_STATE_HOME/foyer" do
      System.delete_env("FOYER_STATE_HOME")
      System.put_env("XDG_STATE_HOME", "/xdg")
      assert Registry.state_root() == "/xdg/foyer"
    end

    test "falls back to HOME/.local/state/foyer" do
      System.delete_env("FOYER_STATE_HOME")
      System.delete_env("XDG_STATE_HOME")
      System.put_env("HOME", "/home/me")
      assert Registry.state_root() == "/home/me/.local/state/foyer"
    end

    test "empty variables count as unset" do
      System.put_env("FOYER_STATE_HOME", "")
      System.put_env("XDG_STATE_HOME", "")
      System.put_env("HOME", "/home/me")
      assert Registry.state_root() == "/home/me/.local/state/foyer"
    end

    test "nil when nothing resolves" do
      System.delete_env("FOYER_STATE_HOME")
      System.delete_env("XDG_STATE_HOME")
      System.delete_env("HOME")
      assert Registry.state_root() == nil
    end
  end

  describe "entry_file/2" do
    test "is the md5 of the path under workspaces/" do
      assert Registry.entry_file(@root, "x") == "/state/workspaces/9dd4e461268c8034f5c8564e155c67a6.json"
    end
  end

  describe "record/3 and read/2" do
    test "a recorded entry reads back with its fields" do
      FakeRunner.start()

      assert :ok = Registry.record(FakeRunner, @root, %{name: "feat", path: "/r-feat", repo: "/r"})

      assert {[entry], []} = Registry.read(FakeRunner, @root)
      assert entry == %{name: "feat", path: "/r-feat", repo: "/r", file: Registry.entry_file(@root, "/r-feat")}

      assert %{"created_at" => created_at} = JSON.decode!(FakeRunner.contents()[entry.file])
      assert {:ok, _, 0} = DateTime.from_iso8601(created_at)
    end

    test "a nil repo is stored and read back as nil" do
      FakeRunner.start()
      :ok = Registry.record(FakeRunner, @root, %{name: "feat", path: "/r-feat", repo: nil})
      assert {[%{repo: nil}], []} = Registry.read(FakeRunner, @root)
    end

    test "recording the same path twice keeps one entry" do
      FakeRunner.start()
      :ok = Registry.record(FakeRunner, @root, %{name: "a", path: "/p", repo: "/r"})
      :ok = Registry.record(FakeRunner, @root, %{name: "b", path: "/p", repo: "/r"})
      assert {[%{name: "b"}], []} = Registry.read(FakeRunner, @root)
    end

    test "a write failure is an error naming the file" do
      file = Registry.entry_file(@root, "/p")
      FakeRunner.start(fail_paths: %{file => :eacces})

      assert {:error, msg} = Registry.record(FakeRunner, @root, %{name: "a", path: "/p", repo: nil})
      assert msg =~ file
      assert msg =~ "permission denied"
    end

    test "an empty or missing registry reads as no entries" do
      FakeRunner.start()
      assert {[], []} = Registry.read(FakeRunner, @root)
    end

    test "files not ending in .json are ignored" do
      FakeRunner.start(contents: %{"/state/workspaces/abc.json.tmp.12" => "garbage"})
      assert {[], []} = Registry.read(FakeRunner, @root)
    end

    test "bad JSON and wrong shapes are skipped with a warning each" do
      good = entry_json(%{"name" => "ok", "path" => "/ok", "repo" => nil})

      FakeRunner.start(
        contents: %{
          "/state/workspaces/1.json" => "not json",
          "/state/workspaces/2.json" => "[1, 2]",
          "/state/workspaces/3.json" => entry_json(%{"name" => "x"}),
          "/state/workspaces/4.json" => entry_json(%{"name" => "x", "path" => "/x", "repo" => 5}),
          "/state/workspaces/5.json" => entry_json(%{"name" => "x", "path" => "rel/x"}),
          "/state/workspaces/6.json" => entry_json(%{"name" => "a\nb", "path" => "/x"}),
          "/state/workspaces/7.json" => entry_json(%{"name" => "", "path" => "/x"}),
          "/state/workspaces/8.json" => "",
          "/state/workspaces/9.json" => good
        }
      )

      assert {[%{name: "ok"}], warnings} = Registry.read(FakeRunner, @root)

      assert warnings == Enum.map(1..8, &"skipped unreadable registry entry /state/workspaces/#{&1}.json")
    end

    test "a file that cannot be read is skipped with a warning" do
      FakeRunner.start(
        contents: %{"/state/workspaces/a.json" => entry_json(%{"name" => "a", "path" => "/a"})},
        read_errors: %{"/state/workspaces/a.json" => :eacces}
      )

      assert {[], ["skipped unreadable registry entry /state/workspaces/a.json"]} = Registry.read(FakeRunner, @root)
    end

    test "a registry directory that cannot be listed is a warning" do
      FakeRunner.start(read_errors: %{"/state/workspaces" => :eacces})
      assert {[], ["could not list /state/workspaces: permission denied"]} = Registry.read(FakeRunner, @root)
    end

    test "a name that cannot be encoded as JSON is an error, not a crash" do
      FakeRunner.start()
      assert {:error, msg} = Registry.record(FakeRunner, @root, %{name: <<255>>, path: "/p", repo: nil})
      assert msg =~ "could not encode registry entry"
      assert FakeRunner.contents() == %{}
    end

    test "a non-atom write error is shown with inspect" do
      file = Registry.entry_file(@root, "/p")
      FakeRunner.start(fail_paths: %{file => {:weird, 1}})
      assert {:error, msg} = Registry.record(FakeRunner, @root, %{name: "a", path: "/p", repo: nil})
      assert msg =~ "{:weird, 1}"
    end
  end

  describe "drop/3" do
    test "deletes the matching entries only" do
      FakeRunner.start()
      :ok = Registry.record(FakeRunner, @root, %{name: "a", path: "/a", repo: "/r"})
      :ok = Registry.record(FakeRunner, @root, %{name: "b", path: "/b", repo: "/r"})

      assert [] = Registry.drop(FakeRunner, @root, &(&1.name == "a"))
      assert {[%{name: "b"}], []} = Registry.read(FakeRunner, @root)
    end

    test "reports a delete failure and read warnings" do
      file = Registry.entry_file(@root, "/a")
      FakeRunner.start(
        fail_paths: %{file => :eacces},
        contents: %{
          "/state/workspaces/bad.json" => "x",
          file => entry_json(%{"name" => "a", "path" => "/a", "repo" => nil})
        }
      )

      assert [read_warning, delete_failure] = Registry.drop(FakeRunner, @root, fn _ -> true end)
      assert read_warning =~ "skipped unreadable registry entry /state/workspaces/bad.json"
      assert delete_failure =~ "could not delete registry entry #{file}"
    end
  end

  describe "find/4" do
    defp e(name, path, repo), do: %{name: name, path: path, repo: repo, file: path}

    test "a nil current repo does not prefer entries whose repo is nil" do
      entries = [e("feat", "/a", nil), e("feat", "/b", "/b")]
      assert {:error, msg} = Registry.find(entries, "feat", nil, nil)
      assert msg =~ "several foyer workspaces are named feat"
    end

    test "two matches in the current repo are ambiguous, and other repos are not listed" do
      entries = [e("feat", "/r-a", "/r"), e("feat", "/r-b", "/r"), e("feat", "/s", "/s")]
      assert {:error, msg} = Registry.find(entries, "feat", nil, "/r")
      assert msg == "several foyer workspaces are named feat; pick one with --to:\n  /r-a\n  /r-b"
    end

    test "a unique name matches" do
      entry = e("feat", "/r-feat", "/r")
      assert {:ok, ^entry} = Registry.find([entry, e("other", "/o", "/r")], "feat", nil, nil)
    end

    test "prefers the entry in the current repo" do
      mine = e("feat", "/r-feat", "/r")
      assert {:ok, ^mine} = Registry.find([e("feat", "/s-feat", "/s"), mine], "feat", nil, "/r")
    end

    test "falls back to every repo when none is in the current one" do
      other = e("feat", "/s-feat", "/s")
      assert {:ok, ^other} = Registry.find([other], "feat", nil, "/r")
    end

    test "several matches is an error listing their paths" do
      entries = [e("feat", "/s-feat", "/s"), e("feat", "/t-feat", "/t")]
      assert {:error, msg} = Registry.find(entries, "feat", nil, nil)
      assert msg =~ "several foyer workspaces are named feat"
      assert msg =~ "/s-feat"
      assert msg =~ "/t-feat"
      assert msg =~ "--to"
    end

    test "no match is an error pointing at foyer list" do
      assert {:error, "no foyer workspace named feat (see foyer list)"} = Registry.find([], "feat", nil, nil)
    end

    test "--to selects by path and name" do
      entries = [e("feat", "/s-feat", "/s"), e("feat", "/t-feat", "/t")]
      assert {:ok, %{path: "/t-feat"}} = Registry.find(entries, "feat", "/t-feat", "/s")
    end

    test "--to with no entry at that path is an error, with no fallback to the name" do
      entries = [e("feat", "/s-feat", "/s")]
      assert {:error, "no foyer workspace named feat at /elsewhere"} = Registry.find(entries, "feat", "/elsewhere", nil)
    end

    test "--to requires the name to match too" do
      entries = [e("other", "/s-feat", "/s")]
      assert {:error, "no foyer workspace named feat at /s-feat"} = Registry.find(entries, "feat", "/s-feat", nil)
    end
  end
end
