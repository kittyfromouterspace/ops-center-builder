defmodule BuildAgent.CronFile do
  @moduledoc """
  B-43: reads and validates an app's `.opscenter/cron.yml` at build time.

  The repository file is the source of an app's file-managed crons (cron
  design, phase 3). It is validated strictly here, so a bad file fails the
  build instead of an apply, and shipped normalised on the artifact: a map
  `%{"version" => 1, "jobs" => [job]}` whose jobs use the field names of
  OpsCenter's `set_cron` (`timeout_s`, `catch_up_window_s`, lowercase
  `method`). Only the keys a job sets are shipped besides `name`, `schedule`,
  `timezone`, `kind`, `method` and `path`; OpsCenter fills its own defaults.

  Format:

      timezone: Europe/Rome          # default for every job (Etc/UTC if absent)
      jobs:
        - name: cleanup
          schedule: "*/10 * * * *"   # five fields, or @hourly/@daily/@weekly/@monthly/@yearly
          http: { path: /api/cron/cleanup, method: POST }
          timeout: 60s               # seconds, or "<n>s", "<n>m", "<n>h"
          secret_env: CRON_SECRET    # the project's binding holding the trigger secret

  B-55: a job names its kind by the one block it carries: `http`,
  `command: [argv...]` (never a shell string) or `checkin: { grace: 30m }`.
  An explicit `kind:` must agree with it. `alert_on_skip` (boolean) is
  allowed on every kind; keys that mean nothing for a kind are refused.

  `paused` is operator state and is refused in the file. Time zones are
  checked for shape only (there is no time zone database here); OpsCenter
  re-validates every entry when it syncs and shows a refused one on /drift.
  """

  @path ".opscenter/cron.yml"
  @top_keys ~w(timezone jobs)
  @job_keys ~w(name schedule timezone kind http command checkin timeout secret_env auth_header overlap catch_up
               catch_up_window retry public alert_on_skip)
  @http_keys ~w(path method)
  @checkin_keys ~w(grace)
  @kinds ~w(http command checkin)

  # Keys a kind has no use for: refused, not ignored (B-55).
  @not_for %{
    "command" => ~w(secret_env auth_header public),
    "checkin" => ~w(secret_env auth_header public timeout retry)
  }

  # Core's CronKind.argv/1; the host agent checks the same again.
  @max_args 32
  @max_arg_bytes 1024

  @aliases ~w(@yearly @annually @monthly @weekly @daily @midnight @hourly)
  @months ~w(JAN FEB MAR APR MAY JUN JUL AUG SEP OCT NOV DEC)
  @days ~w(SUN MON TUE WED THU FRI SAT)

  @doc "The file's path relative to the checkout."
  def path, do: @path

  @doc """
  Reads `.opscenter/cron.yml` under `dir`. `{:ok, nil}` when there is none
  (no file-managed crons), `{:ok, normalised}` or `{:error, message}`.
  """
  @spec read(Path.t()) :: {:ok, map() | nil} | {:error, String.t()}
  def read(dir) do
    full = Path.join(dir, @path)

    case File.lstat(full) do
      {:error, :enoent} ->
        {:ok, nil}

      {:ok, %File.Stat{type: :regular}} ->
        with {:ok, yaml} <- File.read(full),
             {:ok, parsed} <- parse(yaml) do
          {:ok, parsed}
        else
          {:error, msg} when is_binary(msg) -> {:error, "#{@path}: #{msg}"}
          {:error, reason} -> {:error, "#{@path}: unreadable (#{inspect(reason)})"}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, "#{@path}: is a symlink; it must be a regular file in the repository"}

      {:ok, %File.Stat{type: type}} ->
        {:error, "#{@path}: is a #{type}, not a file"}

      {:error, reason} ->
        {:error, "#{@path}: unreadable (#{inspect(reason)})"}
    end
  end

  @doc "Parses and validates the file's YAML text."
  @spec parse(String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse(yaml) when is_binary(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, nil} -> {:ok, %{"version" => 1, "jobs" => []}}
      {:ok, doc} when is_map(doc) -> document(doc)
      {:ok, _} -> {:error, "the file must be a map with a `jobs` list"}
      {:error, e} -> {:error, "invalid YAML: #{yaml_error(e)}"}
    end
  end

  defp yaml_error(%{message: m}) when is_binary(m), do: m
  defp yaml_error(e), do: inspect(e)

  defp document(doc) do
    with :ok <- known_keys(doc, @top_keys, "the file"),
         {:ok, tz} <- timezone(Map.get(doc, "timezone", "Etc/UTC"), "the file"),
         {:ok, jobs} <- jobs(Map.get(doc, "jobs", [])),
         {:ok, normalised} <- map_ok(jobs, &job(&1, tz)),
         :ok <- unique_names(normalised) do
      {:ok, %{"version" => 1, "jobs" => normalised}}
    end
  end

  defp jobs(list) when is_list(list), do: {:ok, list}
  defp jobs(nil), do: {:ok, []}
  defp jobs(_), do: {:error, "`jobs` must be a list"}

  defp job(j, _tz) when not is_map(j), do: {:error, "every entry of `jobs` must be a map"}

  defp job(j, default_tz) do
    label = "job #{inspect(Map.get(j, "name", "(unnamed)"))}"

    with :ok <- known_keys(j, @job_keys, label),
         {:ok, kind} <- kind(j, label),
         :ok <- fits_kind(j, kind, label),
         {:ok, name} <- name(Map.get(j, "name"), label),
         {:ok, schedule} <- schedule(Map.get(j, "schedule"), label),
         {:ok, tz} <- timezone(Map.get(j, "timezone", default_tz), label),
         {:ok, target} <- target(kind, Map.get(j, kind), label),
         {:ok, optional} <- optional(j, label) do
      {:ok,
       Map.merge(
         %{
           "name" => name,
           "schedule" => schedule,
           "timezone" => tz,
           "kind" => kind
         },
         Map.merge(target, optional)
       )}
    end
  end

  defp kind(j, label) do
    case Enum.filter(@kinds, &Map.has_key?(j, &1)) do
      [kind] ->
        case Map.get(j, "kind", kind) do
          ^kind -> {:ok, kind}
          other -> {:error, "#{label}: kind #{inspect(other)} does not match its `#{kind}` block"}
        end

      [] ->
        {:error,
         "#{label}: needs one of `http: { path: ... }`, `command: [argv...]` or `checkin: {}`"}

      _ ->
        {:error, "#{label}: needs exactly one of `http`, `command` or `checkin`"}
    end
  end

  defp fits_kind(j, kind, label) do
    case Enum.filter(Map.get(@not_for, kind, []), &Map.has_key?(j, &1)) do
      [] -> :ok
      keys -> {:error, "#{label}: #{Enum.join(keys, ", ")} is not for a #{kind} cron"}
    end
  end

  defp target("http", h, label), do: http(h, label)
  defp target("command", argv, label), do: command(argv, label)
  defp target("checkin", c, label), do: checkin(c, label)

  defp command(argv, label) when is_list(argv) and argv != [] and length(argv) <= @max_args do
    cond do
      not Enum.all?(argv, &is_binary/1) ->
        {:error, "#{label}: every command item must be a string (quote numbers, e.g. \"5\")"}

      Enum.any?(argv, &String.contains?(&1, "'")) ->
        {:error, "#{label}: a command item may not contain a single quote"}

      not Enum.all?(argv, &arg?/1) ->
        {:error,
         "#{label}: every command item must be 1 to #{@max_arg_bytes} bytes without control characters"}

      true ->
        {:ok, %{"command" => argv}}
    end
  end

  defp command(_, label),
    do:
      {:error,
       "#{label}: command must be a list of 1 to #{@max_args} strings (argv, never a shell string)"}

  defp arg?(a),
    do:
      byte_size(a) in 1..@max_arg_bytes and String.valid?(a) and
        not Regex.match?(~r/[\x00-\x1f\x7f]/u, a)

  defp checkin(c, label) when is_map(c) do
    with :ok <- known_keys(c, @checkin_keys, "#{label} checkin") do
      case Map.fetch(c, "grace") do
        :error ->
          {:ok, %{}}

        {:ok, v} ->
          case duration(v, 60, 86_400) do
            {:ok, secs} -> {:ok, %{"grace_s" => secs}}
            {:error, why} -> {:error, "#{label}: checkin grace #{why}"}
          end
      end
    end
  end

  defp checkin(nil, label), do: checkin(%{}, label)

  defp checkin(_, label),
    do:
      {:error,
       "#{label}: `checkin` must be a map, e.g. `checkin: { grace: 30m }` or `checkin: {}`"}

  defp known_keys(map, allowed, label) do
    case map |> Map.keys() |> Enum.reject(&(&1 in allowed)) do
      [] ->
        :ok

      unknown ->
        {:error,
         "#{label}: unknown key(s) #{Enum.map_join(unknown, ", ", &inspect/1)} (allowed: #{Enum.join(allowed, ", ")})"}
    end
  end

  defp name(n, label) when is_binary(n) do
    if Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/, n),
      do: {:ok, n},
      else:
        {:error,
         "#{label}: name must be lowercase letters, digits, '-' and '_', at most 63 characters"}
  end

  defp name(_, label), do: {:error, "#{label}: name is required"}

  defp http(%{} = h, label) do
    with :ok <- known_keys(h, @http_keys, "#{label} http"),
         {:ok, path} <- http_path(Map.get(h, "path"), label),
         {:ok, method} <- http_method(Map.get(h, "method", "post"), label) do
      {:ok, %{"path" => path, "method" => method}}
    end
  end

  defp http(nil, label),
    do: {:error, "#{label}: needs `http: { path: ... }` (the only kind this version runs)"}

  defp http(_, label),
    do: {:error, "#{label}: `http` must be a map with `path` and optional `method`"}

  defp http_path(p, label) when is_binary(p) do
    if Regex.match?(~r/\A\/[A-Za-z0-9\/._~%!$&'()*+,;=:@-]*(\?[^\s#]*)?\z/, p),
      do: {:ok, p},
      else:
        {:error,
         "#{label}: http path must be an absolute path on the app (starts with /, no scheme, host or spaces)"}
  end

  defp http_path(_, label), do: {:error, "#{label}: http path is required"}

  defp http_method(m, label) when is_binary(m) do
    case String.downcase(m) do
      v when v in ["get", "post"] -> {:ok, v}
      _ -> {:error, "#{label}: http method must be GET or POST"}
    end
  end

  defp http_method(_, label), do: {:error, "#{label}: http method must be GET or POST"}

  # Optional keys: only what the job sets is shipped.
  defp optional(j, label) do
    [
      {"timeout", "timeout_s", &duration(&1, 1, 3600)},
      {"catch_up_window", "catch_up_window_s", &duration(&1, 60, 604_800)},
      {"secret_env", "secret_env",
       &match(&1, ~r/\A[A-Z][A-Z0-9_]{0,63}\z/, "an env var name such as CRON_SECRET")},
      {"auth_header", "auth_header",
       &match(&1, ~r/\A[A-Za-z0-9-]{1,64}\z/, "an HTTP header name")},
      {"overlap", "overlap", &one_of(&1, ~w(skip allow))},
      {"catch_up", "catch_up", &one_of(&1, ~w(none latest))},
      {"retry", "retry", &boolean/1},
      {"public", "public", &boolean/1},
      {"alert_on_skip", "alert_on_skip", &boolean/1}
    ]
    |> Enum.reduce_while({:ok, %{}}, fn {key, out, check}, {:ok, acc} ->
      case Map.fetch(j, key) do
        :error ->
          {:cont, {:ok, acc}}

        {:ok, v} ->
          case check.(v) do
            {:ok, norm} -> {:cont, {:ok, Map.put(acc, out, norm)}}
            {:error, why} -> {:halt, {:error, "#{label}: #{key} #{why}"}}
          end
      end
    end)
  end

  defp duration(v, min, max) do
    secs =
      cond do
        is_integer(v) -> v
        is_binary(v) -> parse_duration(v)
        true -> nil
      end

    cond do
      is_nil(secs) -> {:error, "must be seconds or \"<n>s\", \"<n>m\", \"<n>h\""}
      secs < min or secs > max -> {:error, "must be between #{min} and #{max} seconds"}
      true -> {:ok, secs}
    end
  end

  defp parse_duration(s) do
    case Regex.run(~r/\A(\d+)(s|m|h)?\z/, String.trim(s)) do
      [_, n] -> String.to_integer(n)
      [_, n, "s"] -> String.to_integer(n)
      [_, n, "m"] -> String.to_integer(n) * 60
      [_, n, "h"] -> String.to_integer(n) * 3600
      _ -> nil
    end
  end

  defp match(v, re, what) when is_binary(v),
    do: if(Regex.match?(re, v), do: {:ok, v}, else: {:error, "must be #{what}"})

  defp match(_, _, what), do: {:error, "must be #{what}"}

  defp one_of(v, allowed) when is_binary(v),
    do:
      if(v in allowed, do: {:ok, v}, else: {:error, "must be one of #{Enum.join(allowed, ", ")}"})

  defp one_of(_, allowed), do: {:error, "must be one of #{Enum.join(allowed, ", ")}"}

  defp boolean(v) when is_boolean(v), do: {:ok, v}
  defp boolean(_), do: {:error, "must be true or false"}

  # Shape only: Area/Location[/Sub] or a bare zone such as UTC.
  defp timezone(tz, label) when is_binary(tz) do
    if Regex.match?(~r/\A(?:[A-Za-z][A-Za-z0-9_+-]*)(?:\/[A-Za-z0-9][A-Za-z0-9_+-]*){0,2}\z/, tz),
      do: {:ok, tz},
      else:
        {:error, "#{label}: timezone #{inspect(tz)} is not an IANA zone name such as Europe/Rome"}
  end

  defp timezone(_, label),
    do: {:error, "#{label}: timezone must be an IANA zone name such as Europe/Rome"}

  defp unique_names(jobs) do
    case jobs |> Enum.frequencies_by(& &1["name"]) |> Enum.filter(fn {_, n} -> n > 1 end) do
      [] -> :ok
      dups -> {:error, "duplicate job name(s): #{dups |> Enum.map_join(", ", &elem(&1, 0))}"}
    end
  end

  # --- schedule -------------------------------------------------------------------

  defp schedule(s, label) when is_binary(s) do
    case check_schedule(String.trim(s)) do
      :ok -> {:ok, String.trim(s)}
      {:error, why} -> {:error, "#{label}: invalid schedule #{inspect(s)}: #{why}"}
    end
  end

  defp schedule(_, label),
    do: {:error, "#{label}: schedule is required (five cron fields or @hourly/@daily/...)"}

  defp check_schedule("@reboot"),
    do: {:error, "@reboot is not a schedule a control plane can honour"}

  defp check_schedule("@" <> _ = a),
    do: if(a in @aliases, do: :ok, else: {:error, "unknown alias #{a}"})

  defp check_schedule(expr) do
    case String.split(expr, ~r/\s+/, trim: true) do
      [mi, h, d, mo, dw] ->
        with :ok <- field(mi, 0, 59, [], "minute"),
             :ok <- field(h, 0, 23, [], "hour"),
             :ok <- field(d, 1, 31, [], "day of month"),
             :ok <- field(mo, 1, 12, @months, "month"),
             :ok <- field(dw, 0, 6, @days, "day of week") do
          :ok
        end

      fields ->
        {:error, "expected five fields, got #{length(fields)}"}
    end
  end

  defp field(f, min, max, names, what) do
    f
    |> String.split(",")
    |> Enum.reduce_while(:ok, fn part, :ok ->
      case part_ok?(part, min, max, names) do
        true ->
          {:cont, :ok}

        false ->
          {:halt, {:error, "#{what} #{inspect(part)} is out of range #{min}-#{max} or malformed"}}
      end
    end)
  end

  defp part_ok?(part, min, max, names) do
    {range, step} =
      case String.split(part, "/") do
        [r] -> {r, nil}
        [r, s] -> {r, s}
        _ -> {nil, nil}
      end

    step_ok? = is_nil(step) or match?({n, ""} when n > 0, Integer.parse(step))

    range_ok? =
      case range do
        "*" ->
          true

        nil ->
          false

        r ->
          case String.split(r, "-") do
            [a] ->
              value(a, min, max, names) != nil

            [a, b] ->
              case {value(a, min, max, names), value(b, min, max, names)} do
                {va, vb} when is_integer(va) and is_integer(vb) -> va <= vb
                _ -> false
              end

            _ ->
              false
          end
      end

    step_ok? and range_ok?
  end

  defp value(v, min, max, names) do
    case Integer.parse(v) do
      {n, ""} when n >= min and n <= max ->
        n

      _ ->
        case Enum.find_index(names, &(&1 == String.upcase(v))) do
          nil -> nil
          i -> i + min
        end
    end
  end

  defp map_ok(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end
end
