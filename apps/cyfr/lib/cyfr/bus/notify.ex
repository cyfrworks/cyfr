# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus.Notify do
  @moduledoc """
  What a person's tray shows, on an athanor's `Cyfr.Bus.notify/1` or, for
  a server-level event its operators see, on `Cyfr.Bus.platform_notify/0`
  with `athanor_id: :platform`.

  The kinds are the identity domain's tray vocabulary, pinned equal to it
  by test. The payload keeps only the keys below, and a `reason` is a
  refusal's class and sentence (`%{class, message}`): a tray entry names
  what happened and where, never an arbitrary term.

  `instance` is the opening of the CYFR the message is about; `Cyfr.Bus`
  sets it as it publishes, from the actor or the instance it is given.
  """

  alias Cyfr.Bus.Payload

  @kinds [
    :athanor_changed,
    :allowlist_request,
    :allowlist_changed,
    :execution_finished,
    :execution_failed,
    :schedule_failed,
    :passkey_registered,
    :passkey_recovered,
    :passkey_waiting
  ]

  @payload_keys [
    :name,
    :email,
    :execution_id,
    :reference,
    :schedule_id,
    :reason
  ]

  @enforce_keys [:athanor_id, :kind]
  defstruct [:instance, :athanor_id, :kind, payload: %{}]

  @type kind ::
          :athanor_changed
          | :allowlist_request
          | :allowlist_changed
          | :execution_finished
          | :execution_failed
          | :schedule_failed
          | :passkey_registered
          | :passkey_recovered
          | :passkey_waiting

  @type t :: %__MODULE__{
          instance: Prima.Instance.t() | nil,
          athanor_id: String.t() | :platform,
          kind: kind(),
          payload: %{optional(atom()) => term()}
        }

  @doc "The tray's closed vocabulary."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "A tray entry for `actor`'s athanor. A kind outside `kinds/0` raises."
  @spec new(Prima.Actor.t(), kind(), map()) :: t()
  def new(%Prima.Actor{} = actor, kind, payload \\ %{}) when is_map(payload) do
    %__MODULE__{
      athanor_id: Payload.athanor!(actor),
      kind: Payload.kind!(__MODULE__, kind, @kinds),
      payload: payload(payload)
    }
  end

  @doc "A server-level entry for the operators. A kind outside `kinds/0` raises."
  @spec platform(kind(), map()) :: t()
  def platform(kind, payload \\ %{}) when is_map(payload) do
    %__MODULE__{
      athanor_id: :platform,
      kind: Payload.kind!(__MODULE__, kind, @kinds),
      payload: payload(payload)
    }
  end

  defp payload(payload) do
    payload
    |> Map.take(@payload_keys)
    |> Payload.refusals([:reason])
  end
end
