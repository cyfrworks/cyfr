# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.RestoreComponent do
  @moduledoc """
  System prompt and reset, the last section of Aqua's page: the soul's
  prompt, whose editor the roster holds (`PrismWeb.AquaLive.AgentsComponent`),
  and the way back to the files the server brought. Two
  restores, two confirms — the first reverts edited copies of what ships
  and keeps what the athanor made (`aqua.reset` with `all` false); the
  second also deletes every crew member the athanor made (`all` true).
  Neither touches the packs of scrolls, which are kept on the Scrolls
  group. Each is asked in the owner's sentence of what it would lose
  (`ask_reset/3`), and shows what the owner answers it took.
  Either changes what the roster shows, so the page is asked to read it
  again (`{:refresh, :agents}`).
  """

  use PrismWeb, :live_component

  import PrismWeb.AquaLive.Section

  @impl true
  def mount(socket),
    do: {:ok, assign(socket, reset_result: nil, loaded: false, soul: nil, prompt_said: nil)}

  @impl true
  # The ask card's yes (`PrismWeb.SystemLayer.ask/3`): the act it named.
  def update(%{asked: {event, params}}, socket) do
    {:noreply, socket} = handle_event(event, params, socket)
    {:ok, socket}
  end

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("dismiss_flash", _params, socket), do: {:noreply, clear_flash(socket)}

  # Two restores, each asked first: the first reverts edited copies of what
  # ships and keeps what the athanor made; the second also deletes every
  # crew member the athanor made, so Aqua's own files, its rules file among
  # them, are exactly the shipped set again. The tool answers what it reverted and what it kept, and
  # the page shows both lists rather than a bare "done".
  def handle_event("ask_restore_shipped", _params, socket) do
    {:noreply,
     ask_reset(socket, %{"all" => false},
       title: "Reset Aqua's files?",
       label: "Reset",
       event: "restore_shipped",
       failed: &put_flash(&1, :error, &2)
     )}
  end

  def handle_event("ask_restore_all", _params, socket) do
    {:noreply,
     ask_reset(socket, %{"all" => true},
       title: "Reset Aqua and delete your crew?",
       label: "Reset and delete",
       event: "restore_all",
       failed: &put_flash(&1, :error, &2)
     )}
  end

  def handle_event("restore_shipped", params, socket),
    do: CyfrWeb.ContextGuard.guard(socket, fn socket -> restore(socket, false, params) end)

  def handle_event("restore_all", params, socket),
    do: CyfrWeb.ContextGuard.guard(socket, fn socket -> restore(socket, true, params) end)

  def handle_event("restore_dismiss", _params, socket),
    do: {:noreply, assign(socket, :reset_result, nil)}

  # The press carries what its card showed (`shown`): a reset whose files
  # changed since is refused by its owner with nothing taken.
  defp restore(socket, all?, params) do
    args = %{"all" => all?, "shown" => params["shown"]}

    case call_aqua(socket.assigns.context, "reset", args) do
      {:ok, %{reverted: reverted, kept: kept}} ->
        # Aqua's file and the shipped scrolls may both have gone back.
        for section <- [:agents, :tools, :skills], do: send(self(), {:refresh, section})

        {:noreply, assign(socket, :reset_result, %{reverted: reverted, kept: kept, all?: all?})}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Restore failed: #{error_message(reason)}")}
    end
  end

  @doc """
  Ask the person a reset of `args` (`aqua.reset`'s one selector) on the
  page's card: `opts[:title]`, the whole question, and the owner's
  sentence of this reset (`Sanctum.Catalog.describe/3`), what it loses by
  its count, or none when nothing is lost. The press
  sends `opts[:event]` with `opts[:params]` and what the owner bound
  (its `shown`), so the reset takes no more than the card showed. A reset the owner refuses
  to describe asks nothing: `opts[:failed]` is handed the socket and the
  refusal's sentence.
  """
  @spec ask_reset(Phoenix.LiveView.Socket.t(), map(), keyword()) :: Phoenix.LiveView.Socket.t()
  def ask_reset(socket, args, opts) do
    case Sanctum.Catalog.describe(socket.assigns.context, "aqua.reset", args) do
      {:ok, %{sentence: sentence, takes: takes}} ->
        PrismWeb.SystemLayer.ask(socket, %{
          title: Keyword.fetch!(opts, :title),
          sentence: sentence,
          label: Keyword.fetch!(opts, :label),
          event: Keyword.fetch!(opts, :event),
          params: Map.merge(Keyword.get(opts, :params, %{}), takes)
        })

      {:error, reason} ->
        Keyword.fetch!(opts, :failed).(socket, "Restore failed: #{error_message(reason)}")
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="aqua-restore-section" phx-target={@myself}>
      <.details_fold id="aqua-prompt" heading summary="System prompt and reset">
        <.section_flash flash={@flash} target={@myself} />
        <div class="divide-y divide-border-default">
          <.row
            :if={@soul}
            title="System prompt"
            words="The instructions Aqua follows in every thread."
          >
            <button
              type="button"
              phx-click="editor_edit_prompt"
              phx-target="#aqua-agents"
              phx-value-name={@soul}
              class={button_class("secondary", "sm")}
            >
              Edit prompt
            </button>
            <:said><.notice said={@prompt_said} /></:said>
          </.row>
          <.row
            title="Restore shipped files"
            words="Puts Aqua's own file and your rules file, aqua/rules.md, back to what shipped. The crew you made and your packs of scrolls are kept."
          >
            <button
              :if={@loaded}
              type="button"
              phx-click="ask_restore_shipped"
              phx-target={@myself}
              class={button_class("secondary", "sm")}
            >
              Restore
            </button>
          </.row>
          <.row
            title="Reset and delete crew"
            words="Restores the shipped files and deletes every crew member made here. About you, your packs of scrolls and what Aqua may use are kept."
          >
            <button
              :if={@loaded}
              type="button"
              phx-click="ask_restore_all"
              phx-target={@myself}
              class={button_class("danger", "sm")}
            >
              Reset and delete
            </button>
          </.row>
        </div>
        <div
          :if={@reset_result}
          id="aqua-restore-result"
          class="mb-2 rounded-md border border-border-default bg-surface-base p-3 space-y-1 text-label"
        >
          <div class="flex items-center justify-between gap-2">
            <span class="text-text-secondary">
              {if @reset_result.all?,
                do: "Restored to the shipped set.",
                else: "Restored the shipped files."}
            </span>
            <button
              type="button"
              phx-click="restore_dismiss"
              phx-target={@myself}
              class="icon-button"
              aria-label="Close"
            ><.icon name="close" /></button>
          </div>
          <p class="text-text-muted">
            {if @reset_result.all?, do: "Reverted or removed", else: "Reverted"} ({length(
              @reset_result.reverted
            )}):
            <span :if={@reset_result.reverted == []} class="text-text-muted">nothing was edited</span>
            <code :for={path <- @reset_result.reverted} class="font-mono text-text-secondary mr-2">
              {path}
            </code>
          </p>
          <p class="text-text-muted">
            Kept ({length(@reset_result.kept)}):
            <span :if={@reset_result.kept == []} class="text-text-muted">
              nothing this athanor made
            </span>
            <code :for={path <- @reset_result.kept} class="font-mono text-text-secondary mr-2">{path}</code>
          </p>
        </div>
      </.details_fold>
    </div>
    """
  end

  attr :title, :string, required: true
  attr :words, :string, required: true
  slot :inner_block, required: true
  slot :said

  # One thing this section does: its name, what it does, its button, and
  # what the press said under it.
  defp row(assigns) do
    ~H"""
    <div class="space-y-1 py-3">
      <div class="flex items-center justify-between gap-4">
        <div class="min-w-0">
          <h4 class="text-note font-medium text-text-primary">{@title}</h4>
          <p class="max-w-prose-line text-label text-text-secondary">{@words}</p>
        </div>
        <div class="shrink-0">{render_slot(@inner_block)}</div>
      </div>
      {render_slot(@said)}
    </div>
    """
  end
end
