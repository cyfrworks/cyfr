# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.VaultKey do
  @moduledoc """
  The arguments of `vault.create` for a key of one value, built in one
  place for every page that stores one: the Vault's form, the key pasted
  on Aqua's page and the prompt a frame's `credential` opens.

  Such a key is an `api_key` entry holding one field. CYFR attaches it to
  requests bound for its hosts over https and hands it to no reagent
  (`disclose` false). A caller that offers more (another scheme, a port,
  methods, paths, disclosure) merges that over what this answers, and
  asks the vault through the path it has: this module asks nothing.

  One rule on what a person typed or pasted, kept here for every page
  that stores a credential: a credential's name (`name/1`) and a
  one-value key's value are taken without the spaces and line ends
  around them. The values of a key of several fields are not this
  module's: a page storing one takes only its name from here, and reads
  the fields by its own rule (the Vault's form takes each `FIELD=value`
  line without the spaces around the line).
  """

  @field "API_KEY"

  @typedoc """
  What a person gives: the key's `name`, its `value`, the `hosts` it may
  be sent to (a list, or words separated by spaces or commas), and
  optionally the `field` the value is stored under (`API_KEY` unless
  given) and the `provider_hint` that makes it a provider's key.
  """
  @type key :: %{
          required(:name) => String.t(),
          required(:value) => String.t(),
          required(:hosts) => [String.t()] | String.t(),
          optional(:field) => String.t() | nil,
          optional(:provider_hint) => String.t() | nil
        }

  @doc "The field a key's value is stored under when none is named."
  @spec default_field() :: String.t()
  def default_field, do: @field

  @doc """
  A credential's name as it is stored: what was typed, without the
  spaces and line ends around it. Every page that stores a credential,
  of one value or of several fields, names it through here.
  """
  @spec name(String.t()) :: String.t()
  def name(typed) when is_binary(typed), do: String.trim(typed)

  @doc """
  The `vault.create` arguments for `key`. The name (`name/1`) and the
  value are taken without the spaces and line ends around them, which a
  paste brings and no key holds. Nothing is checked here: the vault
  refuses a blank name, no host or a host outside its grammar.
  """
  @spec create_args(key()) :: %{String.t() => term()}
  def create_args(%{name: name, value: value, hosts: hosts} = key) do
    %{
      "name" => name(name),
      "kind" => "api_key",
      "fields" => %{field(key[:field]) => String.trim(value)},
      "destination" => %{"hosts" => hosts(hosts), "scheme" => "https"},
      "disclose" => false
    }
    |> Prima.MapUtil.put_present("provider_hint", String.trim(key[:provider_hint] || ""))
  end

  defp field(name) when is_binary(name) do
    case String.trim(name) do
      "" -> @field
      named -> named
    end
  end

  defp field(_none), do: @field

  defp hosts(text) when is_binary(text),
    do: text |> String.split(~r/[\s,]+/, trim: true) |> hosts()

  defp hosts(list) when is_list(list), do: Enum.map(list, &String.downcase/1)
end
