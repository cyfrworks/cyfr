# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.Section do
  @moduledoc """
  What the Aqua page's sections share.

  Each section of the page (`PrismWeb.AquaLive`) is a `Phoenix.LiveComponent`
  that owns its reads and its writes: it loads itself when the page tells
  it to (`load: true` in `send_update/3`), reloads itself after a write
  that changes only what it shows, and asks the page for a wider refresh
  (`send(self(), {:refresh, section})`) when a write changes what another
  section shows — a restore, a crew member's provenance. What every section
  wears is here: the provenance chip a card and a scroll both carry, the
  flash a section shows beside what it changed (a component's flash
  never reaches the page's, so each shows its own), and the notice a
  press leaves beside its button (`notice/1`). One step of the page's
  set-up is here too (`step/1`), the first drawn by the page and the second
  by its crew.
  """

  use Phoenix.Component

  import PrismWeb.Drawings, only: [icon: 1]

  attr :flash, :map, required: true
  attr :target, :any, required: true

  def section_flash(assigns) do
    ~H"""
    <div
      :for={kind <- [:info, :error]}
      :if={Phoenix.Flash.get(@flash, kind)}
      role="alert"
      class={[
        "flex items-start gap-3 rounded-lg px-4 py-3 text-note",
        if(kind == :error,
          do: "bg-error-surface text-status-error",
          else: "bg-work-surface text-status-success"
        )
      ]}
    >
      <p class="flex-1">{Phoenix.Flash.get(@flash, kind)}</p>
      <button
        type="button"
        phx-click="dismiss_flash"
        phx-target={@target}
        class="icon-button"
        aria-label="Dismiss"
      ><.icon name="close" /></button>
    </div>
    """
  end

  attr :state, :any, default: nil

  def provenance_chip(assigns) do
    assigns = assign(assigns, :chip, provenance_label(assigns.state))

    ~H"""
    <span
      :if={@chip}
      class={[
        "inline-flex items-center px-1.5 py-0.5 rounded-md text-label font-medium",
        elem(@chip, 1)
      ]}
    >
      {elem(@chip, 0)}
    </span>
    """
  end

  @doc """
  What a press beside it caused, said beside that button: a pull's
  receipt as its owner answered it (`PrismWeb.PullReceipt`), or a line.
  """
  attr :said, :any, default: nil

  def notice(%{said: {:pulled, receipt}} = assigns) do
    assigns = assign(assigns, :receipt, receipt)

    ~H"""
    <PrismWeb.PullReceipt.receipt receipt={@receipt} class="text-label text-text-secondary" />
    """
  end

  def notice(%{said: {kind, _text}} = assigns) do
    assigns = assign(assigns, :kind, kind)

    ~H"""
    <p
      role={if @kind == :error, do: "alert", else: "status"}
      data-test="notice"
      class={["text-label", if(@kind == :error, do: "text-status-error", else: "text-status-success")]}
    >
      {elem(@said, 1)}
    </p>
    """
  end

  def notice(assigns), do: ~H""

  attr :id, :string, required: true
  attr :n, :integer, required: true
  attr :title, :string, required: true
  attr :explain, :string, required: true
  attr :done, :boolean, default: false
  attr :waits, :boolean, default: false
  attr :holds, :boolean, default: true
  slot :inner_block, required: true

  @doc """
  One step of the set-up: its number and name, one line under them, and
  what it holds, if it holds anything yet. One that `waits` on the step
  before is not the person's next.
  """
  def step(assigns) do
    ~H"""
    <section
      id={@id}
      data-step={
        cond do
          @waits -> "waits"
          @done -> "done"
          true -> "open"
        end
      }
      class="@container scroll-mt-6 rounded-lg border border-border-default bg-surface-raised p-5 @3xl:scroll-mt-16"
    >
      <div class="flex items-baseline gap-3">
        <span
          aria-hidden="true"
          class="flex h-6 w-6 shrink-0 items-center justify-center self-center rounded-full bg-surface-overlay text-label font-semibold text-text-secondary"
        >
          {@n}
        </span>
        <div class="min-w-0">
          <h3 class={[
            "text-heading font-semibold",
            if(@waits, do: "text-text-muted", else: "text-text-primary")
          ]}>
            <span class="sr-only">Step {@n}: </span>{@title}
          </h3>
          <p data-explain class="mt-1 max-w-prose-line text-note text-text-secondary">
            {@explain}
          </p>
        </div>
      </div>
      <div :if={@holds} class="mt-4">{render_slot(@inner_block)}</div>
    </section>
    """
  end

  @doc "What a provenance state reads as on a card: `{label, classes}`, or nil."
  @spec provenance_label(term()) :: {String.t(), String.t()} | nil
  def provenance_label("bundled"), do: {"shipped", "bg-surface-overlay text-text-secondary"}

  def provenance_label("bundled_modified"),
    do: {"edited", "bg-warning-surface text-status-warning"}

  def provenance_label("user"), do: {"yours", "bg-work-surface text-status-success"}
  def provenance_label(_unknown), do: nil

  @doc """
  The page's one door to the `aqua` tool's `action`: the console's seam
  (`PrismWeb.Ops.call_tool/3`), so the context is held to the freshness
  rule and the call passes the gate on the caller's external plane. The
  answer is the tool's own, atom-keyed; an agent's `tools` is its
  frontmatter's list of strings.
  """
  @spec call_aqua(Sanctum.Context.t(), String.t(), map()) :: {:ok, term()} | {:error, term()}
  def call_aqua(ctx, action, args),
    do: PrismWeb.Ops.call_tool(ctx, Prima.OperationName.name("aqua", action), args)
end
