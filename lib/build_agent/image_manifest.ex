defmodule BuildAgent.ImageManifest do
  @moduledoc """
  Parses and validates `image-manifest.yml` files for Firecracker image composition.

  The manifest defines layers with packages, custom-compiled binaries, file overlays,
  and image variants. This replaces the flat `packages` file for projects that need
  custom binaries (e.g., Go or Rust tools compiled from source).

  ## Manifest Structure

      base: alpine:3.21
      size_mb: 1024
      # Path prefixes whose changes require a re-bake (besides this file and
      # `packages`).
      watch: [apps/agent/, apps/shared/]
      variants:
        base:
          layers: [ssh, bun, web, backend]
        dev:
          size_mb: 2048
          layers: [ssh, bun, web, browser, coding, backend]
      layers:
        ssh:
          packages: [openssh-server, rsync]
          commands: ["ssh-keygen -A"]
        bun:
          binaries:
            - name: bun
              source: download
              url: {musl: "...", glibc: "..."}
              extract: zip
              dest: /usr/local/bin/bun
  """

  defstruct [:base, :size_mb, :variants, :layers, watch: []]

  defmodule Variant do
    @moduledoc false
    defstruct [:name, :size_mb, :layers]
  end

  defmodule Layer do
    @moduledoc false
    defstruct [
      :name,
      :builtin,
      packages: [],
      packages_glibc: [],
      directories: [],
      commands: [],
      commands_glibc: [],
      env: %{},
      files: [],
      binaries: []
    ]
  end

  defmodule Binary do
    @moduledoc false
    defstruct [:name, :source, :dest, :url, :extract, :path_in_archive, :build]
  end

  defmodule BuildSpec do
    @moduledoc false
    defstruct [:image, :packages, :steps, :artifact]
  end

  defmodule FileOverlay do
    @moduledoc false
    defstruct [:src, :dest, mode: "0644"]
  end

  @doc """
  Parse an image manifest from a YAML string.

  Returns `{:ok, %ImageManifest{}}` or `{:error, reason}`.
  """
  @spec parse(String.t()) :: {:ok, %__MODULE__{}} | {:error, String.t()}
  def parse(yaml_string) do
    case YamlElixir.read_from_string(yaml_string) do
      {:ok, data} when is_map(data) ->
        {:ok, build_manifest(data)}

      {:ok, _} ->
        {:error, "manifest must be a YAML map"}

      {:error, reason} ->
        {:error, "YAML parse error: #{inspect(reason)}"}
    end
  end

  @doc """
  Parse an image manifest from a file path.

  Returns `{:ok, %ImageManifest{}}` or `{:error, reason}`.
  """
  @spec parse_file(String.t()) :: {:ok, %__MODULE__{}} | {:error, String.t()}
  def parse_file(path) do
    case File.read(path) do
      {:ok, content} -> parse(content)
      {:error, reason} -> {:error, "cannot read #{path}: #{inspect(reason)}"}
    end
  end

  @doc """
  Resolve a named variant into its list of layers.

  Returns `{:ok, [%Layer{}]}` or `{:error, reason}`.
  """
  @spec resolve_variant(%__MODULE__{}, String.t()) :: {:ok, [%Layer{}]} | {:error, String.t()}
  def resolve_variant(%__MODULE__{} = manifest, variant_name) do
    case Enum.find(manifest.variants, &(&1.name == variant_name)) do
      nil ->
        {:error, "unknown variant: #{variant_name}"}

      variant ->
        layers =
          variant.layers
          |> Enum.map(fn layer_name ->
            Enum.find(manifest.layers, &(&1.name == layer_name))
          end)
          |> Enum.reject(&is_nil/1)

        {:ok, layers}
    end
  end

  @doc """
  Detect ABI from the base image name.
  Returns `:musl` for Alpine-based images, `:glibc` for Debian/Ubuntu.
  """
  @spec detect_abi(String.t()) :: :musl | :glibc
  def detect_abi(base_image) do
    cond do
      String.starts_with?(base_image, "alpine") -> :musl
      String.contains?(base_image, "alpine") -> :musl
      true -> :glibc
    end
  end

  @doc "Collect all unique packages across layers for the given ABI."
  @spec all_packages([%Layer{}], :musl | :glibc) :: [String.t()]
  def all_packages(layers, abi) do
    layers
    |> Enum.flat_map(fn layer ->
      case abi do
        :glibc ->
          if layer.packages_glibc != [], do: layer.packages_glibc, else: layer.packages

        :musl ->
          layer.packages
      end
    end)
    |> Enum.uniq()
  end

  @doc "Collect all binary definitions across layers."
  @spec all_binaries([%Layer{}]) :: [%Binary{}]
  def all_binaries(layers) do
    Enum.flat_map(layers, & &1.binaries)
  end

  @doc "Collect all file overlays across layers."
  @spec all_files([%Layer{}]) :: [%FileOverlay{}]
  def all_files(layers) do
    Enum.flat_map(layers, & &1.files)
  end

  @doc "Collect all commands across layers for the given ABI."
  @spec all_commands([%Layer{}], :musl | :glibc) :: [String.t()]
  def all_commands(layers, abi) do
    Enum.flat_map(layers, fn layer ->
      case abi do
        :glibc ->
          if layer.commands_glibc != [], do: layer.commands_glibc, else: layer.commands

        :musl ->
          layer.commands
      end
    end)
  end

  @doc "Resolve an ABI-variant value. If the value is a map with musl/glibc keys, pick the right one."
  @spec resolve_abi_value(term(), :musl | :glibc) :: term()
  def resolve_abi_value(value, abi) when is_map(value) do
    key = to_string(abi)
    Map.get(value, key, Map.get(value, abi))
  end

  def resolve_abi_value(value, _abi), do: value

  # --- Private: Manifest Building ---

  defp build_manifest(data) do
    %__MODULE__{
      base: data["base"] || "alpine:3.21",
      size_mb: data["size_mb"] || 1024,
      variants: build_variants(data["variants"] || %{}),
      layers: build_layers(data["layers"] || %{}),
      watch: Enum.filter(List.wrap(data["watch"]), &is_binary/1)
    }
  end

  defp build_variants(variants_map) do
    Enum.map(variants_map, fn {name, config} ->
      %Variant{
        name: name,
        size_mb: config["size_mb"],
        layers: config["layers"] || []
      }
    end)
  end

  defp build_layers(layers_map) do
    Enum.map(layers_map, fn {name, config} ->
      config = config || %{}

      %Layer{
        name: name,
        builtin: config["builtin"],
        packages: config["packages"] || [],
        packages_glibc: config["packages_glibc"] || [],
        directories: config["directories"] || [],
        commands: config["commands"] || [],
        commands_glibc: config["commands_glibc"] || [],
        env: config["env"] || %{},
        files: build_files(config["files"] || []),
        binaries: build_binaries(config["binaries"] || [])
      }
    end)
  end

  defp build_files(files_list) do
    Enum.map(files_list, fn f ->
      %FileOverlay{
        src: f["src"],
        dest: f["dest"],
        mode: f["mode"] || "0644"
      }
    end)
  end

  defp build_binaries(binaries_list) do
    Enum.map(binaries_list, fn b ->
      %Binary{
        name: b["name"],
        source: parse_source(b["source"]),
        dest: b["dest"],
        url: b["url"],
        extract: parse_extract(b["extract"]),
        path_in_archive: b["path_in_archive"],
        build: build_spec(b["build"])
      }
    end)
  end

  defp build_spec(nil), do: nil

  defp build_spec(spec) do
    %BuildSpec{
      image: spec["image"],
      packages: spec["packages"] || [],
      steps: spec["steps"] || [],
      artifact: spec["artifact"]
    }
  end

  defp parse_source("download"), do: :download
  defp parse_source("build"), do: :build
  defp parse_source(other), do: other

  defp parse_extract("binary"), do: :binary
  defp parse_extract("tar.gz"), do: :tar_gz
  defp parse_extract("zip"), do: :zip
  defp parse_extract(other), do: other
end
