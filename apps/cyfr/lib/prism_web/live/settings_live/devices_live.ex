# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.DevicesLive do
  @moduledoc """
  Settings' Devices page: each device and passkey of the person's account
  once, with where it is signed in here, how it connects, and its removal.

  Its rows join two lists by the key's `kid`: the keys the account's log
  lists, with the person's sessions here under each (`session.list`), and
  the person's clients of this CYFR in the athanor in focus
  (`pairing.list`): a protected device with what holds its key and what it
  last reported of its disks, a report a person reads and never a
  decision, and a passkey that signed in here. A key no client here stands
  on is a row with no session. An installation of the CYFR app is a row of
  its own, shown as **CYFR app** with its code and the path its connection
  takes now (`path_words/1`, the one place those words are kept), since it
  is a way in and no key of the account; and so is a client whose key the
  account no longer lists, or whose account could not be read now.

  A removal says which it is. **Remove from this CYFR** (`pairing.remove`)
  keeps a device out of this CYFR alone until **Allow again**
  (`pairing.allow_again`), **Sign out this passkey** ends a passkey's
  sessions here, a session's **Sign out** ends that one (`session.end`;
  the app's own session has none, since signing out there is the app's),
  and **Remove from your account** goes to the account service's own page,
  which alone ends a key everywhere. Each change of a client asks a fresh
  confirmation through the page's system layer.

  On top, an installation of the CYFR app is allowed: the person pastes
  the request the app shows (`pairing.approve`), or types its 16-character
  code, which is resolved once (`pairing.resolve`), and then allows the
  request it named after comparing the check shown here with the app's own
  screen. Under it each passkey a browser offered for the person's account
  (`PrismWeb.WaitingPasskeys`) asks to be added, with its short code. On a
  screen unlocked by its shell, Approve opens the shell's own page with the
  request's public ref alone: the shell reads the passkey from this CYFR
  itself, draws its code, asks the person again and adds it with the
  device's key. Anywhere else the person is told to approve it in Your
  devices, in the CYFR app or on the box's screen, as the sign-in page
  tells them.

  The lists are read again as a session of the person's begins or ends
  (`Cyfr.Bus.Session`, which the guard subscribes every view to), as a
  device's unlock and a passkey's first sign-in do and a device's lock
  does, what is typed kept.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  import PrismWeb.SettingsLive.Page, only: [page: 1]

  alias PrismWeb.{SystemLayer, WaitingPasskeys}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      WaitingPasskeys.subscribe(socket.assigns.context)
      send(self(), :load)
    end

    {:ok,
     socket
     |> assign(:page_title, "Devices")
     |> assign(:active_nav, "devices")
     |> assign(:loading, true)
     |> assign(:keys, {:ok, []})
     |> assign(:account_page, nil)
     |> assign(:clients, {:ok, []})
     |> assign(:waiting, {:ok, []})
     # What a typed code named, until it is allowed, and what is typed.
     |> assign(:install, nil)
     |> assign(:entry, nil)}
  end

  @impl true
  # An installation of the CYFR app allowed onto the device list: a pasted
  # request is approved as it is; a typed code is resolved once, and the
  # person approves the request it named after comparing its check
  # (`Sanctum.Pairing.resolve/2`).
  def handle_event("pairing_install", %{"entry" => entry}, socket) when is_binary(entry) do
    case Sanctum.Link.request_key(entry) do
      {:ok, _peer} ->
        {:noreply, change(socket, "approve", %{"request" => String.trim(entry)})}

      :error ->
        case call_tool(socket, "pairing.resolve", %{"code" => entry}) do
          {:ok, %{request: request, check: check}} ->
            {:noreply, assign(socket, :install, %{request: request, check: check})}

          {:error, reason} ->
            {:noreply,
             socket |> assign(:install, nil) |> put_flash(:error, error_message(reason))}
        end
    end
  end

  # Read as it is typed, so a list read again under it keeps it.
  def handle_event("pairing_entry", %{"entry" => entry}, socket) when is_binary(entry),
    do: {:noreply, assign(socket, :entry, entry)}

  def handle_event("pairing_approve", %{"request" => request}, socket) when is_binary(request),
    do: {:noreply, change(socket, "approve", %{"request" => request})}

  def handle_event("pairing_remove", %{"client" => id}, socket) when is_binary(id),
    do: {:noreply, change(socket, "remove", %{"client_id" => id})}

  def handle_event("pairing_allow_again", %{"client" => id}, socket) when is_binary(id),
    do: {:noreply, change(socket, "allow_again", %{"client_id" => id})}

  # One session of the person's own, signed out at once; the one this page
  # stands on included, after which the page's guard lets it go.
  def handle_event("session_end", %{"id" => id}, socket) do
    case call_tool(socket, "session.end", %{"session_id" => id}) do
      {:ok, _ended} ->
        {:noreply, socket |> load_keys() |> put_flash(:info, "Signed out.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Sign out: #{error_message(reason)}")}
    end
  end

  @impl PrismWeb.SystemLayer.Hook
  def system_layer_repeat({:pairing, action}, _tool, args, socket),
    do: {:noreply, change(socket, action, args)}

  # A change of the device list, made once the person confirms it afresh;
  # then the list is read again.
  defp change(socket, action, args) do
    tool = Prima.OperationName.name("pairing", action)

    case SystemLayer.call(socket, {:pairing, action}, tool, args) do
      {:ok, _changed, socket} ->
        socket = load(socket)
        if action == "approve", do: assign(socket, install: nil, entry: nil), else: socket

      {:asked, socket} ->
        socket

      {:error, reason, socket} ->
        put_flash(socket, :error, error_message(reason))
    end
  end

  @impl true
  def handle_info(:load, socket), do: {:noreply, socket |> load() |> assign(:loading, false)}

  def handle_info(
        %Cyfr.Bus.Session{user_id: user_id},
        %{assigns: %{context: %{user_id: user_id}}} = socket
      ) do
    drain_sessions(user_id)
    {:noreply, load(socket)}
  end

  def handle_info(%Cyfr.Bus.Session{}, socket), do: {:noreply, socket}

  def handle_info(%Cyfr.Bus.Notify{kind: :passkey_waiting}, socket),
    do: {:noreply, load_waiting(socket)}

  def handle_info(%Cyfr.Bus.Notify{}, socket), do: {:noreply, socket}
  def handle_info(:waiting_passkeys, socket), do: {:noreply, load_waiting(socket)}

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The messages already queued behind a session's ask for the same read.
  defp drain_sessions(user_id) do
    receive do
      %Cyfr.Bus.Session{user_id: ^user_id} -> drain_sessions(user_id)
    after
      0 -> :ok
    end
  end

  defp load(socket), do: socket |> load_keys() |> load_clients() |> load_waiting()

  defp load_keys(socket) do
    case call_tool(socket, "session.list", %{}) do
      {:ok, %{keys: keys, account_page: page}} ->
        assign(socket, keys: {:ok, keys}, account_page: page)

      {:error, reason} ->
        assign(socket, keys: {:error, error_message(reason)})
    end
  end

  defp load_clients(socket) do
    case call_tool(socket, "pairing.list", %{}) do
      {:ok, %{clients: clients}} -> assign(socket, clients: {:ok, clients})
      {:error, reason} -> assign(socket, clients: {:error, error_message(reason)})
    end
  end

  defp load_waiting(socket),
    do: assign(socket, :waiting, WaitingPasskeys.read(socket.assigns.context))

  # One row for each key with its clients here, then one for each client of
  # no key listed, the installations last.
  defp rows(keys, clients) do
    of = Enum.group_by(clients, & &1.kid)
    listed = MapSet.new(keys, & &1.kid)

    {installs, others} =
      clients
      |> Enum.reject(&(&1.kid in listed))
      |> Enum.split_with(&(&1.source == "install"))

    Enum.map(keys, &%{key: &1, clients: Map.get(of, &1.kid, [])}) ++
      Enum.map(others ++ installs, &%{key: nil, clients: [&1]})
  end

  defp listed({:ok, list}), do: list
  defp listed({:error, _unread}), do: []

  defp refusal({:error, sentence}), do: sentence
  defp refusal({:ok, _list}), do: nil

  # A key as the card reads it: a passkey by its maker, a device by the
  # name it gave here.
  defp key_title(%{kind: "passkey", maker: maker}) when is_binary(maker), do: "#{maker} passkey"
  defp key_title(%{kind: "passkey"}), do: "Passkey"
  defp key_title(%{name: name}) when is_binary(name), do: name
  defp key_title(_key), do: "Device"

  defp session_title(%{browser: browser, system: system})
       when is_binary(browser) and is_binary(system),
       do: "#{browser} on #{system}"

  defp session_title(%{browser: browser}) when is_binary(browser), do: browser
  defp session_title(%{system: system}) when is_binary(system), do: system
  defp session_title(_session), do: "A session"

  @doc """
  The path an installation's connection takes now, as a person reads it:
  directly, through the link's relay, or not connected (`nil`), as
  `Sanctum.Link.path/2` answers it.
  """
  @spec path_words(String.t() | nil) :: String.t()
  def path_words("direct"), do: "Connected directly through the link."
  def path_words("relay"), do: "Connected through the link's relay."
  def path_words(_not_connected), do: "Not connected through the link now."

  defp name(%{source: "passkey"}), do: "Passkey"
  defp name(%{source: "install", code: code}), do: "CYFR app #{code}"
  defp name(client), do: client[:display_name] || "Paired device"

  # A passkey's row is written at its first sign-in here and never again
  # (`Arca.PairedClients.record_passkey/3`), so its time is that one's.
  defp added(%{source: "passkey"}), do: "First signed in here"
  defp added(%{source: "install"}), do: "Allowed"
  defp added(_client), do: "Paired"

  defp remove(%{source: "passkey"}), do: "Sign out this passkey"
  defp remove(_device), do: "Remove from this CYFR"

  # What signing a passkey out ends: its sessions here, never the key; and
  # what keeps a removed device out.
  defp scope(%{source: "passkey"}),
    do:
      "Signing it out ends its sessions at this CYFR. It stays a passkey of your account, " <>
        "and signing in with it again brings it back."

  defp scope(%{source: "install", standing: "removed"}),
    do:
      "Removed from this CYFR: this installation cannot connect through the link until " <>
        "you allow it again and then allow its request."

  defp scope(%{source: "install"}),
    do: "Connects to this CYFR through its link, from any network."

  defp scope(%{standing: "removed"}),
    do:
      "Removed from this CYFR: its key cannot connect here until you allow it again. " <>
        "Your passkey still signs you in here on that device."

  defp scope(_device), do: nil

  # What holds a key: a passkey's own platform, under the person's screen
  # lock, or what a protected device reports.
  defp holder(%{source: "passkey"}),
    do: "Signs in and confirms with your face, fingerprint or screen lock."

  defp holder(%{holder_kind: "chip"}),
    do: "Unlocks with a PIN; its key is sealed in this device's security chip."

  defp holder(%{holder_kind: "software"}),
    do: "Its key is encrypted on this device's disk."

  defp holder(_client), do: nil

  # What a protected device last reported of its disks: any volume it
  # keeps unencrypted is named, and a volume it could not determine is
  # never called encrypted.
  defp storage(%{storage: %{root: root, data: data}}) do
    unencrypted =
      for {name, "unencrypted"} <- [{"system disk", root}, {"CYFR data volume", data}], do: name

    cond do
      unencrypted != [] ->
        "This device keeps data unencrypted: whoever takes it reads what is on its " <>
          "#{Enum.join(unencrypted, " and its ")}, which " <>
          "#{if match?([_one], unencrypted), do: "is", else: "are"} not encrypted. Keep the " <>
          "device where only people you trust can reach it, or install its system again with " <>
          "disk encryption turned on."

      "unknown" in [root, data] ->
        "Whether this device's disks are encrypted could not be determined."

      true ->
        "This device's system and data disks are encrypted."
    end
  end

  defp storage(_client), do: nil

  defp storage_state(%{storage: %{root: root, data: data}}), do: "#{root} #{data}"

  @impl true
  def render(assigns) do
    ~H"""
    <.page title="Your devices" context={@context} loading={@loading}>
      <.devices
        keys={@keys}
        account_page={@account_page}
        clients={@clients}
        waiting={@waiting}
        install={@install}
        entry={@entry}
        shell={PrismWeb.DeviceUnlockController.shell?(@context)}
        administrator={@context.platform_admin}
        athanor_route={@athanor_route}
      />
    </.page>
    """
  end

  attr :keys, :any,
    required: true,
    doc: "`{:ok, keys}` or `{:error, sentence}`, as the lists below"

  attr :account_page, :string, default: nil
  attr :clients, :any, required: true
  attr :waiting, :any, required: true
  attr :install, :map, default: nil
  attr :entry, :string, default: nil
  attr :shell, :boolean, default: false
  attr :administrator, :boolean, default: false
  attr :athanor_route, :string, default: nil

  @doc "What the page shows of the three lists read: allowing a new one, what waits, and the rows."
  def devices(assigns) do
    assigns = assign(assigns, :rows, rows(listed(assigns.keys), listed(assigns.clients)))

    ~H"""
    <.card>
      <form
        id="pairing-install"
        phx-change="pairing_entry"
        phx-submit="pairing_install"
        class="space-y-2 text-sm"
        data-test="pairing-install"
      >
        <label for="pairing-install-entry" class="font-medium text-text-primary">
          Allow the CYFR app on another of your devices
        </label>
        <p class="text-xs text-gray-400" data-test="pairing-install-help">
          Paste the request the CYFR app shows on your new device, or type the
          16-character code beside it. This is for your own devices.<span :if={@administrator}>
            To let another person in, make an invitation link for them on the
            <.link
              navigate={PrismWeb.Focus.path(@athanor_route, "/settings/people")}
              class="underline"
            >People</.link> page.
          </span>
          Only installations on this list can connect to this
          CYFR through its link.
        </p>
        <div class="flex items-center gap-2">
          <input
            id="pairing-install-entry"
            type="text"
            name="entry"
            value={@entry}
            autocomplete="off"
            spellcheck="false"
            class="min-w-0 flex-1 rounded-lg border border-gray-700 bg-gray-800 px-3 py-1.5 font-mono text-sm text-text-primary"
            data-test="pairing-install-entry"
          />
          <.button type="submit" data-test="pairing-install-submit">Continue</.button>
        </div>
      </form>
      <div
        :if={@install}
        class="mt-4 space-y-2 rounded-lg border border-blue-800 p-3 text-sm"
        data-test="pairing-install-check"
      >
        <p>
          That code names one installation asking now. Its check is <span
            class="font-mono"
            data-test="pairing-install-check-value"
          >{@install.check}</span>.
          Allow it only if the CYFR app in front of you shows this same check.
        </p>
        <.button
          type="button"
          phx-click="pairing_approve"
          phx-value-request={@install.request}
          data-test="pairing-install-approve"
        >
          Allow this installation
        </.button>
      </div>
    </.card>

    <p :if={refusal(@waiting)} class="text-sm" role="alert" data-test="pairing-waiting-unread">
      {refusal(@waiting)}
    </p>
    <.card :for={passkey <- listed(@waiting)}>
      <div class="space-y-1 text-sm" data-test="pairing-waiting" data-ref={passkey.ref}>
        <p class="font-medium text-text-primary">A browser asks to add a passkey</p>
        <p>
          Its code is <span class="font-mono" data-test="pairing-waiting-code">{passkey.code}</span>.
          Approve it only if a browser in front of you shows this same code. If you did
          not ask for it, leave it: it is forgotten five minutes after it was asked,
          and nothing is added.
        </p>
        <p class="text-xs text-gray-400">Asked <.local_time at={passkey.asked_at} /></p>
        <a
          :if={@shell}
          href={PrismWeb.DeviceUnlockController.passkey_url(passkey.ref)}
          target="_blank"
          rel="noopener noreferrer"
          data-test="pairing-approve"
          class="inline-block rounded-lg bg-blue-600 px-4 py-2 text-sm font-medium text-white hover:bg-blue-500"
        >
          Approve
        </a>
        <p
          :if={!@shell}
          class="text-xs text-gray-300"
          data-test="pairing-approve-on-box"
        >
          Approve it in Settings, under Devices, in the CYFR app or on your CYFR box's screen.
        </p>
      </div>
    </.card>

    <.card>
      <section class="space-y-3" aria-label="Your devices and passkeys" data-test="devices">
        <p class="text-xs text-gray-400" data-test="devices-scope">
          Every key that can sign in as you, where each is signed in at this CYFR, and the CYFR
          apps you let in. Removing a device from this CYFR keeps its key out of this CYFR alone,
          until you allow it again: the key stays on your account, and a passkey on that device
          still signs you in here. Removing a key from your account ends it everywhere.
        </p>
        <p
          :for={sentence <- [refusal(@keys), refusal(@clients)]}
          :if={sentence}
          role="alert"
          class="text-sm"
          data-test="devices-unread"
        >
          {sentence}
        </p>
        <p
          :if={@rows == [] and is_nil(refusal(@keys)) and is_nil(refusal(@clients))}
          class="text-sm text-gray-300"
          data-test="devices-none"
        >
          No device or passkey yet.
        </p>
        <ul class="divide-y divide-gray-800 text-sm">
          <li
            :for={row <- @rows}
            class="space-y-2 py-3"
            data-test="device"
            data-kid={row.key && row.key.kid}
          >
            <div class="flex flex-wrap items-start justify-between gap-2">
              <p :if={row.key}>
                <span class="font-medium text-text-primary" data-test="device-name">
                  {key_title(row.key)}, added <.local_time at={row.key.added_at} />
                </span>
                <span class="font-mono text-gray-400">{row.key.code}</span>
              </p>
              <p :if={!row.key} class="font-medium text-text-primary" data-test="device-name">
                {name(hd(row.clients))}
              </p>
              <a
                :if={row.key && @account_page}
                href={@account_page}
                class="text-xs text-gray-400 underline hover:text-text-primary"
                data-test="device-account"
              >
                Remove from your account
              </a>
            </div>

            <.client :for={client <- row.clients} client={client} />

            <div :if={row.key}>
              <p :if={row.key.sessions == []} class="text-xs text-gray-500">No sessions here</p>
              <ul class="space-y-1">
                <li
                  :for={session <- row.key.sessions}
                  class="flex flex-col items-start justify-between gap-1 text-xs text-gray-400 @2xl:flex-row @2xl:items-center @2xl:gap-2"
                  data-test="session"
                  data-id={session.session_id}
                >
                  <span>
                    <span class="text-gray-200">{session_title(session)}</span>
                    <span :if={session.current} class="text-gray-200">(this session)</span>
                    · signed in <.local_time at={session.signed_in_at} /> · last seen
                    <.ago at={session.last_seen_at} />
                  </span>
                  <.button
                    :if={not (@shell and session.current)}
                    variant="ghost"
                    size="sm"
                    class="-ml-3 shrink-0 @2xl:-mr-3 @2xl:ml-0"
                    phx-click="session_end"
                    phx-value-id={session.session_id}
                    data-test="session-end"
                  >
                    Sign out
                  </.button>
                </li>
              </ul>
            </div>
          </li>
        </ul>
      </section>
    </.card>
    """
  end

  attr :client, :map, required: true

  # What this CYFR holds of a device: how it is unlocked, what it last
  # reported of its disks, how it is connected, and its one change here.
  defp client(assigns) do
    ~H"""
    <div
      class="flex flex-col items-start justify-between gap-1 text-xs text-gray-400 @2xl:flex-row @2xl:gap-2"
      data-test="pairing-client"
      data-client={@client.client_id}
    >
      <div class="space-y-0.5">
        <p :if={holder(@client)} data-test="pairing-holder">{holder(@client)}</p>
        <p
          :if={storage(@client)}
          data-test="pairing-storage"
          data-storage={storage_state(@client)}
        >
          {storage(@client)}
        </p>
        <p :if={scope(@client)} data-test="pairing-scope">{scope(@client)}</p>
        <p
          :if={@client.source == "install" and @client.standing != "removed"}
          data-test="pairing-path"
          data-path={@client[:path] || "none"}
        >
          {path_words(@client[:path])}
        </p>
        <p>
          {added(@client)}
          <.local_time at={@client.paired_at} /><span :if={
            is_binary(@client[:certificate_expires_at])
          }>; its certificate renews before <.local_time at={@client.certificate_expires_at} /></span>
        </p>
      </div>
      <.button
        :if={@client.standing == "removed"}
        type="button"
        variant="ghost"
        size="sm"
        class="-ml-3 shrink-0 @2xl:-mr-3 @2xl:ml-0"
        phx-click="pairing_allow_again"
        phx-value-client={@client.client_id}
        data-test="pairing-allow-again"
      >
        Allow again
      </.button>
      <.button
        :if={@client.standing != "removed"}
        type="button"
        variant="ghost"
        size="sm"
        class="-ml-3 shrink-0 @2xl:-mr-3 @2xl:ml-0"
        phx-click="pairing_remove"
        phx-value-client={@client.client_id}
        data-test="pairing-remove"
      >
        {remove(@client)}
      </.button>
    </div>
    """
  end
end
