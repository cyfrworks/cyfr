# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Retention.CallLogs do
  @moduledoc "call logs: rows older than N days go."
  @behaviour Arca.Retention.Kind

  alias Arca.Retention.Kind

  @impl true
  def key, do: "call_log_days"

  @impl true
  def default, do: Kind.configured(:call_log_days, 30)

  @impl true
  def unit, do: :days

  @impl true
  def prune(%Prima.Actor{athanor_id: athanor, instance: instance}, days, dry_run)
      when is_binary(athanor) do
    cutoff = Kind.days_cutoff(days)
    opts = [athanor_id: athanor]

    if dry_run,
      do: Arca.CallLog.count_before(instance, cutoff, opts),
      else: Arca.CallLog.delete_before(instance, cutoff, opts)
  end
end
