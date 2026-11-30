defmodule Foyer.Workspace do
  @moduledoc """
  The core of foyer: create a jj workspace, then furnish it; furnish it again on
  resume; forget it and tear it down on remove. Create and remove also keep the
  workspace registry (`Foyer.Registry`) current.

  Pure decision logic where it can be — building the `jj workspace add`
  argument list, resolving the destination, choosing the furnish step — with
  every side effect pushed through a `Foyer.Runner`. That split is what makes
  the module testable: a fake runner records the commands foyer would run and
  answers filesystem questions, so a test asserts on behavior without a jj repo.
  """

  @type opts :: %{
          required(:name) => String.t(),
          optional(:destination) => String.t() | nil,
          optional(:revision) => String.t() | nil,
          optional(:message) => String.t() | nil,
          optional(:repo_root) => String.t() | nil,
          optional(:furnish) => boolean(),
          optional(:hooks_dir) => String.t() | nil,
          optional(:state_root) => String.t() | nil
        }

  alias Foyer.Hooks
  alias Foyer.Registry

  @setup_rel ".foyer/setup.sh"
  @teardown_rel ".foyer/teardown.sh"

  @doc """
  Create a workspace and furnish it.

  `runner` is a module implementing `Foyer.Runner`. Returns
  `{:ok, %{destination: dest, furnish: status, hooks: results, registry: registry}}`
  or `{:error, reason}`. The furnish status is `:ok`, `:none`, `:skipped`, or
  `{:failed, message}`; `hooks` is the list of `{path, status}` from the global
  create hooks (see `Foyer.Hooks`), empty when none ran; reason is a
  human-readable string.

  After `jj workspace add` succeeds, the workspace is recorded in the registry
  under `:state_root` (see `Foyer.Registry`). `registry` is `:ok`, `:none` when
  no state root was given, or `{:failed, message}`; a failed record never fails
  the create, because the workspace already exists.

  The global create hooks run AFTER the project `.foyer/setup.sh`, so the
  project furnishes the room first and the user's hooks act on the finished
  workspace.
  """
  @spec create(module(), opts()) :: {:ok, map()} | {:error, String.t()}
  def create(runner, %{name: name} = opts) when is_binary(name) and name != "" do
    destination = resolve_destination(opts)

    cond do
      destination == nil ->
        {:error, "could not determine a destination for workspace '#{name}'"}

      runner.dir?(destination) ->
        {:error, "destination already exists: #{destination}"}

      true ->
        with :ok <- add_workspace(runner, name, destination, opts) do
          registry = record(runner, name, destination, opts)
          furnish = furnish(runner, destination, opts)
          hooks = Hooks.run(runner, Map.get(opts, :hooks_dir), destination, env_for(destination, name))
          {:ok, %{destination: destination, furnish: furnish, hooks: hooks, registry: registry}}
        end
    end
  end

  def create(_runner, _opts), do: {:error, "workspace name is required"}

  @doc """
  Remove a workspace: `jj workspace forget`, then run its teardown.

  The order is deliberate. jj forgets the workspace first, so by the time
  `.foyer/teardown.sh` runs the directory is no longer a tracked workspace. A
  teardown script can therefore clean up freely — including deleting its own
  directory (`rm -rf "$JJ_WORKSPACE_ROOT"`) for self-removal — without leaving
  jj tracking a path that is gone. foyer itself never deletes workspace files;
  whether the directory survives is the script's decision.

  The global remove hooks run BEFORE the project `.foyer/teardown.sh`. A
  teardown script may delete its own directory (self-removal); running the hooks
  first guarantees they see a directory that still exists.

  After a successful forget, the workspace's registry entries are deleted: those
  with this name in the same repo (and at `:destination`, when it is given), or,
  when the repo is unknown, those with this name at the resolved directory. The
  repo is resolved before the forget.

  Returns `{:ok, %{name: name, directory: dir, hooks: results, teardown: status, registry: registry}}`
  or `{:error, reason}`. teardown status is `:ok`, `:none`, `:skipped`, or
  `{:failed, message}`; `hooks` is the list of `{path, status}` from the global
  remove hooks (see `Foyer.Hooks`), empty when none ran. `registry` is `:ok`,
  `:none` when no state root was given, `:unknown` when neither the repo nor the
  directory is known, or `{:failed, messages}` when registry entries could not be
  read or deleted (including unreadable entries for other workspaces).
  """
  @spec remove(module(), opts()) :: {:ok, map()} | {:error, String.t()}
  def remove(runner, %{name: name} = opts) when is_binary(name) and name != "" do
    directory = resolve_destination(opts)
    state_root = Map.get(opts, :state_root)
    repo = main_root(runner, Map.get(opts, :repo_root))
    to = explicit_destination(opts)

    with :ok <- forget_workspace(runner, name) do
      registry = drop(runner, state_root, name, repo, to || directory, to != nil)
      hooks = Hooks.run(runner, Map.get(opts, :hooks_dir), directory, env_for(directory, name))
      teardown = teardown(runner, directory, opts)
      {:ok, %{name: name, directory: directory, hooks: hooks, teardown: teardown, registry: registry}}
    end
  end

  def remove(_runner, _opts), do: {:error, "workspace name is required"}

  @doc """
  Furnish an existing workspace again: look it up in the registry, then run its
  `.foyer/setup.sh` and the global create hooks, as `create/2` does after
  `jj workspace add`.

  The workspace is found by `:name`, and by `:destination` when given (see
  `Foyer.Registry.find/4`); otherwise entries in the repo of `:repo_root` are
  preferred. Returns `{:ok, %{destination: dest, furnish: status, hooks: results, warnings: warnings}}`
  or `{:error, reason}`; `warnings` lists unreadable registry entries. A
  workspace directory that no longer exists is an error.
  """
  @spec resume(module(), opts()) :: {:ok, map()} | {:error, String.t()}
  def resume(runner, %{name: name} = opts) when is_binary(name) and name != "" do
    case Map.get(opts, :state_root) do
      nil ->
        {:error, Registry.no_state_root_message()}

      state_root ->
        {entries, warnings} = Registry.read(runner, state_root)
        to = explicit_destination(opts)

        with {:ok, entry} <- Registry.find(entries, name, to, main_root(runner, Map.get(opts, :repo_root))),
             :ok <- require_dir(runner, entry.path) do
          furnish = furnish(runner, entry.path, %{name: name})
          hooks = Hooks.run(runner, Map.get(opts, :hooks_dir), entry.path, env_for(entry.path, name))
          {:ok, %{destination: entry.path, furnish: furnish, hooks: hooks, warnings: warnings}}
        end
    end
  end

  def resume(_runner, _opts), do: {:error, "workspace name is required"}

  @doc """
  The main workspace root of the repo that workspace root `root` belongs to. A
  secondary workspace's `.jj/repo` is a file holding the path of the main
  workspace's `.jj/repo` directory, relative to its own `.jj`; the main
  workspace's `.jj/repo` is that directory, so reading it fails and `root` is
  returned. nil for a nil root.
  """
  @spec main_root(module(), String.t() | nil) :: String.t() | nil
  def main_root(_runner, nil), do: nil

  def main_root(runner, root) do
    jj = Path.join(root, ".jj")

    case runner.read_file(Path.join(jj, "repo")) do
      {:ok, rel} -> rel |> String.trim() |> Path.expand(jj) |> Path.dirname() |> Path.dirname()
      {:error, _} -> root
    end
  end

  @doc """
  The argument list foyer passes to `jj workspace add`. Public so tests can
  assert on it directly. Order is stable: flags first, destination last.
  """
  @spec add_args(String.t(), String.t(), opts()) :: [String.t()]
  def add_args(name, destination, opts) do
    ["workspace", "add", "--name", name]
    |> append_opt("--revision", Map.get(opts, :revision))
    |> append_opt("--message", Map.get(opts, :message))
    |> Kernel.++([destination])
  end

  @doc """
  Resolve the destination directory. An explicit `:destination` wins. Otherwise
  place the workspace as a sibling of the repo root named `<repo>-<name>`,
  matching open-floorplan's default layout. Returns nil when neither is known.
  """
  @spec resolve_destination(opts()) :: String.t() | nil
  def resolve_destination(%{destination: dest}) when is_binary(dest) and dest != "" do
    Path.expand(dest)
  end

  def resolve_destination(%{name: name, repo_root: root})
      when is_binary(root) and root != "" do
    base = Path.basename(root)
    parent = Path.dirname(root)
    Path.join(parent, "#{base}-#{name}")
  end

  def resolve_destination(_), do: nil

  # Run `jj workspace add`, mapping a non-zero exit to a readable error.
  defp add_workspace(runner, name, destination, opts) do
    args = add_args(name, destination, opts)

    case runner.run("jj", args, []) do
      {:ok, _output} -> :ok
      {:error, {_code, output}} -> {:error, "jj workspace add failed: #{String.trim(output)}"}
    end
  end

  # Run `jj workspace forget <name>`, mapping a non-zero exit to a readable
  # error. Runs before teardown so the directory is untracked when it runs.
  defp forget_workspace(runner, name) do
    case runner.run("jj", ["workspace", "forget", name], []) do
      {:ok, _output} -> :ok
      {:error, {_code, output}} -> {:error, "jj workspace forget failed: #{String.trim(output)}"}
    end
  end

  # Furnish the new room. If the project committed a `.foyer/setup.sh`, run it
  # with cwd = the new workspace and JJ_WORKSPACE_ROOT + FOYER_WORKSPACE
  # exported, exactly as jj sets JJ_WORKSPACE_ROOT for a `util exec` alias.
  # Returns one of:
  #
  #   :skipped        — furnishing was disabled with furnish: false
  #   :none           — no setup script in the workspace, nothing to run
  #   :ok             — the setup script ran and succeeded
  #   {:failed, msg}  — the setup script ran and failed (reported, never hidden)
  #
  # A missing script is not a failure; furnishing is optional. A script that
  # runs and fails IS reported — the workspace exists, but setup did not finish.
  defp furnish(_runner, _destination, %{furnish: false}), do: :skipped

  defp furnish(runner, destination, %{name: name}) do
    script = Path.join(destination, @setup_rel)

    if runner.file?(script) do
      env = env_for(destination, name)

      case runner.run("bash", [script], cd: destination, env: env) do
        {:ok, _} -> :ok
        {:error, {_code, output}} -> {:failed, String.trim(output)}
      end
    else
      :none
    end
  end

  # Tear down a removed workspace. jj has already forgotten it, so the directory
  # is untracked when this runs. If the (now-untracked) directory still holds an
  # executable `.foyer/teardown.sh`, run it with cwd = that directory and
  # JJ_WORKSPACE_ROOT + FOYER_WORKSPACE set, mirroring the furnish contract.
  # Returns:
  #
  #   :none           — no directory could be resolved, or no teardown script
  #   :ok             — the teardown script ran and succeeded
  #   {:failed, msg}  — the teardown script ran and failed (reported)
  #
  # A teardown script may delete its own directory (self-removal); foyer never
  # deletes workspace files itself.
  defp teardown(_runner, nil, _opts), do: :none

  defp teardown(runner, directory, %{name: name}) do
    script = Path.join(directory, @teardown_rel)

    if runner.file?(script) do
      env = env_for(directory, name)

      case runner.run("bash", [script], cd: directory, env: env) do
        {:ok, _} -> :ok
        {:error, {_code, output}} -> {:failed, String.trim(output)}
      end
    else
      :none
    end
  end

  # The environment foyer exports into every script it runs (project setup.sh /
  # teardown.sh and the user-global hooks): the workspace directory as
  # JJ_WORKSPACE_ROOT (matching what jj sets for a `util exec` alias) and the
  # workspace name as FOYER_WORKSPACE, so a script can act on the name — e.g.
  # create a bookmark with `jj bookmark create "$FOYER_WORKSPACE" -r @`.
  defp env_for(directory, name) do
    [{"JJ_WORKSPACE_ROOT", directory}, {"FOYER_WORKSPACE", name}]
  end

  defp record(_runner, _name, _destination, %{state_root: nil}), do: :none

  defp record(runner, name, destination, %{state_root: state_root} = opts) do
    entry = %{name: name, path: destination, repo: main_root(runner, Map.get(opts, :repo_root))}

    case Registry.record(runner, state_root, entry) do
      :ok -> :ok
      {:error, message} -> {:failed, message}
    end
  end

  defp record(_runner, _name, _destination, _opts), do: :none

  defp drop(_runner, nil, _name, _repo, _directory, _explicit), do: :none
  defp drop(_runner, _state_root, _name, nil, nil, _explicit), do: :unknown

  defp drop(runner, state_root, name, repo, directory, explicit) do
    match? =
      cond do
        repo && explicit -> &(&1.name == name and &1.repo == repo and &1.path == directory)
        repo -> &(&1.name == name and &1.repo == repo)
        true -> &(&1.name == name and &1.path == directory)
      end

    case Registry.drop(runner, state_root, match?) do
      [] -> :ok
      messages -> {:failed, messages}
    end
  end

  defp explicit_destination(opts) do
    case Map.get(opts, :destination) do
      dest when is_binary(dest) and dest != "" -> Path.expand(dest)
      _ -> nil
    end
  end

  defp require_dir(runner, path) do
    if runner.dir?(path), do: :ok, else: {:error, "workspace directory is missing: #{path}"}
  end

  defp append_opt(args, _flag, nil), do: args
  defp append_opt(args, _flag, ""), do: args
  defp append_opt(args, flag, value), do: args ++ [flag, value]
end
