# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances do
  @moduledoc """
  The open CYFRs of this BEAM: opening one from its description, and
  which openings are live.

  `open/2` starts the CYFR's owner (`Cyfr.Instances.Owner`) under
  `Cyfr.Instances.Supervisor`, through the one decider of openings
  (`Cyfr.Instances.Opener`); a caller in this BEAM asking for the same id
  while its opening is decided, or while it opens, gets that opening's
  answer, a refusal included. A claimant anywhere else, another BEAM or
  an offline command, finds the file's lease live and is refused
  `:held_elsewhere`.

  `fetch/1`, `open_instances/0` and `live?/1` read the openings' registry
  (`Cyfr.Instances.Registry`), an ETS table, and never call a process. An
  opening is live while its gate is `:open` or `:closing`.

  The owners announce `opened`, `closing` and `closed` on the host topic
  `Cyfr.Bus.instances/0` (`Cyfr.Bus.InstanceEvent`).
  """

  alias Cyfr.Instances.{Description, Gate, Opener, Owner}
  alias Cyfr.Instances.Registry, as: Openings
  alias Prima.Instance

  @doc """
  Open `description`'s CYFR, or join its opening already under way, and
  answer its instance or the refusal that ended the opening.

  A description whose database or storage equals, holds or lies inside
  an open CYFR's database or storage, its links resolved, or whose
  browser address has an open CYFR's routing host, is refused
  `{:error, {:shared, field}}`, naming its own field, before anything
  starts: a removal of one must never reach another.

  `restart:` says what follows an opening that ends on its own (its lease
  lost, a piece gone): `:transient`, the default and the ordinary boot's,
  opens it again at once under the owners' supervisor, whose restart
  limit all its owners share; `:temporary` opens nothing, and the caller
  opens it again from a description of its own (a hosting application's
  waker). A caller that joins an opening under way gets that opening's
  answer, whatever its own option.
  """
  @spec open(Description.t(), restart: :transient | :temporary) ::
          {:ok, Instance.t()} | {:error, term()}
  def open(%Description{id: id} = description, opts \\ []) do
    [restart: restart] = Keyword.validate!(opts, restart: :transient)

    unless restart in [:transient, :temporary],
      do: raise(ArgumentError, "restart: must be :transient or :temporary")

    # An owner registers its name before its opening runs, so a caller
    # that finds one waits for that opening's own answer, refusal included.
    # One that finds none asks the opener, which answers it with the
    # decision of that id under way, if one is.
    answer =
      case Openings.lookup({:owner, id}) do
        {:ok, owner, _footprint} -> Owner.instance(owner)
        :error -> Opener.open(description, restart)
      end

    # An owner somebody else started that ends before it answers (it
    # closed, or its opening ended) has no answer for this caller, who asks
    # again and meets the next opening, which a close's second phase never
    # lets it join. An opening this ask started is its answer however it
    # ends, so each time round takes another party's start.
    case answer do
      :ended -> open(description, restart: restart)
      answer -> answer
    end
  end

  @doc """
  Close the open CYFR `id`, apart from its neighbours on this machine:
  `:idle` only when nothing of its opening is under way, `:operator` ending what resumes at
  its next opening and waiting up to 30 s for the rest. Before it commits
  it calls `persist` with the state it is leaving the CYFR in and the time
  the CYFR must open again, the earliest any participant has work due and
  never later than 24 hours from now; a `persist` that fails undoes the
  close. Answers that wake time once the opening has ended, `:busy` while
  it has work it cannot end or wait out, `:not_open` when no opening of
  `id` is open, or `{:failed, step, reason}`: before the commit, which
  stores its wake time, the CYFR serves on as before unless the machine
  stops; after it the opening ended all the same, and the next request
  or its due time opens it (`Cyfr.Instances.Owner`, "The close").
  """
  @spec close(Instance.id(), :idle | :operator, Owner.persist()) ::
          {:ok, DateTime.t()} | {:error, :busy | :not_open | {:failed, atom(), term()}}
  def close(id, kind, persist)
      when is_binary(id) and kind in [:idle, :operator] and is_function(persist, 1) do
    case Openings.lookup({:owner, id}) do
      {:ok, owner, _footprint} -> Owner.close(owner, kind, persist)
      :error -> {:error, :not_open}
    end
  end

  @doc "The live opening of the CYFR `id`."
  @spec fetch(Instance.id()) :: {:ok, Instance.t()} | :error
  def fetch(id) when is_binary(id) do
    case Openings.lookup({:gate, id}) do
      {:ok, _gate, {activation, state}} when state in [:open, :closing] ->
        {:ok, %Instance{id: id, activation: activation}}

      _none ->
        :error
    end
  end

  @doc "Every live opening."
  @spec open_instances() :: [Instance.t()]
  def open_instances do
    for {id, _gate, {activation, state}} <- Openings.live(:gate),
        state in [:open, :closing] do
      %Instance{id: id, activation: activation}
    end
    |> Enum.sort_by(& &1.id)
  end

  @doc """
  Replace the setup token of the open CYFR `id` with `token`, at once
  (`Sanctum.Newcomer.put_setup_token/2`): from the commit the old token
  admits no one, a sign-in that read it is refused in its transaction,
  and `token` makes the account that opens it an administrator, once. A
  CYFR not open here is `:not_open`: its next opening writes the token
  its description holds. The token is a credential, never printed;
  `:invalid_token` names no value.
  """
  @spec put_setup_token(Instance.id(), String.t()) ::
          :ok | {:error, :not_open | :invalid_token | :unavailable}
  def put_setup_token(id, token) when is_binary(id) do
    if Prima.Device.setup_token?(token) do
      case fetch(id) do
        {:ok, instance} -> Sanctum.Newcomer.put_setup_token(instance, token)
        :error -> {:error, :not_open}
      end
    else
      {:error, :invalid_token}
    end
  end

  @participants {__MODULE__, :participants}

  @doc """
  Install the participants of every opening (`Prima.InstanceParticipant`),
  each application's `participants/0` in the order a close settles them:
  the domains first, then Sanctum, then Arca. `Cyfr.Application` writes
  it once at start, beside the ports; a module that is not a participant
  is refused.
  """
  @spec install_participants!([module()]) :: :ok
  def install_participants!(modules) when is_list(modules) do
    for module <- modules, not participant?(module) do
      raise ArgumentError, "#{inspect(module)} does not use Prima.InstanceParticipant"
    end

    :persistent_term.put(@participants, modules)
  end

  @doc "The participants `install_participants!/1` installed, in their order."
  @spec participants() :: [module()]
  def participants, do: :persistent_term.get(@participants)

  defp participant?(module) do
    Code.ensure_loaded?(module) and
      Prima.InstanceParticipant in List.flatten(
        Keyword.get_values(module.module_info(:attributes), :behaviour)
      )
  end

  @doc "Whether `instance`'s opening is live: its gate `:open` or `:closing`."
  @spec live?(Instance.t()) :: boolean()
  def live?(%Instance{} = instance), do: Gate.state(instance) in [:open, :closing]
end
