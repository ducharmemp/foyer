defmodule Foyer.CLI do
  @moduledoc """
  Command-line entry point (the escript `main_module`).

  Usage:

      foyer create <name> [--to <dir>] [--rev <revset>] [--branch <name>] [--remote <r>] [-m <message>] [--no-furnish]
      foyer remove <name> [--to <dir>]
      foyer list
      foyer resume <name> [--to <dir>]
      foyer help
      foyer version

  Invoked either directly (`foyer create feature-x`) or through the jj alias
  `jj foyer create feature-x`, which runs `jj util exec -- foyer …` with
  JJ_WORKSPACE_ROOT set to the current workspace. foyer reads that variable to
  locate the repo; outside the alias it falls back to `jj workspace root`.
  """

  alias Foyer.Hooks
  alias Foyer.Registry
  alias Foyer.Workspace

  @runner Foyer.Runner.System

  @doc "Escript entry point."
  @spec main([String.t()]) :: no_return()
  def main(argv), do: argv |> run(@runner) |> halt()

  @doc """
  Dispatch on argv with an explicit runner. Returns `{:ok, message}` or
  `{:error, message}` so tests drive the whole CLI without exiting the VM.
  """
  @spec run([String.t()], module()) :: {:ok, String.t()} | {:error, String.t()}
  def run(argv, runner)

  def run(["create" | rest], runner), do: create(rest, runner)
  def run(["remove" | rest], runner), do: remove(rest, runner)
  def run(["list"], runner), do: list(runner)
  def run(["list", help], _runner) when help in ["--help", "-h"], do: {:ok, usage()}
  def run(["list" | rest], _runner), do: {:error, "list takes no arguments, got: #{Enum.join(rest, " ")}\n\n#{usage()}"}
  def run(["resume" | rest], runner), do: resume(rest, runner)
  def run(["help" | _], _runner), do: {:ok, usage()}
  def run(["--help" | _], _runner), do: {:ok, usage()}
  def run(["-h" | _], _runner), do: {:ok, usage()}
  def run(["version" | _], _runner), do: {:ok, "foyer #{version()}"}
  def run(["--version" | _], _runner), do: {:ok, "foyer #{version()}"}
  def run([], _runner), do: {:error, usage()}
  def run([other | _], _runner), do: {:error, "unknown command: #{other}\n\n#{usage()}"}

  defp create(args, runner) do
    {parsed, positional, invalid} =
      OptionParser.parse(args,
        strict: [to: :string, rev: :string, branch: :string, remote: :string, message: :string, furnish: :boolean],
        aliases: [m: :message]
      )

    cond do
      invalid != [] ->
        {:error, "unknown option: #{format_invalid(invalid)}\n\n#{usage()}"}

      positional == [] ->
        {:error, "create requires a workspace name\n\n#{usage()}"}

      length(positional) > 1 ->
        {:error, "create takes one name, got: #{Enum.join(positional, " ")}"}

      true ->
        [name] = positional
        do_create(runner, name, parsed)
    end
  end

  defp do_create(runner, name, parsed) do
    case resolve_revision(parsed) do
      {:ok, revision} ->
        opts = %{
          name: name,
          destination: parsed[:to],
          revision: revision,
          message: parsed[:message],
          furnish: Keyword.get(parsed, :furnish, true),
          repo_root: repo_root(runner),
          hooks_dir: Hooks.dir(Hooks.config_root(), :create),
          state_root: Registry.state_root()
        }

        case Workspace.create(runner, opts) do
          {:ok, result} -> {:ok, render_created(name, result)}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Resolve the working copy's parent revision from --rev / --branch / --remote.
  # --branch <name> targets the bookmark <name>@<remote> (remote defaults to
  # origin), assuming it is already present in the local repo. --branch and --rev
  # both set the revision, so they are mutually exclusive. --remote is only
  # meaningful with --branch. Returns {:ok, revision | nil} or {:error, message}.
  defp resolve_revision(parsed) do
    rev = parsed[:rev]
    branch = parsed[:branch]
    remote = parsed[:remote]

    cond do
      branch && rev ->
        {:error, "--branch and --rev are mutually exclusive"}

      remote && !branch ->
        {:error, "--remote requires --branch"}

      branch ->
        {:ok, "#{branch}@#{remote || "origin"}"}

      true ->
        {:ok, rev}
    end
  end

  defp remove(args, runner) do
    {parsed, positional, invalid} =
      OptionParser.parse(args, strict: [to: :string])

    cond do
      invalid != [] ->
        {:error, "unknown option: #{format_invalid(invalid)}\n\n#{usage()}"}

      positional == [] ->
        {:error, "remove requires a workspace name\n\n#{usage()}"}

      length(positional) > 1 ->
        {:error, "remove takes one name, got: #{Enum.join(positional, " ")}"}

      true ->
        [name] = positional
        do_remove(runner, name, parsed)
    end
  end

  defp do_remove(runner, name, parsed) do
    opts = %{
      name: name,
      destination: parsed[:to],
      repo_root: repo_root(runner),
      hooks_dir: Hooks.dir(Hooks.config_root(), :remove),
      state_root: Registry.state_root()
    }

    case Workspace.remove(runner, opts) do
      {:ok, result} -> {:ok, render_removed(name, result)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp list(runner) do
    case Registry.state_root() do
      nil ->
        {:error, Registry.no_state_root_message()}

      state_root ->
        {entries, warnings} = Registry.read(runner, state_root)
        {:ok, render_list(runner, entries) <> render_warnings(warnings)}
    end
  end

  defp resume(args, runner) do
    {parsed, positional, invalid} = OptionParser.parse(args, strict: [to: :string])

    cond do
      invalid != [] ->
        {:error, "unknown option: #{format_invalid(invalid)}\n\n#{usage()}"}

      positional == [] ->
        {:error, "resume requires a workspace name\n\n#{usage()}"}

      length(positional) > 1 ->
        {:error, "resume takes one name, got: #{Enum.join(positional, " ")}"}

      true ->
        [name] = positional
        do_resume(runner, name, parsed)
    end
  end

  defp do_resume(runner, name, parsed) do
    case Registry.state_root() do
      nil ->
        {:error, Registry.no_state_root_message()}

      state_root ->
        opts = %{
          name: name,
          destination: parsed[:to],
          repo_root: repo_root(runner),
          hooks_dir: Hooks.dir(Hooks.config_root(), :create),
          state_root: state_root
        }

        case Workspace.resume(runner, opts) do
          {:ok, result} -> {:ok, render_resumed(name, result)}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # The repo root: prefer JJ_WORKSPACE_ROOT (set by the `jj util exec` alias),
  # else ask jj. nil when neither is available (or jj prints nothing) —
  # Workspace.create then requires an explicit --to.
  defp repo_root(runner) do
    case System.get_env("JJ_WORKSPACE_ROOT") do
      root when is_binary(root) and root != "" ->
        root

      _ ->
        case runner.run("jj", ["workspace", "root"], []) do
          {:ok, out} -> with "" <- String.trim(out), do: nil
          {:error, _} -> nil
        end
    end
  end

  defp render_created(name, %{destination: dest} = result) do
    "created workspace '#{name}' at #{dest}" <>
      render_furnish(result.furnish) <>
      render_record(Map.get(result, :registry, :none)) <>
      render_hooks(Map.get(result, :hooks, []))
  end

  defp render_resumed(name, %{destination: dest} = result) do
    "resumed workspace '#{name}' at #{dest}" <>
      render_furnish(result.furnish) <>
      render_hooks(Map.get(result, :hooks, [])) <>
      render_warnings(Map.get(result, :warnings, []))
  end

  defp render_furnish(:ok), do: "\nfurnished: ran .foyer/setup.sh"
  defp render_furnish(:none), do: "\nfurnished: nothing to do (no .foyer/setup.sh)"
  defp render_furnish(:skipped), do: "\nfurnished: skipped (--no-furnish)"
  defp render_furnish({:failed, msg}), do: "\nWARNING: .foyer/setup.sh failed:\n#{indent(msg)}"

  defp render_record({:failed, msg}), do: "\nWARNING: registry: #{msg}"
  defp render_record(_), do: ""

  defp render_removed(name, %{teardown: teardown} = result) do
    base = "forgot workspace '#{name}'"

    # teardown has three states, not four: remove has no `--no-furnish`
    # equivalent, so `:skipped` never occurs here.
    torn_down =
      case teardown do
        :ok -> base <> "\nteardown: ran .foyer/teardown.sh"
        :none -> base <> "\nteardown: nothing to do (no .foyer/teardown.sh)"
        {:failed, msg} -> base <> "\nWARNING: .foyer/teardown.sh failed:\n#{indent(msg)}"
      end

    torn_down <> render_drop(Map.get(result, :registry, :none)) <> render_hooks(Map.get(result, :hooks, []))
  end

  defp render_drop(:unknown), do: "\nregistry: entry not removed (repo and directory unknown; delete it by hand)"
  defp render_drop({:failed, messages}), do: render_warnings(messages)
  defp render_drop(_), do: ""

  defp render_list(_runner, []), do: "no foyer workspaces recorded"

  defp render_list(runner, entries) do
    rows =
      entries
      |> Enum.sort_by(&{&1.repo == nil, &1.repo, &1.name, &1.path})
      |> Enum.map(fn e ->
        repo = if e.repo, do: Path.basename(e.repo), else: "?"
        path = if runner.dir?(e.path), do: e.path, else: e.path <> " (missing)"
        [repo, e.name, path]
      end)

    repo_width = rows |> Enum.map(&String.length(Enum.at(&1, 0))) |> Enum.max()
    name_width = rows |> Enum.map(&String.length(Enum.at(&1, 1))) |> Enum.max()

    Enum.map_join(rows, "\n", fn [repo, name, path] ->
      String.pad_trailing(repo, repo_width) <> "  " <> String.pad_trailing(name, name_width) <> "  " <> path
    end)
  end

  defp render_warnings(warnings), do: Enum.map_join(warnings, "", &("\nWARNING: " <> &1))

  # Render the user-global hook results (see Foyer.Hooks). Each hook is one
  # line: a success is reported by name, a failure as a non-fatal WARNING with
  # its output. Nothing is rendered when no hooks ran.
  defp render_hooks([]), do: ""

  defp render_hooks(hooks) do
    Enum.map_join(hooks, "", fn
      {path, :ok} -> "\nhook: ran #{Path.basename(path)}"
      {path, {:failed, msg}} -> "\nWARNING: hook #{Path.basename(path)} failed:\n#{indent(msg)}"
    end)
  end

  defp format_invalid(invalid) do
    invalid |> Enum.map(fn {opt, _} -> opt end) |> Enum.join(", ")
  end

  defp indent(text) do
    text |> String.split("\n") |> Enum.map_join("\n", &("  " <> &1))
  end

  defp version, do: "0.3.0"

  defp usage do
    """
    foyer — furnish a jj workspace on arrival

    Usage:
      foyer create <name> [options]    create a workspace and run its setup
      foyer remove <name> [--to <dir>] forget a workspace and run its teardown
      foyer list                       list the workspaces foyer recorded, in every repo
      foyer resume <name> [--to <dir>] run setup and create hooks again in a workspace
      foyer help                       show this help
      foyer version                    print the version

    create options:
      --to <dir>        explicit destination (default: sibling <repo>-<name>)
      --rev <revset>    parent revision(s) for the new working copy
      --branch <name>   base on bookmark <name>@<remote> (mutually exclusive with --rev)
      --remote <r>      remote for --branch (default: origin)
      -m, --message     description for the new working-copy commit
      --no-furnish      create the workspace but skip .foyer/setup.sh

    A project furnishes its rooms by committing an executable .foyer/setup.sh.
    foyer runs it in the new workspace with JJ_WORKSPACE_ROOT and FOYER_WORKSPACE
    (the workspace name) set.

    remove runs `jj workspace forget <name>`, then runs .foyer/teardown.sh (if
    committed) in the now-untracked directory with JJ_WORKSPACE_ROOT and
    FOYER_WORKSPACE set. foyer never deletes workspace files; a teardown script
    can remove its own directory.

    create records each workspace in $FOYER_STATE_HOME (default
    $XDG_STATE_HOME/foyer, else ~/.local/state/foyer); remove deletes the record.
    list shows the records; (missing) marks a directory that no longer exists, ?
    an unknown repo.
    resume finds a recorded workspace by name, preferring the current repo (--to
    picks one by path), and runs .foyer/setup.sh and the create hooks there again.

    User-global hooks run on EVERY workspace, independent of the project. Drop
    executable scripts in $XDG_CONFIG_HOME/foyer/hooks/create/ and .../remove/
    (or configure programs.foyer.hooks in home-manager). foyer runs each with
    JJ_WORKSPACE_ROOT and FOYER_WORKSPACE set: create hooks after
    .foyer/setup.sh (on create and resume), remove hooks before
    .foyer/teardown.sh. A failing hook is a warning, never fatal.
    """
  end

  defp halt({:ok, message}) do
    IO.puts(message)
    System.halt(0)
  end

  defp halt({:error, message}) do
    IO.puts(:stderr, message)
    System.halt(1)
  end
end
