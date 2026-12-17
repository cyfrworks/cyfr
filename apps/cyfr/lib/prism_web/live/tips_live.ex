# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.TipsLive do
  @moduledoc """
  Tips: short answers to what the first screen and setup leave out, one
  card each, in every UI mode. Each card's "Show me" is a link to the
  place it describes, a page of the athanor's, Aqua's page at its canvas
  settings among them, so a tip opens nothing a person could not open
  themselves. The page holds words and links only: it reads and stores
  nothing.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  # Each tip's "Show me", by the tip's id: a path under the athanor,
  # linked through `PrismWeb.Nav.href/2`.
  @show_me [
    {"aqua", "/aqua#aqua-programs"},
    {"canvases", "/aqua?canvases=1"},
    {"cards", "/"},
    {"modes", "/settings/preferences"},
    {"people", "/settings/people"},
    {"keys", "/api-keys"},
    {"failures", "/executions"}
  ]

  @doc "Each tip's id and where its \"Show me\" goes, in the page's order."
  @spec show_me() :: [{String.t(), String.t()}]
  def show_me, do: @show_me

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Tips")
     |> assign(:active_nav, "tips")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <.page_header title="Tips" />
      <p class="text-sm text-gray-400">
        Short answers to what CYFR does not show at first. Each "Show me" opens the place a tip
        talks about.
      </p>

      <.tip id="aqua" title="Aqua's first answer" athanor_route={@athanor_route}>
        <p>
          Aqua answers once it runs on a crew member. On Aqua's page, under <strong>Programs and keys</strong>, connect a program with its
          <strong>Set up</strong>
          or add a key; then make a crew member on it with <strong>New crew member</strong>, and
          press <strong>Run Aqua on</strong> on its row.
        </p>
        <p>
          With no key and no plan of your own, set up OpenCode: its own free models need no key
          and no sign-in, and what Aqua sends on one goes to OpenCode under its terms.
        </p>
      </.tip>

      <.tip id="canvases" title="Choose your canvases" athanor_route={@athanor_route}>
        <p>
          Each thread opens on a canvas: the daily thread on one you choose, and each workspace
          thread on the one Aqua named for it, or else on your default. Choose both on Aqua's page,
          under <strong>Canvases</strong>, among every canvas installed. Each tincture opens over a
          canvas as a window, a tile at an edge or full, and stays where you leave it.
        </p>
        <p data-glossary="tincture">{Prima.Glossary.sentence(:tincture)}</p>
        <p data-glossary="canvas">{Prima.Glossary.sentence(:canvas)}</p>
        <p>
          Or ask Aqua: press Aqua's icon, at the bottom right (Ctrl+J), and say what you want to see. It
          changes either choice,
          names another canvas for one workspace thread, or writes a new version of a canvas,
          which is checked to start before it shows.
        </p>
      </.tip>

      <.tip id="cards" title="Cards and workspace threads" athanor_route={@athanor_route}>
        <p>
          Aqua writes its work on the thread's canvas as cards: tasks, notes and the questions it
          asks you. Answer a question on its card, or dismiss a card you do not need;
          <strong>Edit</strong>
          changes a card's title and text. An answer once sent stands: to change it, ask Aqua to
          ask again.
        </p>
        <p>
          A longer job gets a workspace thread of its own, which Aqua opens on a canvas of its own.
        </p>
      </.tip>

      <.tip id="modes" title="Two modes: lite and dev" athanor_route={@athanor_route}>
        <p>
          <strong>lite</strong>
          shows the pages for everyday work. <strong>dev</strong>
          adds icons to Settings, the pages for building and looking closer: Executions, the
          Compendium, Builds and more. What you may do is the same in both, and a page's link
          opens it in either.
        </p>
        <p data-glossary="compendium">{Prima.Glossary.sentence(:compendium)}</p>
        <p>
          Everyone starts in lite but the administrator, who starts in dev. Change yours in
          Settings, under Preferences.
        </p>
      </.tip>

      <.tip
        id="people"
        title="Letting people in"
        athanor_route={@athanor_route}
        show={@context.platform_admin}
      >
        <p :if={@context.platform_admin}>
          An administrator lets people into this CYFR from People, in Settings:
          <strong>Create link</strong>
          makes a link, with its QR code, that lets one person in, once, within seven days,
          the one whose @name it names or the first to open it, and the
          <strong>Server allowlist</strong> decides who may sign in at all.
        </p>
        <p>
          Anyone brings people into a thread from the thread itself: <strong>Add someone by @name</strong>, or
          <strong>Invitation link</strong> for someone who is not here yet.
        </p>
        <p :if={@context.platform_admin}>
          While CYFR has no browser address, an invitation link for a browser opens only on this
          computer: <code>cyfr access</code>
          gives it one. Someone who uses the CYFR app pastes the same link under Connect to CYFR
          Server, or shows it the QR code.
        </p>
      </.tip>

      <.tip id="keys" title="API keys and scripts" athanor_route={@athanor_route}>
        <p>
          A script, a CI job or the <code>cyfr</code>
          command line acts as you with an API key. On API Keys, <strong>Create Key</strong>, name
          it and tick what it may do; copy the key when it is shown, since it is shown only once.
          Revoke it there when the script no longer needs it.
        </p>
        <p>
          Each new key needs your fresh confirmation: CYFR shows the request, and the key is made
          once you confirm it. <code>cyfr key create</code>
          asks the same way: confirm its request in CYFR, then press Enter at the terminal.
        </p>
        <p>
          Give the key to the script: <code>cyfr</code>
          reads it from <code>CYFR_TOKEN</code>
          or <code>--token</code>, and a script calling CYFR over HTTP sends it as
          <code>Authorization: Bearer</code> followed by the key.
        </p>
      </.tip>

      <.tip id="failures" title="When something fails" athanor_route={@athanor_route}>
        <p>
          Executions shows recent runs, newest first, with their <strong>Status</strong>,
          <strong>Duration</strong>
          and when each <strong>Started</strong>. Open a failed one to
          read its <strong>Error</strong>, what went wrong in the run's own words.
        </p>
        <p>
          A run fails only when CYFR itself could not run it. A reagent's own refusal or error answer,
          such as a fetch that finds no page, completes its run: open the run and its
          <strong>Output</strong> says what the reagent answered.
        </p>
        <p>Executions is in Settings in dev, and "Show me" opens it in lite too.</p>
      </.tip>

      <.live_component
        module={PrismWeb.SystemLayer}
        id={PrismWeb.SystemLayer.layer_id()}
        context={@context}
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :athanor_route, :string, default: nil

  attr :show, :boolean,
    default: true,
    doc: "whether the place it describes is one this person may open"

  slot :inner_block, required: true

  defp tip(assigns) do
    assigns = assign(assigns, :to, show_me_path(assigns.id))

    ~H"""
    <.card>
      <section id={"tip-" <> @id} class="space-y-3">
        <h3 class="text-sm font-medium text-white">{@title}</h3>
        <div class="space-y-2 text-sm text-gray-300">
          {render_slot(@inner_block)}
        </div>
        <.link
          :if={@show}
          navigate={PrismWeb.Nav.href(@to, @athanor_route)}
          id={"tip-" <> @id <> "-show"}
          class="inline-block text-sm text-blue-400 hover:underline"
        >
          Show me
        </.link>
      </section>
    </.card>
    """
  end

  defp show_me_path(id) do
    {^id, path} = List.keyfind(@show_me, id, 0)
    path
  end
end
