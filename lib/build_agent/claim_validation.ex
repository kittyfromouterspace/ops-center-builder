defmodule BuildAgent.ClaimValidation do
  @moduledoc """
  Validates the fields of a claimed build job before any of them reach git or
  the filesystem.

  The claim payload comes from the control plane, but its values originate
  from project configuration and webhook events, so the builder treats them as
  untrusted. A repository URL such as `--upload-pack=...` or a ref such as
  `--output=...` would otherwise be parsed by git as an option, and a slug
  containing `/` or `..` would escape the build root.
  """

  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/
  @sha ~r/\A[0-9a-f]{7,40}\z/
  @ref_chars ~r/\A[A-Za-z0-9_][A-Za-z0-9._\/-]{0,199}\z/

  @host "[A-Za-z0-9][A-Za-z0-9._-]*"
  @path "[A-Za-z0-9._~][A-Za-z0-9._\\/~-]*"
  @repo_urls [
    ~r/\Ahttps:\/\/#{@host}(:\d{1,5})?\/#{@path}\z/,
    ~r/\Assh:\/\/[A-Za-z0-9._-]+@#{@host}(:\d{1,5})?\/#{@path}\z/,
    ~r/\A[A-Za-z0-9._-]+@#{@host}:#{@path}\z/
  ]

  @type claim :: %{
          optional(:project_slug) => term(),
          optional(:branch) => term(),
          optional(:source_ref) => term(),
          optional(:repo_url) => term()
        }

  @doc "Returns `:ok` or `{:error, {field, reason}}` for the first invalid field."
  @spec validate(claim()) :: :ok | {:error, {atom(), String.t()}}
  def validate(claim) do
    with :ok <- check(:project_slug, Map.get(claim, :project_slug), &slug?/1),
         :ok <- check(:repo_url, Map.get(claim, :repo_url), &repo_url?/1),
         :ok <- check(:branch, Map.get(claim, :branch), &ref?/1) do
      case Map.get(claim, :source_ref) do
        nil -> :ok
        ref -> check(:source_ref, ref, &(sha?(&1) or ref?(&1)))
      end
    end
  end

  @doc "True when `value` is a safe project slug (also used for paths)."
  @spec slug?(term()) :: boolean()
  def slug?(value), do: is_binary(value) and Regex.match?(@slug, value)

  @doc "True when `value` is a git ref name that git cannot read as an option."
  @spec ref?(term()) :: boolean()
  def ref?(value) when is_binary(value) do
    Regex.match?(@ref_chars, value) and
      not String.contains?(value, ["..", "//", "@{"]) and
      not String.ends_with?(value, [".lock", "/", "."])
  end

  def ref?(_), do: false

  defp sha?(value), do: is_binary(value) and Regex.match?(@sha, value)

  @doc "True when `value` is an https, ssh:// or scp-style ssh repository URL."
  @spec repo_url?(term()) :: boolean()
  def repo_url?(value) when is_binary(value),
    do: Enum.any?(@repo_urls, &Regex.match?(&1, value))

  def repo_url?(_), do: false

  defp check(field, value, pred) do
    if pred.(value), do: :ok, else: {:error, {field, "invalid #{field}: #{inspect(value)}"}}
  end
end
