defmodule Foyer.Runner.SystemTest do
  use ExUnit.Case, async: true

  alias Foyer.Runner.System, as: Runner

  describe "list_executables/1" do
    setup do
      dir = Path.join(System.tmp_dir!(), "foyer-hooks-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "returns only executable regular files, as absolute paths sorted by name", %{dir: dir} do
      exec_b = write(dir, "20-b", 0o755)
      exec_a = write(dir, "10-a", 0o755)
      _plain = write(dir, "15-plain", 0o644)

      assert Runner.list_executables(dir) == [exec_a, exec_b]
    end

    test "excludes subdirectories even when they are traversable", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "sub"))
      exec = write(dir, "10-a", 0o755)

      assert Runner.list_executables(dir) == [exec]
    end

    test "a missing directory yields an empty list, not an error", %{dir: dir} do
      assert Runner.list_executables(Path.join(dir, "does-not-exist")) == []
    end

    test "an empty directory yields an empty list", %{dir: dir} do
      assert Runner.list_executables(dir) == []
    end

    defp write(dir, name, mode) do
      path = Path.join(dir, name)
      File.write!(path, "#!/usr/bin/env bash\n")
      File.chmod!(path, mode)
      path
    end
  end

  describe "file operations" do
    setup do
      dir = Path.join(System.tmp_dir!(), "foyer-files-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir}
    end

    test "read_file/write_file/rm round-trip, creating parent directories, leaving no temp file", %{dir: dir} do
      nested = Path.join(dir, "nested")
      path = Path.join(nested, "a.json")

      assert :ok = Runner.write_file(path, "one")
      assert {:ok, "one"} = Runner.read_file(path)
      assert :ok = Runner.write_file(path, "two")
      assert {:ok, "two"} = Runner.read_file(path)
      assert File.ls!(nested) == ["a.json"]

      assert :ok = Runner.rm(path)
      assert {:error, :enoent} = Runner.read_file(path)
      assert :ok = Runner.rm(path)
    end

    test "list_files returns sorted regular files only", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "sub"))
      File.write!(Path.join(dir, "b"), "")
      File.write!(Path.join(dir, "a"), "")

      assert Runner.list_files(dir) == {:ok, [Path.join(dir, "a"), Path.join(dir, "b")]}
    end

    test "list_files of a missing directory is empty", %{dir: dir} do
      assert Runner.list_files(Path.join(dir, "missing")) == {:ok, []}
    end

    test "list_files of a file reports the error", %{dir: dir} do
      file = Path.join(dir, "f")
      File.write!(file, "")
      assert {:error, :enotdir} = Runner.list_files(file)
    end

    test "a failed rename reports the error and leaves no temp file", %{dir: dir} do
      File.mkdir_p!(Path.join([dir, "taken.json", "inner"]))
      assert {:error, _} = Runner.write_file(Path.join(dir, "taken.json"), "data")
      assert File.ls!(dir) == ["taken.json"]
    end

    test "a failed write reports the error and leaves no temp file", %{dir: dir} do
      File.chmod!(dir, 0o500)
      on_exit(fn -> File.chmod(dir, 0o700) end)

      assert {:error, :eacces} = Runner.write_file(Path.join(dir, "x.json"), "data")
      File.chmod!(dir, 0o700)
      assert File.ls!(dir) == []
    end
  end
end
