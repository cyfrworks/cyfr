# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.SetupLive do
  @moduledoc """
  Settings' Setup page: setting this CYFR up for the people let in, a
  guided order over controls that exist, for a person whose row carries
  the administrator's mark when it opens (never the session's remembered
  capability).

  Five steps, each a title, what is true of it now as the stores read
  (`setup-state`, marked done or not), one sentence and at most one
  button; what few need is folded under Details. In order: how people
  reach this CYFR (a browser address, its link connected); inviting
  people, never said done while nobody on another computer can reach it;
  sharing a key with everyone, which is optional, listing the person's
  own keys the store would share, the newest first (`vault.list`,
  `share.list`), and opening the system layer's sharing sheet for one at
  the setup's preset (`PrismWeb.SystemLayer.Share`); a second
  administrator; and keeping a copy. The first step still to do that has
  a button has the page's one solid button.

  Its controls carry `setup`, `setup-state`, `setup-key`,
  `setup-key-share`, `setup-no-key`, `setup-not-own`, `setup-unread`,
  `setup-reach-how` and `setup-reach-now`.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  require Logger

  import PrismWeb.SettingsLive.Page, only: [page: 1]

  alias PrismWeb.SystemLayer
  alias PrismWeb.SystemLayer.Share

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: send(self(), :load)

    {:ok,
     socket
     |> assign(:page_title, "Setup")
     |> assign(:active_nav, "setup")
     |> assign(:setup, administrator?(socket))
     |> assign(:setup_keys, {:listed, []})
     |> assign(:invited, 0)
     |> assign(:people, 1)
     |> assign(:administrators, 1)}
  end

  # Whether the person may use the administrator's setup: they carry the
  # mark as their row reads now (`Sanctum.Tenancy.revalidate/1`), never by
  # the session's remembered capability. Asked when it opens and again at
  # each of its acts, so a mark taken away while it is open closes it.
  defp administrator?(%{assigns: %{context: %Sanctum.Context{} = ctx}}),
    do: match?({:ok, %Sanctum.Context{platform_admin: true}}, Sanctum.Tenancy.revalidate(ctx))

  defp administrator?(_socket), do: false

  defp setup_still_open(%{assigns: %{setup: true}} = socket),
    do: assign(socket, :setup, administrator?(socket))

  defp setup_still_open(socket), do: socket

  @impl true
  def handle_event("setup_share", %{"id" => id}, %{assigns: %{setup: true}} = socket) do
    socket = setup_still_open(socket)

    case {socket.assigns.setup, Enum.find(listed(socket.assigns.setup_keys), &(&1.id == id))} do
      {false, _key} ->
        {:noreply,
         put_flash(socket, :error, "You no longer administer this CYFR, so nothing was done.")}

      {true, %{shared: false} = key} ->
        SystemLayer.show(SystemLayer.layer_id(), Share.prompt(key, Share.threads(socket), :setup))
        {:noreply, socket}

      {true, _shared_or_unlisted} ->
        {:noreply, socket}
    end
  end

  def handle_event("setup_share", _params, socket), do: {:noreply, socket}

  # A share the setup's sheet made: the setup's keys are read again.
  @impl PrismWeb.SystemLayer.Hook
  def system_layer_report("share-" <> _entry_id, :confirmed, socket),
    do:
      {:noreply, socket |> setup_still_open() |> load_setup_keys() |> put_flash(:info, "Shared.")}

  def system_layer_report("share-" <> _entry_id, _outcome, socket), do: {:noreply, socket}
  def system_layer_report(_prompt_id, _outcome, _socket), do: :pass

  @impl true
  def handle_info(:load, socket),
    do: {:noreply, socket |> load_setup_keys() |> load_counts()}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The setup's first step: the person's own keys the store would share,
  # the newest first, each saying whether it is shared with everyone
  # already, as `{:listed, keys}`; `:not_own` outside the person's own
  # athanor, where keys are not shared, and `:unread` when they could not
  # be read.
  defp load_setup_keys(%{assigns: %{setup: true, context: ctx}} = socket) do
    with true <- PrismWeb.Athanors.own?(%{id: ctx.athanor_id}, ctx),
         {:ok, entries} <- fetch_list(socket, "vault.list", :entries),
         {:ok, shares} <- fetch_list(socket, "share.list", :shares) do
      everyone =
        for %{status: "active", audience: "everyone", entry_id: id} <- shares,
            into: MapSet.new(),
            do: id

      keys =
        entries
        |> Enum.filter(&Share.shareable?/1)
        |> Enum.sort_by(& &1.created_at, {:desc, DateTime})
        |> Enum.map(&%{id: &1.id, name: &1.name, shared: MapSet.member?(everyone, &1.id)})

      assign(socket, :setup_keys, {:listed, keys})
    else
      false ->
        assign(socket, :setup_keys, :not_own)

      {:error, message} ->
        Logger.warning("[SettingsLive.SetupLive] the setup's keys were not read: #{message}")
        assign(socket, :setup_keys, :unread)
    end
  end

  defp load_setup_keys(socket), do: socket

  defp listed({:listed, keys}), do: keys
  defp listed(_not_listed), do: []

  # What the steps count, each as its own store says now; one that cannot
  # be read counts nothing, so its step is not said to be done.
  defp load_counts(%{assigns: %{setup: true}} = socket) do
    # The invitations still to be used: one cancelled, used or run out
    # lets nobody in, and is not counted.
    invited =
      case call_tool(socket, "invitation.list", %{"pending" => true}) do
        {:ok, %{invitations: invitations}} -> Enum.count(invitations, &(&1[:state] == "pending"))
        _unread -> 0
      end

    {people, administrators} =
      case call_tool(socket, "door.list", %{}) do
        {:ok, %{people: people}} -> {length(people), Enum.count(people, & &1.admin)}
        _unread -> {1, 1}
      end

    assign(socket, invited: invited, people: people, administrators: administrators)
  end

  defp load_counts(socket), do: socket

  @impl true
  def render(assigns) do
    ~H"""
    <.page
      title="Set up this CYFR"
      explain="What to do before other people come in, in order. Each step opens a control this CYFR already has."
      context={@context}
      refused={not (@setup and @context.platform_admin)}
    >
      <.setup_panel
        instance={@context.instance}
        keys={@setup_keys}
        invited={@invited}
        people={@people}
        administrators={@administrators}
        athanor_route={assigns[:athanor_route]}
      />
    </.page>
    """
  end

  # How this CYFR is reached, in a person's words, by the kind of browser
  # address it has.
  # Who can come in now, by what this CYFR has: its browser address, by its
  # kind; with none, the CYFR app's link where it is connected.
  defp reach_state(kind, address, _link) when not is_nil(address), do: reach_words(kind)
  defp reach_state(_kind, nil, link) when not is_nil(link), do: "With the CYFR app"
  defp reach_state(_kind, nil, nil), do: "Only the computer that runs CYFR"

  defp reach_words(:none), do: "Only the computer that runs CYFR"
  defp reach_words(:tailnet), do: "Your devices on Tailscale"
  defp reach_words(:domain), do: "Anyone on the internet"
  defp reach_words(:proxy), do: "Through your own proxy"

  defp count(1, one, _many), do: "1 " <> one
  defp count(n, _one, many), do: "#{n} " <> many

  # What is true of inviting now. Nobody is said to be let in while no one
  # on another computer can reach this CYFR.
  defp invite_state(false, _people, _invited), do: {false, "Nobody can reach this CYFR yet"}

  defp invite_state(true, people, invited) when people > 1 and invited > 0,
    do:
      {true,
       count(people - 1, "other person here", "other people here") <>
         ", " <> count(invited, "invitation waiting", "invitations waiting")}

  defp invite_state(true, people, _invited) when people > 1,
    do: {true, count(people - 1, "other person here", "other people here")}

  defp invite_state(true, _people, invited) when invited > 0,
    do: {true, count(invited, "invitation waiting", "invitations waiting")}

  defp invite_state(true, _people, _invited), do: {false, "Nobody invited yet"}

  attr :test, :string, required: true
  attr :title, :string, required: true
  attr :done, :boolean, default: false
  attr :state, :string, default: nil
  slot :inner_block, required: true, doc: "the step's one sentence"
  slot :act
  slot :more

  # One step: its title, what is true of it now, its one sentence, its one
  # button and, under it, what few need.
  defp step(assigns) do
    ~H"""
    <li
      data-test={@test}
      class="rounded-lg border border-border-default bg-surface-raised p-5"
    >
      <div class="flex flex-wrap items-start justify-between gap-x-4 gap-y-3">
        <div class="min-w-0 space-y-1">
          <h3 class="flex flex-wrap items-center gap-x-3 gap-y-1 text-heading font-semibold text-text-primary">
            <span data-test="setup-title">{@title}</span>
            <span :if={@state} data-test="setup-state" data-done={to_string(@done)}>
              <.badge color={if @done, do: "green", else: "gray"}>{@state}</.badge>
            </span>
          </h3>
          <p class="max-w-prose-line text-read text-text-secondary" data-test="setup-says">
            {render_slot(@inner_block)}
          </p>
        </div>
        <div :if={@act != []} class="flex shrink-0 items-center gap-2">{render_slot(@act)}</div>
      </div>
      <div :if={@more != []} class="mt-3 space-y-3">{render_slot(@more)}</div>
    </li>
    """
  end

  attr :to, :string, required: true
  attr :solid, :boolean, required: true
  slot :inner_block, required: true

  # A step's button, which opens its control on another page: the solid
  # one where the step is the next to do.
  defp step_link(assigns) do
    ~H"""
    <.link navigate={@to} data-solid={to_string(@solid)}>
      <.button variant={if @solid, do: "primary", else: "secondary"} tabindex="-1">
        {render_slot(@inner_block)}
      </.button>
    </.link>
    """
  end

  attr :command, :string, required: true

  defp command(assigns) do
    ~H"""
    <span class="inline-flex items-center gap-2">
      <code>{@command}</code>
      <.copy_button text={@command} what={@command} />
    </span>
    """
  end

  attr :instance, Prima.Instance, required: true
  attr :keys, :any, required: true
  attr :invited, :integer, required: true
  attr :people, :integer, required: true
  attr :administrators, :integer, required: true
  attr :athanor_route, :any, default: nil

  # The administrator's setup: a guided order over controls that exist,
  # each step saying what is true now and opening its control. How this
  # CYFR is reached shows its addresses and changes none of them.
  defp setup_panel(assigns) do
    instance = assigns.instance
    browser_address = Sanctum.browser_address(instance)
    server_link = Sanctum.Link.link(instance)
    reachable = browser_address != nil or server_link != nil
    {invited?, invite_state} = invite_state(reachable, assigns.people, assigns.invited)
    second? = assigns.administrators > 1

    assigns =
      assign(assigns,
        browser_kind: Sanctum.browser(instance),
        private_address: Sanctum.private_address(instance),
        browser_address: browser_address,
        server_link: server_link,
        reachable: reachable,
        invited?: invited?,
        invite_state: invite_state,
        second?: second?,
        shared?: Enum.any?(listed(assigns.keys), & &1.shared),
        # The first step still to do that has a button of its own.
        next:
          cond do
            not reachable -> nil
            not invited? -> :let_in
            not second? -> :administrators
            true -> nil
          end
      )

    ~H"""
    <ol id="setup" data-test="setup" class="space-y-4">
      <.step
        test="setup-reach"
        title="1. How people reach this CYFR"
        done={@reachable}
        state={reach_state(@browser_kind, @browser_address, @server_link)}
      >
        <span data-test="setup-reach-how">
          <%= cond do %>
            <% @browser_address && @server_link -> %>
              People open it in a browser at its address, or with the CYFR app.
            <% @browser_address && is_nil(@private_address) -> %>
              People open it in a browser at its address.
            <% @browser_address -> %>
              People open it in a browser at its address. The CYFR app's link to it is not
              connected.
            <% @server_link -> %>
              People come in with the CYFR app: send them an invitation link, which they
              paste under Connect to CYFR Server. A browser needs an address of its own.
            <% true -> %>
              No one on another computer can come in yet.
          <% end %>
        </span>
        <:more>
          <dl class="space-y-1 text-note" data-test="setup-reach-now">
            <div :if={@private_address} class="flex flex-wrap gap-x-2">
              <dt class="text-text-muted">On the computer that runs CYFR</dt>
              <dd class="text-text-primary [overflow-wrap:anywhere]" data-test="setup-reach-private">
                {@private_address}
              </dd>
            </div>
            <div class="flex flex-wrap gap-x-2">
              <dt class="text-text-muted">From other computers</dt>
              <dd class="text-text-primary [overflow-wrap:anywhere]" data-test="setup-reach-browser">
                {@browser_address || "No address yet"}
              </dd>
            </div>
          </dl>
          <.details_fold
            :if={@private_address}
            id="setup-reach-change"
            summary="Change how it is reached"
          >
            <p class="max-w-prose-line" data-test="setup-reach-change">
              On the machine that runs CYFR, open the CYFR app's Ways in, or run
              <.command command="cyfr access" />
            </p>
          </.details_fold>
        </:more>
      </.step>

      <.step test="setup-let-in" title="2. Invite people" done={@invited?} state={@invite_state}>
        An invitation link lets one new person in, once. You can also let anyone with this
        CYFR's link join.
        <:act>
          <.step_link
            to={PrismWeb.Focus.path(@athanor_route, "/settings/people#invite-cyfr")}
            solid={@next == :let_in}
          >
            Invite someone
          </.step_link>
        </:act>
        <:more>
          <.link
            navigate={PrismWeb.Focus.path(@athanor_route, "/settings/people#door-switch")}
            class="text-note text-text-secondary underline hover:text-text-primary"
          >
            Choose who may join
          </.link>
        </:more>
      </.step>

      <.step
        test="setup-share"
        title="3. Share a key (optional)"
        done={@shared?}
        state={@shared? && "Shared with everyone"}
      >
        A key you share with everyone is what each new person's Aqua uses when it fits, so
        they can start without a key of their own. They never see it, and you set a daily cap
        per person before you confirm.
        <:more>
          <ul :if={listed(@keys) != []} class="space-y-2">
            <li
              :for={key <- listed(@keys)}
              class="flex flex-wrap items-center gap-3 text-read"
              data-test="setup-key"
            >
              <span>{key.name}</span>
              <span :if={key.shared} class="text-note text-text-secondary">Shared with everyone</span>
              <.button
                :if={!key.shared}
                variant="secondary"
                size="sm"
                phx-click="setup_share"
                phx-value-id={key.id}
                data-test="setup-key-share"
              >
                Share with everyone
              </.button>
            </li>
          </ul>
          <p
            :if={@keys == {:listed, []}}
            class="text-note text-text-secondary"
            data-test="setup-no-key"
          >
            You have no key that can be shared.
            <.link
              navigate={PrismWeb.Focus.path(@athanor_route, "/aqua#aqua-keys")}
              class="underline hover:text-text-primary"
            >
              Connect one on your Aqua page.
            </.link>
          </p>
          <p :if={@keys == :not_own} class="text-note text-text-secondary" data-test="setup-not-own">
            Keys are shared from your own space. Open this page there to share one.
          </p>
          <p :if={@keys == :unread} class="text-note text-text-secondary" data-test="setup-unread">
            Your keys could not be read just now. Open this again shortly.
          </p>
        </:more>
      </.step>

      <.step
        test="setup-administrators"
        title="4. A second administrator"
        done={@second?}
        state={if @second?, do: "#{@administrators} administrators", else: "Only you"}
      >
        Administrators decide who is here and change this CYFR's settings. Make a second one
        so it is never left without.
        <:act>
          <.step_link
            to={PrismWeb.Focus.path(@athanor_route, "/settings/people#people-here")}
            solid={@next == :administrators}
          >
            Choose someone
          </.step_link>
        </:act>
        <:more>
          <.details_fold id="setup-administrators-more" summary="What only administrators can do">
            <p class="max-w-prose-line" data-test="setup-administrators-more">
              They block and remove people, open this CYFR to anyone with its link and change
              its settings. Anyone here can invite someone into a chat they are in.
            </p>
          </.details_fold>
        </:more>
      </.step>

      <.step test="setup-backup" title="5. Keep a copy">
        <span :if={is_nil(@private_address)} data-test="setup-backup-hosted">
          Your CYFR is hosted, so its host keeps the copies: ask them how often one is made,
          and how to have one put back.
        </span>
        <span :if={@private_address} data-test="setup-backup-machine">
          A copy holds the database, the files stored on this machine, the keys CYFR encrypts
          with and the configuration, so keep it as safe as CYFR itself.
        </span>
        <:more :if={@private_address}>
          <.details_fold id="setup-backup-how" summary="How to make one and put it back">
            <div class="max-w-prose-line space-y-2" data-test="setup-backup-how">
              <p>
                On the machine that runs CYFR, run <.command command="cyfr backup" />
              </p>
              <p>
                A running CYFR stops for the snapshot and starts again afterwards. Files kept
                in S3 storage are not in it.
              </p>
              <p>
                To put a copy back, run there the <code>cyfr restore</code>
                command that <code>cyfr backup</code> printed.
              </p>
              <p>
                What was made since the copy is gone, and everyone signs in again. API keys and
                webhooks wait to be enabled again, every key in the Vault to be entered again,
                and a shared key to be shared again. CYFR asks again where someone had answered
                Always. People blocked or removed since are in again.
              </p>
            </div>
          </.details_fold>
        </:more>
      </.step>
    </ol>
    """
  end
end
