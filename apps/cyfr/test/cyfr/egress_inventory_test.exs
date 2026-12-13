# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.EgressInventoryTest do
  @moduledoc """
  A mechanical inventory of everywhere this node speaks HTTP outward —
  the mirror of `Cyfr.IngressInventoryTest`.

  Outbound HTTP is where SSRF, credential leakage and unbounded buffering
  live, so each site must be a classified, deliberate act: the control
  plane's pinned transport, the object store, a guest's attached request
  through the control plane, the worker wire's CYFR side, and the builds
  wire's client.
  A new `Req`/`Finch`/`Mint`/`httpc` call fails here until someone
  classifies it — the fail-closed direction.

  The pure `Prima.Network` policy validates a supplied address and constructs
  pinned options. Sanctum owns DNS resolution; Sanctum.Egress sends
  control-plane requests, and the runtime owns the guest HTTP handlers, which
  connect to the address the control plane pinned and resolve nothing.
  A guest's request that names a connection is the one guest request the
  control plane makes itself (`Opus.Host.AttachedFetch`), to the
  address it pinned for it and resolving nothing more.

  Resolving an outbound name is inventoried beside sending to it: every
  site that resolves a host (`getaddr`) or pins a URL through the control
  plane's resolver (`Sanctum.Network.pin/2`) is classified. A guest's
  outbound target is pinned by the control plane (`Opus.Host.Egress`,
  the `egress_pin` host call), under the attempt's admitted authority.

  The runtime role is a Go process (`cyfr-locus role runtime`), outside
  this scan of the Elixir apps: its runners' fetches and its calls to
  CYFR's host API are its own tests', and its space reaches what the
  guard's route for it allows.

  The backends role is a Go process too (`cyfr-locus role backends`), its
  own egress arm: it spawns each stdio MCP program under the keeper
  (`locusbackends.Spawn`), whose processes reach the network as their
  commands do, and speaks to them only over their stdio. The role itself
  sends no HTTP; it is called out so this inventory is honest about its
  edge. CYFR reaches the role through `Sanctum.Egress`.
  """

  use ExUnit.Case, async: true

  @allowed %{
    # OCI, registry, MCP and OAuth token requests all connect through the
    # address Sanctum.Network validates, with streamed response ceilings.
    "apps/sanctum/lib/sanctum/egress.ex" => :pinned_owner,
    # S3-compatible object store — operator-configured endpoint, SigV4.
    "apps/arca/lib/arca/adapters/s3.ex" => :object_store,
    # A guest's attached request (`attached_fetch`), made by the control
    # plane itself because it carries a credential no runner or worker
    # service holds: the connection granted, the destination and the
    # grant's egress checked, the one pin CYFR took for it connected to on
    # a connection of the request's own, never pooled, no redirect
    # followed, the answer bounded and masked as it streams.
    "apps/cyfr/lib/opus/host/attached_fetch.ex" => :attached_fetch,
    # The worker wire, CYFR's side: `Prima.WorkerAPI` requests to the
    # operator-configured worker services (CYFR_LOCUS_RUNTIME_WORKERS), signed with each
    # service's dispatch key, bounded answers (`Prima.WorkerWire`); and the
    # pool wire to the same services, signed with each one's pool key, its
    # answer bounded and read strictly (`Prima.LocusPool`).
    "apps/cyfr/lib/opus/worker_client.ex" => :worker_client,
    # The builds wire, CYFR's side: `Prima.BuilderProtocol` requests to the
    # operator-configured Locus builds role (CYFR_LOCUS_BUILDS_KEY, beside
    # CYFR_LOCUS_BACKENDS_URL),
    # signed with the key derived from the service's, the answer bounded
    # while it streams (`Prima.BoundedBody`) and read strictly; and the pool
    # wire to the same role, signed with its pool key, the answer bounded
    # and read strictly (`Prima.LocusPool`).
    "apps/cyfr/lib/compendium/builds/client.ex" => :builds_client
  }

  @patterns [
    "Req.request(",
    "Req.get(",
    "Req.get!(",
    "Req.post(",
    "Req.post!(",
    "Finch.build(",
    "Finch.request(",
    "Mint.HTTP.connect(",
    ":httpc."
  ]

  # Every site that resolves an outbound host name.
  @resolvers %{
    # The control plane's one resolver: IPv4 first, IPv6 only when no IPv4
    # address resolves, the address pinned for the connection.
    "apps/sanctum/lib/sanctum/network.ex" => :control_plane_resolver,
    # The control plane's pinned transport, resolving through the above.
    "apps/sanctum/lib/sanctum/egress.ex" => :pinned_owner,
    # A guest's outbound target, pinned by the control plane under the
    # attempt's admitted authority (`egress_pin`), through the above.
    "apps/cyfr/lib/opus/host/egress.ex" => :guest_pin,
    # The source development stack's settings task asks whether every
    # address the local cyfr.run's two names resolve to is this machine's
    # loopback before the loop starts the server (`scripts/dev-stack.sh`);
    # it connects to nothing.
    "apps/cyfr/lib/mix/tasks/cyfr.locus.dev_stack.ex" => :dev_stack_check
  }

  @resolver_patterns ["getaddr(", "getaddrs(", "Sanctum.Network.pin("]

  # The operator's private targets (`CYFR_PRIVATE_EGRESS_TARGETS`) are the
  # control plane's own: its outbound callers reach them through
  # `Sanctum.Network` under `private_policy: :operator`. What decides a
  # guest's outbound target — the engine, and the execution domain whose
  # `Opus.Host.Egress` pins it under the attempt's authority — never
  # names them.
  @operator_targets [":operator", "private_egress_targets", "private_allowed?"]
  @guest_side ~w(apps/cyfr/lib/opus/**/*.ex apps/cyfr/lib/opus.ex)

  # The programs controller lives in the execution domain but decides no
  # guest's target: it is the control plane's own caller of its backends
  # service, which the operator's private targets name (compose's
  # `locus`): the backends wire's control calls and the pool wire's ask
  # (`Opus.Programs.Box.pool/3`). Nor do the outside tool servers: a
  # connection's URL is the one its admin defined, which may be among the
  # operator's private targets, checked when it is defined
  # (`Opus.ToolServers.Provider`) and pinned when its server posts to it
  # (`Opus.ToolServers.Server`). Exactly these files, and only for those
  # calls.
  @control_plane_callers ~w(
    apps/cyfr/lib/opus/programs/box.ex
    apps/cyfr/lib/opus/programs/session.ex
    apps/cyfr/lib/opus/tool_servers/provider.ex
    apps/cyfr/lib/opus/tool_servers/server.ex
  )

  defp root, do: Path.expand("../../../..", __DIR__)

  # The files under `globs` whose code (docs and comment lines aside) names
  # any of `patterns`, relative to the root.
  defp sites(patterns, globs \\ ["apps/*/lib/**/*.ex"]) do
    globs
    |> Enum.flat_map(&Prima.Test.SourceTree.files!(Path.join(root(), &1)))
    |> Enum.filter(fn path ->
      source =
        path
        |> Prima.Test.SourceTree.read()
        |> String.replace(~r/"""[\s\S]*?"""/, "")
        |> String.split("\n")
        |> Enum.reject(&String.match?(&1, ~r/^\s*#/))
        |> Enum.join("\n")

      Enum.any?(patterns, &String.contains?(source, &1))
    end)
    |> Enum.map(&Path.relative_to(&1, root()))
    |> Enum.sort()
  end

  test "every outbound HTTP site is classified" do
    found = sites(@patterns)
    allowed = @allowed |> Map.keys() |> Enum.sort()

    assert found == allowed,
           """
           the outbound-HTTP inventory changed.

           unclassified sites (add a row to @allowed with what they are,
           or route them through a pinned site above):
             #{inspect(found -- allowed)}

           stale rows (the site speaks no HTTP):
             #{inspect(allowed -- found)}
           """
  end

  test "every site that resolves an outbound host is classified" do
    found = sites(@resolver_patterns)
    allowed = @resolvers |> Map.keys() |> Enum.sort()

    assert found == allowed,
           """
           the outbound name-resolution inventory changed.

           unclassified sites (add a row to @resolvers with what they are,
           or resolve through a site above):
             #{inspect(found -- allowed)}

           stale rows (the site resolves no host):
             #{inspect(allowed -- found)}
           """
  end

  test "a guest's outbound target is never decided under the operator's private targets" do
    guest_side = sites(@operator_targets, @guest_side)

    assert guest_side -- @control_plane_callers == [],
           "the guest side names the operator's private targets"

    assert @control_plane_callers -- guest_side == [],
           "a control-plane caller no longer names the operator's targets: drop it"

    # The scan sees the control plane's own reader, so its silence above is
    # a finding rather than a pattern that matches nothing.
    assert "apps/sanctum/lib/sanctum/network.ex" in sites(@operator_targets)
  end

  test "the backends role's egress arm is where this inventory says, and sends no HTTP itself" do
    keeper = Path.join(root(), "apps/locus/keeper/internal")
    spawn = File.read!(Path.join(keeper, "wire/locusbackends/spawn.go"))
    assert spawn =~ ~s("/bin/sh", "-c") and spawn =~ ~r/Pool:\s+Pool,/
    assert File.read!(Path.join(keeper, "backends/session.go")) =~ "t.keeper.Spawn("

    sends_http = ~r/http\.(Client|Get|Post|NewRequest)|net\.Dial/
    # The pattern finds the runtime role's own calls, so its silence below
    # is a finding.
    assert File.read!(Path.join(keeper, "runtime/upstream.go")) =~ sends_http

    sending =
      for path <- Path.wildcard(Path.join(keeper, "backends/*.go")),
          not String.ends_with?(path, "_test.go"),
          File.read!(path) =~ sends_http,
          do: Path.relative_to(path, root())

    assert sending == []
  end
end
