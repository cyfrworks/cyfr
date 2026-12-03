# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Instance.Wire do
  @moduledoc """
  The ids the BEAM sends Locus, each naming its CYFR, so that two CYFRs'
  ids differ by construction while Locus learns of no CYFR: to it they
  stay opaque strings, which nothing in Locus splits or prefixes.

  Inside the BEAM every id is local, the one its CYFR's file holds; the
  encoding is put on where an id leaves for Locus and taken off where one
  comes back.

  | Id | Encoded |
  |---|---|
  | an athanor, an execution (and its parent and root), an attempt | `<CYFR id>/<local id>` (`encode/2`) |
  | a kept folder (Locus's kept home) | `<CYFR id>-<home id>` (`encode_home/2`) |

  A decoding answers `{:ok, {cyfr_id, local}}` only when the first 16
  characters are a CYFR's id (`Prima.Instance.valid_id?/1`), the 17th is
  the form's separator, the local id is not empty, and the whole is what
  every reader in Locus takes: for the first form 1 to 256 printable
  ASCII bytes without spaces, the text of the keeper's athanor check, the
  runner's assignment and `Prima.MacEnvelope`; for a kept folder
  `^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`, the keeper's kept-home id. Anything
  else is `:error`.

  The producers bound what they take so the encoding fits: an athanor,
  execution or attempt id is at most 239 bytes (`max_local_bytes/0`), so
  its encoding is at most 256; a kept folder's id is always minted. The
  vectors are `tests/fixtures/instance_wire.json`, read by Prima, the
  keeper and the runner.
  """

  alias Prima.Instance

  @separator "/"
  @home_separator "-"
  @id_bytes 16
  @max_wire_bytes 256
  @max_local_bytes @max_wire_bytes - @id_bytes - 1

  @text ~r/\A[\x21-\x7E]{1,256}\z/
  @home ~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/

  @doc "The longest local id the first form carries: 239 bytes."
  @spec max_local_bytes() :: pos_integer()
  def max_local_bytes, do: @max_local_bytes

  @doc """
  Whether `term` is a local id the first form carries: 1 to 239 printable
  ASCII bytes without spaces. What a producer that takes a supplied
  athanor, execution or attempt id holds it to.
  """
  @spec local?(term()) :: boolean()
  def local?(term),
    do: is_binary(term) and byte_size(term) <= @max_local_bytes and Regex.match?(@text, term)

  @doc """
  `id`, supplied to a producer as its option `name`, when `local?/1`;
  otherwise an `ArgumentError` naming the option, never the value.
  """
  @spec local!(term(), atom()) :: String.t()
  def local!(id, name) when is_atom(name) do
    if local?(id),
      do: id,
      else:
        raise(
          ArgumentError,
          "#{name} is no id the worker wire carries: 1 to #{@max_local_bytes} printable bytes"
        )
  end

  @doc "`local` (an athanor, execution or attempt id) of `instance`, as Locus is sent it."
  @spec encode(Instance.t() | Instance.id(), String.t()) :: String.t()
  def encode(%Instance{id: id}, local), do: encode(id, local)
  def encode(id, local) when is_binary(id) and is_binary(local), do: id <> @separator <> local

  @doc "The kept folder `home_id` of `instance`, as Locus is sent it."
  @spec encode_home(Instance.t() | Instance.id(), String.t()) :: String.t()
  def encode_home(%Instance{id: id}, home_id), do: encode_home(id, home_id)

  def encode_home(id, home_id) when is_binary(id) and is_binary(home_id),
    do: id <> @home_separator <> home_id

  @doc "The CYFR and the local id an athanor, execution or attempt id from Locus names."
  @spec decode(term()) :: {:ok, {Instance.id(), String.t()}} | :error
  def decode(wire) when is_binary(wire) do
    if Regex.match?(@text, wire), do: split(wire, @separator), else: :error
  end

  def decode(_wire), do: :error

  @doc "The CYFR and the home id a kept folder's id from Locus names."
  @spec decode_home(term()) :: {:ok, {Instance.id(), String.t()}} | :error
  def decode_home(wire) when is_binary(wire) do
    if Regex.match?(@home, wire), do: split(wire, @home_separator), else: :error
  end

  def decode_home(_wire), do: :error

  @doc """
  The one CYFR every id of `wires` names and their local ids, in order:
  `:error` when any does not decode or two name different CYFRs.
  """
  @spec decode_all([term()]) :: {:ok, {Instance.id(), [String.t()]}} | :error
  def decode_all([_ | _] = wires) do
    Enum.reduce_while(wires, {:ok, {nil, []}}, fn wire, {:ok, {named, locals}} ->
      case decode(wire) do
        {:ok, {id, local}} when named in [nil, id] -> {:cont, {:ok, {id, [local | locals]}}}
        _refused -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, {id, locals}} -> {:ok, {id, Enum.reverse(locals)}}
      :error -> :error
    end
  end

  def decode_all(_wires), do: :error

  defp split(wire, separator) do
    case wire do
      <<id::binary-size(@id_bytes), ^separator::binary-size(1), local::binary>>
      when local != "" ->
        if Instance.valid_id?(id), do: {:ok, {id, local}}, else: :error

      _malformed ->
        :error
    end
  end
end
