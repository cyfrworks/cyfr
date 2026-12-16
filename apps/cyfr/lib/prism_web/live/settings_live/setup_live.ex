# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.SetupLive do
  @moduledoc """
  Settings' Setup page: setting this CYFR up for the people let in, a
  guided order over controls that exist, for a person whose row carries
  the administrator's mark when it opens (never the session's remembered
  capability). Opening it writes `admin_setup_seen` in their
  `users.prefs`, which ends the top bar's word that they administer this
  CYFR.

  Each step says whether it is done, as the stores read now: a key shared
  with everyone, an invitation made, a browser address, a second
  administrator. The first lists the person's own keys the store would
  share, the newest first (`vault.list`, `share.list`), and opens the
  system layer's sharing sheet for one at the setup's preset
  (`PrismWeb.SystemLayer.Share`); the others link to the People page, say
  how people come in by what this CYFR has now (a browser address, its
  link connected) and what `cyfr access` and `cyfr backup` do.

  Its controls carry `setup`, `setup-done`, `setup-key`,
  `setup-key-share`, `setup-no-key`, `setup-not-own`, `setup-unread` and
  `setup-reach-how`.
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
     |> assign(:setup, setup_open?(socket))
     |> assign(:setup_keys, {:listed, []})
     |> assign(:done, MapSet.new())}
  end

  # Opening the administrator's setup once is what the top bar stops
  # saying they administer this CYFR on (`users.prefs`' `admin_setup_seen`).
  defp setup_open?(socket) do
    case setup_standing(socket) do
      {:ok, user} ->
        if connected?(socket), do: setup_seen(socket.assigns.context.instance, user)
        true

      :none ->
        false
    end
  end

  # Whether the person may use the administrator's setup: they carry the
  # mark as their row reads now (`Sanctum.Tenancy.revalidate/1`), never by
  # the session's remembered capability. Asked when it opens and again at
  # each of its acts, so a mark taken away while it is open closes it.
  defp setup_standing(%{assigns: %{context: %Sanctum.Context{user_id: user_id} = ctx}})
       when is_binary(user_id) do
    with {:ok, %Sanctum.Context{platform_admin: true}} <- Sanctum.Tenancy.revalidate(ctx),
         {:ok, user} <- Sanctum.Tenancy.Users.get(ctx.instance, user_id) do
      {:ok, user}
    else
      _not_an_administrator -> :none
    end
  end

  defp setup_standing(_socket), do: :none

  defp setup_still_open(%{assigns: %{setup: true}} = socket),
    do: assign(socket, :setup, match?({:ok, _user}, setup_standing(socket)))

  defp setup_still_open(socket), do: socket

  defp setup_seen(instance, user) do
    case Sanctum.Tenancy.Users.put_prefs(instance, user, %{"admin_setup_seen" => true}) do
      {:ok, _user} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[SettingsLive.SetupLive] admin_setup_seen was not written: #{inspect(reason)}"
        )
    end
  end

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
    do: {:noreply, socket |> load_setup_keys() |> load_done()}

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

  # The steps done, each as its own store says now; one that cannot be
  # read is not said to be done.
  defp load_done(%{assigns: %{setup: true, context: ctx}} = socket) do
    invited? = match?({:ok, %{invitations: [_ | _]}}, call_tool(socket, "invitation.list", %{}))
    second? = match?({:ok, %{admins: [_, _ | _]}}, call_tool(socket, "door.list", %{}))

    done =
      for {step, true} <- [
            let_in: invited?,
            reach: Sanctum.browser_address(ctx.instance) != nil,
            administrators: second?
          ],
          into: MapSet.new(),
          do: step

    assign(socket, :done, done)
  end

  defp load_done(socket), do: socket

  @impl true
  def render(assigns) do
    ~H"""
    <.page title="Set up this CYFR" context={@context} refused={not @setup}>
      <.setup_panel
        instance={@context.instance}
        keys={@setup_keys}
        done={@done}
        athanor_route={assigns[:athanor_route]}
      />
    </.page>
    """
  end

  attr :done, :boolean, required: true

  defp done(assigns) do
    ~H"""
    <span :if={@done} class="ml-2 text-xs text-green-400" data-test="setup-done">✓ Done</span>
    """
  end

  attr :instance, Prima.Instance, required: true
  attr :keys, :any, required: true
  attr :done, :any, required: true
  attr :athanor_route, :any, default: nil

  # The administrator's setup: a guided order over controls that exist,
  # each step saying what it does and opening its control. How this CYFR
  # is reached says how people come in by what it has now (a browser
  # address, the link connected), shows its addresses and changes none of
  # them.
  defp setup_panel(assigns) do
    assigns =
      assign(assigns,
        browser_kind: Sanctum.browser(assigns.instance),
        private_address: Sanctum.private_address(assigns.instance),
        browser_address: Sanctum.browser_address(assigns.instance),
        server_link: Sanctum.Link.link(assigns.instance)
      )

    ~H"""
    <.card>
      <section id="setup" data-test="setup" class="space-y-4">
        <p class="text-xs text-gray-400">
          For the people you let in. Each step opens a control this CYFR already has.
        </p>

        <ol class="space-y-4 text-sm list-decimal list-inside">
          <li data-test="setup-share">
            <span class="font-medium">Share a key with everyone.</span>
            <.done done={Enum.any?(listed(@keys), & &1.shared)} />
            <p class="text-xs text-gray-400 mt-1">
              A key you share with everyone is what each new person's Aqua uses when it fits,
              so they can start without a key of their own. They never see it. The sheet opens
              with a daily cap per person filled in; change it before you confirm.
            </p>
            <ul :if={listed(@keys) != []} class="mt-2 space-y-1">
              <li :for={key <- listed(@keys)} class="flex items-center gap-3" data-test="setup-key">
                <span>{key.name}</span>
                <span :if={key.shared} class="text-xs text-gray-400">Shared with everyone</span>
                <.button
                  :if={!key.shared}
                  variant="ghost"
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
              class="text-xs text-gray-400 mt-2"
              data-test="setup-no-key"
            >
              You have no key that can be shared.
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/aqua#aqua-keys")}
                class="text-blue-400 hover:underline"
              >
                Connect one on your Aqua page.
              </.link>
            </p>
            <p :if={@keys == :not_own} class="text-xs text-gray-400 mt-2" data-test="setup-not-own">
              Keys are shared from your own athanor. Open this page there to share one.
            </p>
            <p :if={@keys == :unread} class="text-xs text-gray-400 mt-2" data-test="setup-unread">
              Your keys could not be read just now. Open this again shortly.
            </p>
          </li>

          <li data-test="setup-let-in">
            <span class="font-medium">Let people in.</span>
            <.done done={MapSet.member?(@done, :let_in)} />
            <p class="text-xs text-gray-400 mt-1">
              Make an
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/settings/people#invite-cyfr")}
                class="text-blue-400 hover:underline"
              >invitation link</.link>
              and send it: it lets one new person in, once. The
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/settings/people#allowlist")}
                class="text-blue-400 hover:underline"
              >allowlist</.link>
              decides who may sign in at all: allow an account, or * for anyone with a CYFR
              account; a deny keeps one out.
            </p>
          </li>

          <li data-test="setup-reach">
            <span class="font-medium">How this CYFR is reached.</span>
            <.done done={MapSet.member?(@done, :reach)} />
            <p class="text-xs text-gray-400 mt-1" data-test="setup-reach-how">
              <%= cond do %>
                <% is_nil(@private_address) -> %>
                  People come in from a browser at its browser address, where an invitation
                  link opens.
                <% @browser_address && @server_link -> %>
                  People come in from a browser at its browser address, where an invitation
                  link opens, and with the CYFR app by this CYFR's link.
                <% @browser_address -> %>
                  People come in from a browser at its browser address, where an invitation
                  link opens. This CYFR's link, the CYFR app's way in, is not connected.
                <% @server_link -> %>
                  People come in with the CYFR app by this CYFR's link: their app shows a
                  request, which you paste into the <.link
                    navigate={PrismWeb.Focus.path(@athanor_route, "/settings/people#invite-cyfr")}
                    class="text-blue-400 hover:underline"
                  >invitation form</.link>, and the link it makes admits that app alone.
                  A browser needs a browser address: <code>cyfr access</code> gives it one.
                <% true -> %>
                  No one on another computer can come in yet: this CYFR has no browser address,
                  and its link is not connected. A browser needs a browser address:
                  <code>cyfr access</code> gives it one.
              <% end %>
              <span :if={@private_address}>
                On the machine that runs CYFR, the CYFR app's Ways in, or <code>cyfr access</code>,
                changes how it is reached.
              </span>
            </p>
            <dl class="mt-2 space-y-1 text-xs" data-test="setup-reach-now">
              <div class="flex gap-2">
                <dt class="text-gray-500">Kind</dt>
                <dd class="text-white" data-test="setup-reach-kind">{@browser_kind}</dd>
              </div>
              <div :if={@private_address} class="flex gap-2">
                <dt class="text-gray-500">On the machine that runs it</dt>
                <dd class="text-white font-mono break-all" data-test="setup-reach-private">
                  {@private_address}
                </dd>
              </div>
              <div class="flex gap-2">
                <dt class="text-gray-500">Browser address</dt>
                <dd class="text-white font-mono break-all" data-test="setup-reach-browser">
                  {@browser_address || "None"}
                </dd>
              </div>
            </dl>
          </li>

          <li data-test="setup-administrators">
            <span class="font-medium">What only administrators can do.</span>
            <.done done={MapSet.member?(@done, :administrators)} />
            <p class="text-xs text-gray-400 mt-1">
              Administrators change the allowlist, invite people and change this CYFR's
              settings.
              <.link
                navigate={PrismWeb.Focus.path(@athanor_route, "/settings/people#admins")}
                class="text-blue-400 hover:underline"
              >Make a second
              administrator</.link>
              so this CYFR is never left without one.
              <span :if={is_nil(@private_address)} data-test="setup-backup-hosted">
                Your CYFR is hosted, so its host keeps the copies: ask them how often one is made,
                and how to have one put back.
              </span>
              <span :if={@private_address} data-test="setup-backup-machine">
                To keep a copy, run <code>cyfr backup</code>
                on the machine that runs CYFR: it takes a snapshot of the
                database, the files stored on that machine, the keyring and the configuration, which
                <code>cyfr restore</code>
                puts back. A running CYFR stops for the snapshot and starts again afterwards.
                Files kept in S3 storage are not in it, and a
                snapshot holds the keyring, so keep it as safe as CYFR itself.
              </span>
            </p>
          </li>
        </ol>
      </section>
    </.card>
    """
  end
end
