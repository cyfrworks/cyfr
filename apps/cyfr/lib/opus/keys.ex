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

  `member/0` is this boot's identity, `Prima.Boot.id/0`.
  Every assignment carries it and every host call of that assignment's
  attempt presents it, so the calls of an attempt reach the one member
  holding it: `standing/1` pairs it with the generation, and that pair is
  what a host call is verified against (`Prima.WorkerAuth.verify_host_call/5`).
  The generation alone cannot do this work — it is each member's own, and
  in a freshly formed cell every member holds generation 1 — so a peer
  would answer from the rows a call it holds no process for.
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
  The keys of one attempt at one fence and generation on one worker
  service: the key its runner signs host calls with and the key it seals
  them with.
  """
  @spec attempt_keys(WorkerAuth.attempt()) ::
          {:ok, WorkerAuth.attempt_keys()} | {:error, Prima.MacEnvelope.invalid_field()}
  def attempt_keys(attempt) when is_map(attempt), do: WorkerAuth.attempt_keys(root(), attempt)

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
  This member's identity in the cell: the boot every assignment it issues
  names, and the one a host call of that attempt must present.
  """
  @spec member() :: String.t()
  def member, do: Prima.Boot.id()

  @doc """
  What this member holds in `instance`, as a host call is verified
  against (`t:Prima.WorkerAuth.standing/0`): that opening's generation and
  this member's own boot. Refused exactly as `generation/1` is.
  """
  @spec standing(Prima.Instance.t()) :: {:ok, WorkerAuth.standing()} | {:error, :unavailable}
  def standing(%Prima.Instance{} = instance) do
    with {:ok, generation} <- generation(instance),
         do: {:ok, %{generation: generation, member: member()}}
  end
end
