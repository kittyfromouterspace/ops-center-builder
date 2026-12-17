defmodule BuildAgent.PreflightTest do
  @moduledoc "B-121: build preflight — static extraction of system-binary call sites from lib/."
  use ExUnit.Case, async: true

  alias BuildAgent.BuildPipeline

  describe "scan_binary_calls/1 (B-121)" do
    setup do
      root = Path.join(System.tmp_dir!(), "pf-#{System.unique_integer([:positive])}")
      lib = Path.join(root, "lib")
      File.mkdir_p!(Path.join(lib, "myapp"))
      on_exit(fn -> File.rm_rf!(root) end)
      {:ok, lib: lib}
    end

    test "extracts System.cmd + find_executable literals with call sites", %{lib: lib} do
      File.write!(Path.join([lib, "myapp", "scratch.ex"]), """
      defmodule MyApp.Scratch do
        def check do
          System.cmd("findmnt", ["-T", "/tmp"])
          path = System.find_executable("pdftotext")
          path
        end
      end
      """)

      calls = BuildPipeline.scan_binary_calls(lib)
      bins = calls |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      assert bins == ["findmnt", "pdftotext"]

      assert Enum.any?(calls, fn {b, loc} ->
               b == "findmnt" and loc =~ "lib/myapp/scratch.ex:"
             end)
    end

    test "skips full-line comments and dynamic (non-literal) names", %{lib: lib} do
      File.write!(Path.join([lib, "myapp", "x.ex"]), """
      defmodule MyApp.X do
        # System.cmd("commented_out", [])
        def run(bin), do: System.cmd(bin, [])
      end
      """)

      assert BuildPipeline.scan_binary_calls(lib) == []
    end

    test "empty for a lib with no binary calls", %{lib: lib} do
      File.write!(
        Path.join([lib, "myapp", "y.ex"]),
        "defmodule MyApp.Y do\n  def f, do: :ok\nend\n"
      )

      assert BuildPipeline.scan_binary_calls(lib) == []
    end

    test "dedups a binary called from multiple lines but keeps distinct sites", %{lib: lib} do
      File.write!(Path.join([lib, "myapp", "z.ex"]), """
      System.cmd("git", ["status"])
      System.cmd("git", ["log"])
      """)

      calls = BuildPipeline.scan_binary_calls(lib)
      assert Enum.map(calls, &elem(&1, 0)) |> Enum.uniq() == ["git"]
      assert length(calls) == 2
    end
  end
end
