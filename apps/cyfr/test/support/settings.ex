# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.Settings do
  @moduledoc """
  The suite's one way to set a platform setting: a row in the store, as an
  operator's write leaves it, read back through
  `Arca.PlatformSettings.effective/1` like every reader reads it; and to
  set a machine setting, where the boot writes it (`machine/2`).

  `install!/0` installs the roster's defaults with the suite's own values
  over them (`suite/0`): the test helper calls it once, after the boot
  installed the roster's. `put/2` validates the value with the roster's
  validator, stores it at the current store revision and drops the key's
  cached value; `reset/1` deletes the row and drops the cached value, so
  the key reads its installed default again.

  A row lives in the calling test's sandbox transaction and is gone when
  that test's connection is checked in, but the accessor's cache is one
  per node: the sandbox owner ages every cached setting once it has rolled
  the transaction back (`Arca.Test.Sandbox`). A caller that reaches no
  connection checks one out, owned by the test process, whose rollback
  comes as the test process ends, and the same aging is registered for
  the test's exit. Only a synchronous test, which runs alone, may call
  `put/2` or `reset/1`.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  alias Arca.PlatformSettings, as: Store
  alias Cyfr.Platform.Settings.Roster

  # A subscription stream would otherwise stay open to the production
  # bound: short enough that the graceful close is what the assertions
  # observe. The MCP rate limit keeps its shipped value: each MCP case test
  # comes from an address of its own (`Emissary.Web.ConnCase`).
  @suite %{"mcp_subscription_max_ms" => 50}

  @doc "The values the suite installs over the roster's defaults."
  @spec suite() :: %{String.t() => term()}
  def suite, do: @suite

  @doc "Install the roster's defaults with `suite/0` over them."
  @spec install!() :: :ok
  def install! do
    Roster.defaults()
    |> Map.new(fn {key, declared} ->
      case Map.fetch(@suite, key) do
        {:ok, value} -> {key, %{declared | default: value}}
        :error -> {key, declared}
      end
    end)
    |> Store.install_defaults!()
  end

  @doc """
  Store `value` under the rostered `key` for the rest of the calling test.
  A value the roster's validator refuses fails the test.
  """
  @spec put(String.t(), term()) :: :ok
  def put(key, value) when is_binary(key) do
    validated =
      case Roster.fetch(key) do
        {:ok, %{validator: validator}} ->
          case validator.(value) do
            {:ok, validated} -> validated
            {:error, form} -> flunk("#{key}=#{inspect(value)} #{form}")
          end

        :error ->
          flunk("#{inspect(key)} is not a rostered setting")
      end

    instance = connect!()
    {:ok, %{revision: revision}} = Store.all(instance)
    {:ok, _next} = Store.put(instance, key, validated, revision, "test")
    Store.invalidate(instance, key)
  end

  @doc """
  Set the machine setting written under `{:cyfr, key}`
  (`Cyfr.Platform.Settings.Roster.machine/0`) to `value` for the rest of
  the calling test, where the boot writes the operator's value and its
  accessor (`Cyfr.RuntimeConfig`) reads it. A value the roster's validator
  refuses fails the test. Its restore is registered before the change
  (`Prima.Test.Env.put_app_env/3`). Only a synchronous test, which runs
  alone, may call it.
  """
  @spec machine(atom(), term()) :: :ok
  def machine(key, value) when is_atom(key) do
    %{validator: validator} = Roster.machine(:cyfr, key)

    validated =
      case validator.(value) do
        {:ok, validated} -> validated
        {:error, form} -> flunk("#{key}=#{inspect(value)} #{form}")
      end

    Prima.Test.Env.put_app_env(:cyfr, key, validated)
  end

  @doc "Age `key`'s cached value past its lifetime (`Sanctum.Test.Settings.expire/1`)."
  @spec expire(String.t()) :: :ok
  defdelegate expire(key), to: Sanctum.Test.Settings

  @doc "Make the store unable to answer (`Sanctum.Test.Settings.break_store!/0`)."
  @spec break_store!() :: :ok
  defdelegate break_store!(), to: Sanctum.Test.Settings

  @doc "Delete `key`'s row, so it reads its installed default again."
  @spec reset(String.t()) :: :ok
  def reset(key) when is_binary(key) do
    instance = connect!()
    {:ok, %{revision: revision}} = Store.all(instance)
    {:ok, _next} = Store.delete(instance, key, revision)
    Store.invalidate(instance, key)
  end

  # The suite's CYFR, which the settings are written in. A process that
  # reaches a connection to its file already (its own, an allowance or a
  # shared owner's) writes through it, so every process the test shares it
  # with reads the row; only one with none checks one out of that
  # opening's pool, and ages the cache when the test has ended, as an
  # owner does.
  defp connect! do
    instance = Arca.Test.SuiteBoot.instance()

    try do
      Arca.Instance.bind(instance, fn -> Arca.Repo.query!("SELECT 1") end)
    rescue
      DBConnection.OwnershipError ->
        {:ok, pool} = Arca.Instance.pool(instance)
        :ok = Ecto.Adapters.SQL.Sandbox.checkout(pool)

        ExUnit.Callbacks.on_exit({__MODULE__, :checkout}, fn ->
          Store.invalidate(instance, :all)
        end)
    end

    instance
  end
end
