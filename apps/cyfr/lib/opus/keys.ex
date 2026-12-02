# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Keys do
  @moduledoc """
  The keys CYFR and its execution workers authenticate each other with
  (`Prima.WorkerAuth`).

  The worker root is `config :cyfr, :locus_runtime_root` (`CYFR_LOCUS_RUNTIME_ROOT`, 32
  bytes). Without one, the root is 32 random bytes minted when the
  application starts and held only in this BEAM, from which no worker
  service holds a key, so no reagent runs (`config/runtime.exs` warns
  at boot); a restart would retire every assignment, worker and attempt
  key the previous boot issued. Every other key is derived from the root.

  `generation/1` is the control-plane generation assignments are issued
  under and host calls are checked against: the generation of the claim
  the CYFR's opening holds (`Arca.ControlPlane.generation/1`), or `1` for
  an opening that claims no control plane (claiming switched off).
  A generation the control plane cannot answer is a refusal, never `1`:
  no assignment is issued and no host call verifies under it.

  `member/1` is the opening's activation (`Prima.Instance`). Every
  assignment carries it and every host call of that assignment's attempt
  presents it, so the calls of an attempt reach the one opening that
  issued it: `standing/1` pairs it with the generation, and that pair is
  what a host call is verified against (`Prima.WorkerAuth.verify_host_call/5`).
  The generation alone cannot do this work: a restore of an older file
  can repeat its lease generation, and every opening that claims no
  control plane holds generation 1.

  **A callback is bound to its opening twice.** Besides its `member`, an
  attempt's call and seal keys derive from the opening's own root
  (`opening_root/1`, the worker root under the CYFR's id and the
  activation), not from the worker root itself. With the athanor,
  execution, attempt, fence, generation and service of two openings
  equal, their keys differ, so a callback captured before a CYFR closed
  verifies under none of its later openings. The ids those keys derive
  over are the ones the worker is sent, each naming its CYFR
  (`Prima.Instance.Wire`): `attempt_keys/2` and `attempt_seal_key/2` take
  an attempt's local ids and encode them. The worker receives its keys
  sealed and derives none. The assignment, dispatch and report keys stay
  the worker root's: they are the machine's, not an opening's.
  """

  alias Prima.WorkerAuth

  @key {__MODULE__, :root}

  @doc """
  The worker root. Only CYFR holds it. `mint/0` sets it at application
  start, before any process that issues or verifies a key; a read before
  that raises rather than mint a root no other process would share.
  """
  @spec root() :: binary()
  def root, do: :persistent_term.get(@key)

  @doc false
  # Set once at application start (`Cyfr.Application`).
  def mint do
    root =
      case Application.get_env(:cyfr, :locus_runtime_root) do
        <<_::binary-size(32)>> = configured -> configured
        nil -> :crypto.strong_rand_bytes(32)
      end

    :persistent_term.put(@key, root)
    root
  end

  @doc "The key assignments are MAC'd with (`Prima.Assignment`)."
  @spec assign_key() :: binary()
  def assign_key, do: WorkerAuth.assign_key(root())

  @doc """
  The key of the worker service `service` (its configured id, never its
  boot), from which its dispatch and dispatch seal keys derive
  (`Prima.WorkerAuth.worker_key/2`).
  """
  @spec locus_runtime_key(String.t()) ::
          {:ok, binary()} | {:error, Prima.MacEnvelope.invalid_field()}
  def locus_runtime_key(service) when is_binary(service),
    do: WorkerAuth.worker_key(root(), service)

  @doc """
  The root `instance`'s opening derives its attempts' keys from: the
  worker root under the CYFR's id and the opening's activation.
  """
  @spec opening_root(Prima.Instance.t()) :: binary()
  def opening_root(%Prima.Instance{id: id, activation: activation}) do
    {:ok, key} =
      Prima.MacEnvelope.derive(
        root(),
        "cyfr/v1/opening",
        [instance: :string, activation: :string],
        %{instance: id, activation: activation}
      )

    key
  end

  @doc """
  The keys of one attempt of `instance`'s opening at one fence and
  generation on one worker service: the key its runner signs host calls
  with and the key it seals them with, derived from the opening's root
  over the attempt's ids as the worker is sent them. `attempt` names its
  athanor, execution and attempt by their local ids.
  """
  @spec attempt_keys(Prima.Instance.t(), WorkerAuth.attempt()) ::
          {:ok, WorkerAuth.attempt_keys()} | {:error, Prima.MacEnvelope.invalid_field()}
  def attempt_keys(%Prima.Instance{} = instance, attempt) when is_map(attempt),
    do: WorkerAuth.attempt_keys(opening_root(instance), wire_attempt(instance, attempt))

  @doc "The seal key alone of `attempt_keys/2`."
  @spec attempt_seal_key(Prima.Instance.t(), WorkerAuth.attempt()) ::
          {:ok, binary()} | {:error, Prima.MacEnvelope.invalid_field()}
  def attempt_seal_key(%Prima.Instance{} = instance, attempt) when is_map(attempt),
    do: WorkerAuth.attempt_seal_key(opening_root(instance), wire_attempt(instance, attempt))

  @doc """
  `attempt`, whose athanor, execution and attempt are local ids of
  `instance`, as the worker is sent it (`Prima.Instance.Wire.encode/2`).
  """
  @spec wire_attempt(Prima.Instance.t(), map()) :: map()
  def wire_attempt(%Prima.Instance{} = instance, attempt) when is_map(attempt) do
    Map.merge(attempt, %{
      athanor_id: Prima.Instance.Wire.encode(instance, attempt.athanor_id),
      execution_id: Prima.Instance.Wire.encode(instance, attempt.execution_id),
      attempt: Prima.Instance.Wire.encode(instance, attempt.attempt)
    })
  end

  @doc """
  The generation assignments are issued under and host calls must present,
  from the control plane's answer.
  """
  @spec generation(Prima.Instance.t()) :: {:ok, pos_integer()} | {:error, :unavailable}
  def generation(%Prima.Instance{} = instance),
    do: generation_of(Arca.ControlPlane.generation(instance))

  # The generation a control-plane answer (`Arca.ControlPlane.generation/1`)
  # issues and checks keys under: the claim's own, `1` for `:none` (a boot
  # that claims no control plane), and `{:error, :unavailable}` for anything
  # else, a refusal to read the claim included.
  defp generation_of({:ok, generation}) when is_integer(generation) and generation > 0,
    do: {:ok, generation}

  defp generation_of(:none), do: {:ok, 1}
  defp generation_of(_unknown), do: {:error, :unavailable}

  @doc """
  The `member` an attempt of `instance`'s opening names: the opening's
  activation, which every assignment it issues carries and a host call of
  that attempt must present.
  """
  @spec member(Prima.Instance.t()) :: Prima.Instance.activation()
  def member(%Prima.Instance{activation: activation}), do: activation

  @doc """
  What `instance`'s opening holds, as a host call is verified against
  (`t:Prima.WorkerAuth.standing/0`): its generation and its activation.
  Refused exactly as `generation/1` is.
  """
  @spec standing(Prima.Instance.t()) :: {:ok, WorkerAuth.standing()} | {:error, :unavailable}
  def standing(%Prima.Instance{} = instance) do
    with {:ok, generation} <- generation(instance),
         do: {:ok, %{generation: generation, member: member(instance)}}
  end
end
