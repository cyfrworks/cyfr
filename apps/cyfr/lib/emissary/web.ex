# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web do
  @moduledoc """
  Emissary's HTTP adapters' `use` definitions: MCP, the HTTP API and its
  event streams, health, inbound webhooks, the vault's OAuth callback,
  tinctures' served files and data routes, and a canvas's page
  (`Emissary.Web.CanvasController`). The device channel
  (`Emissary.Web.DeviceChannel`) is the socket the endpoint mounts beside
  them, and a frame's stream connection (`Emissary.Web.FrameSocket`) the
  socket its data routes upgrade to.

      use Emissary.Web, :controller

  The adapters answer JSON and server-sent events, and serve pages as
  well: a tincture's entry page and files, a canvas's page, and the
  no-session pages `CyfrWeb.MinimalPage` renders. None renders a template or builds a
  path, so a controller here takes no verified routes.
  Content negotiation is each route's pipeline's `accepts`, not the
  controller's formats.
  """

  use Boundary,
    top_level?: true,
    deps: [Emissary, Sanctum, Arca, Cyfr, Compendium, Opus, CyfrWeb],
    exports: [
      CanvasController,
      DeviceChannel,
      ExecutionEventsController,
      FrameSocket,
      HealthController,
      MCPController,
      MCPError,
      OAuthCallbackController,
      Plugs.MCPRequestMetadata,
      TinctureController,
      TinctureDataController,
      WebhookController
    ],
    check: [aliases: true]

  def controller do
    quote do
      use Phoenix.Controller, formats: [:html, :json]

      import Plug.Conn
    end
  end

  @doc """
  Every module of Emissary's web layer that holds work for a CYFR between
  requests (`Prima.InstanceParticipant`): the frames' stream connections.
  """
  @spec participants() :: [module()]
  def participants, do: [Emissary.Web.FrameSocket]

  @doc """
  When used, dispatch to the appropriate definition.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
