# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Integration.Runtime.PinnedFetchTest do
  @moduledoc """
  A guest's pinned request under a standing always reaches its upstream
  however the guest spells its URL. The runner asks CYFR for the pin with
  the guest's URL, and the keeper asks again before it connects with the
  URL it sends, written of the pin and the runner's frame; CYFR binds the
  request's number to the digest of the URL as the keeper sends it
  (`Opus.Host.Egress`), so a bare origin, an upper-case scheme or a
  fragment is the request the keeper rechecks, never `call_mismatch`.

  The runtime's test reagent (`tests/wasm/probe`), its
  `test:probe/api@0.1.0#in-turn`, fetches each URL from a loopback upstream
  that answers the request target it received.
  """

  use ExUnit.Case, async: false

  @moduletag timeout: 180_000
  @moduletag :capture_log

  @probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @probe_wit Path.expand("../../../../../tests/wasm/probe/wit", __DIR__)
  @in_turn "test:probe/api@0.1.0#in-turn"
  @loopback %{
    "domains" => ["127.0.0.1"],
    "methods" => ["GET"],
    "schemes" => ["http"],
    "private_ips" => ["127.0.0.1"]
  }

  defmodule Target do
    @moduledoc "A loopback upstream that answers the request target it received."
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{query_string: ""} = conn, _opts), do: send_resp(conn, 200, conn.request_path)

    def call(conn, _opts),
      do: send_resp(conn, 200, conn.request_path <> "?" <> conn.query_string)
  end

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir = Path.join(System.tmp_dir!(), "pinned_fetch_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(run_dir) end)

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(run_dir, "data")})
    Cyfr.Test.Sandbox.stop_work_on_exit()
    :ok
  end

  for {label, scheme, suffix, target} <- [
        {"with a path", "http", "/x", "/x"},
        {"of a bare origin", "http", "", "/"},
        {"with an upper-case scheme", "HTTP", "/x", "/x"},
        {"with a query and a fragment", "http", "/x?q=1#part", "/x?q=1"}
      ] do
    test "a fetch #{label} under a standing always reaches its upstream" do
      upstream =
        start_supervised!(
          {Bandit, plug: Target, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(upstream)
      {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
      Sanctum.TestContext.ready!(ctx.athanor_id)
      ref = publish_probe!(ctx, %{"egress" => @loopback})
      always!(ctx, ref, "http 127.0.0.1")

      fetch = %{
        "method" => "get",
        "url" => unquote(scheme) <> "://127.0.0.1:#{port}" <> unquote(suffix),
        "headers" => [],
        "body" => "",
        "fill" => 0,
        "connection" => nil,
        "end" => true
      }

      call = %{"function" => @in_turn, "args" => %{"ops" => [%{"fetch" => fetch}]}}

      assert {:ok, %{status: :completed, output: output}} =
               Opus.run_root(ctx, ref <> ":1.0.0", call, [])

      assert %{"results" => [%{"ok" => %{"fetched" => %{"status" => 200, "body" => body}}}]} =
               output,
             inspect(output)

      assert Base.decode64!(body) == unquote(target)
    end
  end

  # The person's standing always for the probe's `line`, for the runs they
  # start: its fetch's pin runs unasked.
  defp always!(ctx, ref, line) do
    {:ok, %Prima.EntryRef{name: name}} = Prima.EntryRef.parse(ref)

    {:ok, _standing} =
      Sanctum.Questions.set(
        ctx,
        "local",
        name,
        line,
        Sanctum.Questions.line_digest(line),
        %Prima.Question.Standing{effect: :allow, caller: :person}
      )
  end

  # The probe, published as a reagent of the person's own that asks for
  # `caps`.
  defp publish_probe!(ctx, caps) do
    name = "pinned-probe-#{System.unique_integer([:positive])}"
    manifest = %{"name" => name, "version" => "1.0.0", "caps" => caps}

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        File.read!(@probe),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: probe_wit()
      )

    "r:local." <> name
  end

  # The probe's WIT folder as registration reads it beside the component.
  defp probe_wit do
    for path <- Path.wildcard(Path.join(@probe_wit, "**/*.wit")),
        do: {["wit" | Path.split(Path.relative_to(path, @probe_wit))], File.read!(path)}
  end
end
