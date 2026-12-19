# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.CanvasOffers do
  @moduledoc """
  What CYFR ships of canvases that a pull would bring an athanor: the one
  decision of "newer", read by the canvas settings
  (`PrismWeb.SettingsLive.CanvasesComponent`), which offer each to install
  or update, and by the dock (`PrismWeb.ShellLive.Waiting`), which tells
  the person of an update to a canvas their threads are drawn on.
  """

  @typedoc """
  One offer: the canvas's `name`, the shipped `version` its pull brings,
  `ref` naming that version, and `held`, the newest version the athanor
  holds of it, nil when it holds none.
  """
  @type offer :: %{
          ref: String.t(),
          name: String.t(),
          version: String.t(),
          held: String.t() | nil
        }

  @doc """
  Each canvas CYFR ships (`Compendium.shipped_canvases/1`) that the
  athanor holds no tincture of its name for, offered to install, or
  holds only older than the shipped version, offered to update:
  `tinctures` is the athanor's listing (`Prism.TinctureRegistry`), whose
  newest installed version decides, the athanor's own on the shipped
  line among them, so a newer own version is never offered an older
  one. Each offer's ref names the version its pull brings. A seed that
  cannot be read offers nothing.
  """
  @spec offers(Sanctum.Context.t(), [map()]) :: [offer()]
  def offers(%Sanctum.Context{} = ctx, tinctures) when is_list(tinctures) do
    local = Prima.EntryPath.default_publisher()

    case Compendium.shipped_canvases(ctx.instance) do
      {:ok, shipped} ->
        Enum.flat_map(shipped, fn %{name: name, version: version} ->
          held = Enum.find(tinctures, &(&1.publisher == local and &1.name == name))

          if is_nil(held) or Prima.Semver.strictly_newer?(version, held.version),
            do: [
              %{
                ref: Prima.EntryRef.build("t", local, name, version),
                name: name,
                version: version,
                held: held && held.version
              }
            ],
            else: []
        end)

      {:error, _unread} ->
        []
    end
  end
end
