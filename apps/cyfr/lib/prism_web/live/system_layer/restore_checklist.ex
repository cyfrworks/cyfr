# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.RestoreChecklist do
  @moduledoc """
  The restore checklist, which only the system layer draws, for a person
  whose home was restored from a backup: what the declared restore
  (`ARCHITECTURE.md` §6.9) suspended or asks for again, as
  `Sanctum.Pairing.restore_checklist/1` lists it.

    * API keys and webhooks to re-enable, each under a fresh
      confirmation.
    * Vault entries to rotate at their destination and enter again: those
      of the person's athanor.
    * For a platform administrator, once above them, that people blocked
      or removed after the backup are in again, with the way to People,
      until they put it away (`restore_people_put_away`).

  Each re-enable is the operation `key.reenable` or `webhook.reenable`
  (`request/4`). The layer dispatches it as its own sensitive change,
  under the confirmation prompt the operation's `confirmation_required`
  signal opens. A key or webhook is re-enabled from a page focused on its
  own athanor, since each is scoped to it.

  The checklist holds nothing secret: names, labels, a key's display
  prefix and ids.

  Over the desktop it floats in a corner; in Settings' window it stands in
  the page's own flow, at its foot, so it covers no control of the page.
  Folded, it stays folded on the next page until what it lists changes or
  the person opens it (`js/hooks/restore_fold.js`, keyed by `fold_key/1`).
  """

  use Phoenix.Component

  # Each operation: the argument naming
  # the item, and the checklist's list of such items.
  @operations %{
    "key.reenable" => {"key_id", :api_keys},
    "webhook.reenable" => {"webhook_id", :webhooks}
  }

  @lists [:api_keys, :webhooks, :vault_entries]

  @doc "The two re-enable operations the checklist offers."
  @spec operations() :: [String.t()]
  def operations, do: @operations |> Map.keys() |> Enum.sort()

  @doc """
  The call that re-enables the item `id` under `operation`, from a page
  focused on `athanor_id`: `{:ok, operation, args}` when `checklist` lists the
  item and this page reaches it (from its own athanor), else `:error`. A
  click for an item no longer listed, or held in another athanor,
  dispatches nothing.
  """
  @spec request(map() | nil, String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t(), map()} | :error
  def request(%{} = checklist, operation, id, athanor_id) when is_binary(id) do
    with {:ok, {arg, list}} <- Map.fetch(@operations, operation),
         %{} = item <- Enum.find(Map.get(checklist, list, []), &(&1.id == id)),
         true <- here?(item, athanor_id) do
      {:ok, operation, %{arg => id}}
    else
      _not_here -> :error
    end
  end

  def request(_checklist, _operation, _id, _athanor_id), do: :error

  @doc "What the layer says once `operation` re-enabled its item."
  @spec reenabled(String.t()) :: String.t()
  def reenabled("key.reenable"), do: "The API key is re-enabled."
  def reenabled("webhook.reenable"), do: "The webhook is re-enabled."

  @doc """
  What the layer says once `operation` found its item running already: it
  was re-enabled on another screen meanwhile, and its row goes.
  """
  @spec done_already(String.t()) :: String.t()
  def done_already("key.reenable"), do: "That API key was re-enabled already."
  def done_already("webhook.reenable"), do: "That webhook was re-enabled already."

  @doc """
  The athanors the checklist's items sit in, each once, which the layer
  reads to link to where an item is re-enabled or rotated.
  """
  @spec athanor_ids(map()) :: [String.t()]
  def athanor_ids(%{} = checklist) do
    @lists
    |> Enum.flat_map(&Map.get(checklist, &1, []))
    |> Enum.map(&Map.get(&1, :athanor_id))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  # An item is reached only from its own athanor.
  defp here?(%{athanor_id: athanor_id}, focus), do: is_binary(focus) and athanor_id == focus

  attr :id, :string, required: true
  attr :checklist, :map, required: true
  attr :places, :map, required: true, doc: "athanor id => %{route, name}"
  attr :athanor_id, :string, default: nil, doc: "the athanor this page is focused on"
  attr :notice, :string, default: nil
  attr :error, :string, default: nil
  attr :myself, :any, required: true
  attr :button_class, :any, required: true

  # What the checklist lists, named for its fold (`js/hooks/restore_fold.js`):
  # a list that changes is another key, and opens again.
  defp fold_key(checklist) do
    listed =
      Enum.flat_map(@lists, fn list -> Enum.map(Map.get(checklist, list, []), & &1.id) end)

    [to_string(checklist[:people]) | Enum.sort(listed)]
    |> Enum.join(" ")
    |> Prima.Digest.sha256_hex()
    |> binary_part(0, 16)
  end

  @doc "The checklist, drawn while it lists anything."
  def checklist(assigns) do
    checklist = assigns.checklist

    assigns =
      assign(assigns,
        credentials:
          Enum.map(checklist.api_keys, &{"key.reenable", &1}) ++
            Enum.map(checklist.webhooks, &{"webhook.reenable", &1}),
        fold_key: fold_key(checklist)
      )

    ~H"""
    <section
      id={@id}
      data-test="restore-checklist"
      aria-labelledby={"#{@id}-title"}
      class={
        [
          "fixed bottom-[var(--canvas-foot)] right-4 z-40 max-h-[70vh] w-full max-w-md overflow-y-auto rounded-2xl bg-surface-raised p-5 text-note text-text-primary shadow-xl",
          # In Settings' window it stands in the page's own flow, at its foot,
          # so it covers no control of the page at any width.
          "in-[.settings-overlay]:static in-[.settings-overlay]:mx-auto in-[.settings-overlay]:mt-6 in-[.settings-overlay]:max-h-none in-[.settings-overlay]:max-w-5xl in-[.settings-overlay]:shadow-none"
        ]
      }
    >
      <details
        id={"#{@id}-details"}
        open
        phx-hook="RestoreFold"
        data-fold-key={@fold_key}
        phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}
        class="space-y-3"
      >
        <summary class="cursor-pointer">
          <h2 id={"#{@id}-title"} class="inline text-heading font-bold">
            This CYFR was restored from a backup
          </h2>
        </summary>

        <div class="mt-3 space-y-3">
          <p>
            Your chats, pages and files are as they were when the backup was made, and anything done after that is gone. Files kept in an S3 bucket are not in a backup: they stay as they are now.
          </p>
          <p class="text-text-secondary">
            You were signed out. Every Always you gave is gone, so CYFR asks you again. What you shared is no longer shared, and invitation links made before no longer work. A run that was going when the backup was made has ended; start it again.
          </p>
          <p class="text-text-secondary">What is listed here does not work until you act on it.</p>

          <p :if={@notice} role="status" data-test="restore-checklist-notice">{@notice}</p>
          <p
            :if={@error}
            role="alert"
            data-test="restore-checklist-error"
            class="rounded-lg bg-error-surface px-4 py-3 text-status-error"
          >
            <span class="font-semibold">Not done:</span> {@error}
          </p>

          <section
            :if={@checklist[:people]}
            class="space-y-2 rounded-lg bg-warning-surface px-4 py-3"
            data-test="restore-checklist-people"
          >
            <p>People blocked or removed after this backup are in again. Look through People.</p>
            <div class="flex flex-wrap items-center gap-3">
              <.link
                :if={@places[@athanor_id]}
                navigate={PrismWeb.Focus.path(@places[@athanor_id].route, "/settings/people")}
                class="text-text-primary underline"
              >
                Open People
              </.link>
              <button
                type="button"
                phx-click="restore_people_put_away"
                phx-target={@myself}
                phx-value-id={@checklist[:people]}
                data-test="restore-people-put-away"
                class={@button_class}
              >
                Put away
              </button>
            </div>
          </section>

          <section :if={@credentials != []} aria-labelledby={"#{@id}-credentials"} class="space-y-1">
            <h3 id={"#{@id}-credentials"} class="font-semibold">
              API keys and webhooks to re-enable
            </h3>
            <ul class="divide-y divide-border-default">
              <.reenable
                :for={{operation, item} <- @credentials}
                operation={operation}
                item={item}
                athanor_id={@athanor_id}
                places={@places}
                myself={@myself}
                button_class={@button_class}
              />
            </ul>
          </section>

          <section
            :if={@checklist.vault_entries != []}
            aria-labelledby={"#{@id}-entries"}
            class="space-y-1"
          >
            <h3 id={"#{@id}-entries"} class="font-semibold">Credentials to rotate and enter again</h3>
            <p class="text-text-secondary">
              The backup's copy of each may be known: rotate it where it came from, then enter the new value. Until then, nothing uses it.
            </p>
            <ul class="divide-y divide-border-default">
              <li
                :for={entry <- @checklist.vault_entries}
                class="space-y-1 py-2"
                data-test="restore-checklist-entry"
                data-kind="vault"
                data-id={entry.id}
              >
                <p class="font-semibold">{entry.name}</p>
                <p class="text-label text-text-secondary">
                  A vault entry{in_place(@places, entry.athanor_id)}.
                </p>
                <.link
                  :if={@places[entry.athanor_id]}
                  navigate={PrismWeb.Focus.path(@places[entry.athanor_id].route, "/vault")}
                  class="text-text-primary underline"
                >
                  Open the vault
                </.link>
              </li>
            </ul>
          </section>
        </div>
      </details>
    </section>
    """
  end

  attr :operation, :string, required: true
  attr :item, :map, required: true
  attr :athanor_id, :string, default: nil
  attr :places, :map, required: true
  attr :myself, :any, required: true
  attr :button_class, :any, required: true

  # One suspended item: its control where this page reaches it, else
  # where it is re-enabled from.
  defp reenable(assigns) do
    item = assigns.item

    assigns =
      assign(assigns,
        here: here?(item, assigns.athanor_id),
        name: name(assigns.operation, item),
        detail: detail(assigns.operation, item, assigns.places)
      )

    ~H"""
    <li
      class="flex items-center justify-between gap-2 py-2"
      data-test="restore-checklist-item"
      data-operation={@operation}
      data-id={@item.id}
    >
      <div>
        <p class="font-semibold">{@name}</p>
        <p :if={@detail} class="text-label text-text-secondary">{@detail}</p>
      </div>
      <button
        :if={@here}
        type="button"
        phx-click="restore_reenable"
        phx-target={@myself}
        phx-value-operation={@operation}
        phx-value-id={@item.id}
        data-test="restore-reenable"
        data-operation={@operation}
        data-id={@item.id}
        class={@button_class}
      >
        Re-enable
      </button>
      <span :if={not @here} class="shrink-0 text-label text-text-secondary">
        Re-enable it from its own athanor.
      </span>
    </li>
    """
  end

  defp name("key.reenable", item), do: present(item.name) || "An API key"
  defp name("webhook.reenable", item), do: present(item.name) || "A webhook"

  defp detail("key.reenable", item, places) do
    prefix = if present(item.prefix), do: ", beginning #{item.prefix}", else: ""
    "An API key#{prefix}" <> in_place(places, item.athanor_id)
  end

  defp detail("webhook.reenable", item, places),
    do: "A webhook" <> in_place(places, item.athanor_id)

  defp in_place(places, athanor_id) do
    case Map.get(places, athanor_id) do
      %{name: name} -> ", in #{name}"
      nil -> ""
    end
  end

  defp present(text) when is_binary(text) and text != "", do: text
  defp present(_text), do: nil
end
