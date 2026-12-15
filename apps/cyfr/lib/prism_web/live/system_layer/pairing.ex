# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.Pairing do
  @moduledoc """
  The pairing prompt's body, which only the system layer draws: the
  person's Devices, one list, in the athanor in focus (listed by
  `Sanctum.Pairing.list/1`): a protected device with what holds its key
  and what it last reported of its disks, a report a person reads and
  never a decision, and each passkey of their account that signed in here
  as **Passkey**. Each that stands has its control that removes it from
  this CYFR (`pairing.remove`): **Remove from this CYFR** for a device,
  which then stays out until **Allow again** (`pairing.allow_again`)
  beside it, and **Sign out this passkey** for a passkey. This CYFR owns
  only its own bindings, so the list names the two removals apart:
  removing from this CYFR leaves the key on the account, and removing the
  key from the account, at the account's own page that **Keys on your
  account** in Settings links to, ends it everywhere.

  A device comes here by its first connection (`Sanctum.DeviceUnlock`),
  once it is a key of the person's account. An installation of the CYFR
  app comes here only from this list, shown as **CYFR app** with its code
  and the path its connection takes now (`path_words/1`, the one place
  those words are kept):
  the person pastes the request the app shows (`pairing.approve`), or
  types its 16-character code, which is resolved once
  (`pairing.resolve`), and then allows the request it named after
  comparing the check shown here with the app's own screen. Removing an
  installation ends what came through it, and the link cuts it off at
  once.

  Above the list, each passkey a browser offered for the person's account
  (`pairing.waiting`, `Sanctum.SignIn.waiting/2`) asks to be added, with
  its short code. On a box's own screen, unlocked by its shell, Approve
  opens the shell's own page with the request's public ref alone: the
  shell reads the passkey from this CYFR itself, draws its code, asks for
  the PIN again and adds it with the box's key. Anywhere else the person
  is told to approve it in Your devices, in the CYFR app or on the box's
  screen, as the sign-in page tells them. Times show in the browser's own time
  zone, in the one form a person reads a time (`time[data-local]`, which
  the layer's script rewrites). A passkey's time is its first sign-in
  here, and says so.
  """

  use Phoenix.Component

  import PrismWeb.CoreComponents, only: [local_time: 1]

  attr :prompt_id, :string, required: true
  attr :pairing, :map, default: nil
  attr :myself, :any, required: true
  attr :button_class, :any, required: true
  attr :shell, :boolean, default: false
  # Only the administrator makes invitation links in Settings.
  attr :administrator, :boolean, default: false

  @doc """
  The passkeys waiting to be added, and the paired clients, each with its
  control that removes it from this CYFR, or allows a removed device
  again.
  """
  def devices(assigns) do
    assigns =
      assign(assigns,
        clients: clients(assigns.pairing),
        waiting: waiting(assigns.pairing),
        install: install(assigns.pairing),
        entry: entry(assigns.pairing)
      )

    ~H"""
    <section class="space-y-3" aria-label="Paired devices" data-test="pairing">
      <form
        id={"#{@prompt_id}-install"}
        phx-change="pairing_entry"
        phx-submit="pairing_install"
        phx-target={@myself}
        class="space-y-2 rounded-md border border-gray-700 p-3 text-sm"
        data-test="pairing-install"
      >
        <input type="hidden" name="prompt" value={@prompt_id} />
        <label for={"#{@prompt_id}-install-entry"} class="font-medium">
          Allow the CYFR app on another of your devices
        </label>
        <p class="text-xs text-gray-300" data-test="pairing-install-help">
          Paste the request the CYFR app shows on your new device, or type the
          16-character code beside it. This is for your own devices.<span :if={@administrator}>
            To let another person in, make an invitation link for them in Settings, under
            Invitation links.
          </span>
          Only installations on this list can connect to this
          CYFR through its link.
        </p>
        <input
          id={"#{@prompt_id}-install-entry"}
          type="text"
          name="entry"
          value={@entry}
          autocomplete="off"
          spellcheck="false"
          class="w-full rounded-md border border-gray-700 bg-gray-900 px-2 py-1 font-mono text-sm"
          data-test="pairing-install-entry"
        />
        <button type="submit" class={@button_class} data-test="pairing-install-submit">
          Continue
        </button>
      </form>
      <div
        :if={@install}
        class="space-y-2 rounded-md border border-gray-700 p-3 text-sm"
        data-test="pairing-install-check"
      >
        <p>
          That code names one installation asking now. Its check is <span
            class="font-mono"
            data-test="pairing-install-check-value"
          >{@install.check}</span>.
          Allow it only if the CYFR app in front of you shows this same check.
        </p>
        <button
          type="button"
          phx-click="pairing_approve"
          phx-target={@myself}
          phx-value-id={@prompt_id}
          phx-value-request={@install.request}
          data-test="pairing-install-approve"
          class={@button_class}
        >
          Allow this installation
        </button>
      </div>
      <%= case @waiting do %>
        <% {:ok, waiting} -> %>
          <div
            :for={passkey <- waiting}
            class="space-y-1 rounded-md border border-gray-700 p-3 text-sm"
            data-test="pairing-waiting"
            data-ref={passkey.ref}
          >
            <p class="font-medium">A browser asks to add a passkey</p>
            <p>
              Its code is <span class="font-mono" data-test="pairing-waiting-code">{passkey.code}</span>.
              Approve it only if a browser in front of you shows this same code. If you did
              not ask for it, leave it: it is forgotten five minutes after it was asked,
              and nothing is added.
            </p>
            <p class="text-xs text-gray-400">
              Asked <.local_time at={passkey.asked_at} />
            </p>
            <a
              :if={@shell}
              href={PrismWeb.DeviceUnlockController.passkey_url(passkey.ref)}
              target="_blank"
              rel="noopener noreferrer"
              data-test="pairing-approve"
              class={@button_class}
            >
              Approve
            </a>
            <p :if={!@shell} class="text-xs text-gray-300" data-test="pairing-approve-on-box">
              Approve it in Your devices, in the CYFR app or on your CYFR box's screen.
            </p>
          </div>
        <% {:error, sentence} -> %>
          <p class="text-sm" role="alert" data-test="pairing-waiting-unread">{sentence}</p>
        <% :unread -> %>
      <% end %>
      <%= case @clients do %>
        <% {:ok, []} -> %>
          <p class="text-sm text-gray-300" data-test="pairing-none">No device is paired yet.</p>
        <% {:ok, clients} -> %>
          <p class="text-xs text-gray-300" data-test="pairing-account">
            Removing a device from this CYFR keeps that device's key out of this CYFR alone,
            until you allow it again. It signs no one out of your account: the key stays on
            it, and on that device your passkey still signs you in here. A device that was
            offline is first told this CYFR no longer takes it, and at its next unlock that
            it was removed here. Removing its key from your account ends it everywhere: Keys
            on your account, in Settings, links to your account page, where you do that.
          </p>
          <ul class="divide-y divide-gray-800 text-sm" data-test="pairing-clients">
            <li
              :for={client <- clients}
              class="flex items-center justify-between gap-2 py-2"
              data-test="pairing-client"
              data-client={client.client_id}
            >
              <div>
                <p class="font-medium" data-test="pairing-client-name">
                  {name(client)}
                </p>
                <p :if={holder(client)} class="text-xs text-gray-300" data-test="pairing-holder">
                  {holder(client)}
                </p>
                <p
                  :if={storage(client)}
                  class="text-xs text-gray-300"
                  data-test="pairing-storage"
                  data-storage={storage_state(client)}
                >
                  {storage(client)}
                </p>
                <p :if={scope(client)} class="text-xs text-gray-300" data-test="pairing-scope">
                  {scope(client)}
                </p>
                <p
                  :if={client.source == "install" and client.standing != "removed"}
                  class="text-xs text-gray-300"
                  data-test="pairing-path"
                  data-path={client[:path] || "none"}
                >
                  {path_words(client[:path])}
                </p>
                <p class="text-xs text-gray-400">
                  {added(client)}
                  <.local_time at={client.paired_at} /><span :if={
                    is_binary(client[:certificate_expires_at])
                  }>; its certificate renews before <.local_time at={client.certificate_expires_at} /></span>
                </p>
              </div>
              <button
                :if={client.standing == "removed"}
                type="button"
                phx-click="pairing_allow_again"
                phx-target={@myself}
                phx-value-id={@prompt_id}
                phx-value-client={client.client_id}
                data-test="pairing-allow-again"
                class={@button_class}
              >
                Allow again
              </button>
              <button
                :if={client.standing != "removed"}
                type="button"
                phx-click="pairing_remove"
                phx-target={@myself}
                phx-value-id={@prompt_id}
                phx-value-client={client.client_id}
                data-test="pairing-remove"
                class={@button_class}
              >
                {remove(client)}
              </button>
            </li>
          </ul>
        <% {:error, sentence} -> %>
          <p class="text-sm" role="alert" data-test="pairing-unread">{sentence}</p>
        <% :unread -> %>
          <p class="text-sm text-gray-300" data-test="pairing-reading">Reading your devices.</p>
      <% end %>
    </section>
    """
  end

  defp clients(%{clients: clients}), do: clients
  defp clients(_pairing), do: {:ok, []}

  defp waiting(%{waiting: waiting}), do: waiting
  defp waiting(_pairing), do: {:ok, []}

  defp install(%{install: %{request: _, check: _} = install}), do: install
  defp install(_pairing), do: nil

  # What is typed and not yet allowed: kept as the list is read again.
  defp entry(%{entry: entry}), do: entry
  defp entry(_pairing), do: nil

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
    do: "Unlocks with a passphrase; its key is encrypted on this device's disk."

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
end
