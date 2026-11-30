# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Call do
  @moduledoc """
  The call document: what a run of a reagent is asked to do.

      {"function": "api#forecast", "args": {"city": "Lisbon"}}

  `function` is the function's canonical name
  (`Prima.TinctureWire.function_name?/1`) and `args` its arguments, a
  JSON object keyed by parameter name in the JSON form
  (`Prima.JsonForm`). Nothing else is a member. The runner reads the
  document and converts `args` to the function's typed values, refusing
  a misfit with its path; nothing here knows a function's types.

  The document's bytes ride a run's input channel: they travel beside the
  signed assignment, which signs their digest, so the bytes the runner
  reads are the bytes CYFR admitted and the signer's canonical encoding
  never meets an argument's float or `null`. `decode/1` reads the bytes
  as they first enter CYFR (`Prima.Json.decode_strict!/1`): a member
  repeated in any object is refused.
  """

  @typedoc "A call document, string-keyed as it crosses."
  @type t :: %{String.t() => String.t() | map()}

  @typedoc "Why bytes are not a call document."
  @type refusal ::
          :not_json | :repeated_member | :not_an_object | :unknown_member | :function | :args

  @doc """
  The call of `function` with `args`, or `{:error, refusal}` when the
  function is not a canonical name or the args are not an object.
  """
  @spec new(term(), term()) :: {:ok, t()} | {:error, :function | :args}
  def new(function, args) do
    cond do
      not Prima.TinctureWire.function_name?(function) -> {:error, :function}
      not (is_map(args) and not is_struct(args)) -> {:error, :args}
      true -> {:ok, %{"function" => function, "args" => args}}
    end
  end

  @doc "A call document's bytes: its JSON text."
  @spec encode(t()) :: {:ok, binary()} | {:error, :unencodable}
  def encode(%{"function" => _, "args" => _} = call) when map_size(call) == 2,
    do: Prima.Json.encode(call)

  @doc """
  Read a call document's bytes: `{:ok, call}`, or the refusal: not JSON,
  a member repeated in any object, not an object, a member other than
  `function` and `args` or one missing, a `function` that is not a
  canonical name, or `args` that are not an object.
  """
  @spec decode(binary()) :: {:ok, t()} | {:error, refusal()}
  def decode(bytes) when is_binary(bytes) do
    case strict(bytes) do
      {:ok, %{} = document}
      when map_size(document) == 2 and is_map_key(document, "function") and
             is_map_key(document, "args") ->
        new(document["function"], document["args"])

      {:ok, %{}} ->
        {:error, :unknown_member}

      {:ok, _other} ->
        {:error, :not_an_object}

      {:error, _} = refusal ->
        refusal
    end
  end

  defp strict(bytes) do
    {:ok, Prima.Json.decode_strict!(bytes)}
  rescue
    Jason.DecodeError -> {:error, :not_json}
    ArgumentError -> {:error, :repeated_member}
  end
end
