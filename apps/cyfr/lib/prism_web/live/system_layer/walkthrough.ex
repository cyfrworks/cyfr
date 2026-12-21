# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.Walkthrough do
  @moduledoc """
  The walkthroughs: a card that says what one thing on the screen is, with
  a ring round that thing. The desktop (`PrismWeb.ShellLive`) mounts it
  once, beside its system layer, so it stays while the person moves
  between the canvas and Settings' pages.

  It is no prompt. It asks nothing, grants nothing and waits in no queue:
  the page under it stays live, nothing is dimmed and no focus is held.
  Of the person's own it writes one thing, the key `walkthrough` of
  `users.prefs`, and reads that and whether Aqua has a crew member to run
  on. Going to a step's place does what the person's own press of that
  place does, by that press's one event and nothing beside it: the message
  box is come to by the panel's Today, which makes today's thread where the
  day has none, and its posts are then read as they come in sight, by the
  pane's own rule.

  `@walks` holds every walkthrough whole, each word a person reads among
  them. The `first` shows the main screen and leaves it once, for Aqua's
  page, whose steps end it; those steps alone are that page's own (`aqua`),
  so the first goes on into them under one count. A step is:

    * `place`: where what it points at stands: `:strip`, `:messages`,
      `:canvas`, or the path of a page of Settings, with the fragment of
      a part of it that opens. The hook goes there by the presses the
      pages already have.
    * `target`: what it points at, a selector.
    * `title` and `words`.
    * `keep`, where something beside the target is to be read or pressed
      with it: selectors the card stays off too.
    * `turns`, for a step the person moves on by what they do on the page:
      each turn has a target, a title and words of its own, taken over from
      those before it once its `when`, a selector, is on the page. The last
      is the step done; until then its Next is quiet, since the page's own
      button is the one to press.
    * `unset`, for a step that promises Aqua's work: the title and words it
      has instead until Aqua is known to have a crew member to run on
      (`aqua.list`), read as the step is come to.

  The `first` one offers itself: its first step is the offer, shown to
  whom `first_step/1` says, where its target is before them and nowhere
  else. Its step reached is kept as it moves, so a
  reload or another screen goes on from there, and `"done"` once it was
  left or finished. The page's own is started by a press on that page,
  keeps nothing and never shows by itself. Either is started by
  `starts/1`, its button.

  Each card has Back, Skip and Next: the first has no Back, and the last
  has Done, which leaves as Skip does, in place of both others. Skip, and
  Escape in the card, leave the walkthrough for good.

  The browser half (`assets/js/system_layer/walkthrough.js`) measures the
  target on each frame and places the ring and the card. It shows the words
  of the step's turn, says by `data-met` that the step is done and by
  `data-away` that its target is not on the screen, where the card offers
  to go there.
  """

  use PrismWeb, :live_component

  alias Phoenix.LiveView.JS
  alias Sanctum.Tenancy.Users

  @key "walkthrough"
  @id "walkthrough"
  @starts "Show me around"

  # The main screen, card by card. None of these leaves it.
  @main [
    %{
      place: :strip,
      target: "#aqua-panel-button",
      title: "This is Aqua",
      words:
        "Aqua is your assistant. Ask it for anything: it answers, remembers and makes things for you.",
      unset: %{
        title: "This is Aqua",
        words:
          "Aqua is your assistant: it answers, remembers and makes things for you. First it needs a program or a key to run on. You set that up at the end of this tour."
      }
    },
    %{
      place: :messages,
      # Today's pane, and no other thread's in the same panel.
      target: "#aqua-panel-sheet[data-today] #aqua-panel-pane-composer",
      keep: ["#aqua-panel-pane-links", "#aqua-panel-pane-reads-notice"],
      title: "Ask Aqua something",
      words: "Type what you want here. Try: “Make a card with three things I should do today.”",
      unset: %{
        title: "Where you write to Aqua",
        words: "You write to Aqua here. It answers once it is set up, at the end of this tour."
      }
    },
    %{
      place: :strip,
      target: "#aqua-strip-threads",
      keep: ["#aqua-strip-start"],
      title: "Today and workspaces",
      words:
        "Today is your thread with Aqua, a new one each day. A workspace is a thread for one bigger job: Aqua opens one when a job needs it, or press New (+). Chats, above, is for writing to the people on this CYFR."
    },
    %{
      place: :canvas,
      target: "#canvas",
      title: "Every thread has a canvas",
      words:
        "The canvas is the thread's own page. It fills in as work happens: tasks, notes and Aqua's questions arrive as cards. Choose another canvas in Preferences, get more from the Compendium, or have Aqua change it or make you one. When something needs your answer, the dock at the foot says so.",
      unset: %{
        title: "Every thread has a canvas",
        words:
          "The canvas is the thread's own page. Once Aqua is set up it fills in as work happens: tasks, notes and Aqua's questions arrive as cards. Choose another canvas in Preferences, get more from the Compendium, or have Aqua change it or make you one."
      }
    },
    %{
      place: :strip,
      target: "#shell-door-button",
      title: "Tinctures: make, use, share",
      words: "Small apps of your own. Ask Aqua to make one, open it here, then share it.",
      unset: %{
        title: "Tinctures: make, use, share",
        words:
          "Small apps of your own. Once Aqua is set up it can make one for you. Open it here, then share it."
      }
    },
    %{
      place: :strip,
      target: "#open-settings",
      title: "Settings",
      words: "Set up and change your CYFR here. Tips, in Settings, starts this tour again."
    }
  ]

  # Aqua's page: what is left of the first tour, and that page's own.
  @aqua [
    %{
      place: "/aqua",
      target: "#aqua-step-connect",
      title: "Let's set up Aqua",
      words:
        "Press Set up or Add key on one of these, then choose its model in step 2 below. With no plan or key of your own, set up OpenCode: it has free models.",
      turns: [
        %{
          when: ~s(#aqua-step-runs-on[data-step="open"]),
          target: "#aqua-step-runs-on",
          title: "Choose what Aqua runs on",
          words:
            "Pick the model for what you just connected. You can change it later on this page."
        },
        %{
          when: ~s(#aqua-pill[data-state="waits"]),
          target: "#aqua-runs-on",
          title: "Aqua can't answer right now",
          words:
            "It is set up, and the reason stands here. If the page says “Check failed” or “No answer”, press Check again. If it says “Needs sign-in”, press Sign in."
        },
        %{
          when: ~s(#aqua-pill[data-state="checking"]),
          target: "#aqua-runs-on",
          title: "Aqua is being checked",
          words:
            "The page is waiting for an answer from what Aqua runs on. It says here how that ends."
        },
        %{
          when: ~s(#aqua-pill[data-state="ready"]),
          target: "#aqua-runs-on",
          title: "Aqua is ready",
          words:
            "It runs on the crew member named here, whose program or key answers you. With more than one, you can change it here."
        }
      ]
    },
    %{
      place: "/aqua",
      target: "#aqua-crew",
      title: "The crew",
      words: "Helpers Aqua hands jobs to, each with its own model and what it is good at."
    },
    %{
      place: "/aqua",
      target: "#aqua-remembers",
      title: "What Aqua remembers",
      words:
        "What you tell it about yourself, which you can edit, and the notes it keeps, which you can read or forget."
    },
    %{
      # The part's own address, which opens it.
      place: "/aqua#aqua-permissions",
      target: "#aqua-permissions",
      title: "Tool Permissions",
      words:
        "Choose what Aqua and its crew may use, and whether Aqua asks you before each tool call."
    }
  ]

  @walks %{"first" => @main ++ @aqua, "aqua" => @aqua}

  @doc "The walkthrough `walk`, step by step (`t:map/0` as the module says)."
  @spec steps(String.t()) :: [map()]
  def steps(walk), do: Map.fetch!(@walks, walk)

  @doc "The component's id, its DOM id too."
  @spec id() :: String.t()
  def id, do: @id

  attr :walk, :string, required: true
  attr :id, :string, required: true
  attr :rest, :global, include: ~w(variant size)

  @doc "The button that starts `walk` at its first step, on any page of the session."
  def starts(assigns) do
    assigns = assign(assigns, :label, @starts)

    ~H"""
    <.button
      id={@id}
      phx-click={JS.push("start", value: %{walk: @walk}, target: "#walkthrough")}
      {@rest}
    >
      {@label}
    </.button>
    """
  end

  # Who is shown the first walkthrough, and where it goes on from: the step
  # kept, or the first for a person who has none kept, whether they are new
  # here or used this CYFR before there was one.
  defp first_step(%{@key => "done"}), do: nil
  defp first_step(%{@key => step}) when is_integer(step) and step >= 0, do: step
  defp first_step(_none_kept), do: 0

  @impl true
  def mount(socket),
    do: {:ok, assign(socket, walk: nil, step: 0, moves: 0, read: false, unset: false)}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    if socket.assigns.read or not connected?(socket) do
      {:ok, socket}
    else
      {:noreply, socket} =
        CyfrWeb.ContextGuard.guard(socket, &{:noreply, &1 |> assign(:read, true) |> offer()})

      {:ok, socket}
    end
  end

  # A person with no athanor of their own has no Aqua to be shown, and one
  # whose row cannot be read is shown nothing.
  defp offer(%{assigns: %{context: %{athanor_id: athanor, user_id: user_id} = ctx}} = socket)
       when is_binary(athanor) and is_binary(user_id) do
    with {:ok, user} <- Users.get(ctx.instance, user_id),
         step when is_integer(step) <- user |> Users.prefs() |> first_step(),
         do: socket |> assign(:walk, "first") |> at(min(step, length(steps("first")) - 1)),
         else: (_shown_nothing -> socket)
  end

  defp offer(socket), do: socket

  @impl true
  def handle_event(event, params, socket) when event in ["start", "next", "back", "leave"],
    do: CyfrWeb.ContextGuard.guard(socket, &{:noreply, pressed(event, params, &1)})

  defp pressed("start", %{"walk" => walk}, socket) when is_map_key(@walks, walk),
    do: socket |> assign(:walk, walk) |> move(0)

  defp pressed(_event, _params, %{assigns: %{walk: nil}} = socket), do: socket

  defp pressed("next", _params, %{assigns: %{walk: walk, step: step}} = socket),
    do: if(step + 1 < length(steps(walk)), do: move(socket, step + 1), else: leave(socket))

  defp pressed("back", _params, %{assigns: %{step: step}} = socket) when step > 0,
    do: move(socket, step - 1)

  defp pressed("leave", _params, socket), do: leave(socket)
  defp pressed(_event, _params, socket), do: socket

  # `moves` counts the moves a press made: the hook goes to the step's
  # place at each, and stays where the person is on a page opened again.
  defp move(socket, step),
    do: socket |> at(step) |> update(:moves, &(&1 + 1)) |> keep(step)

  # At `step`, with whether Aqua has nothing to run on where its words ask.
  defp at(%{assigns: %{walk: walk}} = socket, step) do
    unset? = walk |> steps() |> Enum.at(step) |> is_map_key(:unset)
    assign(socket, step: step, unset: unset? and aqua_unset?(socket))
  end

  # Set up is read, never supposed: the soul names its member and no
  # refusal of it. A list not yet filled or not read has no such soul, so
  # nobody is told to ask an Aqua that cannot answer.
  defp aqua_unset?(socket) do
    case PrismWeb.Ops.call_tool(socket, "aqua.list", %{"detail" => true}) do
      {:ok, %{guides: guides}} ->
        not Enum.any?(guides, &(&1[:member] != nil and &1[:member_refusal] == nil))

      _unread ->
        true
    end
  end

  defp leave(socket), do: socket |> keep("done") |> assign(:walk, nil)

  # One that cannot be written changes nothing on the screen: the next page
  # opened goes on from the step last kept.
  defp keep(%{assigns: %{walk: "first", context: ctx}} = socket, reached) do
    _kept = Users.put_prefs(ctx.instance, %{id: ctx.user_id}, %{@key => reached})
    socket
  end

  defp keep(socket, _reached), do: socket

  @impl true
  def render(%{walk: nil} = assigns) do
    ~H"""
    <div id={@id} phx-hook="Walkthrough" class="contents"></div>
    """
  end

  def render(assigns) do
    steps = steps(assigns.walk)
    now = Enum.at(steps, assigns.step)
    now = if assigns.unset, do: Map.merge(now, now.unset), else: now

    assigns =
      assign(assigns,
        now: now,
        turns: [Map.take(now, [:target, :title, :words]) | now[:turns] || []],
        count: length(steps),
        last?: assigns.step == length(steps) - 1
      )

    ~H"""
    <div
      id={@id}
      phx-hook="Walkthrough"
      class="contents"
      data-moves={@moves}
      data-offer={@walk == "first" and @step == 0 and @moves == 0}
      data-place={if is_atom(@now.place), do: @now.place, else: "page"}
      data-page={is_binary(@now.place) && PrismWeb.Nav.href(@now.place, @athanor_route)}
      data-turns={Jason.encode!(Enum.map(@turns, &%{when: &1[:when], target: &1.target}))}
      data-keep={Jason.encode!(@now[:keep] || [])}
    >
      <div id="walkthrough-ring" class="walkthrough-ring" aria-hidden="true"></div>
      <section
        id="walkthrough-card"
        role="dialog"
        aria-labelledby="walkthrough-title"
        aria-describedby="walkthrough-words"
        tabindex="-1"
        class="walkthrough-card rounded-2xl bg-surface-raised text-text-primary"
      >
        <i id="walkthrough-tip" class="walkthrough-tip" aria-hidden="true"></i>
        <div class="flex items-center gap-2.5">
          <.aqua class="-ml-1 h-10 w-10" />
          <h2 id="walkthrough-title" class="min-w-0 flex-1 text-heading font-bold">
            <span :for={{turn, n} <- Enum.with_index(@turns)} data-turn={n} hidden={n > 0}>{turn.title}</span>
          </h2>
        </div>
        <p id="walkthrough-words" class="mt-1.5 text-read text-text-secondary">
          <span :for={{turn, n} <- Enum.with_index(@turns)} data-turn={n} hidden={n > 0}>{turn.words}</span>
        </p>
        <footer class="mt-4 flex flex-wrap items-center justify-end gap-1">
          <span class="walkthrough-count mr-auto text-label text-text-muted">
            {@step + 1} of {@count}
          </span>
          <.button
            :if={@step > 0}
            variant="ghost"
            size="sm"
            phx-click="back"
            phx-target={@myself}
            data-test="walkthrough-back"
          >
            Back
          </.button>
          <.button
            :if={not @last?}
            variant="ghost"
            size="sm"
            phx-click="leave"
            phx-target={@myself}
            data-test="walkthrough-skip"
          >
            Skip
          </.button>
          <.button
            variant={if @now[:turns], do: "secondary", else: "primary"}
            size="sm"
            phx-click="next"
            phx-target={@myself}
            data-test="walkthrough-next"
          >
            {if @last?, do: "Done", else: "Next"}
          </.button>
          <.button size="sm" class="walkthrough-go" data-test="walkthrough-go">Take me there</.button>
        </footer>
      </section>
    </div>
    """
  end
end
