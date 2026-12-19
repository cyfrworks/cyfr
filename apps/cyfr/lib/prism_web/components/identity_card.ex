# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.IdentityCard do
  @moduledoc """
  The person's name in Settings (`PrismWeb.SettingsLive.AccountLive`): the
  name this CYFR recorded for them. Their account, its keys and its
  recovery code are the account pages', never this CYFR's.

  A person this CYFR has recorded no name for finishes it here: they type
  the name their account holds, and the page records it once cyfr.run
  says it is theirs (`session.name`), or shows the refusal's sentence
  under the field (`#identity-name-input-refusal`), which goes as the
  field changes (`identity_name_changed`) and at the next submit.

  Its controls carry `data-test` names: `identity`, `identity-name`,
  `identity-name-form` and `identity-name-input`.
  """

  use Phoenix.Component

  import PrismWeb.CoreComponents, only: [button: 1, form_field: 1, input: 1]

  attr :name, :string, default: nil
  attr :error, :string, default: nil

  @doc "The name, or the form that finishes it, which submits `identity_name` with `name`."
  def card(assigns) do
    ~H"""
    <div data-test="identity" class="space-y-3">
      <p :if={@name} data-test="identity-name" class="text-title text-text-primary">@{@name}</p>
      <form
        :if={is_nil(@name)}
        phx-submit="identity_name"
        phx-change="identity_name_changed"
        autocomplete="off"
        data-test="identity-name-form"
        class="max-w-xl space-y-3"
      >
        <p class="text-read text-text-secondary">
          This CYFR does not know your @name yet. Type it here.
        </p>
        <.form_field label="Your @name" for="identity-name-input" refusal={@error}>
          <.input
            id="identity-name-input"
            name="name"
            spellcheck="false"
            placeholder="name"
            data-test="identity-name-input"
          />
        </.form_field>
        <.button type="submit" phx-disable-with="Checking…">Finish getting your @name</.button>
      </form>
    </div>
    """
  end
end
