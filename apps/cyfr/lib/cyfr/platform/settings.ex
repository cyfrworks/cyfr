# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Platform.Settings do
  @moduledoc """
  The platform settings as the host runs them: installed at boot, checked
  at a CYFR's opening, listed, set and reset. They are a CYFR's own
  policies, its administrator's; what acts on the whole machine is the
  operator's and is no platform setting (`Cyfr.Platform.Settings.Roster.machine/0`).

  `Cyfr.Platform.Settings.Roster` declares the settings and
  `Arca.PlatformSettings` stores them and answers `effective/1`. This
  module is what joins the two, and it validates every value it writes
  with the roster's validator: Arca never sees one.

  ## Boot and opening

  `install!/0`, in `Cyfr.Application.start/2` before any consumer reads a
  setting, hands Arca the roster's defaults and stale policies with the
  values this server's environment pins (`Roster.pinned/0`), so
  `effective/1` answers a pinned key's pin, else its row, else its
  default. `check_store!/0`, a step of each opening (`Cyfr.Instances.Owner`),
  reads the store once: an unreadable store refuses the opening.

  A stored row of a key the roster no longer declares is ignored: nothing
  reads it, `list/1` does not show it, and `set/4` and `reset/3` refuse
  its key as unknown.

  ## Writes

  `set/4` and `reset/3` are compare-and-set on the store revision
  (`Arca.PlatformSettings.put/4`, `delete/2`): two administrators serialize
  through that row, the second refused `:stale`, and a write carrying a
  revision read before another write is refused the same way. A key the
  environment pins is refused `:pinned`. A committed write is read by
  this server at once and announced on `Cyfr.Bus.settings_changed/0`; a
  store that cannot write refuses and leaves the running value as it was.

  ## Without the console

  `reset/3` and `set/4` are public functions, so an operator without the
  console reaches them on a running server through the release's
  remote shell:

      bin/cyfr rpc 'Cyfr.Platform.Settings.reset(Sanctum.system_context(hd(Cyfr.Instances.open_instances())), "session_ttl_hours")'

  With no server running there is no store to write: a CYFR's file is
  opened by its opening alone. A stored value that keeps an administrator
  out is overruled by the environment's pin, read at the next start.
  """

  require Logger

  alias Arca.PlatformSettings, as: Store
  alias Cyfr.Bus.SettingsChanged
  alias Cyfr.Platform.Settings.Roster
  alias Cyfr.Platform.Settings.Roster.Entry

  @typedoc "Why a write is refused."
  @type refusal ::
          :unknown_key
          | :pinned
          | :stale
          | :unavailable
          | {:invalid, String.t(), String.t()}

  @typedoc "One rostered setting as `list/1` describes it."
  @type setting :: %{
          key: String.t(),
          label: String.t(),
          help: String.t(),
          group: String.t(),
          unit: String.t() | nil,
          shown_value: Store.value(),
          shown_unit: String.t() | nil,
          empty: String.t(),
          stale: String.t(),
          variable: String.t(),
          doc: String.t() | nil,
          value: Store.value(),
          default: Store.value(),
          source: String.t(),
          revision: non_neg_integer() | nil,
          set_by: String.t() | nil,
          set_at: DateTime.t() | nil
        }

  @typedoc "What `list/1` answers."
  @type listing :: %{
          revision: non_neg_integer(),
          groups: [%{group: String.t(), title: String.t()}],
          settings: [setting()]
        }

  # How many of the stored unit make one of the unit a person reads.
  @factors %{
    {:milliseconds, :seconds} => 1_000,
    {:milliseconds, :minutes} => 60_000,
    {:seconds, :minutes} => 60,
    {:seconds, :hours} => 3_600,
    {:hours, :days} => 24,
    {:bytes, :gigabytes} => 1_000_000_000
  }

  # ---------------------------------------------------------------------------
  # Boot and opening
  # ---------------------------------------------------------------------------

  @doc """
  Install the roster's defaults, stale policies and this server's
  environment pins into Arca, plain values.
  """
  @spec install!() :: :ok
  def install!, do: Store.install_defaults!(Roster.defaults())

  @doc """
  Read the store once, as a CYFR opens: raises when it cannot be read, so
  the opening is refused rather than serving on settings it cannot see.
  """
  @spec check_store!(Prima.Instance.t()) :: :ok
  def check_store!(%Prima.Instance{} = instance) do
    case Store.all(instance) do
      {:ok, _snapshot} ->
        :ok

      {:error, _reason} ->
        raise "[Cyfr] FATAL: the platform settings could not be read. The table is " <>
                "created by the schema; check that the database answers and is migrated."
    end
  end

  # ---------------------------------------------------------------------------
  # List, set and reset
  # ---------------------------------------------------------------------------

  @doc """
  Every rostered setting: its name and sentence for a person (`label`,
  `help`) and the part of the Platform page it stands in (`group`), the
  guide's sentence (`doc`), the `value` it takes now with the `unit` it
  counts, the same value as a person reads it (`shown_value` in
  `shown_unit`, `shown/2`), what none is in a person's words (`empty/1`),
  its `default`, its `source` (`environment`
  when this server's environment pins it, `administrator` when an
  administrator's stored row sets it, else `default`), and the row's
  revision, writer and time. With them, the store revision and the parts
  in the page's order, each with its heading (`groups`).
  """
  @spec list(Prima.Instance.t()) :: {:ok, listing()} | {:error, :unavailable}
  def list(%Prima.Instance{} = instance) do
    case Store.all(instance) do
      {:ok, %{revision: revision, settings: rows}} ->
        rows = Map.new(rows, &{&1.key, &1})
        pins = Map.new(pinned())
        settings = for entry <- Roster.entries(), do: describe(entry, rows, pins)
        groups = for {group, title} <- Roster.groups(), do: %{group: "#{group}", title: title}
        {:ok, %{revision: revision, groups: groups, settings: settings}}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  defp describe(%Entry{key: key} = entry, rows, pins) do
    row = Map.get(rows, key)

    {value, source} =
      case {Map.fetch(pins, key), row} do
        {{:ok, pinned}, _row} -> {pinned, "environment"}
        {:error, nil} -> {plain(entry.default), "default"}
        {:error, row} -> {row.value, "administrator"}
      end

    {shown_value, shown_unit} = shown(entry, value)

    %{
      key: key,
      label: entry.label,
      help: help(entry, shown_unit),
      group: Atom.to_string(entry.group),
      unit: unit_name(entry.unit),
      shown_value: shown_value,
      shown_unit: unit_name(shown_unit),
      empty: empty(entry, shown_unit),
      stale: Atom.to_string(entry.stale),
      variable: entry.variable,
      doc: entry.doc,
      value: value,
      default: plain(entry.default),
      source: source,
      revision: row && row.revision,
      set_by: row && row.set_by,
      set_at: row && row.set_at
    }
  end

  # The entry's sentence beside a value read in `unit`: where that is the
  # stored unit and not the one the sentence is written in, its "Empty
  # goes back to" names the default in the unit read, as the placeholder
  # does (`empty/2`).
  defp help(%Entry{help: help, unit: unit, shown: shown, default: default} = entry, unit)
       when unit != shown and is_integer(default) do
    {amount, in_shown} = shown(entry, default)

    String.replace(
      help,
      "Empty goes back to #{delimited(amount)} #{in_shown}.",
      "Empty goes back to #{delimited(default)} #{unit}."
    )
  end

  defp help(%Entry{help: help}, _unit), do: help

  @doc """
  A stored `value` of `entry` as a person reads it, with its unit: in the
  entry's `shown` unit when the value is a whole number of it, else in the
  unit it is stored in, so nothing is rounded. A value that is no number
  (none, a text) is itself, in the `shown` unit.
  """
  @spec shown(Entry.t(), Store.value()) :: {Store.value(), Entry.unit() | nil}
  def shown(%Entry{unit: unit, shown: shown}, value) do
    factor = Map.get(@factors, {unit, shown}, 1)

    cond do
      not is_integer(value) -> {value, shown}
      rem(value, factor) == 0 -> {div(value, factor), shown}
      true -> {value, unit}
    end
  end

  @doc """
  What `entry` is with no value set, as a field's placeholder says it
  beside a value shown in `unit`: its default in that unit (thousands
  apart: "10,000"), so in the stored unit where the value in force reads
  in it; "No limit" for a number with none, and the machine's own name
  for the one text.
  """
  @spec empty(Entry.t(), Entry.unit() | nil) :: String.t()
  def empty(%Entry{type: :string, default: nil}, _unit), do: "The machine's own name"
  def empty(%Entry{default: nil}, _unit), do: "No limit"

  def empty(%Entry{default: default} = entry, unit) do
    amount =
      case shown(entry, default) do
        {amount, ^unit} -> amount
        {_amount, _another} -> default
      end

    delimited(amount)
  end

  # A whole number with its thousands apart: "10,000".
  defp delimited(amount) do
    amount
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  @doc """
  What `entry` stores for `raw` written in `unit`, the inverse of
  `shown/2`: `raw` itself in the unit the entry stores, and a number of
  its `shown` unit multiplied out, a decimal among them where it comes to
  a whole number of the stored unit ("0.5" days is 12 hours). Anything
  else written in the `shown` unit is refused `{:invalid, key, form}`
  with the form it must take: nothing is rounded. Any other unit is no
  unit of the entry's.
  """
  @spec stored(Entry.t(), term(), Entry.unit() | String.t() | nil) ::
          {:ok, term()} | {:error, {:invalid, String.t(), String.t()}}
  def stored(%Entry{unit: unit}, raw, unit), do: {:ok, raw}

  def stored(%Entry{key: key, unit: unit, shown: shown}, raw, shown) do
    factor = Map.fetch!(@factors, {unit, shown})

    with {:ok, {digits, scale}} <- decimal(raw),
         0 <- rem(digits * factor, scale) do
      {:ok, div(digits * factor, scale)}
    else
      :error -> {:error, {:invalid, key, "must be a number of #{shown}"}}
      _left_over -> {:error, {:invalid, key, "must come to a whole number of #{unit}"}}
    end
  end

  def stored(%Entry{key: key, unit: nil}, _raw, _other),
    do: {:error, {:invalid, key, "takes no unit"}}

  def stored(%Entry{key: key, unit: unit, shown: shown}, _raw, _other) do
    units = Enum.map_join(Enum.uniq([shown, unit]), " or ", &unit_name/1)
    {:error, {:invalid, key, "is written in #{units}"}}
  end

  # A number as it is written, exactly: its digits as one whole number and
  # the power of ten they are over ("0.5" is 5 over 10).
  defp decimal(amount) when is_integer(amount) and amount >= 0, do: {:ok, {amount, 1}}

  defp decimal(text) when is_binary(text) do
    case Regex.run(~r/\A\+?(\d+)(?:\.(\d+))?\z/, String.trim(text)) do
      [_, whole] -> {:ok, {String.to_integer(whole), 1}}
      [_, whole, part] -> {:ok, {String.to_integer(whole <> part), 10 ** String.length(part)}}
      nil -> :error
    end
  end

  defp decimal(_other), do: :error

  defp unit_name(nil), do: nil
  defp unit_name(unit), do: Atom.to_string(unit)

  # The unit a caller names, as the roster's atom: a name that is none of
  # the entry's own two is kept as a text, which `stored/3` refuses.
  defp named_unit(%Entry{unit: unit}, nil), do: unit

  defp named_unit(%Entry{unit: unit, shown: shown}, name) do
    Enum.find([unit, shown], name, &(unit_name(&1) == name))
  end

  @doc """
  Set `key` to `raw` (the environment's text or a typed value) for the
  caller `ctx`, recording who and when. `opts[:unit]` names the unit `raw`
  is written in, the setting's own or the one a person reads it in
  (`stored/3`); without it, the unit the setting stores.

  A key the environment pins is `{:error, :pinned}`. `opts[:revision]` is
  the store revision the change was made against, as `list/1` answered
  it; without it, the revision is read now. A write since that revision
  is `{:error, :stale}`, said before the value is read, so a stale write
  is stale whatever it carries. The value then passes the roster's
  validator, `{:error, {:invalid, key, form}}` naming the form and range
  it must take, the range in the unit the value was written in ("must be
  from 0 to 36,500 days"). A store that cannot write is `{:error,
  :unavailable}`. In every refusal nothing changed. The change reaches new and refreshed work
  at once on this server.
  """
  @spec set(Sanctum.Context.t(), String.t(), term(), keyword()) ::
          {:ok, %{key: String.t(), value: Store.value(), revision: pos_integer()}}
          | {:error, refusal()}
  def set(%Sanctum.Context{} = ctx, key, raw, opts \\ []) when is_binary(key) and is_list(opts) do
    # The revision before the value: a write another came before is stale
    # whatever it carries, never told that its number is wrong.
    with {:ok, entry} <- fetch(key),
         :ok <- unpinned(key),
         {:ok, revision} <- snapshot(ctx.instance, opts),
         unit = named_unit(entry, Keyword.get(opts, :unit)),
         {:ok, raw} <- stored(entry, raw, unit),
         {:ok, value} <- validate(entry, raw, unit),
         {:ok, next} <- written(Store.put(ctx.instance, key, value, revision, writer(ctx))) do
      Logger.info("[Cyfr.Platform.Settings] #{key} set by #{writer(ctx)} at revision #{next}")

      announce(
        ctx.instance,
        SettingsChanged.new(:changed, setting: key, revision: next, op: :put, value: plain(value))
      )

      {:ok, %{key: key, value: plain(value), revision: next}}
    end
  end

  @doc """
  Remove `key`'s row so it reads its default again, raising the store
  revision. Refusals and `opts[:revision]` as `set/4`.
  """
  @spec reset(Sanctum.Context.t(), String.t(), keyword()) ::
          {:ok, %{key: String.t(), value: Store.value(), revision: pos_integer()}}
          | {:error, refusal()}
  def reset(%Sanctum.Context{} = ctx, key, opts \\ []) when is_binary(key) and is_list(opts) do
    with {:ok, entry} <- fetch(key),
         :ok <- unpinned(key),
         {:ok, revision} <- snapshot(ctx.instance, opts),
         {:ok, next} <- written(Store.delete(ctx.instance, key, revision)) do
      Logger.info("[Cyfr.Platform.Settings] #{key} reset by #{writer(ctx)} at revision #{next}")

      announce(
        ctx.instance,
        SettingsChanged.new(:changed, setting: key, revision: next, op: :delete)
      )

      {:ok, %{key: key, value: plain(entry.default), revision: next}}
    end
  end

  defp fetch(key) do
    case Roster.fetch(key) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, :unknown_key}
    end
  end

  # The environment's value, which no administrator's write may replace.
  defp unpinned(key) do
    if List.keymember?(pinned(), key, 0), do: {:error, :pinned}, else: :ok
  end

  defp validate(%Entry{key: key, validator: validator} = entry, raw, unit) do
    case validator.(raw) do
      {:ok, value} -> {:ok, value}
      {:error, form} -> {:error, {:invalid, key, in_unit(form, entry, unit)}}
    end
  end

  # The validator words its range in the unit the setting stores. A value
  # written in the unit a person reads is told its range in that unit: the
  # bounds divided, the lower up and the upper down, so every number
  # inside them is one the validator takes.
  defp in_unit(form, %Entry{unit: stored, shown: shown}, shown) when shown != stored do
    with factor when is_integer(factor) <- Map.get(@factors, {stored, shown}),
         [_, low, high] <- Regex.run(~r/ from (\d+) to (\d+)\z/, form) do
      low = div(String.to_integer(low) + factor - 1, factor)
      high = div(String.to_integer(high), factor)
      "must be from #{delimited(low)} to #{delimited(high)} #{shown}"
    else
      _no_range -> form
    end
  end

  defp in_unit(form, _entry, _unit), do: form

  # The revision the write is conditioned on: the store's now, which the
  # write's compare-and-set names. A revision the caller read must be the
  # one this read answers: an older one is stale now. Never the cache,
  # which may be a TTL behind.
  defp snapshot(instance, opts) do
    named = Keyword.get(opts, :revision)

    unless is_nil(named) or (is_integer(named) and named >= 0),
      do: raise(ArgumentError, "a revision is a non-negative integer")

    case Store.all(instance) do
      {:ok, %{revision: revision}} when is_nil(named) or named == revision -> {:ok, revision}
      {:ok, _moved} -> {:error, :stale}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp written({:ok, revision}), do: {:ok, revision}
  defp written({:error, :stale}), do: {:error, :stale}
  defp written({:error, _unavailable}), do: {:error, :unavailable}

  defp writer(%Sanctum.Context{user_id: user_id}) when is_binary(user_id), do: user_id
  defp writer(_ctx), do: "system"

  # The committed write, to the pages that show the settings. The store
  # already dropped this server's cached value.
  defp announce(instance, %SettingsChanged{} = change),
    do: Cyfr.Bus.broadcast_global(instance, Cyfr.Bus.settings_changed(), change)

  # This server's environment pins, as the store holds values.
  defp pinned, do: for({key, value} <- Roster.pinned(), do: {key, plain(value)})

  # A value as the store answers it: JSON's.
  defp plain(value), do: value |> Jason.encode!() |> Jason.decode!()
end
