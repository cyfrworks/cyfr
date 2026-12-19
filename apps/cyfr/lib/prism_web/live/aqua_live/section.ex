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
  press leaves beside its button (`notice/1`).
  """

  use Phoenix.Component

  attr :flash, :map, required: true
  attr :target, :any, required: true

  def section_flash(assigns) do
    ~H"""
    <div
      :for={kind <- [:info, :error]}
      :if={Phoenix.Flash.get(@flash, kind)}
      role="alert"
      class={[
        "flex items-start gap-3 rounded-md border px-3 py-2 text-label",
        if(kind == :error,
          do: "border-status-error bg-error-surface text-status-error",
          else: "border-status-success bg-work-surface text-status-success"
        )
      ]}
    >
      <p class="flex-1">{Phoenix.Flash.get(@flash, kind)}</p>
      <button
        type="button"
        phx-click="dismiss_flash"
        phx-target={@target}
        class="shrink-0 opacity-70 hover:opacity-100"
        aria-label="Dismiss"
      >
        ×
      </button>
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
