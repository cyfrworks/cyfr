# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ConsentFacts do
  @moduledoc """
  What the Compendium answers identity with: the implementation of
  `Sanctum.Consent.Entries`, the entry-facts port.

  Each answer is one call: the row a ref names (its kind given as the
  reference's letter), and a tincture's kind, desktop or app, under the
  frame's rules. `fill/4` is the one answer that writes: filling an
  athanor with its entries, which `Compendium.Provisioning.request/4`
  does.
  """

  @behaviour Sanctum.Consent.Entries

  alias Compendium.Registry
  alias Sanctum.Context

  # The row with its manifest as storage holds it when it does not decode:
  # a reader refuses that as corrupt, where a manifest read as none would
  # read as asking for nothing.
  @impl Sanctum.Consent.Entries
  def get_entry(%Context{} = ctx, name, nil, publisher, kind),
    do: Registry.get_latest(ctx, name, publisher, kind)

  def get_entry(%Context{} = ctx, name, version, publisher, kind),
    do: Registry.get(ctx, name, version, publisher, kind)

  @impl Sanctum.Consent.Entries
  def fill(instance, athanor, acting_ctx, entry_kind),
    do: Compendium.Provisioning.request(instance, athanor, acting_ctx, entry_kind)

  # The frame's rules' verdict on a tincture row's declaration
  # (`Compendium.tincture_declaration/1`): a desktop or an app, or
  # `:refused` when today's rules refuse it, a manifest that does not
  # decode, or none at all, among them.
  @impl Sanctum.Consent.Entries
  def tincture_kind(%Context{}, row) do
    with stored when not is_nil(stored) <- Map.get(row, :manifest),
         {:ok, manifest} <- Prima.Manifest.decode_strict(stored),
         {:ok, declaration} <- Compendium.tincture_declaration(manifest) do
      {:ok, if(Prima.Manifest.Tincture.canvas?(declaration), do: :desktop, else: :app)}
    else
      _refused -> {:error, :refused}
    end
  end
end
