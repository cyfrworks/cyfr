# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.PlatformSettings do
  @moduledoc """
  The platform settings: their rows and `effective/2`, the one accessor
  every reader in every layer uses.

  The host declares the settings (their keys, defaults, stale policies and
  validators); this module stores values and answers them, and names no
  setting. The host hands it the declaration's plain data once at boot,
  `install_defaults!/1`, as it installs a port: each key's default, its
  stale policy and, where the server's environment sets the key, the
  value that pins it. Until then `effective/2`
  answers `{:error, :uninstalled}`, so no Arca or Sanctum child can read a
  setting at its own start.

  ## The store

  `platform_settings` holds one row per setting a person has set, and one
  reserved row, `"$revision"`, whose `revision` is the store revision: a
  counter every `put/5` and `delete/3` raises by one and nothing lowers.
  Both are compare-and-set on it, so two writers serialize through that
  row, and a key deleted and set again cannot make an old revision
  current. Each row records the revision that last wrote it. A key with
  no row is its default. No athanor owns the table.

  ## Values

  A value is stored as JSON text and answered as JSON decodes it, so an
  atom comes back as its string and a keyword list cannot be stored. A
  default is answered in that same shape: `install_defaults!/1` passes each
  one through the encoding, so a default and a row holding it read alike.

  ## The accessor

  `effective/2` answers a pinned key's pin, never asking the store. Every
  other key it answers from a `:persistent_term` cache that lives thirty
  seconds, then asks the store again. A write's invalidation, made once it
  committed, raises one generation for the table; a cached value read under
  an earlier generation is never answered again, so a read begun before a
  write cannot publish what it read over the write. When the store
  cannot answer, the key's stale policy decides: `:refuse` answers
  `{:error, :unavailable}`, and `:serve` answers the last value it read (the
  default when it never read one) and emits
  `[:cyfr, :platform_settings, :stale_served]`.
  """

  use Prima.InstanceParticipant

  import Ecto.Query

  require Logger

  alias Arca.PlatformSettings.Row

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    @primary_key {:key, :string, autogenerate: false}

    schema "platform_settings" do
      field :value, :string
      field :revision, :integer
      field :set_by, :string
      field :set_at, :utc_datetime_usec
    end
  end

  @revision_key "$revision"
  @ttl_ms 30_000
  @stale_event [:cyfr, :platform_settings, :stale_served]
  @installed {__MODULE__, :installed}
  @generation {__MODULE__, :generation}

  @typedoc "A setting's key, as the host's declaration names it."
  @type key :: String.t()

  @typedoc "A value as JSON answers it."
  @type value :: nil | boolean() | number() | String.t() | [value()] | %{String.t() => value()}

  @typedoc "One stored setting."
  @type row :: %{
          key: key(),
          value: value(),
          revision: non_neg_integer(),
          set_by: String.t() | nil,
          set_at: DateTime.t()
        }

  @typedoc """
  The installed data: each key's default and stale policy, and the value
  that pins it where the server's environment sets it.
  """
  @type installed :: %{
          key() => %{
            required(:default) => term(),
            required(:stale) => :refuse | :serve,
            optional(:pinned) => term()
          }
        }

  @doc "The row reserved for the store revision, which no setting may use."
  @spec revision_key() :: String.t()
  def revision_key, do: @revision_key

  @doc "The telemetry event a `:serve` key emits when it answers a stale value."
  @spec stale_event() :: [atom(), ...]
  def stale_event, do: @stale_event

  # ---------------------------------------------------------------------------
  # The accessor
  # ---------------------------------------------------------------------------

  @doc """
  The value `key` takes now: its pin, else its row, else its default.

  `{:error, :uninstalled}` before the host installed the defaults,
  `{:error, :unknown_key}` for a key they do not name, and
  `{:error, :unavailable}` for a `:refuse` key whose cached value has
  expired while the store cannot answer.
  """
  @spec effective(Prima.Instance.t(), key()) ::
          {:ok, value()} | {:error, :uninstalled | :unavailable | :unknown_key}
  def effective(%Prima.Instance{} = instance, key) when is_binary(key) do
    with {:ok, installed} <- installed_map(),
         {:ok, declared} <- declared(installed, key) do
      case declared do
        %{pinned: pinned} -> {:ok, pinned}
        %{default: default, stale: stale} -> cached(instance, key, default, stale)
      end
    end
  end

  defp cached(instance, key, default, stale) do
    now = System.monotonic_time(:millisecond)
    generation = generation()

    case :persistent_term.get(cache_key(key), nil) do
      {value, read_at, ^generation} when now - read_at < @ttl_ms -> {:ok, value}
      cached -> refresh(instance, key, default, stale, cached, now, generation)
    end
  end

  defp installed_map do
    case :persistent_term.get(@installed, nil) do
      nil -> {:error, :uninstalled}
      installed -> {:ok, installed}
    end
  end

  defp declared(installed, key) do
    case Map.fetch(installed, key) do
      {:ok, declared} -> {:ok, declared}
      :error -> {:error, :unknown_key}
    end
  end

  # `generation` is the table's as this read began, before it asked the
  # store: what it read is cached under it, and answered again only while
  # no write has invalidated since.
  defp refresh(instance, key, default, stale, cached, now, generation) do
    case get(instance, key) do
      {:ok, %{value: value}} ->
        remember(key, value, now, generation)

      {:error, :not_found} ->
        remember(key, default, now, generation)

      {:error, _unavailable} when stale == :refuse ->
        {:error, :unavailable}

      {:error, _unavailable} ->
        # The read time is left as it was, so the next read asks the store
        # again rather than trusting this answer for another interval.
        last =
          case cached do
            {value, _read_at, _generation} -> value
            nil -> default
          end

        :telemetry.execute(@stale_event, %{count: 1}, %{key: key})
        {:ok, last}
    end
  end

  # The one writer of the cache. A read inside a transaction answers what
  # its snapshot shows and caches nothing: the snapshot may be older than a
  # write the count already names. Any other read caches what it read only
  # while the count it began under is still the table's; once a write has
  # invalidated since, it drops its result, so it never replaces a newer
  # read's entry, which the stale fallback would otherwise lose. The check
  # and the cache's write are one step under a lock of this node's, so a
  # newer read publishes after it, never before.
  defp remember(key, value, now, generation) do
    unless Arca.Repo.in_transaction?() do
      :global.trans(
        {cache_key(key), self()},
        fn ->
          if generation() == generation,
            do: :persistent_term.put(cache_key(key), {value, now, generation})
        end,
        [node()]
      )
    end

    {:ok, value}
  end

  defp cache_key(key), do: {__MODULE__, :value, key}

  # The table's invalidation generation: one counter, made by the first
  # installation (the boot's, before any reader) and never replaced.
  defp counter do
    case :persistent_term.get(@generation, nil) do
      nil ->
        counter = :atomics.new(1, signed: false)
        :persistent_term.put(@generation, counter)
        counter

      counter ->
        counter
    end
  end

  defp generation, do: :atomics.get(counter(), 1)

  @doc """
  Install the host's declaration: `%{key => %{default: term, stale: :refuse
  | :serve}}`, plain values, a pinned key's map carrying `pinned: term`
  too. Replaces any earlier installation and drops every cached value.
  Raises on a malformed declaration or a value JSON cannot hold.
  """
  @spec install_defaults!(installed()) :: :ok
  def install_defaults!(defaults) when is_map(defaults) do
    installed =
      Map.new(defaults, fn
        {key, %{default: default, stale: stale} = declared}
        when is_binary(key) and key != @revision_key and stale in [:refuse, :serve] ->
          plain = %{default: plain(default), stale: stale}

          case Map.drop(declared, [:default, :stale]) do
            pin when pin == %{} ->
              {key, plain}

            %{pinned: pinned} = pin when map_size(pin) == 1 ->
              {key, Map.put(plain, :pinned, plain(pinned))}

            _other ->
              malformed!()
          end

        _entry ->
          malformed!()
      end)

    # The earlier installation's cached values go with it, and so do the
    # ones cached under this one's keys.
    drop_cached()
    :persistent_term.put(@installed, installed)
    drop_cached()
  end

  defp plain(value), do: value |> Jason.encode!() |> Jason.decode!()

  @spec malformed!() :: no_return()
  defp malformed! do
    raise ArgumentError,
          "[Arca.PlatformSettings] a declaration maps each setting's name, a string " <>
            "other than the reserved revision key, to %{default: value, stale: " <>
            ":refuse | :serve}, and a pinned one's to its pin as well, pinned: value"
  end

  @doc "The installed declaration, or `nil` before `install_defaults!/1`."
  @spec installed() :: installed() | nil
  def installed, do: :persistent_term.get(@installed, nil)

  @doc """
  Forget the installed declaration and every cached value, so
  `effective/2` answers `{:error, :uninstalled}` again: the suite's way
  back to the state before a boot installed it.
  """
  @spec uninstall() :: :ok
  def uninstall do
    drop_cached()
    :persistent_term.erase(@installed)
    :ok
  end

  @doc """
  Make the next read of `key`, or of every key, ask the store, and keep
  any read already begun from caching what it read: the table's
  generation rises, which ages every cached value at once. The values
  stay: a `:serve` key whose store cannot answer that read still answers
  its last one.
  """
  @spec invalidate(Prima.Instance.t(), key() | :all) :: :ok
  def invalidate(%Prima.Instance{}, key) when key == :all or is_binary(key) do
    :atomics.add(counter(), 1, 1)
    :ok
  end

  defp drop_cached do
    :atomics.add(counter(), 1, 1)
    for key <- Map.keys(installed() || %{}), do: :persistent_term.erase(cache_key(key))
    :ok
  end

  # ---------------------------------------------------------------------------
  # The rows
  # ---------------------------------------------------------------------------

  @doc "The row of `key`: `{:error, :not_found}` when none is stored, which is its default."
  @spec get(Prima.Instance.t(), key()) ::
          {:ok, row()} | {:error, :not_found | :reserved | :database_error | :instance_closed}
  def get(%Prima.Instance{}, @revision_key), do: {:error, :reserved}

  def get(%Prima.Instance{} = instance, key) when is_binary(key) do
    Arca.Repo.Errors.on_file(instance, "Arca.PlatformSettings.get", fn ->
      case Arca.Repo.get(Row, key) do
        nil -> {:error, :not_found}
        %Row{} = row -> project(row)
      end
    end)
  end

  @doc """
  Every stored setting the installed declaration names, and the store
  revision, read in one statement so the two agree. A row of a key the
  declaration does not name (one a release no longer declares) is never
  read, so what it holds decides nothing. Before an installation, every row.
  """
  @spec all(Prima.Instance.t()) ::
          {:ok, %{revision: non_neg_integer(), settings: [row()]}}
          | {:error, :database_error | :instance_closed}
  def all(%Prima.Instance{} = instance) do
    Arca.Repo.Errors.on_file(instance, "Arca.PlatformSettings.all", fn ->
      rows = Arca.Repo.all(from(r in Row, where: ^declared_rows(), order_by: r.key))
      {[reserved], settings} = Enum.split_with(rows, &(&1.key == @revision_key))

      settings
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        case project(row) do
          {:ok, projected} -> {:cont, {:ok, [projected | acc]}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, projected} ->
          {:ok, %{revision: reserved.revision, settings: Enum.reverse(projected)}}

        error ->
          error
      end
    end)
  end

  @doc """
  Store `value` under `key` if the store revision still reads `revision`,
  raising it by one; answers the new store revision, which the row
  records. `{:error, :stale}` when another write raised it first.
  """
  @spec put(Prima.Instance.t(), key(), term(), non_neg_integer(), String.t() | nil) ::
          {:ok, pos_integer()}
          | {:error, :stale | :reserved | :unencodable | :database_error | :instance_closed}
  def put(%Prima.Instance{}, @revision_key, _value, _revision, _set_by), do: {:error, :reserved}

  # arca:db-raise-ok the insert runs inside `write/5`, which rescues.
  def put(%Prima.Instance{} = instance, key, value, revision, set_by)
      when is_binary(key) and is_integer(revision) and revision >= 0 and
             (is_binary(set_by) or is_nil(set_by)) do
    case Jason.encode(value) do
      {:ok, encoded} ->
        write(instance, key, revision, "Arca.PlatformSettings.put", fn next, now ->
          Arca.Repo.insert_all(
            Row,
            [%{key: key, value: encoded, revision: next, set_by: set_by, set_at: now}],
            on_conflict: {:replace, [:value, :revision, :set_by, :set_at]},
            conflict_target: :key
          )
        end)

      {:error, _reason} ->
        {:error, :unencodable}
    end
  end

  @doc """
  Remove `key`'s row, so it reads its default again, if the store revision
  still reads `revision`, raising it by one whether or not a row was there.
  """
  @spec delete(Prima.Instance.t(), key(), non_neg_integer()) ::
          {:ok, pos_integer()} | {:error, :stale | :reserved | :database_error | :instance_closed}
  def delete(%Prima.Instance{}, @revision_key, _revision), do: {:error, :reserved}

  # arca:db-raise-ok the delete runs inside `write/5`, which rescues.
  def delete(%Prima.Instance{} = instance, key, revision)
      when is_binary(key) and is_integer(revision) and revision >= 0 do
    write(instance, key, revision, "Arca.PlatformSettings.delete", fn _next, _now ->
      Arca.Repo.delete_all(from(r in Row, where: r.key == ^key))
    end)
  end

  # The store revision is raised by a conditional update of its row, so a
  # writer that read an older revision changes nothing: the transaction
  # holds the one write lock, so the update finds the revision as the last
  # writer left it.
  defp write(instance, key, revision, tag, change) do
    result =
      Arca.Repo.Errors.on_file(instance, tag, fn ->
        Arca.Repo.locking_transaction(fn ->
          next = revision + 1
          now = DateTime.utc_now()

          {raised, _} =
            from(r in Row, where: r.key == ^@revision_key and r.revision == ^revision)
            |> Arca.Repo.update_all(set: [revision: next, set_at: now])

          if raised != 1, do: Arca.Repo.rollback(:stale)

          change.(next, now)
          next
        end)
      end)

    # This server reads its own write at once.
    if match?({:ok, _}, result), do: invalidate(instance, key)
    result
  end

  defp declared_rows do
    case installed() do
      nil -> dynamic(true)
      installed -> dynamic([r], r.key in ^[@revision_key | Map.keys(installed)])
    end
  end

  defp project(%Row{} = row) do
    case Jason.decode(row.value) do
      {:ok, value} ->
        {:ok,
         %{
           key: row.key,
           value: value,
           revision: row.revision,
           set_by: row.set_by,
           set_at: row.set_at
         }}

      {:error, _reason} ->
        undecodable(row.key)
    end
  end

  # A value this module did not write reads as a store that cannot answer:
  # a refuse key refuses and a serve key serves its last value, never the
  # text itself.
  defp undecodable(key) do
    Logger.error("[Arca.PlatformSettings] the stored value of #{inspect(key)} is not JSON")
    {:error, :database_error}
  end
end
