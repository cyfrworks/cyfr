# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Sanctum.Attach do
  @moduledoc """
  Decide the value CYFR attaches to one request a reagent makes under a
  credential need, and hand it to the control plane's transport
  (`Opus.Host.AttachedFetch`), which alone holds it.

  ## The chosen entry

  A credential line's entry is the one the person's answer chose: an
  own entry or a share (`t:choice/0`). `check/4` holds it to this use
  (the order of a guarded call's step 3) and `attach/5` decides the value,
  checking it again, nothing touched before a check that refuses:

    1. the need is attached (a disclose-only need, one with no attach
       rule, is `:connection_not_granted`) and names one value
       (`{:ambiguous, [need]}` otherwise): an OAuth need, which names its
       `scopes`, the token dispensed for them; any other, the one field it
       reads;
    2. the entry: an athanor's own entry, active and fitting the need
       (`Sanctum.VaultReader.chosen/3`), then its destination against the
       request; or a share offered to the run's recipient (`recipient`,
       the person the run's questions ask: a webhook's run uses its
       creator's offer), active, its owner standing and its source fitting
       the need, held to the source's destination and caps before it
       unseals (`Sanctum.Shares.attach_value/5`). A share offers no token,
       so an OAuth need of one attaches nothing (`:no_oauth_material`);
    3. the material: an own entry unsealed (`Sanctum.VaultReader.open/2`)
       and its field read, or its token dispensed by
       `Sanctum.Vault.OAuth.dispense/5` for the need's scopes.

  An entry deleted, revoked or no longer fitting since the answer is
  refused (`:not_found`, `{:entry_unavailable, status}`, `:entry_unfit`),
  and the line asks again. The answer's `masking` lists the value's raw
  form, which the caller joins to the attempt's masking set. The value is
  never logged and no refusal names it.
  """

  alias Prima.Authority.Blob.Edge
  alias Sanctum.Context
  alias Sanctum.VaultReader

  @typedoc "The request a value is attached to: its URI and method."
  @type request :: %{uri: URI.t(), method: String.t()}

  @typedoc """
  The value to attach, the rule it is attached by, and the raw forms the
  caller masks every answer and event against.
  """
  @type answer :: %{
          value: String.t(),
          attach: Prima.Manifest.Needs.attach(),
          masking: [String.t()]
        }

  @typedoc """
  The entry a person's answer to a credential line chose: an own entry of
  the run's athanor by id, or a share by id.
  """
  @type choice :: {:entry, String.t()} | {:share, String.t()}

  @typedoc """
  What `check/4` answers of the chosen entry: where it may be sent, and
  whether it is the athanor's own or a share.
  """
  @type checked :: %{destination: Prima.Destination.t(), source: :own | :share}

  @doc """
  Hold the chosen entry to this use, without using it: an own entry
  active and fitting `need` (`Sanctum.VaultReader.chosen/3`), or a share
  offered to `recipient` now, its owner standing and its source active
  and fitting `need` (`Sanctum.Shares.usable/3`). Answers the entry's
  destination, which bounds every request it is attached to. Nothing is
  unsealed and no use is counted. A refusal asks the line again.
  """
  @spec check(Context.t(), String.t(), Edge.need(), choice()) ::
          {:ok, checked()} | {:error, term()}
  def check(%Context{} = ctx, _recipient, need, {:entry, entry_id})
      when is_map(need) and is_binary(entry_id) do
    with {:ok, entry} <- VaultReader.chosen(ctx, entry_id, need),
         {:ok, destination} <- destination(entry) do
      {:ok, %{destination: destination, source: :own}}
    end
  end

  def check(%Context{} = ctx, recipient, need, {:share, share_id})
      when is_binary(recipient) and is_map(need) and is_binary(share_id) do
    with {:ok, view} <- Sanctum.Shares.usable(ctx, share_id, recipient),
         :ok <- fits(view, need),
         {:ok, destination} <- destination(view) do
      {:ok, %{destination: destination, source: :share}}
    end
  end

  @doc """
  The value the chosen entry attaches to `request` for the need `name`,
  declared as `need`, as the module doc orders it, or why not. `recipient`
  is the person the run's questions ask, whose offer a share is read
  under.
  """
  @spec attach(Context.t(), String.t(), {String.t(), Edge.need()}, choice(), request()) ::
          {:ok, answer()} | {:error, term()}
  def attach(%Context{} = ctx, recipient, {name, need}, choice, %{uri: %URI{}} = request)
      when is_binary(recipient) and is_binary(name) and is_map(need) do
    with {:ok, rule} <- attach_rule(need),
         {:ok, take} <- take(name, need) do
      case {choice, take} do
        {{:entry, entry_id}, take} when is_binary(entry_id) ->
          own(ctx, entry_id, need, take, request, rule)

        {{:share, _share_id}, :token} ->
          {:error, :no_oauth_material}

        {{:share, share_id}, {:field, need_field}} when is_binary(share_id) ->
          with {:ok, value} <-
                 Sanctum.Shares.attach_value(
                   ctx,
                   share_id,
                   recipient,
                   request,
                   {need_field, need}
                 ) do
            {:ok, %{value: value, attach: rule, masking: [value]}}
          end
      end
    end
  end

  # A disclose-only need is read by its reagent, never attached.
  defp attach_rule(%{attach: %{} = rule}), do: {:ok, rule}
  defp attach_rule(_need), do: {:error, :connection_not_granted}

  # What fills the rule's `{value}`, decided on the need alone.
  defp take(_name, %{scopes: [_ | _]}), do: {:ok, :token}
  defp take(_name, %{fields: [field]}), do: {:ok, {:field, field}}
  defp take(name, _need), do: {:error, {:ambiguous, [name]}}

  defp own(ctx, entry_id, need, take, request, rule) do
    with {:ok, entry} <- VaultReader.chosen(ctx, entry_id, need),
         :ok <- inside(entry, request),
         {:ok, payload} <- VaultReader.open(ctx, entry),
         {:ok, value} <- own_value(ctx, entry, payload, take, need) do
      {:ok, %{value: value, attach: rule, masking: [value]}}
    end
  end

  defp own_value(_ctx, entry, payload, {:field, need_field}, need) do
    entry_field = Map.fetch!(VaultReader.field_map(entry, need), need_field)
    field_value(payload, {:field, need_field, entry_field})
  end

  # An OAuth entry serves the provider it names, which its fit held to
  # the need's.
  defp own_value(ctx, entry, %{"oauth" => %{} = oauth}, :token, need),
    do: Sanctum.Vault.OAuth.dispense(Context.actor(ctx), entry, oauth, need.provider, need.scopes)

  defp own_value(_ctx, _entry, _payload, :token, _need), do: {:error, :no_oauth_material}

  defp fits(view, need),
    do: if(VaultReader.fits?(view, need), do: :ok, else: {:error, :entry_unfit})

  # The destination an entry's stored text or a share view's map reads
  # back as, through the grammar.
  defp destination(%{destination: text}) when is_binary(text) do
    with {:ok, %{} = map} <- Prima.Json.decode(text),
         {:ok, destination} <- Prima.Destination.from_map(map) do
      {:ok, destination}
    else
      _unreadable -> {:error, :destination_mismatch}
    end
  end

  defp destination(%{destination: %{} = map}) do
    case Prima.Destination.from_map(map) do
      {:ok, destination} -> {:ok, destination}
      {:error, _unreadable} -> {:error, :destination_mismatch}
    end
  end

  defp destination(_entry), do: {:error, :destination_mismatch}

  # The entry field the map names, refused by the reagent's own name.
  defp field_value(%{"fields" => fields}, {:field, need_field, entry_field}) do
    case Map.fetch(fields, entry_field) do
      {:ok, value} when is_binary(value) and value != "" -> {:ok, value}
      _absent -> {:error, {:missing_field, need_field}}
    end
  end

  # The request inside the destination an entry names: its stored text
  # read back through the grammar, so a row whose destination does not
  # read admits nothing.
  defp inside(%Prima.Destination{} = destination, %{uri: uri, method: method}) do
    if Prima.Destination.matches?(destination, uri, method),
      do: :ok,
      else: {:error, :destination_mismatch}
  end

  defp inside(%{destination: text}, request) when is_binary(text) do
    with {:ok, %{} = map} <- Prima.Json.decode(text),
         {:ok, destination} <- Prima.Destination.from_map(map) do
      inside(destination, request)
    else
      _unreadable -> {:error, :destination_mismatch}
    end
  end

  defp inside(_entry, _request), do: {:error, :destination_mismatch}
end
