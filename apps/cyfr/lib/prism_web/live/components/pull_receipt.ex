# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.PullReceipt do
  @moduledoc """
  What a pull pulled, as its owner answers it (`entry.pull`): the entry it
  landed, by the reference the owner resolved, the dependencies pulled
  with it, those that could not be pulled, the optional ones missing, and
  the owner's note. Every page that pulls (the Compendium, the Aqua page's
  model and canvas installs) draws this one receipt and words none of its
  own; a dependency that failed is drawn as a warning, never left out.
  """

  use Phoenix.Component

  @typedoc "A pull's answer as the receipt reads it."
  @type t :: %{
          entry: String.t(),
          pulled: [String.t()],
          failed: [String.t()],
          optional_missing: [String.t()],
          note: String.t() | nil
        }

  @doc """
  The receipt of a pull's successful answer: the entry is the reference
  the owner answers (`entry_ref`), never the one the caller asked for.
  """
  @spec read(map()) :: t()
  def read(%{} = answer) do
    %{
      entry: field(answer, :entry_ref),
      pulled: refs(field(answer, :pulled_dependencies)),
      failed: refs(field(answer, :failed_pulls)),
      optional_missing: refs(field(answer, :optional_missing)),
      note: field(answer, :warning)
    }
  end

  defp field(answer, key), do: Map.get(answer, key, Map.get(answer, Atom.to_string(key)))

  defp refs(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp refs(_absent), do: []

  @doc "An entry's reference as a person reads it: its name and version."
  @spec named(String.t()) :: String.t()
  def named(ref) when is_binary(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %{name: name, version: nil}} -> name
      {:ok, %{name: name, version: version}} -> "#{name} #{version}"
      {:error, _} -> ref
    end
  end

  def named(_ref), do: "the entry"

  attr :receipt, :map, required: true
  attr :class, :any, default: nil
  attr :words, :string, default: nil, doc: "the page's own words after what landed"

  @doc """
  The receipt drawn: one line for what landed (followed by the page's own
  words, when it gives any), then the dependencies pulled, a warning for
  those that failed, the optional ones missing, and the owner's note.
  """
  def receipt(assigns) do
    ~H"""
    <div data-test="pull-receipt" class={["space-y-1", @class]}>
      <p role="status" class="text-status-success">
        Pulled {named(@receipt.entry)}. {@words}
      </p>
      <p :if={@receipt.pulled != []} data-test="pull-receipt-pulled">
        With its {dependencies(@receipt.pulled)}: {Enum.map_join(@receipt.pulled, ", ", &named/1)}.
      </p>
      <p
        :if={@receipt.failed != []}
        role="alert"
        data-test="pull-receipt-failed"
        class="text-status-warning"
      >
        Could not pull its {dependencies(@receipt.failed)} {Enum.map_join(
          @receipt.failed,
          ", ",
          &named/1
        )}: it may not run until {if length(@receipt.failed) == 1, do: "it is", else: "they are"} pulled.
      </p>
      <p :if={@receipt.optional_missing != []} data-test="pull-receipt-optional">
        Optional {dependencies(@receipt.optional_missing)} not here: {Enum.map_join(
          @receipt.optional_missing,
          ", ",
          &named/1
        )}.
      </p>
      <p :if={@receipt.note} data-test="pull-receipt-note" class="text-status-warning">
        <PrismWeb.CoreComponents.said_line id="pull-receipt-note" line={@receipt.note} />
      </p>
    </div>
    """
  end

  defp dependencies([_one]), do: "dependency"
  defp dependencies(_many), do: "dependencies"
end
