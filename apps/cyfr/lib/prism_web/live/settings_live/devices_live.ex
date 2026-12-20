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

  The session the page stands on comes first, marked **this browser**.
  A way to leave says which it is beside it, whole before the press:
  everything it ends here, what it leaves and what brings it back. A session's
  **Sign out** ends that one (`session.end`, which asks nothing first; the
  app's own session has none, since signing out there is the app's).
  **Sign out this passkey here** ends a passkey's sign-ins here, and
  **Remove from this CYFR** (`pairing.remove`) keeps a device out of this
  CYFR alone until **Allow again** (`pairing.allow_again`); each change of
  a client asks a fresh confirmation through the page's system layer.
  **Remove from your account**, set apart, goes to the account service's
  own page, which alone ends a key everywhere. What only identifies or
  dates a row, its code, when it was added and how its key is held, is
  under its Details; a device that keeps data unencrypted says so in
  plain sight.

  A press is answered where it was made: a code not entered or refused
  under its field, an act refused in its row (`row_answer/1`), and a
  session signed out by leaving the list.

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

  @no_code "Enter the code first."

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
     |> assign(:entry, nil)
     # Why the code typed was refused, under its field, until it changes;
     # and what the last press on a row answered, `%{at: {:client | :session,
     # id}, kind: :refused, lines: [words]}`, until the next press.
     |> assign(:entry_refusal, nil)
     |> assign(:answer, nil)}
  end

  @impl true
  # An installation of the CYFR app allowed onto the device list: a pasted
  # request is approved as it is; a typed code is resolved once, and the
  # person approves the request it named after comparing its check
  # (`Sanctum.Pairing.resolve/2`).
  def handle_event("pairing_install", %{"entry" => entry}, socket) when is_binary(entry) do
    socket = pressed(socket)

    cond do
      String.trim(entry) == "" ->
        {:noreply, socket |> assign(:install, nil) |> assign(:entry_refusal, @no_code)}

      match?({:ok, _peer}, Sanctum.Link.request_key(entry)) ->
        {:noreply, change(socket, "approve", %{"request" => String.trim(entry)})}

      true ->
        case call_tool(socket, "pairing.resolve", %{"code" => entry}) do
          {:ok, %{request: request, check: check}} ->
            {:noreply, assign(socket, :install, %{request: request, check: check})}

          {:error, reason} ->
            {:noreply,
             socket |> assign(:install, nil) |> assign(:entry_refusal, error_message(reason))}
        end
    end
  end

  # Read as it is typed, so a list read again under it keeps it; what was
  # refused of it is no longer said once it changes.
  def handle_event("pairing_entry", %{"entry" => entry}, socket) when is_binary(entry),
    do: {:noreply, assign(socket, entry: entry, entry_refusal: nil)}

  def handle_event("pairing_approve", %{"request" => request}, socket) when is_binary(request),
    do: {:noreply, socket |> pressed() |> change("approve", %{"request" => request})}

  def handle_event("pairing_remove", %{"client" => id}, socket) when is_binary(id),
    do: {:noreply, socket |> pressed() |> change("remove", %{"client_id" => id})}

  def handle_event("pairing_allow_again", %{"client" => id}, socket) when is_binary(id),
    do: {:noreply, socket |> pressed() |> change("allow_again", %{"client_id" => id})}

  # One session of the person's own, signed out at once; the one this page
  # stands on included, after which the page's guard lets it go. It leaves
  # the list, which is the answer; a refusal is said in its row.
  def handle_event("session_end", %{"id" => id}, socket) do
    socket = pressed(socket)

    case call_tool(socket, "session.end", %{"session_id" => id}) do
      {:ok, _ended} ->
        {:noreply, load_keys(socket)}

      {:error, reason} ->
        {:noreply,
         row_refused(socket, {:session, id}, "Not signed out: #{error_message(reason)}")}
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
        refused(socket, args, error_message(reason))
    end
  end

  # A new press: what the last one answered is no longer news.
  defp pressed(socket), do: assign(socket, answer: nil, entry_refusal: nil)

  # A refused change is said where it was pressed: of a client, in its
  # row; of a request to allow, under the field that named it.
  defp refused(socket, %{"client_id" => id}, words), do: row_refused(socket, {:client, id}, words)
  defp refused(socket, _request, words), do: assign(socket, :entry_refusal, words)

  # Of a row no longer listed it is a notice, there being no row to say it
  # in.
  defp row_refused(socket, at, words) do
    if listed?(socket.assigns, at),
      do: assign(socket, :answer, %{at: at, kind: :refused, lines: [words]}),
      else: put_flash(socket, :error, words)
  end

  defp listed?(assigns, {:client, id}),
    do: Enum.any?(listed(assigns.clients), &(&1.client_id == id))

  defp listed?(assigns, {:session, id}) do
    Enum.any?(listed(assigns.keys), fn key ->
      Enum.any?(key.sessions, &(&1.session_id == id))
    end)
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

    keys = keys |> Enum.map(&here_first/1) |> Enum.sort_by(&(not here?(&1)))

    Enum.map(keys, &%{key: &1, clients: Map.get(of, &1.kid, [])}) ++
      Enum.map(others ++ installs, &%{key: nil, clients: [&1]})
  end

  # The session the page stands on comes first: its key before the others,
  # and it before its key's other sessions.
  defp here?(key), do: Enum.any?(key.sessions, & &1.current)
  defp here_first(key), do: %{key | sessions: Enum.sort_by(key.sessions, &(not &1.current))}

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

  # A session's Sign out names what it signs out: this browser, or the
  # other by its name.
  defp sign_out(%{current: true}), do: "Sign out this browser"

  defp sign_out(%{browser: browser} = session) when is_binary(browser),
    do: "Sign out #{session_title(session)}"

  defp sign_out(%{system: system} = session) when is_binary(system),
    do: "Sign out #{session_title(session)}"

  defp sign_out(_session), do: "Sign out"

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

  defp remove(%{source: "passkey"}), do: "Sign out this passkey here"
  defp remove(_device), do: "Remove from this CYFR"

  # What stands beside a client's act, whole before the press: everything
  # the act ends here (`Arca.PairedClients.remove/2` and `revoke/2`), what
  # it leaves, and what brings it back; of one removed, what keeps it out
  # and what allowing it again does not restore
  # (`Arca.PairedClients.allow_again/4`). The page is not told which
  # devices an installation alone connects, so that part is said as a
  # condition.
  defp scope(%{source: "install", standing: "removed"}),
    do:
      "Removed from this CYFR: this installation cannot connect until you allow it " <>
        "again and then allow its request. That brings back none of the sign-ins or " <>
        "certificates that ended with it."

  defp scope(%{standing: "removed"}),
    do:
      "Removed from this CYFR: this device cannot connect here until you allow it again. " <>
        "It is then paired anew, and none of its earlier connections come back. " <>
        "Your passkey still signs you in here on it."

  defp scope(%{source: "passkey"}),
    do:
      "Ends its sign-ins at this CYFR. It stays a passkey of your account, and signing in " <>
        "with it again brings it back."

  defp scope(%{source: "install"}),
    do:
      "Ends the sign-ins made through this installation and the certificates it gave your " <>
        "devices, and keeps it out of this CYFR until you allow it again. A device that " <>
        "connects only through it is removed with it."

  defp scope(_device),
    do:
      "Ends this device's sign-ins and certificates at this CYFR, through every " <>
        "installation, and keeps it out until you allow it again. A passkey made on this " <>
        "device still signs you in here."

  # How an installation reaches this CYFR, among its details.
  defp reach(%{source: "install"}),
    do: "Connects to this CYFR through its link, from any network."

  defp reach(_client), do: nil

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

  # A device that keeps data unencrypted is told in plain sight; what else
  # it reported of its disks is among its details.
  defp unencrypted?(%{storage: %{root: root, data: data}}), do: "unencrypted" in [root, data]
  defp unencrypted?(_client), do: false

  # A row's Details by an id of its own: its key's, or its one client's.
  defp details_id(%{key: %{kid: kid}}), do: "device-details-" <> slug(kid)
  defp details_id(%{clients: [%{client_id: id} | _]}), do: "device-details-" <> slug(id)

  defp slug(id), do: String.replace(id, ~r/[^A-Za-z0-9_-]/, "-")

  # What a key is to its person: a passkey, or a device.
  defp key_word(%{kind: "passkey"}), do: "passkey"
  defp key_word(_device), do: "device"

  defp answered?(%{at: at}, at), do: true
  defp answered?(_answer, _at), do: false

  defp storage_state(%{storage: %{root: root, data: data}}), do: "#{root} #{data}"

  @impl true
  def render(assigns) do
    ~H"""
    <.page
      title="Your devices"
      explain="The devices and passkeys that sign in as you, and where each is signed in here."
      context={@context}
      loading={@loading}
    >
      <.devices
        keys={@keys}
        account_page={@account_page}
        clients={@clients}
        waiting={@waiting}
        install={@install}
        entry={@entry}
        entry_refusal={@entry_refusal}
        answer={@answer}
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
  attr :entry_refusal, :string, default: nil
  attr :answer, :map, default: nil
  attr :shell, :boolean, default: false
  attr :administrator, :boolean, default: false
  attr :athanor_route, :string, default: nil

  @doc "What the page shows of the three lists read: allowing a new one, what waits, and the rows."
  def devices(assigns) do
    assigns = assign(assigns, :rows, rows(listed(assigns.keys), listed(assigns.clients)))

    ~H"""
    <.part
      id="devices-allow"
      title="Allow the CYFR app on another of your devices"
      explain="Paste the request the CYFR app shows on your new device, or type the 16-character code beside it."
    >
      <form
        id="pairing-install"
        phx-change="pairing_entry"
        phx-submit="pairing_install"
        class="space-y-3"
        data-test="pairing-install"
      >
        <.form_field label="Request or code" for="pairing-install-entry" refusal={@entry_refusal}>
          <div class="flex items-center gap-2">
            <input
              id="pairing-install-entry"
              type="text"
              name="entry"
              value={@entry}
              autocomplete="off"
              spellcheck="false"
              aria-describedby="pairing-install-entry-refusal"
              class={["min-w-0 flex-1 font-mono", field_class()]}
              data-test="pairing-install-entry"
            />
            <.button type="submit" phx-disable-with="Checking…" data-test="pairing-install-submit">
              Continue
            </.button>
          </div>
        </.form_field>
        <p class="max-w-prose-line text-note text-text-muted" data-test="pairing-install-help">
          This is for your own devices.<span :if={@administrator}>
            To let another person in, make an invitation link for them on the
            <.link
              navigate={PrismWeb.Focus.path(@athanor_route, "/settings/people")}
              class="underline"
            >People</.link> page.
          </span>
        </p>
      </form>
      <div
        :if={@install}
        class="mt-4 space-y-3 rounded-lg border border-border-focus p-3 text-read text-text-primary"
        data-test="pairing-install-check"
      >
        <p class="max-w-prose-line">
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
    </.part>

    <div :if={refusal(@waiting)} data-test="pairing-waiting-unread">
      <.field_refusal>{refusal(@waiting)}</.field_refusal>
    </div>
    <.card :for={passkey <- listed(@waiting)}>
      <div
        class="space-y-2 text-read text-text-secondary"
        data-test="pairing-waiting"
        data-ref={passkey.ref}
      >
        <p class="font-medium text-text-primary">A browser asks to add a passkey</p>
        <p class="max-w-prose-line">
          Its code is <span class="font-mono" data-test="pairing-waiting-code">{passkey.code}</span>.
          Approve it only if a browser in front of you shows this same code. If you did
          not ask for it, leave it: it is forgotten five minutes after it was asked,
          and nothing is added.
        </p>
        <p class="text-note text-text-muted">Asked <.local_time at={passkey.asked_at} /></p>
        <a
          :if={@shell}
          href={PrismWeb.DeviceUnlockController.passkey_url(passkey.ref)}
          target="_blank"
          rel="noopener noreferrer"
          data-test="pairing-approve"
          class={button_class("primary")}
        >
          Approve
        </a>
        <p :if={!@shell} class="text-note text-text-secondary" data-test="pairing-approve-on-box">
          Approve it in Settings, under Devices, in the CYFR app or on your CYFR box's screen.
        </p>
      </div>
    </.card>

    <%!-- What the list is for, what an installation is where the word
         first stands, and why one computer can have two rows. --%>
    <.part
      id="devices-list"
      title="Your devices and passkeys"
      explain="Only installations on this list can connect to this CYFR through its link; an installation is the CYFR app on one device. A computer can stand here twice, once for its own key and once for the CYFR app installed on it, each with its own Remove."
    >
      <section class="space-y-3" aria-label="Your devices and passkeys" data-test="devices">
        <div
          :for={sentence <- [refusal(@keys), refusal(@clients)]}
          :if={sentence}
          data-test="devices-unread"
        >
          <.field_refusal>{sentence}</.field_refusal>
        </div>
        <p
          :if={@rows == [] and is_nil(refusal(@keys)) and is_nil(refusal(@clients))}
          class="text-read text-text-secondary"
          data-test="devices-none"
        >
          No device or passkey yet.
        </p>
        <ul class="divide-y divide-border-default">
          <li
            :for={row <- @rows}
            class="space-y-3 py-4 first:pt-0 last:pb-0"
            data-test="device"
            data-kid={row.key && row.key.kid}
          >
            <p class="text-read font-medium text-text-primary" data-test="device-name">
              {if row.key, do: key_title(row.key), else: name(hd(row.clients))}
            </p>

            <div :if={row.key} class="space-y-2" data-test="sessions">
              <p :if={row.key.sessions == []} class="text-note text-text-muted">
                Not signed in here now.
              </p>
              <ul class="space-y-2">
                <li
                  :for={session <- row.key.sessions}
                  class="space-y-1"
                  data-test="session"
                  data-id={session.session_id}
                >
                  <div class="flex flex-col items-start justify-between gap-1 @2xl:flex-row @2xl:items-center @2xl:gap-3">
                    <span class="text-note text-text-secondary">
                      <%!-- The app's own session (unlocked by its shell) is
                            the app's, which records no browser. --%>
                      <span class="text-read text-text-primary">
                        {if @shell and session.current,
                          do: "The CYFR app",
                          else: session_title(session)}
                      </span>
                      <span :if={session.current} class="text-text-primary" data-test="session-here">
                        · {if @shell, do: "this app", else: "this browser"}
                      </span>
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
                      {sign_out(session)}
                    </.button>
                  </div>
                  <.row_answer
                    :if={answered?(@answer, {:session, session.session_id})}
                    answer={@answer}
                  />
                </li>
              </ul>
              <p
                :if={row.key.sessions != []}
                class="max-w-prose-line text-note text-text-muted"
                data-test="session-scope"
              >
                Signing out ends that sign-in here. Signing in again brings it back.
              </p>
            </div>

            <.client :for={client <- row.clients} client={client} answer={@answer} />

            <.details_fold id={details_id(row)}>
              <div class="space-y-1" data-test="device-details">
                <p :if={row.key} data-test="device-added">
                  Added <.local_time at={row.key.added_at} />
                </p>
                <p :if={row.key}>
                  Its code: <span class="font-mono" data-test="device-code">{row.key.code}</span>
                </p>
                <.client_details :for={client <- row.clients} client={client} />
              </div>
            </.details_fold>

            <%!-- The one way that ends it everywhere, apart from this CYFR's own. --%>
            <p
              :if={row.key && @account_page}
              class="max-w-prose-line border-t border-border-default pt-3 text-note text-text-muted"
              data-test="device-everywhere"
            >
              <a
                href={@account_page}
                class="text-status-error underline hover:text-text-primary"
                data-test="device-account"
              >Remove from your account</a>
              ends this {key_word(row.key)} everywhere, on your account's own page.
            </p>
          </li>
        </ul>
      </section>
    </.part>
    """
  end

  attr :client, :map, required: true
  attr :answer, :map, default: nil

  # What this CYFR holds of a device: its one change here with what that
  # ends, how it is connected, and a warning of its disks.
  defp client(assigns) do
    ~H"""
    <div class="space-y-1" data-test="pairing-client" data-client={@client.client_id}>
      <div class="flex flex-col items-start justify-between gap-1 @2xl:flex-row @2xl:gap-3">
        <div class="space-y-1 text-note text-text-secondary">
          <p
            :if={unencrypted?(@client)}
            class="max-w-prose-line text-status-warning"
            data-test="pairing-storage"
            data-storage={storage_state(@client)}
          >
            {storage(@client)}
          </p>
          <p
            :if={@client.source == "install" and @client.standing != "removed"}
            data-test="pairing-path"
            data-path={@client[:path] || "none"}
          >
            {path_words(@client[:path])}
          </p>
          <p class="max-w-prose-line text-text-muted" data-test="pairing-scope">{scope(@client)}</p>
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
      <.row_answer :if={answered?(@answer, {:client, @client.client_id})} answer={@answer} />
    </div>
    """
  end

  attr :client, :map, required: true

  # What only identifies or dates a client: how its key is held, what it
  # reported of its disks when that is no warning, how it reaches this
  # CYFR, and since when.
  defp client_details(assigns) do
    ~H"""
    <div class="space-y-1" data-details-of={@client.client_id}>
      <p :if={holder(@client)} data-test="pairing-holder">{holder(@client)}</p>
      <p
        :if={storage(@client) && !unencrypted?(@client)}
        data-test="pairing-storage"
        data-storage={storage_state(@client)}
      >
        {storage(@client)}
      </p>
      <p :if={reach(@client)} data-test="pairing-reach">{reach(@client)}</p>
      <p data-test="pairing-added">
        {added(@client)}
        <.local_time at={@client.paired_at} /><span :if={is_binary(@client[:certificate_expires_at])}>; its certificate renews before
        <.local_time at={@client.certificate_expires_at} /></span>
      </p>
    </div>
    """
  end
end
