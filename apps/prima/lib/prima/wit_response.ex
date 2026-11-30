# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.WitResponse do
  @moduledoc """
  The reply a `push_deltas` answer carries for each delta
  (`c:Prima.HostAPI.push_deltas/2`), a JSON text the runner reads into its
  guest's `emit` result:

    * a reply that cannot be encoded is still valid JSON, the fallback
      error, never a raised error, and
    * a refusal is one envelope, `{"error": {"type", "message"}}`, whose
      type and message the runner hands its guest as its error's refusal
      record.

  Callers pass an already-stringified `message`, so each keeps its own reason
  coercion (a bare string, `to_string/1`, or a richer `stringify_reason/1`).
  """

  @encode_failure ~s({"error":{"type":"encoding_error","message":"Failed to encode response"}})

  @doc "Encode to JSON, falling back to a valid error envelope on failure."
  @spec safe_encode(term()) :: String.t()
  def safe_encode(data) do
    case Jason.encode(data) do
      {:ok, json} -> json
      {:error, _} -> @encode_failure
    end
  end

  @doc """
  Encode the shared `{"error": {type, message}}` envelope. `message` is
  normalized to a string (never raises), so callers may pass a pre-coerced
  string or a raw term.
  """
  @spec encode_error(atom() | String.t(), term()) :: String.t()
  def encode_error(type, message) do
    safe_encode(%{"error" => %{"type" => to_string(type), "message" => normalize(message)}})
  end

  defp normalize(message) when is_binary(message), do: message
  defp normalize(message) when is_atom(message), do: to_string(message)
  defp normalize(message), do: inspect(message)
end
