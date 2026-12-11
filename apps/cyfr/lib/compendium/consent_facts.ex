# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ConsentFacts do
  @moduledoc """
  What the Compendium answers identity with: the implementation of
  `Sanctum.Consent.Entries`, the entry-facts port.

  Each answer is one call: the row a ref names (its kind given as the
  reference's letter), and the kind of the release a frame runs, desktop
  or app, under the frame's rules. `fill/4` is the one answer that writes: filling an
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

  # The frame's rules' verdict on the release the frame runs, read from
  # its binding by the one function that decides it
  # (`Compendium.frame_version/2`: a shared thread's copy, or the
  # registry), then its declaration (`Compendium.tincture_declaration/1`):
  # a desktop or an app; the release's own refusal when it moved or
  # cannot be read; `:refused` when today's rules refuse the declaration.
  @impl Sanctum.Consent.Entries
  def frame_kind(%Context{frame: %{reference: reference, version_digest: digest}} = ctx) do
    binding = %{
      thread: bound_thread(ctx.frame_thread),
      reference: reference,
      version_digest: digest
    }

    with {:ok, manifest} <- Compendium.frame_version(ctx, binding),
         {:ok, declaration} <- declaration(manifest) do
      {:ok, if(Prima.Manifest.Tincture.canvas?(declaration), do: :desktop, else: :app)}
    end
  end

  # A frame bound to no thread names none in its binding.
  defp bound_thread(thread) when is_binary(thread), do: thread
  defp bound_thread(_unbound), do: nil

  defp declaration(manifest) do
    case Compendium.tincture_declaration(manifest) do
      {:ok, declaration} -> {:ok, declaration}
      {:error, _refused} -> {:error, :refused}
    end
  end
end
