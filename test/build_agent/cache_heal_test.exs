defmodule BuildAgent.CacheHealTest do
  @moduledoc """
  B-714 (truncated sidecar-cache artifacts self-heal) + B-729 (the toolchain
  allow-list follows the project's `.tool-versions`, not a hardcoded version).
  """
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  describe "truncated_app_dirs/1 — B-714" do
    setup do
      lib = Path.join(System.tmp_dir!(), "lib_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(lib) end)
      {:ok, lib: lib}
    end

    defp app(lib, name, files) do
      ebin = Path.join([lib, name, "ebin"])
      File.mkdir_p!(ebin)
      Enum.each(files, fn {file, content} -> File.write!(Path.join(ebin, file), content) end)
      Path.join(lib, name)
    end

    test "a healthy cache yields nothing to heal", %{lib: lib} do
      app(lib, "libcluster", [{"libcluster.app", "{application,libcluster,[]}."}])
      app(lib, "finch", [{"finch.app", "{application,finch,[]}."}, {"Elixir.Finch.beam", "BEAM"}])

      assert BuildPipeline.truncated_app_dirs(lib) == []
    end

    test "an app dir with a 0-byte .app file is flagged — the exact 2026-07-24 symptom", %{
      lib: lib
    } do
      dir = app(lib, "libcluster", [{"libcluster.app", ""}])
      app(lib, "finch", [{"finch.app", "{application,finch,[]}."}])

      assert BuildPipeline.truncated_app_dirs(lib) == [dir]
    end

    defp nif(lib, name, rel_path, content) do
      full = Path.join([lib, name, "priv", rel_path])
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
      Path.join(lib, name)
    end

    test "a 0-byte NIF in priv/ is flagged — the 2026-08-21 control-plane outage" do
      # Scanning only ebin/*.{app,beam} let a 0-byte picosat_nif.so through. Ash
      # cannot boot without picosat, so every ops_center release for 90 minutes
      # shipped a NIF that failed to load and both replicas crash-looped, while
      # their heartbeats still reported healthy. A NIF is as load-bearing as a
      # beam; the extension is not what makes an artifact critical.
      lib = Path.join(System.tmp_dir!(), "lib_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(lib) end)

      app(lib, "picosat_elixir", [{"picosat_elixir.app", "{application,picosat_elixir,[]}."}])
      dir = nif(lib, "picosat_elixir", "picosat_nif.so", "")

      assert BuildPipeline.truncated_app_dirs(lib) == [dir]
    end

    test "a healthy NIF is left alone" do
      lib = Path.join(System.tmp_dir!(), "lib_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(lib) end)

      app(lib, "picosat_elixir", [{"picosat_elixir.app", "ok."}])
      nif(lib, "picosat_elixir", "picosat_nif.so", "ELF-ish bytes")

      assert BuildPipeline.truncated_app_dirs(lib) == []
    end

    test "a NIF nested deeper under priv/ is still found" do
      # The app dir is derived from the path RELATIVE to lib_dir, not by counting
      # dirname hops — a beam is always exactly two levels down, a NIF need not be.
      lib = Path.join(System.tmp_dir!(), "lib_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(lib) end)

      dir = nif(lib, "some_dep", "native/x86_64/thing.so", "")

      assert BuildPipeline.truncated_app_dirs(lib) == [dir]
    end

    test "one truncated app is reported once, however many bad files it holds" do
      lib = Path.join(System.tmp_dir!(), "lib_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(lib) end)

      app(lib, "picosat_elixir", [{"picosat_elixir.app", ""}, {"Elixir.PicoSAT.beam", ""}])
      dir = nif(lib, "picosat_elixir", "picosat_nif.so", "")

      assert BuildPipeline.truncated_app_dirs(lib) == [dir]
    end

    test "a 0-byte .beam counts too — it fails later and just as fatally", %{lib: lib} do
      dir = app(lib, "nimble_pool", [{"nimble_pool.app", "ok."}, {"Elixir.NimblePool.beam", ""}])

      assert BuildPipeline.truncated_app_dirs(lib) == [dir]
    end

    test "one app dir is reported once even with several truncated files", %{lib: lib} do
      dir = app(lib, "req", [{"req.app", ""}, {"Elixir.Req.beam", ""}])

      assert BuildPipeline.truncated_app_dirs(lib) == [dir]
    end

    test "flags every affected app (the second 2026-07-24 hit was finch + nimble_pool)", %{
      lib: lib
    } do
      a = app(lib, "finch", [{"finch.app", ""}])
      b = app(lib, "nimble_pool", [{"nimble_pool.app", ""}])
      app(lib, "libcluster", [{"libcluster.app", "ok."}])

      assert Enum.sort(BuildPipeline.truncated_app_dirs(lib)) == Enum.sort([a, b])
    end

    test "a missing cache dir is not an error — a first build has no cache yet" do
      assert BuildPipeline.truncated_app_dirs("/nonexistent/lib") == []
    end
  end

  describe "tool_versions_from_file/1 — B-729" do
    setup do
      dir = Path.join(System.tmp_dir!(), "tv_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, path: Path.join(dir, ".tool-versions")}
    end

    test "reads the project's own pins — the toolchain `mix release` bundles", %{path: path} do
      File.write!(path, "erlang 28.5\nelixir 1.19.5-otp-28\nnodejs 22.11.0\n")

      assert %{erlang: "28.5", elixir: "1.19.5-otp-28"} =
               BuildPipeline.tool_versions_from_file(path)
    end

    test "tolerates blank lines and extra whitespace", %{path: path} do
      File.write!(path, "\n  erlang   28.5  \n\nelixir 1.19.5-otp-28\n")

      assert %{erlang: "28.5", elixir: "1.19.5-otp-28"} =
               BuildPipeline.tool_versions_from_file(path)
    end

    test "falls back to the bootstrap versions when the file is absent" do
      versions = BuildPipeline.tool_versions_from_file("/nonexistent/.tool-versions")

      assert is_binary(versions.erlang)
      assert is_binary(versions.elixir)
    end

    test "a partial file keeps the fallback for the missing tool", %{path: path} do
      File.write!(path, "elixir 1.19.5-otp-28\n")

      versions = BuildPipeline.tool_versions_from_file(path)
      assert versions.elixir == "1.19.5-otp-28"
      assert is_binary(versions.erlang)
    end
  end
end
