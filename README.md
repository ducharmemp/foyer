# foyer

`foyer create <name>` runs `jj workspace add`, then runs the new workspace's
`.foyer/setup.sh` if it has one. Meant to canonicalize standard setup for things so automated tooling and agents can get going without having to encode a skill or some other terrible solution.

If you like jj workspaces and work in neovim, try [open-floorplan.nvim](https://github.com/ducharmemp/open-floorplan.nvim). Foyer support coming soon.

## Try it in your browser

<!-- The store path below is content-addressed. foyer is built from a
     filtered source (lib/, lib_prod/, mix.exs, mix.lock \u2014 see flake.nix
     foyerSrc), so doc/CI/flake commits do NOT change it. It moves only when
     the code or locked deps change, or on a flake.lock bump (nixpkgs/erlang).
     When it moves: the Cachix workflow prints the current path on every push
     to main ("Report demo store path"); update the ?path= here. Rebuild
     locally with:  nix build .#foyer-demo --print-out-paths
     The key's + and / are percent-encoded (%2B, %2F) because trynix parses
     the query with URLSearchParams, which would otherwise turn + into a
     space and drop the cache. -->
[**Run foyer in your browser**](https://trynix.dev/?path=/nix/store/v5h7y745nphzyn2360awrbm5453fwhwb-foyer-demo&cache=https://foyer.cachix.org%20foyer.cachix.org-1:xsCXcKqEATnlu%2BHrpG9CLZE6vaY0IS0kZLApVU3Q%2Fgk=)

The link opens [trynix.dev](https://trynix.dev), which boots a small Linux VM
in the browser tab — [QEMU compiled to
WebAssembly](https://github.com/ktock/qemu-wasm). At the
shell prompt, run:

```
foyer-demo
```

That seeds a jj repo with a committed `.foyer/setup.sh`, runs
`foyer create feature-x`, and shows the furnished workspace. `foyer` and `jj`
are already on `PATH`, so you can keep going by hand afterwards.

## Use

```
foyer create <name> [options]
foyer remove <name> [--to <dir>]
foyer list
foyer resume <name> [--to <dir>]
```

`create` options:

| option            | effect                                                |
| ----------------- | ----------------------------------------------------- |
| `--to <dir>`      | destination (default: sibling `<repo>-<name>`)        |
| `--rev <revset>`  | parent revision(s) for the new working copy           |
| `--branch <name>` | base on bookmark `<name>@<remote>` (excludes `--rev`) |
| `--remote <r>`    | remote for `--branch` (default: `origin`)             |
| `-m <message>`    | description for the new working-copy commit           |
| `--no-furnish`    | create the workspace, skip `.foyer/setup.sh`          |

Run any of them directly, or as `jj foyer create <name>` — the home-manager
module installs that alias.

foyer requires `jj` on `PATH`.

## The setup script

If the new workspace contains an executable `.foyer/setup.sh`, foyer runs it
there with `JJ_WORKSPACE_ROOT` pointing at the workspace root and
`FOYER_WORKSPACE` set to the workspace name. A typical one
activates the environment:

```bash
#!/usr/bin/env bash
# .foyer/setup.sh
direnv allow
```

The script has to be committed.

## The teardown script

`foyer remove <name>` is the reverse of `create`. It runs `jj workspace forget
<name>` first, then, if the directory holds an executable `.foyer/teardown.sh`,
runs it there with `JJ_WORKSPACE_ROOT` and `FOYER_WORKSPACE` set.

Because we forget the workspace first, A teardown script can clean up
freely, including deleting its own directory:

```bash
#!/usr/bin/env bash
# .foyer/teardown.sh
rm -rf "$JJ_WORKSPACE_ROOT"    # self-removal, if you want it
```

foyer itself never deletes workspace files.

## Listing and resuming workspaces

`foyer create` records each workspace it makes, and `foyer remove` deletes the
record. `foyer list` prints the records from every repo, one per line:

```
foyer  feature-x  /code/foyer-feature-x
foyer  old-idea   /code/foyer-old-idea (missing)
other  bugfix     /code/other-bugfix
```

The first column is the directory name of the repo's main workspace. `(missing)`
marks a workspace whose directory no longer exists; `?` marks one whose repo
foyer could not determine.

`foyer resume <name>` runs `.foyer/setup.sh` and the create hooks (see
[User-global hooks](#user-global-hooks)) again in a recorded workspace, with the
same environment as `create`. Use it when what setup.sh built is gone, for
example after a reboot. resume fails when the directory no longer exists
(`list` shows it as `(missing)`). When the current repo has a workspace with
that name, foyer picks it. Otherwise foyer resumes the only workspace with that
name in any repo, or fails and lists the candidates; `--to <dir>` picks one by
path.

The records live in `$FOYER_STATE_HOME/workspaces/` (default
`$XDG_STATE_HOME/foyer/workspaces/`, else `~/.local/state/foyer/workspaces/`),
one JSON file per workspace. Workspaces made before foyer recorded them, or made
with plain `jj workspace add`, are not listed.

A workspace removed with plain `jj workspace forget` keeps its record, and
`foyer remove` then fails at the forget step. Delete its JSON file by hand
(`grep -l '"name":"<name>"' "$FOYER_STATE_HOME"/workspaces/*.json` finds it).

Paths are recorded as absolute paths without resolving symlinks. On macOS, a
workspace created with `--to /tmp/x` is recorded as `/tmp/x`, so
`resume --to /private/tmp/x` does not find it.

## User-global hooks

The setup and teardown scripts are committed to a repo, so everyone who uses
that repo shares them. Hooks are the reverse: per-user scripts that run on
**every** workspace, whatever the project. Drop executable scripts in

```
$XDG_CONFIG_HOME/foyer/hooks/create/    # run on every `foyer create` and `foyer resume`
$XDG_CONFIG_HOME/foyer/hooks/remove/    # run on every `foyer remove`
```

foyer runs every executable in the relevant directory, in file-name order,
with `cwd` set to the workspace and `JJ_WORKSPACE_ROOT` + `FOYER_WORKSPACE`
exported — the same environment the project script gets. Order relative to the
project script:

- `create` and `resume` — project `.foyer/setup.sh` first, then the create hooks.
- `remove` — the remove hooks first, then project `.foyer/teardown.sh`.

The remove order is deliberate: a teardown may delete its own directory, so
the hooks run first, while the directory still exists. A failing hook is
reported as a warning; it never fails the command.

With home-manager, configure them in Nix instead of writing files by hand:

```nix
programs.foyer.hooks.create = [
  { text = "direnv allow"; }              # a bash snippet; shebang added for you
  { source = ./my-hook.sh; }              # a file you already keep on disk
  { name = "notify"; text = ''
      #!/usr/bin/env bash
      notify-send "furnished $(basename "$JJ_WORKSPACE_ROOT")"
    ''; }
];
programs.foyer.hooks.remove = [
  { text = "my-cleanup"; }
];
```

Each entry becomes a numbered executable under `foyer/hooks/<event>/`
(`10-…`, `20-…`, in list order). `name` fixes the file-name suffix; omit it
and the list index is used.

A hook is **either** `text` (an inline body — a `#!/usr/bin/env bash` shebang
is added when absent) **or** `source` (a path to an existing script, installed
verbatim). `source` takes any Nix path: a file in your config, or one another
expression produces (for example `pkgs.writeShellScript`). Setting both, or
neither, is a build-time error.

## Install

### Home-manager (Nix)

```nix
{
  imports = [ inputs.foyer.homeModules.foyer ];
  programs.foyer.enable = true;   # installs the CLI + `jj foyer` alias
}
```

`programs.foyer.aliasName` renames the jj alias (default `"foyer"`).
`programs.foyer.installJjAlias = false` installs the CLI without touching your
jj config. `programs.foyer.hooks.{create,remove}` install user-global hook
scripts (see [User-global hooks](#user-global-hooks)).

### Download a binary

Each release attaches self-contained binaries for Linux (x86_64, aarch64) and
macOS (Apple Silicon). 

```sh
curl -LO https://github.com/ducharmemp/foyer/releases/latest/download/foyer-linux_amd64
chmod +x foyer-linux_amd64
./foyer-linux_amd64 help
```

Verify against the release's `SHA256SUMS` with `sha256sum -c`.

### Nix (without home-manager)

```sh
nix profile install github:ducharmemp/foyer   # escript; needs Erlang at runtime
```

## Develop

```sh
nix develop        # elixir, erlang, elixir-ls, jj, zig, xz
mix test
nix build .#foyer  # the escript
nix flake check    # tests in the sandbox
```

Release binaries are built by `scripts/build-release.sh` if needed. It needs
Elixir/Erlang, Zig and xz. The Erlang OTP version must be one Burrito publishes
precompiled ERTS for (the CI workflow pins it); see `scripts/build-release.sh`
and `.github/workflows/release.yml`.

