defmodule BuildAgent.Profiles.Common do
  @moduledoc """
  Shared filesystem/packaging helpers for the non-Elixir build profiles
  (B-4732). The Elixir pipeline in `BuildAgent.BuildPipeline` is
  untouched; profiles reuse its clone step, tarball staging and artifact
  registration tail by producing the same contract: a
  `<slug>_<version>.tar.gz` in the releases dir with a single top-level
  `app/` directory (Fusebox strips one component into `/opt/app`).
  """

  alias BuildAgent.BuildPipeline

  @type build :: map()

  @doc "Normalised stack for a build (legacy payloads without stack are :phoenix)."
  @spec stack_of(build()) :: atom()
  def stack_of(build) do
    case Map.get(build, :stack) do
      s when s in [:phoenix, :otp, :laravel, :php_plain, :nextjs, :flask, :static, :custom] -> s
      s when is_binary(s) -> parse_stack(s)
      _ -> :phoenix
    end
  end

  defp parse_stack(s) do
    String.to_existing_atom(s)
  rescue
    ArgumentError -> :phoenix
  end

  @doc "Elixir stacks keep the original Mix pipeline."
  @spec elixir_stack?(build()) :: boolean()
  def elixir_stack?(build), do: stack_of(build) in [:phoenix, :otp]

  @spec project_dir(build()) :: Path.t()
  def project_dir(build), do: BuildPipeline.project_dir(build.project_slug)

  @spec releases_dir() :: Path.t()
  def releases_dir, do: BuildPipeline.releases_dir()

  @doc "Staging root for a build's package tree: `<releases>/staging-<slug>-<version>/app`."
  @spec staging_app_dir(build()) :: Path.t()
  def staging_app_dir(build) do
    Path.join([releases_dir(), "staging-#{build.project_slug}-#{build.version}", "app"])
  end

  @doc "Final tarball path — the exact name stage_release_tarball expects."
  @spec tarball_path(build()) :: Path.t()
  def tarball_path(build) do
    Path.join(releases_dir(), "#{build.project_slug}_#{build.version}.tar.gz")
  end

  @doc """
  Shell out through the pipeline's logging runner (callbacks +
  telemetry parity with Elixir steps).
  """
  @spec run_cmd(String.t(), [String.t()], Path.t(), build(), keyword()) ::
          :ok | {:error, term()}
  def run_cmd(cmd, args, cd, build, opts \\ []) do
    BuildPipeline.run_command(cmd, args, cd, build, opts)
  end

  @doc """
  Copy `src` tree into `dst`, skipping exclusions.

  Options:
    * `:exclude_dirs` — path segments to skip anywhere (`[".git", "node_modules"]`)
    * `:exclude_paths` — repo-relative exact paths to skip (files or dirs)
    * `:exclude_regexes` — regexes matched against repo-relative paths

  Symlinks are recreated; absolute symlink targets pointing inside the
  source tree are relativised from the link's own directory (a Forge-layout
  `public/storage -> /app/…` symlink must not bake the build host's absolute
  path into the artifact). Links that leave the tree are copied as they are;
  `Package.check_symlinks/1` refuses them before the tarball.
  """
  @spec copy_tree!(Path.t(), Path.t(), keyword()) :: :ok
  def copy_tree!(src, dst, opts \\ []) do
    exclude_dirs = MapSet.new(Keyword.get(opts, :exclude_dirs, [".git"]))
    exclude_paths = MapSet.new(Keyword.get(opts, :exclude_paths, []))
    exclude_regexes = Keyword.get(opts, :exclude_regexes, [])
    File.mkdir_p!(dst)

    src
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: :dot)
    |> Enum.each(fn path ->
      rel = Path.relative_to(path, src)

      cond do
        excluded?(rel, exclude_dirs, exclude_paths, exclude_regexes) ->
          :ok

        through_symlink?(src, rel) ->
          # Contents reached THROUGH a symlinked dir are the symlink
          # target's own files (copied via their real paths); recreating
          # them under the link would fight the recreated symlink.
          :ok

        symlinked?(path) ->
          copy_symlink(path, rel, src, dst)

        File.dir?(path) ->
          File.mkdir_p!(Path.join(dst, rel))

        File.regular?(path) ->
          target = Path.join(dst, rel)
          File.mkdir_p!(Path.dirname(target))
          File.cp!(path, target)

        true ->
          :ok
      end
    end)

    :ok
  end

  defp excluded?(rel, exclude_dirs, exclude_paths, exclude_regexes) do
    segments = Path.split(rel)

    MapSet.member?(exclude_paths, rel) or
      Enum.any?(segments, &MapSet.member?(exclude_dirs, &1)) or
      Enum.any?(exclude_regexes, &Regex.match?(&1, rel))
  end

  defp symlinked?(path), do: match?({:ok, _}, File.read_link(path))

  defp inside?(path, root) do
    path = Path.expand(path)
    root = Path.expand(root)
    path == root or String.starts_with?(path, root <> "/")
  end

  # True when any ANCESTOR of rel (not rel itself) is a symlink in src.
  defp through_symlink?(src, rel) do
    rel
    |> Path.split()
    |> Enum.slice(0..-2//1)
    |> Enum.reduce_while("", fn segment, acc ->
      dir = Path.join(acc, segment)
      if symlinked?(Path.join(src, dir)), do: {:halt, true}, else: {:cont, dir}
    end)
    |> case do
      true -> true
      _ -> false
    end
  end

  defp copy_symlink(path, rel, src, dst) do
    link_target = File.read_link!(path)
    dst_path = Path.join(dst, rel)
    File.mkdir_p!(Path.dirname(dst_path))

    resolved =
      if Path.type(link_target) == :absolute and inside?(link_target, src) do
        # B-5164: relative to the link's own directory, which is where a
        # relative symlink resolves from.
        Path.relative_to(link_target, Path.dirname(path), force: true)
      else
        link_target
      end

    File.ln_s!(resolved, dst_path)
  rescue
    _ -> :ok
  end

  @doc """
  Tar a staging `app/` dir into the release tarball path.
  """
  @spec tarball!(build(), Path.t()) :: :ok | {:error, term()}
  def tarball!(build, staging_app_dir) do
    File.mkdir_p!(releases_dir())
    tarball = tarball_path(build)
    parent = Path.dirname(staging_app_dir)

    case BuildPipeline.sandboxed_tarball(build, tarball, ["-C", parent, "app"], parent) do
      :ok -> :ok
      {:error, _} = error -> error
    end
  end

  @doc "List tarball entries (for verification in steps and tests)."
  @spec tar_entries(Path.t()) :: [String.t()]
  def tar_entries(tarball) do
    case System.cmd("tar", ["-tzf", tarball], stderr_to_stdout: true) do
      {out, 0} -> String.split(out, "\n", trim: true)
      _ -> []
    end
  end
end
