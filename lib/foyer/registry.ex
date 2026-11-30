defmodule Foyer.Registry do
  @moduledoc """
  The record of workspaces foyer created, kept so `foyer list` can show them across every repo and
  `foyer resume` can find one by name.

  Each workspace is one JSON file, `<state root>/workspaces/<md5 of the workspace path>.json`, holding
  `name`, `path`, `repo` (the main workspace root of the repo it belongs to, or null when unknown) and
  `created_at`. One file per workspace keeps two concurrent `foyer create` runs from overwriting each
  other's entries. All file access goes through a `Foyer.Runner`.

  Only workspaces made by `foyer create` are recorded; `foyer remove` deletes their entries. A
  workspace made with plain `jj workspace add` never appears, and one forgotten with plain
  `jj workspace forget` keeps its entry until the file is deleted by hand.
  """

  @type entry :: %{
          name: String.t(),
          path: String.t(),
          repo: String.t() | nil,
          file: String.t()
        }

  @doc """
  Resolve foyer's state root. Precedence:

    1. `$FOYER_STATE_HOME`
    2. `$XDG_STATE_HOME/foyer`
    3. `$HOME/.local/state/foyer`

  An empty variable counts as unset. Returns nil when none resolves.
  """
  @spec state_root() :: String.t() | nil
  def state_root do
    cond do
      override = env("FOYER_STATE_HOME") -> override
      xdg = env("XDG_STATE_HOME") -> Path.join(xdg, "foyer")
      home = env("HOME") -> Path.join([home, ".local", "state", "foyer"])
      true -> nil
    end
  end

  @doc "The directory holding the entry files under a state root."
  @spec dir(String.t()) :: String.t()
  def dir(state_root), do: Path.join(state_root, "workspaces")

  @doc "The entry file for a workspace path."
  @spec entry_file(String.t(), String.t()) :: String.t()
  def entry_file(state_root, path) do
    Path.join(dir(state_root), Base.encode16(:erlang.md5(path), case: :lower) <> ".json")
  end

  @doc """
  Record a workspace. Overwrites any entry for the same path. Returns `:ok` or
  `{:error, message}`.
  """
  @spec record(module(), String.t(), %{name: String.t(), path: String.t(), repo: String.t() | nil}) ::
          :ok | {:error, String.t()}
  def record(runner, state_root, %{name: name, path: path, repo: repo}) do
    file = entry_file(state_root, path)

    entry = %{
      "name" => name,
      "path" => path,
      "repo" => repo,
      "created_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }

    with {:ok, json} <- encode(entry),
         {:error, reason} <- runner.write_file(file, json) do
      {:error, "could not write #{file}: #{format_reason(reason)}"}
    end
  end

  @doc """
  Read every entry. Returns `{entries, warnings}`: a file that cannot be read, is not JSON, lacks
  a non-empty string `name` without line breaks or an absolute `path`, or has a `repo` that is
  neither a string nor null is skipped with a warning naming it. A registry directory that cannot be listed is one warning. Files not ending in `.json`
  (such as a temp file a crashed write left behind) are ignored.
  """
  @spec read(module(), String.t()) :: {[entry()], [String.t()]}
  def read(runner, state_root) do
    dir = dir(state_root)

    case runner.list_files(dir) do
      {:ok, files} -> read_entries(runner, files)
      {:error, reason} -> {[], ["could not list #{dir}: #{format_reason(reason)}"]}
    end
  end

  @doc """
  The error message for commands that need the registry when `state_root/0` is nil.
  """
  @spec no_state_root_message() :: String.t()
  def no_state_root_message,
    do: "no state directory for the foyer registry (set FOYER_STATE_HOME, XDG_STATE_HOME or HOME)"

  defp read_entries(runner, files) do
    files
    |> Enum.filter(&String.ends_with?(&1, ".json"))
    |> Enum.reduce({[], []}, fn file, {entries, warnings} ->
      case read_entry(runner, file) do
        {:ok, entry} -> {[entry | entries], warnings}
        :error -> {entries, ["skipped unreadable registry entry #{file}" | warnings]}
      end
    end)
    |> then(fn {entries, warnings} -> {Enum.reverse(entries), Enum.reverse(warnings)} end)
  end

  @doc """
  Delete every entry for which `match?` returns true. Returns the warnings from reading plus one
  message per entry file that could not be deleted.
  """
  @spec drop(module(), String.t(), (entry() -> boolean())) :: [String.t()]
  def drop(runner, state_root, match?) do
    {entries, warnings} = read(runner, state_root)

    failures =
      for entry <- entries, match?.(entry), {:error, reason} <- [runner.rm(entry.file)] do
        "could not delete registry entry #{entry.file}: #{format_reason(reason)}"
      end

    warnings ++ failures
  end

  @doc """
  Pick the entry `foyer resume` acts on.

  With `to` set, the entry must have that path and `name`. Without it, the candidates are the
  entries named `name`; when any of them belong to `current_repo`, only those count. Exactly one
  candidate must remain.
  """
  @spec find([entry()], String.t(), String.t() | nil, String.t() | nil) :: {:ok, entry()} | {:error, String.t()}
  def find(entries, name, to, current_repo)

  def find(entries, name, to, _current_repo) when is_binary(to) do
    case Enum.find(entries, &(&1.name == name and &1.path == to)) do
      nil -> {:error, "no foyer workspace named #{name} at #{to}"}
      entry -> {:ok, entry}
    end
  end

  def find(entries, name, nil, current_repo) do
    named = Enum.filter(entries, &(&1.name == name))

    candidates =
      case Enum.filter(named, &(current_repo != nil and &1.repo == current_repo)) do
        [] -> named
        in_repo -> in_repo
      end

    case candidates do
      [] ->
        {:error, "no foyer workspace named #{name} (see foyer list)"}

      [entry] ->
        {:ok, entry}

      several ->
        paths = Enum.map_join(several, "\n", &("  " <> &1.path))
        {:error, "several foyer workspaces are named #{name}; pick one with --to:\n#{paths}"}
    end
  end

  defp read_entry(runner, file) do
    with {:ok, data} <- runner.read_file(file),
         {:ok, %{"name" => name, "path" => path} = map} when is_binary(name) and is_binary(path) <-
           JSON.decode(data),
         true <- valid_name?(name) and Path.type(path) == :absolute,
         repo when is_binary(repo) or is_nil(repo) <- Map.get(map, "repo") do
      {:ok, %{name: name, path: path, repo: repo, file: file}}
    else
      _ -> :error
    end
  end

  defp valid_name?(name), do: name != "" and not String.contains?(name, ["\n", "\r"])

  defp encode(entry) do
    {:ok, JSON.encode!(entry)}
  rescue
    e -> {:error, "could not encode registry entry: #{Exception.message(e)}"}
  end

  defp format_reason(reason) when is_atom(reason), do: :file.format_error(reason) |> to_string()
  defp format_reason(reason), do: inspect(reason)

  defp env(name) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end
end
