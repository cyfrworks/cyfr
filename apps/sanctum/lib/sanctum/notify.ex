# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Notify do
  @moduledoc """
  What a person's tray shows: members joining or leaving, invites,
  the door's changes, executions finishing, schedules failing, a passkey
  registered under the first-method rule or the administrator's
  authorization, a passkey the platform administrator recovered, and a
  passkey a browser offered that came to wait for a device to add it, or
  was decided on one —
  about one athanor, or, for its operators, about the server.

  This module owns the vocabulary (`t:kind/0`, `kinds/0`) and the
  announcements; it names no topic and never broadcasts. A foundation
  below the host emits `:telemetry` (`[:cyfr, :sanctum, :notify]`) and the
  host's bridge is the one place that becomes a bus message, so a tray
  update travels the same path as every other standing change.
  """

  @kinds [
    :athanor_changed,
    :people_changed,
    :execution_finished,
    :execution_failed,
    :schedule_failed,
    :passkey_registered,
    :passkey_recovered,
    :passkey_waiting
  ]

  @type kind ::
          :athanor_changed
          | :people_changed
          | :execution_finished
          | :execution_failed
          | :schedule_failed
          | :passkey_registered
          | :passkey_recovered
          | :passkey_waiting

  @doc "The tray's closed vocabulary, in the order `t:kind/0` names it."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "Announce an event about one athanor."
  @spec broadcast(Prima.Instance.t(), String.t(), kind(), map()) :: :ok
  def broadcast(%Prima.Instance{} = instance, athanor_id, kind, payload \\ %{})
      when is_binary(athanor_id) and is_atom(kind) and is_map(payload),
      do: Sanctum.Telemetry.notify(instance, athanor_id, kind, payload)

  @doc "Announce a CYFR-level event to its platform admins."
  @spec broadcast_platform(Prima.Instance.t(), kind(), map()) :: :ok
  def broadcast_platform(%Prima.Instance{} = instance, kind, payload \\ %{})
      when is_atom(kind) and is_map(payload),
      do: Sanctum.Telemetry.notify(instance, nil, kind, payload)

  @doc """
  Who is here or invited changed: the door (the switch, a deny, a
  removal, an administrator's mark), an admission, an allow written as
  someone the switch let in comes back, or an invitation made, used or
  taken back. Operators re-read the People page.
  """
  def people_changed(instance), do: broadcast_platform(instance, :people_changed)
end
