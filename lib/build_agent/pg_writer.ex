defmodule BuildAgent.PgWriter do
  @moduledoc """
  Direct Postgrex writer for build_artifacts and build_queue tables.

  Removes OpsCenter from the synchronous write path for artifact registration
  and queue completion. A build can complete and register its artifact even
  when OpsCenter is fully down. The Postgres trigger
  `promote_intent_on_ready_artifact` advances `project_intents.desired_version`
  atomically inside the same DB transaction.

  Requires DATABASE_URL or POSTGRES_URL env var. If not set, all functions
  return {:error, :pg_not_configured} so callers fall back to HTTP.

  Pool is started in application.ex via `pg_pool_child_spec/0`; this module
  provides the query functions only.
  """

  require Logger

  @pool BuildAgent.PgPool

  @doc "Child spec for the Postgrex connection pool. Returns nil if DB not configured."
  def pool_child_spec do
    case db_url() do
      nil ->
        nil

      url ->
        opts = url_to_opts(url) ++ [name: @pool, pool_size: 2, connect_timeout: 5_000]
        %{id: @pool, start: {Postgrex, :start_link, [opts]}}
    end
  end

  @doc """
  Upsert a build_artifact row. Looks up project_id from attrs[:project_slug].
  """
  def upsert_artifact(attrs) when is_map(attrs) do
    with :ok <- require_pool() do
      run(
        """
        INSERT INTO build_artifacts
          (id, project_id, artifact_hash, artifact_kind, source_ref, source_branch, size_bytes,
           status, build_started_at, build_log_excerpt, source_ref_from, commit_count,
           changed_paths, tickets, inserted_at, updated_at)
        SELECT
          gen_random_uuid(), p.id, $1, $2, $3, $4, $5, $6, $7, $8, $10, $11, $12, $13, NOW(), NOW()
        FROM projects p
        WHERE p.slug = $9
        ON CONFLICT (project_id, artifact_hash)
        DO UPDATE SET
          source_ref        = COALESCE(EXCLUDED.source_ref, build_artifacts.source_ref),
          source_branch     = COALESCE(EXCLUDED.source_branch, build_artifacts.source_branch),
          source_ref_from   = COALESCE(EXCLUDED.source_ref_from, build_artifacts.source_ref_from),
          commit_count      = COALESCE(EXCLUDED.commit_count, build_artifacts.commit_count),
          changed_paths     = COALESCE(EXCLUDED.changed_paths, build_artifacts.changed_paths),
          tickets           = COALESCE(EXCLUDED.tickets, build_artifacts.tickets),
          size_bytes        = COALESCE(EXCLUDED.size_bytes, build_artifacts.size_bytes),
          build_log_excerpt = COALESCE(EXCLUDED.build_log_excerpt, build_artifacts.build_log_excerpt),
          updated_at        = NOW()
        """,
        [
          attrs[:artifact_hash],
          # B-120: :image (legacy/bare default) | :tarball (VM assemble-on-host).
          # Set on insert only — the kind is immutable per hash, so ON CONFLICT
          # leaves it untouched.
          to_string(attrs[:artifact_kind] || "image"),
          attrs[:source_ref],
          attrs[:source_branch],
          attrs[:size_bytes],
          to_string(attrs[:status] || "building"),
          attrs[:build_started_at],
          attrs[:build_log_excerpt],
          attrs[:project_slug],
          # B-738: the artifact's own blast radius. COALESCE on conflict so a
          # later status-only upsert cannot blank a range we already recorded.
          attrs[:source_ref_from],
          attrs[:commit_count],
          attrs[:changed_paths],
          # B-2021: Ticket: trailers of the range. If ops_center has not yet
          # migrated the column, this insert fails and register/1 falls back
          # to the HTTP path — attribution never blocks a build.
          attrs[:tickets]
        ]
      )
    end
  end

  @doc """
  B-43: record the build's normalised `.opscenter/cron.yml` on the artifact
  (NULL when the commit has none). Always written for the build, so a rebuild
  of the same hash from a commit without the file clears it.
  """
  def record_cron_file(attrs) when is_map(attrs) do
    with :ok <- require_pool() do
      run(
        """
        UPDATE build_artifacts a
        SET cron_file = $1::jsonb, updated_at = NOW()
        FROM projects p
        WHERE p.id = a.project_id AND p.slug = $2 AND a.artifact_hash = $3
        """,
        [
          # Postgrex encodes the map as jsonb itself.
          attrs[:cron_file],
          attrs[:project_slug],
          attrs[:artifact_hash]
        ]
      )
    end
  end

  @doc """
  B-4874: record the signed release tag an artifact was built from, and the
  fingerprint of the key that signed it. Separate from `upsert_artifact/1` so
  an OpsCenter without these columns still registers every other build.
  """
  def record_release_tag(attrs) when is_map(attrs) do
    with :ok <- require_pool() do
      run(
        """
        UPDATE build_artifacts a
        SET release_tag = $1, release_tag_signer = $2, updated_at = NOW()
        FROM projects p
        WHERE p.id = a.project_id AND p.slug = $3 AND a.artifact_hash = $4
        """,
        [
          attrs[:release_tag],
          attrs[:release_tag_signer],
          attrs[:project_slug],
          attrs[:artifact_hash]
        ]
      )
    end
  end

  @doc """
  B-5263: record the app's anonymisation rules (`.opscenter/anonymise.yml`
  at the built commit) on the artifact. Separate from `upsert_artifact/1`
  so an OpsCenter without the column still registers every build.
  """
  def record_anonymise_rules(attrs) when is_map(attrs) do
    with :ok <- require_pool() do
      run(
        """
        UPDATE build_artifacts a
        SET anonymise_rules = $1, updated_at = NOW()
        FROM projects p
        WHERE p.id = a.project_id AND p.slug = $2 AND a.artifact_hash = $3
        """,
        [attrs[:anonymise_rules], attrs[:project_slug], attrs[:artifact_hash]]
      )
    end
  end

  @doc """
  The `source_ref` of the project's most recent **ready** artifact (B-738).

  This is the authoritative base for an artifact's commit range: what
  actually shipped last, as opposed to `.last_built_sha`, which only records
  what a given build cache last compiled.

  Returns `nil` — never an error — when the pool is down, the query fails, or
  no prior ready artifact exists. Attribution is bookkeeping; it must degrade
  to "unknown" rather than fail a build.
  """
  def previous_ready_source_ref(project_slug, exclude_hash \\ nil) do
    with :ok <- require_pool() do
      sql = """
      SELECT ba.source_ref
      FROM build_artifacts ba
      JOIN projects p ON p.id = ba.project_id
      WHERE p.slug = $1
        AND ba.status = 'ready'
        AND ba.source_ref IS NOT NULL
        AND ($2::text IS NULL OR ba.artifact_hash <> $2)
      ORDER BY ba.build_finished_at DESC NULLS LAST, ba.inserted_at DESC
      LIMIT 1
      """

      case Postgrex.query(@pool, sql, [project_slug, exclude_hash]) do
        {:ok, %{rows: [[sha]]}} when is_binary(sha) ->
          sha

        {:ok, _} ->
          nil

        {:error, reason} ->
          Logger.warning("PgWriter: previous_ready_source_ref failed — #{inspect(reason)}")
          nil
      end
    else
      _ -> nil
    end
  end

  @doc "Transition an artifact's status. Sets build_finished_at when transitioning to :ready/:failed."
  def update_artifact_status(project_slug, artifact_hash, status) do
    with :ok <- require_pool() do
      run(
        """
        UPDATE build_artifacts ba
        SET status = $1,
            build_finished_at =
              CASE WHEN $1 IN ('ready', 'failed') THEN NOW()
                   ELSE ba.build_finished_at END,
            updated_at = NOW()
        FROM projects p
        WHERE ba.project_id = p.id
          AND p.slug = $2
          AND ba.artifact_hash = $3
        """,
        [to_string(status), project_slug, artifact_hash]
      )
    end
  end

  @doc "Idempotently append a server name to present_on_servers."
  def append_artifact_server(project_slug, artifact_hash, server_name) do
    with :ok <- require_pool() do
      run(
        """
        UPDATE build_artifacts ba
        SET present_on_servers = array_append(ba.present_on_servers, $1),
            updated_at = NOW()
        FROM projects p
        WHERE ba.project_id = p.id
          AND p.slug = $2
          AND ba.artifact_hash = $3
          AND NOT ($1 = ANY(ba.present_on_servers))
        """,
        [server_name, project_slug, artifact_hash]
      )
    end
  end

  @doc "Mark a build_queue row done with the given artifact hash."
  def mark_build_done(build_queue_id, artifact_hash) do
    with :ok <- require_pool() do
      run(
        "UPDATE build_queue SET status = 'done', artifact_hash = $1, finished_at = NOW(), updated_at = NOW() WHERE id = $2",
        [artifact_hash, uuid_bin(build_queue_id)]
      )
    end
  end

  @doc "Mark a build_queue row failed with an error message."
  def mark_build_failed(build_queue_id, error_message) do
    with :ok <- require_pool() do
      run(
        "UPDATE build_queue SET status = 'failed', error_message = $1, finished_at = NOW(), updated_at = NOW() WHERE id = $2",
        [error_message, uuid_bin(build_queue_id)]
      )
    end
  end

  # --- Internals ---

  defp require_pool do
    case Process.whereis(@pool) do
      nil -> {:error, :pg_not_configured}
      _pid -> :ok
    end
  end

  defp run(sql, params) do
    case Postgrex.query(@pool, sql, params) do
      {:ok, _result} ->
        :ok

      {:error, %{postgres: %{pg_code: "25006"}} = reason} ->
        # B-051: read-only standby — the connection was routed to a
        # PostgreSQL replica. Retry once; Postgrex will likely pick a
        # different pool connection on the second attempt.
        Logger.warning("PgWriter: read-only standby, retrying once — #{inspect(reason)}")

        :telemetry.execute(
          [:build_agent, :pg_writer, :standby_retry],
          %{count: 1}
        )

        case Postgrex.query(@pool, sql, params) do
          {:ok, _result} ->
            :ok

          {:error, reason2} ->
            Logger.warning(
              "PgWriter fallback to HTTP (PgWriter retry also failed): #{inspect(reason2)}"
            )

            :telemetry.execute(
              [:build_agent, :pg_writer, :fallback],
              %{count: 1}
            )

            {:error, reason2}
        end

      {:error, %{postgres: %{pg_code: "42501"}} = reason} ->
        # B-718: insufficient_privilege is PERMANENT, not transient. Warning on it
        # every build and falling through to HTTP is how B-022's whole point — a
        # build completing while OpsCenter is down — stayed dead for months while
        # looking healthy: the fallback is good, so outcomes were correct and the
        # only symptom was log noise nobody read. Log it at :error and mark the
        # telemetry so `PgWriterDegraded` can page on the shipped-but-dead path
        # instead of accumulating warnings.
        Logger.error(
          "PgWriter: PERMISSION DENIED (42501) — the direct-Postgres path is DEAD and every " <>
            "write is silently riding the HTTP fallback. build_agent_writer is missing grants; " <>
            "run create-databases.yml (B-718). #{inspect(reason)}"
        )

        :telemetry.execute(
          [:build_agent, :pg_writer, :fallback],
          %{count: 1},
          %{reason: :insufficient_privilege, permanent: true}
        )

        {:error, reason}

      {:error, reason} ->
        Logger.warning("PgWriter query failed: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    e ->
      Logger.warning("PgWriter query crashed: #{Exception.message(e)}")

      :telemetry.execute(
        [:build_agent, :pg_writer, :fallback],
        %{count: 1}
      )

      {:error, {:exception, Exception.message(e)}}
  end

  # UUID string → 16-byte binary that Postgrex uses for uuid columns.
  defp uuid_bin(uuid) when is_binary(uuid) do
    uuid |> String.replace("-", "") |> Base.decode16!(case: :lower)
  end

  defp normalize_url(url) do
    String.replace(url, ~r/\Aecto:\/\//, "postgres://")
  end

  defp url_to_opts(url) do
    url = normalize_url(url)
    %URI{host: host, port: port, path: path, userinfo: userinfo} = URI.parse(url)

    {username, password} =
      case userinfo do
        nil ->
          {nil, nil}

        info ->
          case String.split(info, ":", parts: 2) do
            [u, p] -> {URI.decode(u), URI.decode(p)}
            [u] -> {URI.decode(u), nil}
          end
      end

    database =
      case path do
        nil -> nil
        "/" <> db -> db
        db -> db
      end

    opts = [hostname: host || "localhost", database: database]
    opts = if port, do: [{:port, port} | opts], else: opts
    opts = if username, do: [{:username, username} | opts], else: opts
    opts = if password, do: [{:password, password} | opts], else: opts
    opts
  end

  defp db_url do
    System.get_env("DATABASE_URL") || System.get_env("POSTGRES_URL")
  end
end
