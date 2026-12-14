# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Json do
  @moduledoc """
  One spelling for "decode this stored JSON" and "encode or say so".

  Provides JSON encoding and decoding with explicit fallback behavior
  for callers handling stored values and log payloads.

  The failure posture is the caller's visible choice, not an accident of
  which private copy it reached:

    * `decode/1` — `{:ok, term} | {:error, :invalid_json}`. The caller
      decides what a corrupt column means and says so in its own log;
      execution paths fail closed.
    * `decode_strict!/1` — the reading of a JSON text where it first
      enters CYFR: the value, or an exception, and a member repeated in
      any object is refused, never resolved to one of its values. It is
      the HTTP body parser's decoder (`CyfrWeb.Plugs.RawBodyReader`).
    * `decode_stored/2` — a stored column that may be absent: `{:ok,
      default}` for nil or empty, otherwise `decode/1`'s answer. The owner
      logs a corrupt column under its own prefix and picks its reading.
    * `safe_encode/1` — encode, or the one `#{inspect(~s({"_encoding_error":"value not encodable"}))}`
      envelope. An unencodable value must neither crash the caller nor
      masquerade as data.

  Guest-facing envelopes keep their own shapes where the wire demands it
  (`Prima.WitResponse.safe_encode/1` answers the guest protocol's error
  object); this module is for host-side storage and logs.
  """

  @encode_failure ~s({"_encoding_error":"value not encodable"})

  @doc "Strict decode: the caller owns what a corrupt value means."
  @spec decode(term()) :: {:ok, term()} | {:error, :invalid_json}
  def decode(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  def decode(_), do: {:error, :invalid_json}

  @doc """
  Decode a JSON text arriving from outside, refusing a member repeated in
  any object: raises `Jason.DecodeError` for text that is not JSON, and
  `ArgumentError` naming the repeated member's JSON Pointer. The value is
  what `decode/1` answers for the same text.
  """
  @spec decode_strict!(binary()) :: term()
  def decode_strict!(json) when is_binary(json) do
    json |> Jason.decode!(objects: :ordered_objects) |> unordered([])
  end

  # Ordered objects keep every member as written, so a repeat is seen here
  # rather than resolved by the decoder to its last value. The path is
  # held reversed and spelled only for a refusal.
  defp unordered(%Jason.OrderedObject{values: members}, path) do
    Enum.reduce(members, %{}, fn {key, value}, object ->
      if Map.has_key?(object, key),
        do: raise(ArgumentError, "repeated member at " <> pointer([key | path])),
        else: Map.put(object, key, unordered(value, [key | path]))
    end)
  end

  defp unordered(values, path) when is_list(values) do
    values
    |> Enum.with_index()
    |> Enum.map(fn {value, index} -> unordered(value, [index | path]) end)
  end

  defp unordered(value, _path), do: value

  # RFC 6901, `~` and `/` escaped in a member name.
  defp pointer(path) do
    path
    |> Enum.reverse()
    |> Enum.map_join(fn
      index when is_integer(index) -> "/#{index}"
      key -> "/" <> (key |> String.replace("~", "~0") |> String.replace("/", "~1"))
    end)
  end

  @doc """
  Decode a stored JSON column that may be absent: nil or the empty string
  answers `{:ok, default}`, anything else `decode/1`'s answer.
  """
  @spec decode_stored(String.t() | nil, term()) :: {:ok, term()} | {:error, :invalid_json}
  def decode_stored(nil, default), do: {:ok, default}
  def decode_stored("", default), do: {:ok, default}
  def decode_stored(json, _default) when is_binary(json), do: decode(json)

  @doc "Encode, or the one failure envelope — never `inspect/1` output."
  @spec safe_encode(term()) :: String.t()
  def safe_encode(value) do
    case encode(value) do
      {:ok, json} -> json
      {:error, :unencodable} -> @encode_failure
    end
  end

  @doc """
  Encodes a value, returning `{:error, :unencodable}` for a value JSON
  cannot hold, whether Jason answers an error or raises: it raises, rather
  than answering, for a map key with no string form (a tuple) and for an
  improper list.
  """
  @spec encode(term()) :: {:ok, String.t()} | {:error, :unencodable}
  def encode(value) do
    case Jason.encode(value) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:error, :unencodable}
    end
  rescue
    _raised -> {:error, :unencodable}
  end
end
