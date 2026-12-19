# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Providers.Settings do
  @moduledoc """
  The `settings` tool: the platform settings, for this CYFR's
  administrators only (`scope: :platform` on every action). The console's card, the CLI
  and the release's remote shell are adapters over the same three
  actions of `Cyfr.Platform.Settings`.

  `list` shows every setting with its value, default and source
  (`environment | administrator | default`), and the store revision.
  `set` validates the value through the setting's own validator and
  writes it; `reset` removes the stored value so the default applies.
  Both carry the store revision the change was made against, as `list`
  answered it, and a write made since refuses the change. A key the
  deployment's environment pins cannot be changed here. What acts on the
  whole machine is the operator's and no platform setting, so a name of
  one is answered as an unknown setting.
  """

  @behaviour Prima.Provider

  alias Cyfr.Platform.Settings
  alias Sanctum.Context

  @impl true
  def service, do: "cyfr"

  @impl true
  def tools do
    alias Prima.{Arg, Operation}

    key = Arg.new("key", :string, required: true, description: "The setting, as list names it")

    revision =
      Arg.new("revision", :integer,
        required: true,
        min: 0,
        description:
          "The store revision the change is made against, as list answered it; a write " <>
            "made since refuses the change"
      )

    [
      Operation.tool(
        [
          Operation.new("settings", "list", "List platform settings", [],
            scope: :platform,
            answers: [listing_answer()],
            kind: :read,
            planes: [:external]
          ),
          Operation.new(
            "settings",
            "set",
            "Set a platform setting",
            [
              key,
              Arg.new("value", :string,
                required: true,
                description: "The value, written as the setting's variable takes it"
              ),
              Arg.new("unit", :string,
                description:
                  "The unit the value is written in: the setting's unit or its shown_unit, " <>
                    "as list answered them. Left out, the setting's unit"
              ),
              revision
            ],
            scope: :platform,
            answers: [setting_answer("The setting as written")],
            kind: :write,
            planes: [:external]
          ),
          Operation.new("settings", "reset", "Reset a platform setting", [key, revision],
            scope: :platform,
            answers: [setting_answer("The setting back on its default")],
            kind: :write,
            planes: [:external]
          )
        ],
        description:
          "This CYFR's platform settings — platform admins only. A change reaches new " <>
            "and refreshed work at once, not work in flight. A setting the " <>
            "deployment's environment pins is read-only here.",
        title: "Platform Settings"
      )
    ]
  end

  # What settings' actions answer, as `Cyfr.Platform.Settings` builds it.
  # A value is the setting's own JSON. No word of an entry names an
  # action.
  defp listing_answer do
    alias Prima.Arg

    text = fn name, opts -> Arg.new(name, :string, [required: true] ++ opts) end

    setting =
      Arg.new(
        nil,
        {:record,
         [
           text.("key", []),
           text.("label", description: "Its name as a person reads it"),
           text.("help", description: "What it bounds, and what zero and none each do"),
           text.("group", description: "The part of the Platform page it stands in"),
           text.("unit", nullable: true, description: "What the value counts, null for none"),
           Arg.new("shown_value", :json,
             required: true,
             nullable: true,
             description: "The value as a person reads it, in shown_unit"
           ),
           text.("shown_unit", nullable: true),
           text.("empty", description: "What no value is, as a person reads it"),
           text.("stale", description: "How work in flight takes a change"),
           text.("variable", description: "The environment variable that pins it"),
           text.("doc", nullable: true),
           Arg.new("value", :json, required: true, nullable: true),
           Arg.new("default", :json, required: true, nullable: true),
           text.("source", description: "environment, administrator or default"),
           Arg.new("revision", :integer,
             required: true,
             nullable: true,
             description: "The stored row's, null for none"
           ),
           text.("set_by", nullable: true),
           text.("set_at", nullable: true, description: "ISO 8601")
         ]}
      )

    Arg.new(
      "listing",
      {:record,
       [
         Arg.new("revision", :integer,
           required: true,
           description: "The store revision a change is made against"
         ),
         Arg.new(
           "groups",
           {:array, Arg.new(nil, {:record, [text.("group", []), text.("title", [])]})},
           required: true,
           min: 1,
           description: "The parts of the Platform page, in its order"
         ),
         Arg.new("settings", {:array, setting}, required: true, min: 1),
         Arg.new("count", :integer, required: true, min: 1)
       ]},
      description: "Every setting, with the store revision"
    )
  end

  defp setting_answer(description) do
    alias Prima.Arg

    Arg.new(
      "setting",
      {:record,
       [
         Arg.new("key", :string, required: true),
         Arg.new("value", :json, required: true, nullable: true),
         Arg.new("revision", :integer,
           required: true,
           description: "The store revision after the change"
         )
       ]},
      description: description
    )
  end

  @impl true
  def handle("settings", %Context{instance: instance}, %{"action" => "list"}) do
    case Settings.list(instance) do
      {:ok, listing} -> {:ok, Map.put(listing, :count, length(listing.settings))}
      {:error, reason} -> refuse(reason, nil)
    end
  end

  def handle(
        "settings",
        %Context{} = ctx,
        %{"action" => "set", "key" => key, "value" => value, "revision" => revision} = args
      )
      when is_binary(key) and is_integer(revision) do
    case Settings.set(ctx, key, value, revision: revision, unit: args["unit"]) do
      {:ok, written} -> {:ok, written}
      {:error, reason} -> refuse(reason, key)
    end
  end

  def handle(
        "settings",
        %Context{} = ctx,
        %{"action" => "reset", "key" => key, "revision" => revision}
      )
      when is_binary(key) and is_integer(revision) do
    case Settings.reset(ctx, key, revision: revision) do
      {:ok, written} -> {:ok, written}
      {:error, reason} -> refuse(reason, key)
    end
  end

  def handle("settings", _ctx, %{"action" => "set", "key" => _key}),
    do: {:error, {:invalid_argument, "Missing required argument: value"}}

  def handle("settings", _ctx, %{"action" => action, "key" => key})
      when action in ["set", "reset"] and is_binary(key),
      do: {:error, {:invalid_argument, "Missing required argument: revision"}}

  def handle("settings", _ctx, %{"action" => action}) when action in ["set", "reset"],
    do: {:error, {:invalid_argument, "Missing required argument: key"}}

  def handle("settings", _ctx, %{"action" => action}),
    do: {:error, {:unknown_action, "settings.#{action}"}}

  def handle(tool, _ctx, _args), do: {:error, {:not_found, "Tool", tool}}

  defp refuse(:unknown_key, key), do: {:error, {:not_found, "Setting", key}}

  defp refuse(:pinned, key) do
    {:error,
     {:conflict,
      "#{key} is set by this server's environment and cannot be changed here; " <>
        "its operator changes it there"}}
  end

  defp refuse(:stale, _key) do
    {:error, {:conflict, "The settings changed since they were read — list them again and retry"}}
  end

  defp refuse({:invalid, key, form}, _key), do: {:error, {:invalid_argument, "#{key} #{form}"}}
  defp refuse(:unavailable, _key), do: {:error, {:unavailable, "The platform settings store"}}
end
