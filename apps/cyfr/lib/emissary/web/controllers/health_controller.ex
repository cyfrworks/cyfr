# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.HealthController do
  @moduledoc """
  Health check endpoints for load balancers and monitoring.

  - `/api/health` — liveness probe (always 200)
  - `/api/health/ready` — readiness probe (checks DB + cache)

  On the proxy or the tunnel the request is admitted for a CYFR
  (`CyfrWeb.Ingress.instance!/1`) and is that CYFR's readiness. The
  machine's own probe, on the loopback listener, is admitted for none
  (`CyfrWeb.Ingress`): it asks the machine first
  (`Cyfr.Instances.Resolver.ready?/0`), and while the machine is not ready
  answers 503, `{"status": "not_ready"}`, reading nothing an opening owns.
  A ready machine is ready when every live opening is
  (`Cyfr.Instances.open_instances/0`), and with none open it is ready: a
  machine of many CYFRs serves with none of them open. A probe's cached
  result is its CYFR's activation's, so it never outlives its opening.
  """

  use Emissary.Web, :controller

  require Logger

  def check(conn, _params) do
    json(conn, %{status: "ok", service: "emissary"})
  end

  # Probes from several monitors collapse onto one real check per window;
  # the DB query, PubSub round-trip and storage write are not free (on the
  # S3 adapter the write probe is a billable PUT per uncached hit).
  # Operators on an object store can lengthen the window, the
  # `health_ready_cache_ms` platform setting, without a release. It serves
  # a stale value, so the probe of a store that cannot answer still runs.
  @ready_cache_key {__MODULE__, :ready_cache}

  # An opening that ends under the probe takes its settings with it: its
  # result is kept for no window.
  defp ready_cache_ms(instance) do
    {:ok, ms} = Arca.PlatformSettings.effective(instance, "health_ready_cache_ms")
    ms
  rescue
    _gone -> 0
  catch
    :exit, _gone -> 0
  end

  def ready(conn, _params) do
    case Sanctum.ClientIp.ingress(conn) do
      :loopback -> machine_ready(conn)
      _admitted -> ready_under(conn, [CyfrWeb.Ingress.instance!(conn)])
    end
  end

  defp machine_ready(conn) do
    if Cyfr.Instances.Resolver.ready?() do
      ready_under(conn, Cyfr.Instances.open_instances())
    else
      Logger.warning("[HealthController] not_ready: this machine is not ready to serve")

      conn
      |> put_status(503)
      |> json(%{status: "not_ready"})
    end
  end

  # Each check passes only when it passes for every CYFR asked: the
  # worst answer of each is the one reported. None asked, none fails.
  defp ready_under(conn, instances) do
    checks =
      instances
      |> Enum.map(&cached_checks/1)
      |> Enum.reduce(%{}, &worse/2)

    all_ok = Enum.all?(checks, fn {_k, v} -> v == :ok or match?({:degraded, _}, v) end)

    status_code = if all_ok, do: 200, else: 503

    unless all_ok do
      Logger.warning("[HealthController] not_ready: #{inspect(checks)}")
    end

    conn
    |> put_status(status_code)
    |> json(%{
      status: if(all_ok, do: "ready", else: "not_ready"),
      checks:
        Map.new(checks, fn {k, v} ->
          # Anonymous callers get pass/fail only; raw DB/storage error
          # internals go to the log line above.
          case v do
            :ok -> {k, "ok"}
            {:degraded, _} -> {k, "degraded"}
            _ -> {k, "failed"}
          end
        end)
    })
  end

  defp worse(checks, acc),
    do: Map.merge(acc, checks, fn _k, a, b -> if rank(b) > rank(a), do: b, else: a end)

  defp rank(:ok), do: 0
  defp rank({:degraded, _}), do: 1
  defp rank(_failed), do: 2

  # Cache readiness results in ETS under the CYFR and the activation they
  # were probed under: another opening's result is a miss. If the table is
  # unavailable, run the checks and report the cache failure.
  defp cached_checks(%Prima.Instance{id: id, activation: activation} = instance) do
    key = {@ready_cache_key, id}

    case Arca.Cache.get(key) do
      {:ok, {^activation, checks}} ->
        checks

      _miss_or_another_opening ->
        checks = run_checks(instance)
        Arca.Cache.put(key, {activation, checks}, ready_cache_ms(instance))
        checks
    end
  end

  defp run_checks(instance) do
    %{
      database: check_database(instance),
      cache: check_cache(),
      pubsub: check_pubsub(),
      storage: check_storage(instance),
      # The operation table and its resource index are written once at
      # boot, before any listener: each check says its term is there.
      tool_registry: check_written(&Sanctum.Catalog.operations/0),
      resource_registry: check_written(&Sanctum.Resources.table/0),
      # A boot that lost its control-plane lease is not ready: the endpoint
      # answers 503 to everything but this probe until the claim is won back.
      control_plane:
        if(Arca.ControlPlane.held?(instance),
          do: :ok,
          else: {:error, "control plane ownership lost"}
        ),
      # Degrading, never failing: a control-plane node without the engine
      # still serves everything else, and the probe says so instead of
      # flapping the container.
      execution: if(Opus.available?(), do: :ok, else: {:degraded, "engine unavailable"})
    }
  end

  # A check failure is kept as it came, for the not-ready log line, the
  # only place it is read: the probe's body says pass or fail.
  #
  # `Arca.Health` owns what "the database answers" means and keeps an
  # outage apart from an empty database: the probe reads no table, so a
  # freshly migrated node is ready and an unreachable one is not. The
  # rescue is the belt its siblings here also wear — nothing on this path
  # may turn a probe into a 500.
  defp check_database(instance) do
    case Arca.Health.check(Prima.Actor.system(instance)) do
      :ok -> :ok
      {:error, {:unavailable, why}} -> {:error, why}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Prima.LogFilter.exception_message(e)}
  end

  defp check_cache do
    if :ets.whereis(Arca.Cache.table_name()) != :undefined do
      :ok
    else
      {:error, :ets_missing}
    end
  end

  # The readiness probe's directory under the `system/` global root.
  @probe_dir ["system", "health"]

  # Round-trips a tiny write through Arca so a full disk, a read-only volume,
  # or broken object-store credentials flip readiness while the node runs.
  defp check_storage(instance) do
    ctx =
      Sanctum.Context.internal(instance,
        via: :system,
        user_id: "_health_probe",
        permissions: [:storage_read, :storage_write]
      )

    # ONE fixed key: the put overwrites whatever a past failed delete
    # stranded, so the probe self-cleans without listing or sweeping the
    # directory, which on an object store would be a billable LIST and
    # batch DELETE per cache window of an unauthenticated endpoint.
    # Concurrent probes racing on the shared key are covered by the
    # `:not_found` arm below. "system" is in
    # `Arca.Storage.global_prefixes/0`, the one kind of root the probe's
    # system actor may write.
    path = @probe_dir ++ [".write_probe"]

    with :ok <-
           Arca.put(
             Sanctum.Context.actor(ctx),
             path,
             Integer.to_string(System.system_time(:second))
           ) do
      case Arca.delete(Sanctum.Context.actor(ctx), path) do
        :ok ->
          :ok

        {:error, :not_found} ->
          # A concurrent probe's delete won the race — the write already
          # proved the store.
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Prima.LogFilter.exception_message(e)}
  end

  defp check_pubsub do
    nonce = System.unique_integer([:positive])
    topic = Cyfr.Bus.health_check(nonce)

    :ok = Cyfr.Bus.subscribe_host(topic)
    :ok = Cyfr.Bus.broadcast_host(topic, Cyfr.Bus.Ping.new(nonce))

    result =
      receive do
        %Cyfr.Bus.Ping{nonce: ^nonce} -> :ok
      after
        1_000 -> {:error, :pubsub_timeout}
      end

    Cyfr.Bus.unsubscribe_host(topic)
    result
  rescue
    e -> {:error, Prima.LogFilter.exception_message(e)}
  end

  # An unwritten term is `:persistent_term`'s `ArgumentError`, or the
  # operation table's own refusal to be read before boot loaded it.
  defp check_written(read) do
    if is_map(read.()), do: :ok, else: {:error, :not_written}
  rescue
    ArgumentError -> {:error, :not_written}
    Sanctum.Catalog.NotLoadedError -> {:error, :not_written}
  end
end
