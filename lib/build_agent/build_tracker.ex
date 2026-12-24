defmodule BuildAgent.BuildTracker do
  @moduledoc """
  In-memory GenServer that tracks build state.

  Each build has:
    - id (random hex string)
    - status: :pending | :building | :deploying | :completed | :failed
    - step: current pipeline step description
    - timestamps and error info
  """

  use GenServer

  defstruct [
    :id,
    :project_slug,
    :branch,
    :version,
    :repo_url,
    :deployment_id,
    :secrets,
    :started_at,
    :completed_at,
    :error,
    # Deploy config fields
    :vm_ip,
    :domain,
    :domains,
    :health_path,
    :release_name,
    :release_module,
    :server_name,
    :targets,
    :network_id,
    :cluster_bridge_name,
    :upgrade_auth_token,
    # Umbrella project fields
    :backend_release_name,
    :workspace_image_variant,
    :deploy_plan,
    # B-4732: framework profile from the claim payload
    :stack,
    # Pull-mode fields (set when claimed from BuildQueue)
    :source_ref,
    :build_queue_id,
    :artifact_hash,
    :release_cookie,
    # B-4874: build only from a release tag signed by a trusted key
    :verify_tag,
    :allowed_signers,
    :tag_signer,
    # B-43: normalised .opscenter/cron.yml (nil = none)
    :cron_file,
    memory: 512,
    cpu: 1,
    disk_size_mb: 512,
    port: 4000,
    run_migrations: true,
    deploy_mode: :cold,
    project_type: :standard,
    # B-4732: operator config from the claim payload (flask_app, db_engine…)
    config: %{},
    status: :pending,
    step: nil,
    steps_completed: []
  ]

  # --- Client API ---

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @doc "Create a new build record from validated params."
  def create_build(params) do
    GenServer.call(__MODULE__, {:create, params})
  end

  @doc "Get a build by ID."
  def get_build(id) do
    GenServer.call(__MODULE__, {:get, id})
  end

  @doc "Update build status and optional fields."
  def update_build(id, updates) do
    GenServer.call(__MODULE__, {:update, id, updates})
  end

  @doc """
  Snapshot of all currently-tracked builds.

  Used by the /health endpoint to surface live queue state without
  needing a separate metrics path.
  """
  def list_builds do
    GenServer.call(__MODULE__, :list)
  end

  # --- Server callbacks ---

  @impl true
  def init(_) do
    {:ok, %{}}
  end

  @impl true
  def handle_call({:create, params}, _from, builds) do
    id = generate_id()

    build = %__MODULE__{
      id: id,
      project_slug: params.project_slug,
      branch: params.branch,
      version: params.version,
      repo_url: params.repo_url,
      deployment_id: params.deployment_id,
      secrets: params.secrets,
      # Deploy config
      vm_ip: params[:vm_ip],
      domain: params[:domain],
      domains: params[:domains] || [],
      health_path: params[:health_path] || "/health",
      memory: params[:memory] || 512,
      cpu: params[:cpu] || 1,
      disk_size_mb: params[:disk_size_mb] || 512,
      port: params[:port] || 4000,
      release_name: params[:release_name] || params.project_slug,
      release_module: params[:release_module],
      run_migrations: params[:run_migrations] != false,
      server_name: params[:server_name] || Application.get_env(:build_agent, :server_name),
      targets: params[:targets],
      network_id: params[:network_id],
      cluster_bridge_name: params[:cluster_bridge_name],
      deploy_mode: parse_deploy_mode(params[:deploy_mode]),
      upgrade_auth_token: params[:upgrade_auth_token],
      project_type: parse_project_type(params[:project_type]),
      backend_release_name: params[:backend_release_name],
      workspace_image_variant: params[:workspace_image_variant],
      deploy_plan: params[:deploy_plan],
      source_ref: params[:source_ref],
      build_queue_id: params[:build_queue_id],
      release_cookie: params[:release_cookie],
      verify_tag: params[:verify_tag],
      allowed_signers: params[:allowed_signers],
      # B-5153: without these a non-Elixir build ran the Mix pipeline.
      stack: params[:stack],
      config: params[:config] || %{},
      started_at: DateTime.utc_now(),
      status: :pending
    }

    {:reply, {:ok, build}, Map.put(builds, id, build)}
  end

  def handle_call({:get, id}, _from, builds) do
    case Map.fetch(builds, id) do
      {:ok, build} -> {:reply, {:ok, build}, builds}
      :error -> {:reply, :error, builds}
    end
  end

  def handle_call(:list, _from, builds) do
    {:reply, Map.values(builds), builds}
  end

  def handle_call({:update, id, updates}, _from, builds) do
    case Map.fetch(builds, id) do
      {:ok, build} ->
        updated = struct(build, updates)
        {:reply, {:ok, updated}, Map.put(builds, id, updated)}

      :error ->
        {:reply, :error, builds}
    end
  end

  defp parse_deploy_mode("hot"), do: :hot
  defp parse_deploy_mode(:hot), do: :hot
  defp parse_deploy_mode("bare_metal"), do: :bare_metal
  defp parse_deploy_mode(:bare_metal), do: :bare_metal
  defp parse_deploy_mode(_), do: :cold

  defp parse_project_type("umbrella"), do: :umbrella
  defp parse_project_type(:umbrella), do: :umbrella
  defp parse_project_type(_), do: :standard

  defp generate_id do
    :crypto.strong_rand_bytes(16) |> Base.hex_encode32(case: :lower, padding: false)
  end
end
