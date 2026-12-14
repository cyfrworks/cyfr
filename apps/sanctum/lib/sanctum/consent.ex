# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Consent do
  @moduledoc """
  The person's say over a sensitive change, read from above: the facade a
  domain or a surface outside Sanctum reaches the confirmation vocabulary
  through (`Sanctum.Consent.Authz`, which decides).

    * `authorize_interactive/1` and `authorize_interactive_in_chain/1` say
      whether a call is a person's own, at a screen or inside the chain a
      turn of theirs runs;
    * `request_preview/4` is the preview a frame's request is shown on;
    * `confirm_program_definition/2` and `confirm_disk_removal/2` decide
      the two confirmed changes whose data no Sanctum module writes;
    * `waiting_confirmations/1` lists the confirmations waiting for a
      person, and
      `withdraw/1` withdraws one for the client that opened it.

  A confirmation is no denial: the change stands and waits for its
  person's fresh confirmation, answered as `confirmation_required`
  (`Prima.ConsentSignal`) with the pending confirmation's `id`, which
  the asking client repeats the change under.
  """

  @doc """
  The preview the person approves a frame's request on: the call
  `operation` with `args` as it runs, touching `resource` by name or
  nothing named, in the shape a confirmation's record holds
  (`Sanctum.Consent.Authz.request_preview/4`).
  """
  @spec request_preview(Sanctum.Context.t(), String.t(), map(), String.t() | nil) ::
          {:ok, Prima.Confirmation.Preview.t()} | {:error, term()}
  defdelegate request_preview(ctx, operation, args, resource), to: Sanctum.Consent.Authz

  @doc """
  Whether `ctx` is a person at a screen: the gate's own reading of an
  action declared `consent: :interactive` (`Sanctum.Consent.Authz`), an
  authenticated signed-in session (`:session`) or a paired device outside the guest
  plane, and never a key.
  """
  @spec authorize_interactive(Sanctum.Context.t()) ::
          {:ok, :interactive} | {:error, Sanctum.Consent.Authz.refusal()}
  defdelegate authorize_interactive(ctx), to: Sanctum.Consent.Authz

  @doc """
  Whether `ctx`, a call inside a running chain, is a person's own: the
  gate's reading of an action declared `consent: :interactive` on the
  in-chain plane (`Sanctum.Consent.Authz`), an authenticated `:session`
  chain, and never a key's.
  """
  @spec authorize_interactive_in_chain(Sanctum.Context.t()) ::
          {:ok, :interactive} | {:error, Sanctum.Consent.Authz.refusal()}
  defdelegate authorize_interactive_in_chain(ctx), to: Sanctum.Consent.Authz

  @doc """
  Withdraw the request whose secret `ctx.confirmation_id` holds, by the
  credential that opened it (`Sanctum.Consent.Authz.withdraw/1`): always
  an error, `{:conflict, _}` (the cancelled answer) when it was cancelled
  now and `{:not_found, "confirmation", ref}` when nothing of this pair's
  was waiting.
  """
  @spec withdraw(Sanctum.Context.t()) :: {:error, term()}
  defdelegate withdraw(ctx), to: Sanctum.Consent.Authz

  @doc """
  Decide `change`, a change to a program row's definition
  (`program_definition`, `Sanctum.Pairing`): its operation, its exact
  arguments and its preview (`Sanctum.Consent.Authz.confirm/3`). Every
  other confirmed change is decided inside the Sanctum module that owns
  its data; a program row is written by `Opus.Programs.Operations`
  through Arca, so it asks for and consumes this one action here, for
  the program operations alone (`programs.create`, `update` and
  `delete`); any other operation is `{:error, :invalid_request}`.
  """
  @spec confirm_program_definition(Sanctum.Context.t(), Sanctum.Consent.Authz.change()) ::
          :ok | {:error, term()}
  def confirm_program_definition(%Sanctum.Context{} = ctx, %{operation: operation} = change)
      when operation in ["programs.create", "programs.update", "programs.delete"],
      do: Sanctum.Consent.Authz.confirm(ctx, :program_definition, change)

  def confirm_program_definition(%Sanctum.Context{}, _change), do: {:error, :invalid_request}

  @doc """
  Decide `change`, a platform administrator's removal of an archived
  person's disk (`disk_removal`, `Sanctum.Pairing`): its operation, its
  exact arguments, the person by id, and its preview, the person by name
  (`Sanctum.Consent.Authz.confirm/3`). The removal is decided by
  `Opus.Programs.remove_disk/2`, which no Sanctum module may name, so it
  asks for and consumes this one action here, for
  `programs.remove_disk` alone; any other operation is
  `{:error, :invalid_request}`.
  """
  @spec confirm_disk_removal(Sanctum.Context.t(), Sanctum.Consent.Authz.change()) ::
          :ok | {:error, term()}
  def confirm_disk_removal(
        %Sanctum.Context{} = ctx,
        %{operation: "programs.remove_disk"} = change
      ),
      do: Sanctum.Consent.Authz.confirm(ctx, :disk_removal, change)

  def confirm_disk_removal(%Sanctum.Context{}, _change), do: {:error, :invalid_request}

  @doc """
  The context's own person's confirmations of sensitive changes still
  waiting for them in its athanor, open and not yet proven (a proven one
  waits for its asker alone), oldest first, each as its public `ref`
  (`Prima.Confirmation.ref/1`), the operation it confirms and when it
  opened (`opened_at`), and nothing of the change: no secret, argument,
  preview or asker, which a client of theirs reads through
  `confirmation.pending` under its own session.

  `{:error, :unavailable}` is a store that could not answer;
  `{:error, :no_athanor}` is a context with no tenant or no person.
  """
  @spec waiting_confirmations(Sanctum.Context.t()) ::
          {:ok, [%{ref: String.t(), operation: String.t(), opened_at: DateTime.t()}]}
          | {:error, :unavailable | :no_athanor}
  def waiting_confirmations(%Sanctum.Context{user_id: user_id} = ctx)
      when is_binary(user_id) and user_id != "" do
    case Arca.PendingConfirmations.list_open(Sanctum.Context.actor(ctx), user_id) do
      {:ok, rows} ->
        {:ok,
         for(%{state: "pending"} = row <- rows, do: Map.take(row, [:ref, :operation, :opened_at]))}

      {:error, :no_athanor} ->
        {:error, :no_athanor}

      {:error, _unreadable} ->
        {:error, :unavailable}
    end
  end

  def waiting_confirmations(%Sanctum.Context{}), do: {:error, :no_athanor}
end
