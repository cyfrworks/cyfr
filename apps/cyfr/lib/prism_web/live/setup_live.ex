# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SetupLive do
  @moduledoc """
  `/setup`: the page the setup link opens (`<CYFR address>/setup#<token>`,
  which `cyfr up` prints and the CYFR app opens on macOS and Windows). Its
  holder, with a new @name or the one they have, becomes the CYFR's
  administrator, once: the first such opening sets the CYFR up. It never
  touches the machine.

  It is sessionless. The token travels in the address's fragment, which
  no server log records; the page's script hands it over
  (`system_layer/index.js`, the `SystemLayer` hook with
  `data-account="setup"`), again whenever the fragment changes, and the
  page asks whether it opens setup (`Sanctum.Newcomer.setup_open/2`)
  before it offers anything. A token
  that is not this CYFR's current one, or one spent, is one answer: the
  page goes to `/`, saying so, so the setup link can always be opened, whoever opens
  it.

  The person signs in with their @name, or gets one; a browser that
  holds a session that stands, which only a CYFR with people has, is
  offered "Become an administrator", which signs in the same way. On a
  CYFR that already has people the page says the link makes one more
  administrator of a CYFR that is set up, not a first setup. This CYFR
  mints a sign-in request bound to this browser and holding the setup
  token's digest (`Sanctum.SignIn.request/3`), and the page sends the browser to the
  account pages with it, the sign page or the new page. The answer comes
  back to the sign-in page (`PrismWeb.LoginLive`), which admits the
  account under the token, a new person (`Sanctum.Newcomer.admit/4`) or
  one this CYFR holds (`Sanctum.Newcomer.promote/3`), and signs them in.

  Its controls carry `data-test` names: `setup-sign-in`, `setup-create`,
  `setup-become` and `setup-error`.
  """

  use PrismWeb, :live_view

  # Requests minted per address, as the sign-in page bounds its own: the
  # page is reached over the LiveView socket, which passes no rate-limit
  # plug.
  @starts 30
  @window_ms 60_000

  @not_owner "This server is not accepting sign-ins right now. Try again in a moment."
  @rate_limited "Too many sign-ins from here. Try again in a minute."

  @impl true
  def mount(params, session, socket) do
    socket =
      socket
      # The CYFR the route admitted, read where `connect_info` is readable.
      |> assign(:instance, CyfrWeb.Ingress.instance!(socket))
      |> assign(:page_title, "Set up CYFR")
      |> assign(:browser_binding, session["_csrf_token"])
      |> assign(:client_ip, PrismWeb.AuthHelpers.socket_client_ip(socket))
      # The listener this page came in by: its sign-in request is minted
      # at that entry's address alone.
      |> assign(:entry, CyfrWeb.ContextGuard.entry(socket))
      |> assign(:step, :reading)
      |> assign(:token, nil)
      |> assign(:directory_host, Sanctum.SignIn.directory_host())
      |> assign(:error, nil)
      |> assign(:set_up?, false)

    {:ok, assign(socket, :signed_in, signed_in?(socket, params, session)), layout: false}
  end

  # A browser that holds a session that stands, guarded as every console
  # page is, is offered the one step; a session that no longer stands is
  # offered both, so a stale cookie never keeps a person from setting up.
  defp signed_in?(socket, params, session) do
    case CyfrWeb.SessionCookie.token(session, socket.assigns.instance) do
      token when is_binary(token) and token != "" ->
        match?(
          {:cont, _guarded},
          CyfrWeb.ContextGuard.on_mount(:protected, params, session, socket)
        )

      _none ->
        false
    end
  end

  @impl true
  def handle_event("account_token", %{"token" => token}, socket) when is_binary(token) do
    case Sanctum.Newcomer.setup_open(socket.assigns.instance, token) do
      :ok ->
        set_up? = set_up?(socket.assigns.instance)

        {:noreply,
         assign(socket,
           step: :open,
           token: token,
           error: nil,
           set_up?: set_up?,
           page_title: if(set_up?, do: "Become an administrator", else: "Set up CYFR")
         )}

      {:error, :setup_closed} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "This setup link no longer works: it was used, or a newer one replaced it."
         )
         |> redirect(to: ~p"/")}

      # A token that could not be read now leaves no earlier one's way in
      # standing under its address.
      {:error, reason} ->
        {:noreply,
         assign(socket,
           step: :reading,
           token: nil,
           error: PrismWeb.Ops.error_message(reason)
         )}
    end
  end

  def handle_event("account_token", _params, socket), do: {:noreply, socket}

  def handle_event("sign_in", _params, socket), do: {:noreply, hop(socket, :sign)}
  def handle_event("create", _params, socket), do: {:noreply, hop(socket, {:new, nil})}

  # The sign-in request under the setup token, and the browser sent to the
  # account pages with it.
  defp hop(%{assigns: %{step: :open, token: token}} = socket, page) do
    cond do
      not Arca.ControlPlane.held?(socket.assigns.instance) ->
        assign(socket, :error, @not_owner)

      Prima.RateLimiter.check({:sign_in, socket.assigns.client_ip}, @starts, @window_ms) != :ok ->
        assign(socket, :error, @rate_limited)

      true ->
        case Sanctum.SignIn.request(
               socket.assigns.instance,
               :sign_in,
               {:browser, socket.assigns.browser_binding},
               admission: {:setup, token},
               page: page,
               entry: socket.assigns.entry
             ) do
          {:ok, %{url: url}} -> push_event(socket, "account:hop", %{url: url})
          {:error, reason} -> assign(socket, :error, PrismWeb.Ops.error_message(reason))
        end
    end
  end

  defp hop(socket, _page), do: socket

  # Whether the CYFR already has people (`Sanctum.Link` asks the same).
  # The answer only chooses the page's words and decides nothing, so a
  # refusal from the store reads as a first setup, as the page did before
  # it asked.
  defp set_up?(instance) do
    case Sanctum.Tenancy.Users.list_by_id(instance, limit: 1) do
      {:ok, [_person | _]} -> true
      _none_or_refused -> false
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.flash_group flash={@flash} />
    <div class="min-h-screen flex items-center justify-center bg-gray-950 px-4 py-8">
      <div class="max-w-md w-full space-y-6">
        <div class="text-center space-y-3">
          <img
            src={~p"/images/logo.jpg"}
            alt="Aqua"
            class="h-14 w-14 rounded-full mx-auto ring-2 ring-indigo-400/30"
          />
          <h1 class="text-2xl font-bold tracking-tight text-indigo-200">
            {if @set_up?, do: "Become an administrator", else: "Set up CYFR"}
          </h1>
        </div>

        <div
          id="setup-account"
          phx-hook="SystemLayer"
          data-account="setup"
          class="bg-gray-900 rounded-lg shadow-xl p-6 space-y-4"
        >
          <p :if={@step == :reading} class="text-sm text-gray-400">Reading the setup link.</p>
          <p :if={@error} role="alert" data-test="setup-error" class="text-sm text-red-300">
            {@error}
          </p>
          <div :if={@step == :open} class="space-y-4">
            <p :if={!@set_up?} class="text-sm text-gray-300 leading-relaxed">
              This link makes you this CYFR's administrator, with your @name.
            </p>
            <p :if={@set_up?} data-test="setup-set-up" class="text-sm text-gray-300 leading-relaxed">
              This CYFR is already set up. This link makes you one of its administrators, with your @name.
            </p>
            <p data-test="account-host" class="text-sm text-gray-400 leading-relaxed">
              Your @name is kept at {@directory_host}. {if @signed_in,
                do: "This button takes you there and brings you back here.",
                else: "These buttons take you there and bring you back here."}
            </p>
            <button
              :if={@signed_in}
              type="button"
              phx-click="sign_in"
              data-test="setup-become"
              class="w-full px-4 py-3 bg-indigo-700 hover:bg-indigo-600 text-white rounded-lg transition-colors cursor-pointer"
            >
              Become an administrator
            </button>
            <button
              :if={!@signed_in}
              type="button"
              phx-click="sign_in"
              data-test="setup-sign-in"
              class="w-full px-4 py-3 bg-indigo-700 hover:bg-indigo-600 text-white rounded-lg transition-colors cursor-pointer"
            >
              Sign in with your @name
            </button>
            <button
              :if={!@signed_in}
              type="button"
              phx-click="create"
              data-test="setup-create"
              class="w-full px-4 py-3 bg-gray-800 hover:bg-gray-700 text-white rounded-lg border border-gray-700 transition-colors cursor-pointer"
            >
              Get your @name
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
