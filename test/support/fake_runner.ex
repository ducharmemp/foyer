defmodule Foyer.FakeRunner do
  @moduledoc false
  # A `Foyer.Runner` for tests. It records every command through an Agent and
  # answers filesystem questions and command results from a configured script.
  #
  # Configure per test with `start/1`:
  #
  #   Foyer.FakeRunner.start(
  #     dirs: ["/repo-existing"],           # paths dir?/1 returns true for
  #     files: ["/repo-x/.foyer/setup.sh"], # paths file?/1 returns true for
  #     executables: %{                      # dir => list_executables/1 result
  #       "/cfg/hooks/create" => ["/cfg/hooks/create/10-a", "/cfg/hooks/create/20-b"]
  #     },
  #     results: %{                          # {command, args} => run/3 result
  #       {"jj", ["workspace", "root"]} => {:ok, "/repo\n"},
  #       {"bash", ["/repo-x/.foyer/setup.sh"]} => {:error, {1, "boom"}}
  #     },
  #     default: {:ok, ""},                  # result for unlisted commands
  #     contents: %{"/state/x.json" => "{}"}, # in-memory file system for read_file/write_file/rm/list_files
  #     fail_paths: %{"/state/x.json" => :eacces}, # write_file/rm on these paths return {:error, reason}
  #     read_errors: %{"/state/workspaces" => :eacces}, # read_file/list_files on these paths return {:error, reason}
  #     deletes: %{{"jj", ["workspace", "forget", "x"]} => ["/w/.jj/repo"]} # run/3 removes these from contents
  #   )
  #
  # `calls/0` returns the recorded commands, newest last, each as
  # `{command, args, opts}`. read_file/write_file/rm/list_files are not recorded there;
  # `contents/0` returns the in-memory file map after them.

  @behaviour Foyer.Runner

  @agent __MODULE__

  def start(config \\ []) do
    stop()

    state = %{
      dirs: MapSet.new(config[:dirs] || []),
      files: MapSet.new(config[:files] || []),
      executables: config[:executables] || %{},
      results: config[:results] || %{},
      default: Keyword.get(config, :default, {:ok, ""}),
      contents: config[:contents] || %{},
      fail_paths: config[:fail_paths] || %{},
      read_errors: config[:read_errors] || %{},
      deletes: config[:deletes] || %{},
      calls: []
    }

    {:ok, _pid} = Agent.start_link(fn -> state end, name: @agent)
    :ok
  end

  def stop do
    case Process.whereis(@agent) do
      nil -> :ok
      pid -> if Process.alive?(pid), do: safe_stop(pid), else: :ok
    end
  end

  defp safe_stop(pid) do
    Agent.stop(pid)
  catch
    :exit, _ -> :ok
  end

  def calls do
    Agent.get(@agent, fn s -> Enum.reverse(s.calls) end)
  end

  def contents do
    Agent.get(@agent, fn s -> s.contents end)
  end

  @impl true
  def run(command, args, opts) do
    Agent.get_and_update(@agent, fn s ->
      contents = Map.drop(s.contents, Map.get(s.deletes, {command, args}, []))
      state = %{s | calls: [{command, args, opts} | s.calls], contents: contents}
      result = Map.get(s.results, {command, args}, s.default)
      {result, state}
    end)
  end

  @impl true
  def dir?(path) do
    Agent.get(@agent, fn s -> MapSet.member?(s.dirs, path) end)
  end

  @impl true
  def file?(path) do
    Agent.get(@agent, fn s -> MapSet.member?(s.files, path) end)
  end

  @impl true
  def list_executables(dir) do
    Agent.get(@agent, fn s -> Map.get(s.executables, dir, []) end)
  end

  @impl true
  def read_file(path) do
    Agent.get(@agent, fn s ->
      case {Map.fetch(s.read_errors, path), Map.fetch(s.contents, path)} do
        {{:ok, reason}, _} -> {:error, reason}
        {:error, {:ok, data}} -> {:ok, data}
        {:error, :error} -> {:error, :enoent}
      end
    end)
  end

  @impl true
  def write_file(path, data) do
    Agent.get_and_update(@agent, fn s ->
      case Map.fetch(s.fail_paths, path) do
        {:ok, reason} -> {{:error, reason}, s}
        :error -> {:ok, %{s | contents: Map.put(s.contents, path, IO.iodata_to_binary(data))}}
      end
    end)
  end

  @impl true
  def rm(path) do
    Agent.get_and_update(@agent, fn s ->
      case Map.fetch(s.fail_paths, path) do
        {:ok, reason} -> {{:error, reason}, s}
        :error -> {:ok, %{s | contents: Map.delete(s.contents, path)}}
      end
    end)
  end

  @impl true
  def list_files(dir) do
    Agent.get(@agent, fn s ->
      case Map.fetch(s.read_errors, dir) do
        {:ok, reason} -> {:error, reason}
        :error -> {:ok, s.contents |> Map.keys() |> Enum.filter(&(Path.dirname(&1) == dir)) |> Enum.sort()}
      end
    end)
  end
end
