defmodule BuildAgent.MixLock do
  @moduledoc """
  Parses a project's `mix.lock` without executing it.

  `mix.lock` is a file from the repository being built, so it is untrusted
  input. Evaluating it (`Code.eval_string/1`) would run arbitrary code inside
  the build agent itself. Instead the file is parsed to an AST and only
  literal terms are accepted: maps, tuples, lists, binaries, atoms, numbers.
  Anything else (calls, variables, module attributes, anonymous functions,
  operators) is refused.
  """

  @type lock :: %{optional(atom() | binary()) => term()}

  @doc "Reads and parses `mix.lock` in `project_dir`."
  @spec read(Path.t()) :: {:ok, lock()} | {:error, term()}
  def read(project_dir) do
    case File.read(Path.join(project_dir, "mix.lock")) do
      {:ok, content} -> parse(content)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Parses lockfile content, accepting literal terms only."
  @spec parse(binary()) :: {:ok, lock()} | {:error, term()}
  def parse(content) when is_binary(content) do
    case Code.string_to_quoted(content, existing_atoms_only: false) do
      {:ok, ast} ->
        with {:ok, term} <- literal(ast) do
          if is_map(term), do: {:ok, term}, else: {:error, :not_a_map}
        end

      {:error, reason} ->
        {:error, {:syntax, reason}}
    end
  end

  # Map literal: {:%{}, meta, [{k, v}, ...]}
  defp literal({:%{}, _meta, pairs}) when is_list(pairs) do
    with {:ok, kvs} <- literal_list(pairs, &literal_pair/1), do: {:ok, Map.new(kvs)}
  end

  # N-tuple literal (n != 2): {:{}, meta, elems}
  defp literal({:{}, _meta, elems}) when is_list(elems) do
    with {:ok, terms} <- literal_list(elems, &literal/1), do: {:ok, List.to_tuple(terms)}
  end

  # 2-tuples are represented as themselves in the AST.
  defp literal({a, b}) do
    with {:ok, a} <- literal(a), {:ok, b} <- literal(b), do: {:ok, {a, b}}
  end

  defp literal(list) when is_list(list), do: literal_list(list, &literal/1)

  defp literal(term)
       when is_binary(term) or is_atom(term) or is_integer(term) or is_float(term),
       do: {:ok, term}

  defp literal(_other), do: {:error, :not_a_literal}

  defp literal_pair({k, v}) do
    with {:ok, k} <- literal(k), {:ok, v} <- literal(v), do: {:ok, {k, v}}
  end

  defp literal_pair(_), do: {:error, :not_a_literal}

  defp literal_list(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, term} -> {:cont, {:ok, [term | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end
end
