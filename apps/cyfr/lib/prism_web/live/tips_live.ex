# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.TipsLive do
  @moduledoc """
  Tips: short answers to what the first screen and setup leave out, one
  card each, in every UI mode. Each card's "Show me" is a link to the
  place it describes, a page of the athanor's, Preferences at its canvas
  settings among them, so a tip opens nothing a person could not open
  themselves; the cards', which are on the desktop, turns it to them by
  the panel's own presses (`show_me/0`). "Show me around", on top, starts the first walkthrough
  again (`PrismWeb.SystemLayer.Walkthrough`). The page holds words and
  links only: it reads and stores nothing.
  """

  use PrismWeb, :live_view

  alias Phoenix.LiveView.JS

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  # Each tip's "Show me", by the tip's id: a path under the athanor,
  # linked through `PrismWeb.Nav.href/2`, or the panel's own events, each
  # pushed to it in turn. The cards stand on the desktop, whose address names
  # no thread and turns nothing: a chat on screen stays there, and a phone
  # stays at its list. So the panel is pressed there: the tab that lists the
  # workspace threads; Today, at which Settings closes; and the canvas.
  @show_me [
    {"aqua", "/aqua"},
    {"canvases", "/settings/preferences#canvases"},
    {"cards", {:panel, [{"door", %{door: "aqua"}}, {"today", %{}}, {"side", %{side: "canvas"}}]}},
    {"developer", "/activities"},
    {"people", "/settings/people"},
    {"keys", "/api-keys"},
    {"failures", "/executions"}
  ]

  @doc """
  Each tip's id and where its "Show me" goes, in the page's order: a path,
  or `{:panel, events}`, each `{event, value}` pushed to Aqua's panel.
  """
  @spec show_me() :: [{String.t(), String.t() | {:panel, [{String.t(), map()}]}}]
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
      <.page_header
        title="Tips"
        explain={
          ~s(Short answers to what CYFR does not show at first. Each "Show me" opens the place a tip talks about.)
        }
      >
        <:actions>
          <PrismWeb.SystemLayer.Walkthrough.starts id="tips-walkthrough" walk="first" />
        </:actions>
      </.page_header>

      <.tip id="aqua" title="Aqua's first answer" athanor_route={@athanor_route}>
        <p>
          Your assistant, Aqua, is the default crew member. On Aqua's page, connect a program
          with its <strong>Set up</strong>
          or add a key, then press <strong>Add and make default</strong> in the second step.
        </p>
        <p>
          With no key and no plan of your own, set up OpenCode: its own free models need no key
          and no sign-in, and what Aqua sends on one goes to OpenCode under its terms.
        </p>
      </.tip>

      <.tip id="canvases" title="Choose your canvases" athanor_route={@athanor_route}>
        <p>
          Each thread opens on a canvas: the daily thread on one you choose, and each workspace
          thread on the one Aqua named for it, or else on your default. Choose both in Preferences,
          under <strong>Canvases</strong>, among every canvas installed. Each tincture opens over a
          canvas as a window, a tile at an edge or full, and stays where you leave it.
        </p>
        <p data-glossary="tincture">{Prima.Glossary.sentence(:tincture)}</p>
        <p data-glossary="canvas">{Prima.Glossary.sentence(:canvas)}</p>
        <p>
          Or ask Aqua: press <strong>Aqua</strong>, the capybara above your threads, then <strong>Today</strong>, the thread marked with today's date, and say there what you
          want to see. It changes either choice,
          names another canvas for one workspace thread, or writes a new version of a canvas,
          which is checked to start before it shows.
        </p>
      </.tip>

      <.tip
        id="cards"
        title="Cards and workspace threads"
        athanor_route={@athanor_route}
      >
        <p>
          Aqua writes its work on the thread's canvas as cards: tasks, notes and the questions it
          asks you. Answer a question on its card, or dismiss a card you do not need;
          <strong>Edit</strong>
          changes a card's title and text. An answer once sent stands: to change it, ask Aqua to
          ask again.
        </p>
        <p>
          A longer job gets a workspace thread of its own, which Aqua opens on a canvas of its own.
          <strong>New</strong>
          under Aqua starts one: write what you want done, and it gets a thread of its own.
        </p>
      </.tip>

      <.tip id="developer" title="The Developer pages" athanor_route={@athanor_route}>
        <p>
          The <strong>Developer</strong> group of Settings holds the pages for building and
          looking closer: Activities, Executions, the Compendium, Builds and more. Everybody has
          them.
        </p>
        <p data-glossary="compendium">{Prima.Glossary.sentence(:compendium)}</p>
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
          the one whose @name it names or the first to open it. Or turn on <strong>Anyone with this CYFR's link can join</strong>.
        </p>
        <p>
          Anyone brings people into a thread from the thread itself: open the menu at its top, <strong>…</strong>, where
          <strong>Add someone by @name</strong>
          seats someone here, and makes the link to send someone who is not here yet.
        </p>
        <p :if={@context.platform_admin}>
          While CYFR has no browser address, an invitation link for a browser opens only on the
          computer that runs CYFR: <code>cyfr access</code>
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
        <p>Executions is in Settings, under Developer.</p>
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
    {_id, to} = List.keyfind(@show_me, assigns.id, 0)
    assigns = assign(assigns, :to, to)

    ~H"""
    <.card>
      <section id={"tip-" <> @id} class="space-y-3">
        <h3 class="text-note font-medium text-text-primary">{@title}</h3>
        <div class="space-y-2 text-note text-text-secondary">
          {render_slot(@inner_block)}
        </div>
        <.link
          :if={@show}
          navigate={if is_binary(@to), do: PrismWeb.Nav.href(@to, @athanor_route)}
          phx-click={presses(@to)}
          id={"tip-" <> @id <> "-show"}
          class="inline-block text-note text-text-primary underline hover:text-text-secondary"
        >
          Show me
        </.link>
      </section>
    </.card>
    """
  end

  defp presses({:panel, events}),
    do:
      Enum.reduce(events, %JS{}, fn {event, value}, js ->
        JS.push(js, event, value: value, target: "#aqua-panel-root")
      end)

  defp presses(_path), do: nil
end
