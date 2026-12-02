# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Instance do
  @moduledoc """
  One opening of one CYFR: which CYFR, and which of its openings.

  `id` names the CYFR through every close, opening and restore. It is
  minted once, when the CYFR is made (`cyfr init` in the ordinary release),
  and its file records it: an opening under another id is refused.

  `activation` names one opening of it. The owner mints it at each
  opening and never reuses it: the lease's owner is the activation, so
  losing the lease ends that opening, and the next opening is another
  activation. Work claimed under an activation is live while that
  activation holds the lease, and abandoned once it does not.

  Both are lowercase base32 without padding (RFC 4648, `[a-z2-7]`): an
  id of 10 random bytes in 16 characters, an activation of 16 random
  bytes in 26.
  """

  @enforce_keys [:id, :activation]
  defstruct [:id, :activation]

  @typedoc "A CYFR's id: 16 characters of `[a-z2-7]`."
  @type id :: String.t()

  @typedoc "One opening's activation: 26 characters of `[a-z2-7]`."
  @type activation :: String.t()

  @type t :: %__MODULE__{id: id(), activation: activation()}

  @id ~r/\A[a-z2-7]{16}\z/
  @activation ~r/\A[a-z2-7]{26}\z/

  @doc "Mint a CYFR's id, once, when the CYFR is made."
  @spec new_id() :: id()
  def new_id, do: encode(:crypto.strong_rand_bytes(10))

  @doc "Mint an opening's activation, at each opening."
  @spec new_activation() :: activation()
  def new_activation, do: encode(:crypto.strong_rand_bytes(16))

  @doc "Whether `term` is spelled as a CYFR's id is."
  @spec valid_id?(term()) :: boolean()
  def valid_id?(term), do: is_binary(term) and Regex.match?(@id, term)

  @doc "Whether `term` is spelled as an activation is."
  @spec valid_activation?(term()) :: boolean()
  def valid_activation?(term), do: is_binary(term) and Regex.match?(@activation, term)

  @doc """
  Whether `a` and `b` are the same opening of the same CYFR: both fields
  compared.
  """
  @spec same?(t(), t()) :: boolean()
  def same?(%__MODULE__{id: id, activation: activation}, %__MODULE__{
        id: id,
        activation: activation
      }),
      do: true

  def same?(%__MODULE__{}, %__MODULE__{}), do: false

  @doc """
  Whether `a` and `b` name the same CYFR, whichever opening each is: the
  id alone.
  """
  @spec same_cyfr?(t(), t()) :: boolean()
  def same_cyfr?(%__MODULE__{id: id}, %__MODULE__{id: id}), do: true
  def same_cyfr?(%__MODULE__{}, %__MODULE__{}), do: false

  defp encode(bytes), do: Base.encode32(bytes, case: :lower, padding: false)
end
