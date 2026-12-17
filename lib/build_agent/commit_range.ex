defmodule BuildAgent.CommitRange do
  @moduledoc """
  Computes the commit range an artifact contains (B-738).

  `BuildArtifact.source_ref` records only the head SHA a build was made
  from, so an artifact says *where* it landed but never *what it contains*.
  When two pushes land close together — routine at agentic push velocity,
  and the explicit goal of B-426 — one build covers N commits and the blast
  radius silently widens from 1 to N.

  This module records it instead. `source_ref_from..source_ref` is the
  exclusive-lower-bound range, so `git log <from>..<to>` reproduces exactly
  the commits in that deploy.

  ## The nil contract

  `nil` means **unknown**, not empty, and the two must never collapse:

    * `%{commit_count: nil, changed_paths: nil}` — we could not determine
      the range (no prior artifact, pull-mode build, force-push, GC'd or
      shallow history). Downstream must not read this as "nothing changed".
    * `%{commit_count: 0, changed_paths: []}` — the range is known and
      genuinely empty (a rebuild of the same SHA).

  Every failure path here degrades to *unknown*, never to *empty*: a build
  must not be blocked because its attribution could not be computed, and a
  wrong-but-confident range is worse than an absent one.

  ## Tickets (B-2021)

  `tickets` are the `Ticket: B-NNN` git trailers of the range's commits (the
  fleet commit convention, ops_center_runtime docs/agent-workflow.md), unique and
  sorted, `Ticket: none` dropped. Same nil contract: `nil` = unknown range,
  `[]` = known range with no ticketed commits. ops_center's
  `change_failure_rate` joins failed deploys to tickets through them.
  """

  require Logger

  # Enough to explain any realistic deploy; guards against a
  # first-build-after-a-cache-wipe writing tens of thousands of rows.
  # Truncation is recorded (see `truncated?`) rather than silent.
  @changed_paths_cap 500

  @type t :: %{
          source_ref_from: String.t() | nil,
          commit_count: non_neg_integer() | nil,
          changed_paths: [String.t()] | nil,
          tickets: [String.t()] | nil,
          truncated?: boolean()
        }

  @doc """
  Compute the range between two SHAs inside `project_dir`.

  Returns the unknown result unless both refs resolve in the checkout.
  """
  @spec compute(String.t(), String.t() | nil, String.t() | nil) :: t()
  def compute(project_dir, from, to)

  def compute(_project_dir, from, to) when not is_binary(from) or not is_binary(to),
    do: unknown()

  def compute(_project_dir, from, to) when from == "" or to == "", do: unknown()

  def compute(project_dir, from, to) do
    cond do
      not commit?(project_dir, from) ->
        Logger.info(
          "commit range: base #{short(from)} not in checkout (force-push/shallow/GC?) — recording unknown"
        )

        unknown()

      not commit?(project_dir, to) ->
        Logger.info("commit range: head #{short(to)} not in checkout — recording unknown")
        unknown()

      from == to ->
        # A rebuild of the same SHA. The range is KNOWN and empty — a
        # genuinely different fact from "we could not work it out".
        %{
          source_ref_from: from,
          commit_count: 0,
          changed_paths: [],
          tickets: [],
          truncated?: false
        }

      true ->
        with {:ok, count} <- rev_count(project_dir, from, to),
             {:ok, paths} <- changed_paths(project_dir, from, to),
             {:ok, tickets} <- tickets(project_dir, from, to) do
          {capped, truncated?} = cap(paths)

          %{
            source_ref_from: from,
            commit_count: count,
            changed_paths: capped,
            tickets: tickets,
            truncated?: truncated?
          }
        else
          {:error, reason} ->
            Logger.warning("commit range: git failed (#{inspect(reason)}) — recording unknown")
            unknown()
        end
    end
  end

  @doc """
  Resolve the range for a build, given the candidate bases in priority order.

  `previous_ready_sha` is authoritative — the project's last `:ready`
  artifact, which is what actually shipped. `last_built_sha` is only a
  cache marker ("what this cache last compiled"): it is per-cache and
  resets on a cache wipe, so it is a fallback, not a source of truth.
  """
  @spec resolve(String.t(), String.t() | nil, keyword()) :: t()
  def resolve(project_dir, source_ref, opts \\ []) do
    base =
      [opts[:previous_ready_sha], opts[:last_built_sha]]
      |> Enum.map(&nil_if_blank/1)
      |> Enum.find(&is_binary/1)

    compute(project_dir, base, source_ref)
  end

  @doc "The unknown result. Exposed so callers can be explicit rather than building maps inline."
  @spec unknown(String.t() | nil) :: t()
  def unknown(source_ref_from \\ nil) do
    %{
      source_ref_from: source_ref_from,
      commit_count: nil,
      changed_paths: nil,
      tickets: nil,
      truncated?: false
    }
  end

  @doc """
  Changed paths for cache/layer decisions, as `:all` or a list.

  `:all` (conservative — assume everything changed) whenever the range is
  unknown. This preserves `ImageBaker`'s existing fail-safe behaviour while
  fixing its single-commit assumption.
  """
  @spec changed_paths_or_all(t()) :: :all | [String.t()]
  def changed_paths_or_all(%{changed_paths: nil}), do: :all
  def changed_paths_or_all(%{truncated?: true}), do: :all
  def changed_paths_or_all(%{changed_paths: paths}) when is_list(paths), do: paths

  # --- Private ---

  defp cap(paths) when length(paths) > @changed_paths_cap,
    do: {Enum.take(paths, @changed_paths_cap), true}

  defp cap(paths), do: {paths, false}

  defp rev_count(project_dir, from, to) do
    case git(project_dir, ["rev-list", "--count", "--end-of-options", "#{from}..#{to}"]) do
      {:ok, out} ->
        case Integer.parse(String.trim(out)) do
          {n, _} when n >= 0 -> {:ok, n}
          _ -> {:error, {:unparsable_count, String.trim(out)}}
        end

      error ->
        error
    end
  end

  defp changed_paths(project_dir, from, to) do
    case git(project_dir, ["diff", "--name-only", "--end-of-options", "#{from}..#{to}", "--"]) do
      {:ok, out} -> {:ok, String.split(out, "\n", trim: true)}
      error -> error
    end
  end

  # B-2021: the range's `Ticket:` trailers. Values may be comma-separated
  # (several tickets in one trailer) or repeated trailers; anything that is not
  # a B-number (`none`, typos) is dropped rather than guessed at.
  defp tickets(project_dir, from, to) do
    format = "--format=%(trailers:key=Ticket,valueonly,separator=%x2C)"

    case git(project_dir, ["log", format, "--end-of-options", "#{from}..#{to}"]) do
      {:ok, out} -> {:ok, parse_tickets(out)}
      error -> error
    end
  end

  @doc false
  @spec parse_tickets(String.t()) :: [String.t()]
  def parse_tickets(out) do
    out
    |> String.split([",", "\n"], trim: true)
    |> Enum.map(&(&1 |> String.trim() |> String.upcase()))
    |> Enum.filter(&Regex.match?(~r/^B-\d+$/, &1))
    |> Enum.uniq()
    |> Enum.sort_by(fn "B-" <> n -> String.to_integer(n) end)
  end

  # `<sha>^{commit}` forces peeling to a commit, so a tag or tree with the
  # same name cannot masquerade as one.
  defp commit?(project_dir, sha) do
    match?({:ok, _}, git(project_dir, ["cat-file", "-e", "--end-of-options", "#{sha}^{commit}"]))
  end

  defp git(project_dir, args) do
    case System.cmd("git", args, cd: project_dir, stderr_to_stdout: true) do
      {out, 0} -> {:ok, out}
      {out, code} -> {:error, {code, String.trim(out)}}
    end
  rescue
    # No git binary, or project_dir does not exist. Never let attribution
    # bookkeeping take down a build.
    e -> {:error, e}
  end

  defp nil_if_blank(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp nil_if_blank(_), do: nil

  defp short(sha) when is_binary(sha), do: String.slice(sha, 0..11)
  defp short(other), do: inspect(other)
end
