# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.AccountKeys do
  @moduledoc """
  The keys of a person's account, as their Settings lists them
  (`session.list`): every key the account's log lists, read from the head
  this CYFR caches (`Sanctum.IdentityFreshness.keys/1`, within its
  freshness bound), in the order they were added, and under each the
  person's sessions here that it signed.

  A key is its `kid`, its `kind` (`passkey` or `device`), its short `code`
  (the first 16 hexadecimal digits of its kid, as the account pages and a
  device show it) and when it was added (`added_at`, the `at` of the
  entry that listed it). A passkey whose `add_key` named its maker has
  its `maker`, a name from `priv/passkey_makers.json`; a device that said hello here
  has its `name`, the display name its newest client here was paired
  with, whether that client still stands or was signed out. A session is its `session_id`, the `browser` and `system` its
  sign-in named, when it was signed in and last seen, and whether it is
  the caller's own (`current`).

  This CYFR owns only the sessions: a key is the account's, and removing
  one is the account pages', at the directory the account's genesis names
  (`account_page`, its `/account/devices`). Ending one session is
  `Sanctum.Session.end_own/2`.
  """

  alias Sanctum.{Context, IdentityFreshness}

  # The makers a passkey's AAGUID names: the passkey managers and
  # security keys people most often hold, from the community list at
  # github.com/passkeydeveloper/passkey-authenticator-aaguids (aaguid.json
  # and combined_aaguid.json, read 2026-11-08; the list is retired in
  # 2027). An AAGUID not there reads as a plain passkey. The account pages
  # are built with the same file (apps/cyfr/assets/account/pages/common.js).
  @makers_path Path.expand("../../priv/passkey_makers.json", __DIR__)
  @external_resource @makers_path
  # arca:bypass-ok=C — compile-time embed of the tracked maker names.
  @makers @makers_path |> File.read!() |> Jason.decode!()

  @typedoc "One session of the person's here, under the key that signed it."
  @type session :: %{
          session_id: String.t(),
          browser: String.t() | nil,
          system: String.t() | nil,
          signed_in_at: String.t(),
          last_seen_at: String.t(),
          current: boolean()
        }

  @typedoc "One key of the person's account (the module doc)."
  @type key :: %{
          kid: String.t(),
          kind: String.t(),
          code: String.t(),
          added_at: String.t(),
          maker: String.t() | nil,
          name: String.t() | nil,
          sessions: [session()]
        }

  @doc """
  The context person's account keys and their sessions here, and the
  account page where a key is removed (the module doc). Refused with `:unauthenticated` for no person, the account's
  freshness refusals (`{:refused, :identity_stale | :identity_gone}`),
  and `:unavailable` when a store cannot answer.
  """
  @spec list(Context.t()) ::
          {:ok, %{keys: [key()], account_page: String.t()}}
          | {:error, :unauthenticated | :unavailable}
          | IdentityFreshness.refusal()
  def list(%Context{} = ctx) do
    with {:ok, user_id} <- person(ctx),
         {:ok, identifier} <- identifier(ctx.instance, user_id),
         {:ok, head} <- fresh(ctx.instance, identifier),
         {:ok, keys} <- listed(head),
         {:ok, sessions} <- sessions(ctx.instance, user_id),
         {:ok, names} <- names(ctx.instance, user_id) do
      by_kid = Enum.group_by(sessions, & &1.kid)

      listed =
        Enum.map(keys, fn %{key: key} = listed ->
          %{
            kid: key.kid,
            kind: Atom.to_string(key.kind),
            code: code(key.kid),
            added_at: iso(DateTime.from_unix!(listed.added_at, :millisecond)),
            maker: listed.aaguid && Map.get(@makers, listed.aaguid),
            name: if(key.kind == :device, do: Map.get(names, key.kid)),
            sessions: Enum.map(Map.get(by_kid, key.kid, []), &session(&1, ctx))
          }
        end)

      {:ok, %{keys: listed, account_page: head.directory_url <> "/account/devices"}}
    end
  end

  defp person(%Context{plane: :guest}), do: {:error, :unauthenticated}

  defp person(%Context{authenticated: true, user_id: user_id}) when is_binary(user_id) do
    if Prima.PersonId.person?(user_id), do: {:ok, user_id}, else: {:error, :unauthenticated}
  end

  defp person(%Context{}), do: {:error, :unauthenticated}

  defp identifier(instance, user_id) do
    case Arca.PersonIdentities.get(Prima.Actor.system(instance), user_id) do
      {:ok, %{identifier: identifier}} when is_binary(identifier) -> {:ok, identifier}
      {:ok, _none} -> {:error, :unauthenticated}
      {:error, :not_found} -> {:error, :unauthenticated}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp fresh(instance, identifier) do
    case IdentityFreshness.fresh?(instance, identifier) do
      {:ok, head} -> {:ok, head}
      {:refused, _why} = refused -> refused
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  defp listed(head) do
    case IdentityFreshness.keys(head) do
      {:ok, keys} -> {:ok, keys}
      {:error, :corrupt} -> {:error, :unavailable}
    end
  end

  defp sessions(instance, user_id) do
    case Arca.SessionStorage.list_live(instance, user_id) do
      {:ok, rows} -> {:ok, rows}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # Each device's name, as its newest client here was paired with it,
  # whatever that client's standing: a client signed out here, or one a
  # restore suspended, leaves its key on the account and its name known.
  defp names(instance, user_id) do
    case Arca.PairedClients.list(Prima.Actor.system(instance), user_id: user_id, standing: :all) do
      {:ok, clients} ->
        {:ok,
         clients
         |> Enum.filter(&(is_binary(&1.kid) and is_binary(&1.display_name)))
         |> Enum.sort_by(& &1.inserted_at, DateTime)
         |> Map.new(&{&1.kid, &1.display_name})}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  defp session(row, %Context{session_token_hash: own}) do
    %{
      session_id: row.id,
      browser: row.browser,
      system: row.system,
      signed_in_at: iso(row.inserted_at),
      last_seen_at: iso(row.last_seen_at || row.inserted_at),
      current: is_binary(own) and row.token_hash == own
    }
  end

  defp code("sha256:" <> hex), do: String.slice(hex, 0, 16)

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
end
