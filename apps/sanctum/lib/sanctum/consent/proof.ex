# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Consent.Proof do
  @moduledoc """
  Single-use authorization bound to one exact set of consent decisions.

  A consent commit must prove that *this* commit — this commit digest, this
  profile, this actor, this expected revision — is the one that was
  authorized. A permission cannot express that: it says who you are, not
  what you approved, and `:*` satisfies every permission check there is.

  So authorization is a token minted server-side at preview time, carrying
  the bindings, and consumed exactly once at commit. Change any decision
  between preview and commit and the digest no longer matches; replay the
  token and it is already gone.

  **It is a token, not a human-presence assertion.** Any code holding the
  interactive session can walk plan → preview → commit unattended. Genuine
  presence, where it is wanted, is a separate step: a fresh confirmation
  by a key of the person's account (`Sanctum.Consent.Authz`).

  ## Consumption is unconditional

  A token is taken from the store *before* its bindings are checked, so a
  mismatched attempt burns it. That is deliberate: it makes a token
  unusable for probing which binding was wrong, and the caller's remedy —
  re-preview to see the current digest — is the right one anyway.

  The store is `Sanctum.Consent.Proof.DB`: single-use rows keyed by token
  hash, so a proof survives a restart and is consumed on whichever member
  takes the commit.
  """

  alias Sanctum.Consent.Proof.DB

  @type token :: String.t()

  @type bindings :: %{
          required(:kind) => atom(),
          required(:commit_digest) => String.t(),
          required(:athanor_id) => String.t(),
          optional(:actor) => String.t(),
          optional(:profile_id) => String.t(),
          optional(:expected_revision) => non_neg_integer()
        }

  @type consume_error ::
          :not_found | :expired | {:binding_mismatch, atom()} | {:invalid_bindings, atom()}

  # Two minutes: long enough for an operator to read a consent sheet and
  # click, short enough that a leaked token is near-worthless. Mirrors the
  # OAuth pending-state TTL.
  @default_ttl_ms 120_000

  @required_bindings [:kind, :commit_digest, :athanor_id]

  # The token's strength, spelled once.
  @token_bytes 32

  @doc "Mint a fresh single-use proof token."
  @spec mint_token() :: String.t()
  def mint_token, do: Base.url_encode64(:crypto.strong_rand_bytes(@token_bytes), padding: false)

  @doc """
  Mint a proof in the store.
  """
  @spec mint(Prima.Instance.t(), bindings(), keyword()) :: {:ok, token()} | {:error, term()}
  def mint(%Prima.Instance{} = instance, bindings, opts \\ []) do
    with :ok <- validate_bindings(bindings) do
      DB.mint(instance, bindings, Keyword.get(opts, :ttl_ms, @default_ttl_ms))
    end
  end

  @doc """
  Consume a proof from the store.
  """
  @spec consume(Prima.Instance.t(), token(), bindings()) :: :ok | {:error, consume_error()}
  def consume(instance, token, bindings) when is_binary(token) do
    with :ok <- validate_bindings(bindings) do
      DB.consume(instance, token, bindings)
    end
  end

  def consume(_instance, _token, _bindings), do: {:error, {:invalid_bindings, :token}}

  @doc """
  Compare two binding sets, returning the first field that differs.

  The store's one definition of "what counts as the same authorization". The digest comparison is constant-time —
  a proof consumer is an oracle otherwise.
  """
  @spec compare(bindings(), bindings()) :: :ok | {:error, {:binding_mismatch, atom()}}
  def compare(minted, presented) do
    digests_match? =
      Plug.Crypto.secure_compare(
        to_string(minted[:commit_digest]),
        to_string(presented[:commit_digest])
      )

    cond do
      not digests_match? ->
        {:error, {:binding_mismatch, :commit_digest}}

      true ->
        case Enum.find(binding_keys(minted, presented), &(minted[&1] != presented[&1])) do
          nil -> :ok
          field -> {:error, {:binding_mismatch, field}}
        end
    end
  end

  defp binding_keys(minted, presented) do
    (Map.keys(minted) ++ Map.keys(presented))
    |> Enum.uniq()
    |> List.delete(:commit_digest)
  end

  defp validate_bindings(bindings) when is_map(bindings) do
    case Enum.find(
           @required_bindings,
           &(is_nil(Map.get(bindings, &1)) or Map.get(bindings, &1) == "")
         ) do
      nil -> :ok
      missing -> {:error, {:invalid_bindings, missing}}
    end
  end

  defp validate_bindings(_bindings), do: {:error, {:invalid_bindings, :bindings}}
end
