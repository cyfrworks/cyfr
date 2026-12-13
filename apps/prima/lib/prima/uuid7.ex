# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.UUID7 do
  @moduledoc """
  UUID v7 generator compliant with RFC 9562.

  The repo-wide id generator. Every layer mints ids with it — Arca its
  rows, Sanctum its challenges, consent profiles and requests, Locus its
  runners, the product its executions; it is a shared primitive
  with no transport or domain in it, so it lives in the contracts every
  layer may reach.

  UUID v7 provides time-ordered, random UUIDs suitable for database keys
  and correlation IDs. The format guarantees:
  - Time-ordering (UUIDs generated later sort after earlier ones)
  - Uniqueness through random components
  - 48-bit timestamp with millisecond precision

  ## Format (RFC 9562)

  ```
   0                   1                   2                   3
   0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
  +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
  |                         unix_ts_ms (32 bits)                  |
  +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
  |          unix_ts_ms (16)      |  ver  |  rand_a (12 bits)     |
  +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
  |var|         rand_b (62 bits)                                  |
  +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
  |                         rand_b (cont)                         |
  +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
  ```

  ## Usage

      # Generate a raw UUID v7
      iex> Prima.UUID7.generate()
      "018f3d3c-5b10-7abc-8def-123456789012"

      # Generate a prefixed ID
      iex> Prima.UUID7.generate_id("req")
      "req_018f3d3c-5b10-7abc-8def-123456789012"

      # Standard prefixes
      iex> Prima.UUID7.request_id()
      "req_018f3d3c-..."

      iex> Prima.UUID7.execution_id()
      "exec_018f3d3c-..."
  """

  @version 7
  @variant 0b10

  # What `generate/0` spells: lowercase hex, version 7, variant 1.
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

  @doc """
  Generate a UUID v7 string.

  Returns a standard UUID string format: `xxxxxxxx-xxxx-7xxx-yxxx-xxxxxxxxxxxx`
  where `7` indicates version 7 and `y` is 8, 9, a, or b (variant 1).

  ## Examples

      iex> uuid = Prima.UUID7.generate()
      iex> String.length(uuid)
      36
      iex> String.at(uuid, 14)
      "7"

  """
  @spec generate() :: String.t()
  def generate do
    generate_at(System.system_time(:millisecond))
  end

  @doc """
  Generate a UUID v7 at a specific timestamp (milliseconds since Unix epoch).

  Useful for testing or replaying events.

  Within a single millisecond there is no monotonic counter: the ordering of IDs
  minted in the same millisecond is random, and uniqueness rests on 74 bits of
  CSPRNG randomness per ID (collision probability is negligible — about 2^-74 per
  pair — even at very high throughput). IDs are therefore time-ordered only at
  millisecond granularity, which is sufficient for log/event sequencing here.
  """
  @spec generate_at(non_neg_integer()) :: String.t()
  def generate_at(timestamp_ms) when is_integer(timestamp_ms) and timestamp_ms >= 0 do
    # Get 10 bytes of random data (80 bits)
    random_bytes = :crypto.strong_rand_bytes(10)

    # Extract rand_a (12 bits) and rand_b (62 bits) from the random bytes
    # We need 74 bits total, so we use all 80 bits and ignore some
    <<rand_a::12, _::4, rand_b::62, _::2>> = random_bytes

    # Construct the UUID binary (128 bits total)
    # Bits 0-47: timestamp (48 bits)
    # Bits 48-51: version = 7 (4 bits)
    # Bits 52-63: rand_a (12 bits)
    # Bits 64-65: variant = 10 (2 bits)
    # Bits 66-127: rand_b (62 bits)

    uuid_binary = <<
      timestamp_ms::48,
      @version::4,
      rand_a::12,
      @variant::2,
      rand_b::62
    >>

    format_uuid(uuid_binary)
  end

  @doc """
  Generate a prefixed ID using UUID v7.

  ## Examples

      iex> id = Prima.UUID7.generate_id("req")
      iex> String.starts_with?(id, "req_")
      true

      iex> id = Prima.UUID7.generate_id("exec")
      iex> String.starts_with?(id, "exec_")
      true

  """
  @spec generate_id(String.t()) :: String.t()
  def generate_id(prefix) when is_binary(prefix) do
    "#{prefix}_#{generate()}"
  end

  @doc """
  Whether `value` is an id `generate_id/1` mints with `prefix`: the
  prefix, `_` and a UUID v7 spelt as `generate/0` spells it.
  """
  @spec id?(term(), String.t()) :: boolean()
  def id?(value, prefix) when is_binary(value) and is_binary(prefix) do
    head = prefix <> "_"
    size = byte_size(head)

    String.starts_with?(value, head) and
      Regex.match?(@uuid, binary_part(value, size, byte_size(value) - size))
  end

  def id?(_value, prefix) when is_binary(prefix), do: false

  @doc """
  Generate a request ID (`req_<uuid7>`).

  Request IDs are minted for every request an entry admits
  (`CyfrWeb.Plugs.CallIdentity`), and by the shell for each request a
  frame makes of the person
  (`Prima.TinctureWire.request_id?/1`).
  """
  @spec request_id() :: String.t()
  def request_id, do: generate_id("req")

  @doc """
  Generate an execution ID (`exec_<uuid7>`).

  An execution ID is generated for each reagent execution.
  """
  @spec execution_id() :: String.t()
  def execution_id, do: generate_id("exec")

  # ============================================================================
  # Private Functions
  # ============================================================================

  # Format 16 bytes as a UUID string
  defp format_uuid(<<a::32, b::16, c::16, d::16, e::48>>) do
    [
      Integer.to_string(a, 16) |> String.pad_leading(8, "0"),
      "-",
      Integer.to_string(b, 16) |> String.pad_leading(4, "0"),
      "-",
      Integer.to_string(c, 16) |> String.pad_leading(4, "0"),
      "-",
      Integer.to_string(d, 16) |> String.pad_leading(4, "0"),
      "-",
      Integer.to_string(e, 16) |> String.pad_leading(12, "0")
    ]
    |> IO.iodata_to_binary()
    |> String.downcase()
  end
end
