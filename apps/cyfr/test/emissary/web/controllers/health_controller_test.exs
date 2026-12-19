# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.HealthControllerTest do
  use CyfrWeb.ConnCase, async: false

  # A machine that is not ready to serve, though the suite's CYFR is open:
  # the loopback listener still reaches the suite's CYFR, as the seam asks.
  defmodule UnreadyMachine do
    @moduledoc false
    @behaviour Cyfr.Instances.Resolver

    @impl true
    def boot, do: []

    @impl true
    def held, do: []

    @impl true
    def ready?, do: false

    @impl true
    def acquire(%Cyfr.Instances.Route{entry: :loopback}),
      do: {:ok, Arca.Test.SuiteBoot.instance()}

    def acquire(%Cyfr.Instances.Route{}), do: {:error, :unknown}
  end

  # A probe's result is cached under its CYFR's id.
  defp bust_ready_cache,
    do:
      Arca.Cache.invalidate(
        {{Emissary.Web.HealthController, :ready_cache}, Arca.Test.SuiteBoot.instance().id}
      )

  describe "GET /api/health" do
    test "returns ok status", %{conn: conn} do
      conn = get(conn, "/api/health")

      assert json_response(conn, 200)
      response = json_response(conn, 200)
      assert response["status"] == "ok"
    end

    test "includes service name", %{conn: conn} do
      conn = get(conn, "/api/health")

      response = json_response(conn, 200)
      assert response["service"] == "emissary"
    end

    test "returns JSON content type", %{conn: conn} do
      conn = get(conn, "/api/health")

      assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
    end
  end

  describe "the health rate limit" do
    # The `:health_throttle` pipeline's shipped ceiling: 60 requests a minute
    # from one address, the liveness and readiness probes counted together.
    test "refuses the probe past the shipped 60 a minute from one address", %{conn: conn} do
      conn = %{conn | remote_ip: {198, 51, 100, 60}}

      for n <- 1..60 do
        path = if rem(n, 2) == 0, do: "/api/health", else: "/api/health/ready"
        assert get(conn, path).status == 200
      end

      over = get(conn, "/api/health")
      assert over.status == 429
      assert [_seconds] = get_resp_header(over, "retry-after")
    end
  end

  describe "the machine's readiness on the loopback listener" do
    # The machine is asked before any CYFR: while it is not ready the probe
    # answers so, naming no opening and reading no CYFR's checks, even with
    # a CYFR open whose checks pass.
    test "a machine not ready is 503 not_ready, with a CYFR open", %{conn: conn} do
      bust_ready_cache()
      on_exit(&bust_ready_cache/0)
      assert [_open] = Cyfr.Instances.open_instances()
      Prima.Test.Env.put_persistent_term({Cyfr.Instances.Resolver, :impl}, UnreadyMachine)

      {response, log} =
        ExUnit.CaptureLog.with_log(fn -> json_response(get(conn, "/api/health/ready"), 503) end)

      assert response == %{"status" => "not_ready"}
      assert log =~ "[HealthController] not_ready: this machine is not ready to serve"
    end
  end

  describe "GET /api/health/ready" do
    test "returns ready with all subsystem checks", %{conn: conn} do
      conn = get(conn, "/api/health/ready")

      response = json_response(conn, 200)
      assert response["status"] == "ready"
      assert response["checks"]["database"] == "ok"
      assert response["checks"]["cache"] == "ok"
      assert response["checks"]["pubsub"] == "ok"
      assert response["checks"]["storage"] == "ok"
      assert response["checks"]["tool_registry"] == "ok"
      assert response["checks"]["resource_registry"] == "ok"
    end

    test "an empty but reachable database is still ready", %{conn: conn} do
      # A freshly migrated node has a schema and no rows. The probe asks
      # the database for a value it computes itself, so "nothing stored
      # yet" never reaches it — and a healthy node stays in rotation.
      bust_ready_cache()
      Arca.Repo.delete_all(Arca.Schemas.BuildRecord)

      response = json_response(get(conn, "/api/health/ready"), 200)
      assert response["status"] == "ready"
      assert response["checks"]["database"] == "ok"
    end

    test "an unreachable database is 503 not_ready, and says so", %{conn: conn} do
      # The pool will hand this process nothing, which is what a database
      # the node cannot reach looks like from here. What must not happen is
      # a 200 or the word "ready": either one puts a broken node back in
      # front of traffic.
      bust_ready_cache()

      on_exit(fn ->
        bust_ready_cache()
      end)

      # The probe reads its cache window first, a setting served from the
      # accessor's cache; read it now, while the pool still answers, since
      # a pool that hands out nothing raises rather than answering as an
      # unreachable database does.
      {:ok, _window} =
        Arca.PlatformSettings.effective(Arca.Test.SuiteBoot.instance(), "health_ready_cache_ms")

      {:ok, pool} = Arca.Instance.pool(Arca.Test.SuiteBoot.instance())
      Ecto.Adapters.SQL.Sandbox.mode(pool, :manual)

      response = json_response(get(conn, "/api/health/ready"), 503)
      assert response["status"] == "not_ready"
      assert response["checks"]["database"] == "failed"
    end

    test "a member that holds no slot in the cell is 503 not_ready, and says so", %{conn: conn} do
      # The readiness probe is how a member that lost its standing leaves
      # rotation: the endpoint answers 503 to everything but this probe
      # until the claim is won back, and the probe must not answer "ready"
      # meanwhile. It reads the cached standing, so it costs no query.
      bust_ready_cache()
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)

      on_exit(fn ->
        Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
        bust_ready_cache()
      end)

      response = json_response(get(conn, "/api/health/ready"), 503)
      assert response["status"] == "not_ready"
      assert response["checks"]["control_plane"] == "failed"

      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
      bust_ready_cache()

      response = json_response(get(conn, "/api/health/ready"), 200)
      assert response["status"] == "ready"
      assert response["checks"]["control_plane"] == "ok"
    end

    test "a probe's result is kept for the health_ready_cache_ms window", %{conn: conn} do
      # The window is read when a probe's result is stored: a long one keeps
      # answering the stored result while the standing it recorded changes.
      Cyfr.Test.Settings.put("health_ready_cache_ms", 60_000)
      bust_ready_cache()

      on_exit(fn ->
        Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
        bust_ready_cache()
      end)

      assert json_response(get(conn, "/api/health/ready"), 200)["status"] == "ready"

      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)
      assert json_response(get(conn, "/api/health/ready"), 200)["status"] == "ready"

      bust_ready_cache()
      assert json_response(get(conn, "/api/health/ready"), 503)["status"] == "not_ready"
    end

    # What the setting's sentence on the Platform page says of 0: it checks
    # every time, once an answer already kept has run out its time.
    test "a window of 0 keeps no new result, and an answer kept under the old window still answers until it ends",
         %{conn: conn} do
      Cyfr.Test.Settings.put("health_ready_cache_ms", 60_000)
      bust_ready_cache()

      on_exit(fn ->
        Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
        bust_ready_cache()
      end)

      assert json_response(get(conn, "/api/health/ready"), 200)["status"] == "ready"

      # Set to 0 with a result kept under the long window: it still answers.
      Cyfr.Test.Settings.put("health_ready_cache_ms", 0)
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)
      assert json_response(get(conn, "/api/health/ready"), 200)["status"] == "ready"

      # Once that result is gone, every probe is a check of its own.
      bust_ready_cache()
      assert json_response(get(conn, "/api/health/ready"), 503)["status"] == "not_ready"
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
      assert json_response(get(conn, "/api/health/ready"), 200)["status"] == "ready"
    end

    test "an unloaded operation table is 503 not_ready: its registry is not written", %{
      conn: conn
    } do
      # Boot writes the table before any listener, so this is a probe that
      # finds it unwritten. The table refuses every read by name until it is
      # loaded, and the probe answers that as not written, never a crash.
      bust_ready_cache()

      on_exit(fn ->
        bust_ready_cache()
      end)

      terms =
        for name <- [:operations, :streams, :resources], do: {Sanctum.Gate, name}

      saved = for key <- terms, do: {key, :persistent_term.get(key)}
      restore = fn -> for {key, term} <- saved, do: :persistent_term.put(key, term) end
      # Registered before the erasure: a case killed while the table is
      # erased runs no `after`, and every later case would read it unloaded.
      on_exit(restore)
      Enum.each(terms, &:persistent_term.erase/1)

      {response, log} =
        try do
          ExUnit.CaptureLog.with_log(fn -> json_response(get(conn, "/api/health/ready"), 503) end)
        after
          restore.()
          bust_ready_cache()
        end

      assert response["status"] == "not_ready"
      assert response["checks"]["tool_registry"] == "failed"
      assert response["checks"]["resource_registry"] == "failed"
      assert log =~ "tool_registry: {:error, :not_written}"
      assert log =~ "resource_registry: {:error, :not_written}"
    end

    test "a stranded probe key is overwritten, not accumulated", %{conn: conn} do
      # The probe writes ONE fixed key under the global `system/` root and
      # deletes it: a failed delete strands at most one object, which the
      # next probe's write overwrites. Bust the result cache so this
      # request runs a real probe.
      bust_ready_cache()

      ctx =
        Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
          user_id: "_test",
          permissions: [:storage_write],
          via: :system
        )

      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          ["system", "health", ".write_probe"],
          "stranded"
        )

      conn = get(conn, "/api/health/ready")
      assert json_response(conn, 200)["checks"]["storage"] == "ok"

      assert {:ok, []} =
               Arca.list_typed(Sanctum.Context.actor(ctx), ["system", "health"])
    end
  end
end
