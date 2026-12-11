# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Assignments do
  @moduledoc """
  The signed assignment of an admitted execution attempt, and the keys its
  runner signs and seals host calls with.

  `issue/1` builds a `Prima.Assignment` from what admission settled and
  signs it with the assign key (`Opus.Keys`). The runner presents
  the token at attach (`Opus.Host`), which verifies it, checks
  it names the attempt its header does and claims the attempt.

  The run's input is its call document (`Prima.Call`). Its bytes are
  `Prima.Call.encode/1` of the call admission settled, encoded once here:
  the assignment signs their digest (`input_digest`), and `issue/1`
  answers them, so the bytes a start sends beside the assignment are the
  bytes it signs. A child's call reaches its runner in the host's answer
  to `admit_child`, which writes it with `Prima.Call.encode/1` as well.

  An assignment is issued under the current generation of the run's CYFR
  (`Opus.Keys.generation/1`), to the worker service and the boot
  of it the run is dispatched to, and may be claimed within the claim
  window (`Prima.Assignment.claim_window_ms/0`). Its deadline is the
  subtree deadline admission settled, and its lease runs one lease period
  from issue. Its attempt's keys are bound to that worker
  service as well as to the attempt, its fence and its generation.

  It also carries **its opening**: the `member`, the CYFR's opening's
  activation (`Opus.Keys.member/1`), and the address a worker reaches
  this BEAM's host API at (`Cyfr.RuntimeConfig.host_api_url/0`), or no
  address where the deployment has not been told one. The attempt has
  one process, in this opening, so its host calls belong here: the
  address is where they are posted and the `member` is what any other
  opening refuses them by. Its athanor, execution, parent, root and
  attempt ids are sent naming their CYFR (`Prima.Instance.Wire`).
  """

  alias Prima.{Actor, Assignment, Authority}
  alias Prima.Instance.Wire
  alias Opus.{Keys, Record}
  alias Sanctum.Context

  @typedoc """
  What an assignment is built from: the admission context, the admitted
  row, the run's authority, its reagent (`ref`, `digest`,
  `declared_needs`, `activation_digest`), its call document, its consented timeout
  and the subtree deadline admission settled from it, the worker service it
  is dispatched to and the boot of it dispatch selected, the turn step
  that dispatched it (nil when none did), and the vault entry the run
  uses, by name (`connection`, nil or absent for none).
  """
  @type admitted :: %{
          required(:ctx) => Context.t(),
          required(:record) => Record.t(),
          required(:authority) => Authority.t(),
          required(:reagent) => Assignment.reagent(),
          required(:input) => Prima.Call.t(),
          required(:timeout_ms) => pos_integer(),
          required(:service) => String.t(),
          required(:boot) => String.t(),
          required(:deadline) => non_neg_integer(),
          required(:step) => Assignment.step() | nil,
          optional(:connection) => String.t() | nil
        }

  @typedoc """
  An issued assignment: its token, its attempt's keys, naming the
  attempt as a host call header carries it (each id naming its CYFR), the
  attempt by the ids its CYFR's file holds, and the bytes of its call
  document, whose digest it signs.
  """
  @type issued :: %{
          assignment: Assignment.token(),
          attempt_keys: Prima.WorkerAuth.attempt_keys(),
          attempt: Prima.WorkerAuth.attempt(),
          input: binary()
        }

  @doc """
  Sign the assignment of the admitted attempt at fence 1. Answers
  `{:error, :unavailable}` when the control-plane generation is not known
  in the run's CYFR (`Opus.Keys.generation/1`), `{:error, :unencodable}` when the call
  document has no JSON text, and `{:error, reason}` when what admission
  settled is not a valid assignment (`Prima.Assignment.sign/2`).
  """
  @spec issue(admitted()) :: {:ok, issued()} | {:error, term()}
  def issue(%{record: %Record{} = record, input: call} = admitted) do
    with {:ok, generation} <- Keys.generation(record.instance),
         {:ok, input} <- Prima.Call.encode(call) do
      sign(admitted, record, generation, input)
    end
  end

  defp sign(admitted, record, generation, input) do
    now = System.system_time(:millisecond)
    instance = record.instance

    attempt = %{
      athanor_id: record.athanor_id,
      execution_id: record.id,
      attempt: record.attempt,
      fence: 1,
      generation: generation,
      service: admitted.service
    }

    assignment = %Assignment{
      generation: attempt.generation,
      service: admitted.service,
      boot: admitted.boot,
      member: Keys.member(instance),
      host_url: Cyfr.RuntimeConfig.host_api_url(),
      issued_at: now,
      claim_by: now + Assignment.claim_window_ms(),
      # Every id the worker keys its work by names this CYFR.
      execution_id: Wire.encode(instance, record.id),
      attempt: Wire.encode(instance, record.attempt),
      fence: attempt.fence,
      parent_execution_id:
        record.parent_execution_id && Wire.encode(instance, record.parent_execution_id),
      root_execution_id: Wire.encode(instance, record.root_execution_id),
      step: admitted.step,
      athanor_id: Wire.encode(instance, record.athanor_id),
      actor: actor(admitted.ctx),
      authority: Authority.to_wire(admitted.authority),
      reagent: admitted.reagent,
      input_digest: Prima.Digest.sha256(input),
      timeout_ms: admitted.timeout_ms,
      # The subtree deadline admission settled, already capped by the
      # parent's.
      deadline: admitted.deadline,
      lease_until: now + Arca.ExecutionAttempts.lease_seconds() * 1000
    }

    with {:ok, token} <- Assignment.sign(assignment, Keys.assign_key()),
         {:ok, keys} <- Keys.attempt_keys(instance, attempt) do
      {:ok, %{assignment: token, attempt_keys: keys, attempt: attempt, input: input}}
    end
  end

  # The wire's four members alone: an assignment carries no live actor,
  # and the control plane never makes one from it.
  defp actor(%Context{} = ctx) do
    %Actor.Wire{
      user_id: present(ctx.user_id),
      request_id: present(ctx.request_id),
      authenticated: ctx.authenticated == true,
      client_ip: present(ctx.client_ip)
    }
  end

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil
end
