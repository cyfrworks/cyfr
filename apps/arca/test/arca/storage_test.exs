# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.StorageTest do
  use ExUnit.Case, async: true

  alias Arca.Storage

  describe "validate_path!/1" do
    test "accepts valid path segments" do
      assert :ok = Storage.validate_path!(["executions", "exec_123", "started.json"])
    end

    test "accepts single segment" do
      assert :ok = Storage.validate_path!(["entries"])
    end

    test "accepts empty list" do
      assert :ok = Storage.validate_path!([])
    end

    test "rejects path traversal with .." do
      assert_raise ArgumentError, ~r/Path traversal rejected/, fn ->
        Storage.validate_path!(["executions", "..", "..", "etc", "passwd"])
      end
    end

    test "rejects .. even as first segment" do
      assert_raise ArgumentError, ~r/Path traversal rejected/, fn ->
        Storage.validate_path!(["..", "secret"])
      end
    end

    test "rejects .. as only segment" do
      assert_raise ArgumentError, ~r/Path traversal rejected/, fn ->
        Storage.validate_path!([".."])
      end
    end

    test "rejects single dot and empty segments" do
      # `"."` names the parent directory itself (an athanor id of "." would
      # be the all-athanors root) and `""` is not a name — both fail closed.
      assert_raise ArgumentError, ~r/Path traversal rejected/, fn ->
        Storage.validate_path!([".", "file.txt"])
      end

      assert_raise ArgumentError, ~r/empty segments/, fn ->
        Storage.validate_path!(["data", "", "file.txt"])
      end

      assert_raise ArgumentError, ~r/encoded dot segments/, fn ->
        Storage.validate_path!(["%2e", "file.txt"])
      end
    end

    test "allows segments containing .. in names" do
      assert :ok = Storage.validate_path!(["file..bak", "test"])
    end
  end

  describe "physical_segments/2" do
    defp ath_actor do
      %{Arca.Test.Actor.in_athanor("ath_x") | user_id: "u", authenticated: true}
    end

    test "everything an athanor owns lives under athanors/{id} — the actor's id, verbatim" do
      assert Storage.physical_segments(ath_actor(), ["entries", "local", "t"]) ==
               ["athanors", "ath_x", "entries", "local", "t"]

      assert Storage.physical_segments(ath_actor(), ["threads", "thread_1", "a.png"]) ==
               ["athanors", "ath_x", "threads", "thread_1", "a.png"]

      # The one spelling: the Local sweep walks the same root this mapping
      # writes under, via tenant_physical_root/0 — never a second literal.
      assert hd(Storage.physical_segments(ath_actor(), ["data"])) ==
               Storage.tenant_physical_root()
    end

    test "the guest scope is a sibling of the host scopes" do
      # The guest's `data/` is the athanor's `data/` root, so a `data/`
      # grant physically cannot reach aqua/, threads/ or any other
      # host scope — they are siblings, not children.
      assert Storage.physical_segments(ath_actor(), ["data", "notes.txt"]) ==
               ["athanors", "ath_x", "data", "notes.txt"]

      assert Storage.physical_segments(ath_actor(), ["aqua", "agent.json"]) ==
               ["athanors", "ath_x", "aqua", "agent.json"]
    end

    test "the empty path is the athanor's whole tree" do
      # The storage cap's one walk: everything the athanor owns, entries
      # included.
      assert Storage.physical_segments(ath_actor(), []) == ["athanors", "ath_x"]
    end

    test "globals stay at the storage root" do
      assert Storage.physical_segments(ath_actor(), ["cache", "oci", "d"]) == [
               "cache",
               "oci",
               "d"
             ]

      assert Storage.physical_segments(ath_actor(), ["system", "health", ".write_probe"]) ==
               ["system", "health", ".write_probe"]
    end

    test "seed media is not tenant storage" do
      assert_raise ArgumentError, ~r/seed media/, fn ->
        Storage.physical_segments(ath_actor(), ["seed", "entries", "x"])
      end

      assert_raise ArgumentError, ~r/seed media/, fn ->
        Storage.physical_segments(ath_actor(), ["seed", "aqua", "agent.json"])
      end
    end

    test "the bare entries root is the athanor's own entries subtree" do
      assert Storage.physical_segments(ath_actor(), ["entries"]) ==
               ["athanors", "ath_x", "entries"]
    end

    test "an actor without an athanor cannot name an entry path (fail closed)" do
      for unresolved <- [
            Arca.Test.Actor.platform(),
            %Prima.Actor{instance: Arca.Test.Actor.instance(), athanor_id: ""}
          ] do
        assert_raise ArgumentError, ~r/a resolved athanor_id is required/, fn ->
          Storage.physical_segments(unresolved, ["entries", "local", "t"])
        end
      end
    end
  end

  describe "global_prefixes/0" do
    test "returns expected prefixes" do
      prefixes = Storage.global_prefixes()
      assert "cache" in prefixes
      assert "system" in prefixes
      refute "call_logs" in prefixes
    end

    test "returns a list" do
      assert is_list(Storage.global_prefixes())
    end
  end

  describe "tenant_segments/1" do
    test "the athanor id names the tenant directory (the identity is not in the path)" do
      actor = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        user_id: "user_1",
        athanor_id: "ath_acme",
        authenticated: true
      }

      # The person ("user_1") is identity-only and does NOT appear in the path.
      assert Storage.tenant_segments(actor) == ["ath_acme"]
    end

    test "nothing but the athanor determines the path" do
      named = %{Arca.Test.Actor.in_athanor("ath_acme") | user_id: "u", request_id: "req_1"}
      bare = Arca.Test.Actor.in_athanor("ath_acme")

      assert Storage.tenant_segments(named) == Storage.tenant_segments(bare)
      assert Storage.tenant_segments(named) == ["ath_acme"]
    end

    test "raises when the actor has no athanor (fail closed)" do
      # A resolved athanor is required to name a tenant directory; a nil
      # means a caller reached here around the chokepoint that resolves one.
      actor = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        user_id: "user_1",
        athanor_id: nil,
        authenticated: false
      }

      assert_raise ArgumentError, ~r/a resolved athanor_id is required/, fn ->
        Storage.tenant_segments(actor)
      end
    end

    test "raises for a platform actor with no athanor too" do
      actor = Arca.Test.Actor.platform(user_id: "system")

      assert_raise ArgumentError, ~r/a resolved athanor_id is required/, fn ->
        Storage.tenant_segments(actor)
      end
    end

    test "rejects an athanor_id outside the strict id grammar" do
      # `".."` escapes, and `"."` IS the all-athanors root once joined and
      # expanded — the grammar has no dots or slashes at all.
      for bad <- ["..", ".", "a/b", "a.b", "%2e"] do
        actor = %Prima.Actor{
          instance: Arca.Test.Actor.instance(),
          user_id: "user_1",
          athanor_id: bad,
          authenticated: true
        }

        assert_raise ArgumentError, ~r/invalid athanor_id/, fn ->
          Storage.tenant_segments(actor)
        end
      end
    end
  end

  describe "authorize_path/2" do
    test "an athanor's entry tree is its own — the path is tenant-relative" do
      actor = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        user_id: "u",
        athanor_id: "ath_a",
        authenticated: true
      }

      assert :ok = Storage.authorize_path(actor, ["entries", "local", "r"])
      assert :ok = Storage.authorize_path(actor, ["entries"])
    end

    test "the seed bundle is readable only by a system actor" do
      member = %{Arca.Test.Actor.in_athanor("ath_a") | user_id: "u", authenticated: true}

      # An operator reading across athanors is platform SCOPE, which is a
      # different authority from `system`: it widens a read, it does not
      # open a shared path.
      platform = %{Arca.Test.Actor.in_athanor("ath_a") | user_id: "op", scope: :platform}

      seed = %{
        Arca.Test.Actor.platform()
        | user_id: "_seed",
          athanor_id: "ath_a",
          scope: :athanor
      }

      assert {:error, :forbidden} = Storage.authorize_path(member, ["seed", "entries"])
      assert {:error, :forbidden} = Storage.authorize_path(platform, ["seed", "aqua"])
      assert :ok = Storage.authorize_path(seed, ["seed", "entries", "local"])
      assert :ok = Storage.authorize_path(seed, ["seed", "aqua", "agent.json"])
    end

    test "tenant-prefixed paths are not gated here; the global roots are the server's" do
      actor = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        user_id: "u",
        athanor_id: "ath_a",
        authenticated: true
      }

      assert {:error, :forbidden} = Storage.authorize_path(actor, ["config", "retention.json"])
      assert :ok = Storage.authorize_path(actor, ["data", "notes.txt"])
      assert {:error, :forbidden} = Storage.authorize_path(actor, ["cache", "oci", "x"])
      assert {:error, :forbidden} = Storage.authorize_path(actor, ["system", "health"])

      assert :ok = Storage.authorize_path(Arca.Test.Actor.platform(), ["cache", "oci", "x"])
      assert :ok = Storage.authorize_path(Arca.Test.Actor.platform(), ["system", "health"])
    end

    test "an unknown first segment is refused for every actor" do
      actor = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        user_id: "u",
        athanor_id: "ath_a",
        authenticated: true
      }

      assert {:error, :forbidden} = Storage.authorize_path(actor, ["scratch", "hello.txt"])
      assert {:error, :forbidden} = Storage.authorize_path(actor, ["guest", "x.txt"])

      assert {:error, :forbidden} =
               Storage.authorize_path(Arca.Test.Actor.platform(), ["scratch"])
    end
  end

  describe "classify/1 and tenant_roots/0" do
    test "the tenant roster is closed, and every scope classifies" do
      assert Storage.tenant_roots() ==
               ~w(aqua entries threads notes payloads staging objects data)

      for root <- Storage.tenant_roots() do
        assert Storage.classify([root, "x"]) == :tenant
      end

      assert Storage.classify([]) == :tenant
      assert Storage.classify(["seed", "entries"]) == :seed
      assert Storage.classify(["cache", "oci"]) == :global
      assert Storage.classify(["system", "health"]) == :global
      assert Storage.classify(["scratch", "x"]) == :invalid
      assert Storage.classify(["guest", "x"]) == :invalid
    end

    test "physical_segments refuses an unknown root instead of minting a subtree" do
      assert_raise ArgumentError, ~r/unknown storage root/, fn ->
        Storage.physical_segments(ath_actor(), ["scratch", "hello.txt"])
      end
    end

    test "the guest scope map names only tenant scopes" do
      assert Storage.guest_scopes() == %{"data" => "data", "entries" => "entries"}

      for {_guest, physical} <- Storage.guest_scopes() do
        assert physical in Storage.tenant_roots()
      end
    end
  end

  describe "the offers' and receipts' prefixes" do
    test "live under the reserved payloads root, host-only and invisible to a person" do
      assert Storage.offers_prefix() == ["payloads", "offers"]
      assert Storage.receipts_prefix() == ["payloads", "receipts"]

      for [root | _] <- [Storage.offers_prefix(), Storage.receipts_prefix()] do
        assert root in Storage.reserved_roots()
        assert Storage.tier(root) == :system
        refute root in Map.values(Storage.guest_scopes())
      end

      refute Storage.staging_root() in [
               hd(Storage.offers_prefix()),
               hd(Storage.receipts_prefix())
             ]
    end

    test "a member's write under either is refused before any adapter is asked" do
      member = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        athanor_id: "ath_prefix_member",
        user_id: "usr_member"
      }

      for prefix <- [Storage.offers_prefix(), Storage.receipts_prefix()] do
        path = prefix ++ ["ofr_x", "a.txt"]
        assert {:error, :forbidden} = Arca.put(member, path, "x")
        assert {:error, :forbidden} = Arca.put_if_none_match(member, path, "x")
        assert {:error, :forbidden} = Arca.delete(member, path)
      end
    end
  end

  describe "the layout table (derived rosters)" do
    test "the rosters are consistent views of one layout" do
      # Every roster is derived from @layout; these pin the derived values
      # so an edited row cannot silently reshape a roster.
      assert Enum.sort(Storage.tenant_roots()) ==
               ~w(aqua data entries notes objects payloads staging threads)

      assert Enum.sort(Storage.global_prefixes()) == ~w(cache shared system)
      assert Enum.sort(Storage.seed_roots()) == ~w(aqua entries)
      assert Enum.sort(Storage.overlay_roots()) == ~w(aqua entries)
      assert Storage.reserved_roots() == ~w(payloads staging objects)
      assert Storage.guest_scopes() == %{"data" => "data", "entries" => "entries"}

      # The console tier: what a person sees of the tree, system absent.
      assert Storage.console_folders() == [
               %{name: "data", root: "data", tier: :open},
               %{name: "aqua", root: "aqua", tier: :shaped},
               %{name: "entries", root: "entries", tier: :shaped},
               %{name: "threads", root: "threads", tier: :removable},
               %{name: "notes", root: "notes", tier: :read}
             ]

      assert Storage.console_scopes() == %{
               "data" => "data",
               "aqua" => "aqua",
               "entries" => "entries",
               "threads" => "threads",
               "notes" => "notes"
             }

      assert Storage.tier("payloads") == :system
      assert Storage.tier("staging") == :system
      assert Storage.tier("cache") == :system
      assert Storage.tier("shared") == :system
      assert Storage.tier("data") == :open
      assert Storage.tier("threads") == :removable
      assert Storage.tier("notes") == :read
      assert Storage.tier("guest") == nil
      assert Storage.tier("nope") == nil
      assert Enum.all?(Storage.console_folders(), &(&1.root in Storage.tenant_roots()))

      # The classes partition: no root is both tenant and global; every
      # seed root, overlay root and guest-scope target is a tenant root;
      # every overlay root has an installed locator (the unit shapes are
      # the locators' own — their tests witness them).
      assert Storage.tenant_roots() -- Storage.global_prefixes() == Storage.tenant_roots()
      assert Enum.all?(Storage.seed_roots(), &(&1 in Storage.tenant_roots()))
      assert Enum.all?(Storage.overlay_roots(), &(&1 in Storage.tenant_roots()))
      assert Enum.all?(Map.values(Storage.guest_scopes()), &(&1 in Storage.tenant_roots()))

      locators = Arca.Storage.UnitLocator.impl!()
      assert Enum.sort(Map.keys(locators)) == Enum.sort(Storage.overlay_roots())

      for {_root, mod} <- locators do
        assert Code.ensure_loaded?(mod) and function_exported?(mod, :locate, 1)
      end
    end

    test "locate/1 routes through the installed locator, and only there" do
      assert Storage.locate(["data", "x"]) == :not_overlaid
      assert Storage.locate(["payloads", "sha256", "x"]) == :not_overlaid
      assert Storage.locate([]) == :not_overlaid
      assert Storage.locate(["entries"]) == :above_unit
      assert Storage.locate(["aqua"]) == :above_unit

      assert {:dir, _, _} = Storage.locate(["entries", "local", "r", "n", "1.0.0"])
      assert {:file, _} = Storage.locate(["aqua", "crew", "a.md"])
    end

    test "seed_prefix/1 spells the seed vocabulary, and only for seed roots" do
      for root <- Storage.seed_roots() do
        assert Storage.seed_prefix(root) == ["seed", root]
        assert Storage.classify(Storage.seed_prefix(root) ++ ["x"]) == :seed
      end

      assert_raise FunctionClauseError, fn -> Storage.seed_prefix("data") end
      assert_raise FunctionClauseError, fn -> Storage.seed_prefix("nope") end
    end

    test "valid_guest_path?/1 speaks exactly the guest vocabulary" do
      assert Storage.valid_guest_path?("")
      assert Storage.valid_guest_path?("data")
      assert Storage.valid_guest_path?("data/")
      assert Storage.valid_guest_path?("data/notes.txt")
      assert Storage.valid_guest_path?("entries/local/r/x/0.1.0/reagent.wasm")

      refute Storage.valid_guest_path?("aqua/agent.json")
      refute Storage.valid_guest_path?("threads/thread_1")
      # Refused as a host scope, not as an unknown root.
      assert "threads" in Storage.tenant_roots()
      refute Storage.valid_guest_path?("guest/notes.txt")
      refute Storage.valid_guest_path?("datax/notes.txt")
      refute Storage.valid_guest_path?("*")
    end
  end

  describe "Arca.exists?/2 is a total predicate" do
    test "a traversal segment under a legal root answers false, never raises" do
      actor = Arca.Test.Actor.local()

      refute Arca.exists?(actor, ["data", "..", "aqua"])
      refute Arca.exists?(actor, ["data", ".."])
      refute Arca.exists?(actor, ["nope", "x"])
      refute Arca.exists?(actor, ["data", String.duplicate("a", 500)])

      # Every other facade entry keeps failing loud on the same input.
      assert_raise ArgumentError, fn ->
        Arca.get(actor, ["data", "..", "aqua"])
      end
    end

    test "an athanor-less actor answers false for a tenant path, never raises" do
      actor = Arca.Test.Actor.platform()

      refute Arca.exists?(actor, ["data", "x"])
      refute Arca.exists?(actor, ["entries"])

      refute Arca.exists?(%Prima.Actor{instance: Arca.Test.Actor.instance(), athanor_id: ""}, [
               "data",
               "x"
             ])

      # Every other facade entry refuses the same actor loudly rather than
      # answering an empty result, and the raise stays under the facade,
      # for anything that reaches an adapter directly.
      assert {:error, :no_athanor} = Arca.get(actor, ["data", "x"])

      assert {:error, :no_athanor} =
               Arca.list(%Prima.Actor{instance: Arca.Test.Actor.instance(), athanor_id: ""}, [
                 "data"
               ])

      assert_raise ArgumentError, ~r/a resolved athanor_id is required/, fn ->
        Arca.Storage.tenant_segments(actor)
      end
    end
  end

  describe "mutating ops refuse root and scope-root paths" do
    # The refusals fire before any adapter dispatch: the athanor root and
    # the scope roots are directories, never objects — a put there would
    # wedge the tree (a regular file where the tree root belongs).
    #
    # A mutation that passes the path gate reaches the storage cap, which
    # the settings accessor reads from the store, so the tests
    # that exercise a deeper path need a sandbox owner.
    setup tags do
      Arca.Test.Sandbox.setup!(tags)
      :ok
    end

    test "put/append/delete below depth 2 answer {:error, :invalid_path}" do
      actor = Arca.Test.Actor.local()

      assert {:error, :invalid_path} = Arca.put(actor, [], "x")
      assert {:error, :invalid_path} = Arca.put(actor, ["data"], "x")
      assert {:error, :invalid_path} = Arca.append(actor, ["data"], "x")
      assert {:error, :invalid_path} = Arca.delete(actor, ["data"])

      # Globals are covered by the same gate.
      assert {:error, :invalid_path} = Arca.put(Arca.Test.Actor.platform(), ["cache"], "x")
    end

    test "a multi-level string segment counts as its real depth" do
      actor = Arca.Test.Actor.local()

      # `"data/…"` normalizes to two segments before the gate runs, so the
      # gate cannot regress to counting pre-split shapes.
      assert :ok = Arca.put(actor, ["data/depth_gate_pin.txt"], "x")
      assert :ok = Arca.delete(actor, ["data/depth_gate_pin.txt"])
    end

    test "delete_tree keeps working on the whole tree and on a scope" do
      actor = Arca.Test.Actor.local()

      assert :ok = Arca.put(actor, ["data", "depth_gate_tree", "a.txt"], "x")
      assert :ok = Arca.delete_tree(actor, ["data", "depth_gate_tree"])
    end
  end

  describe "read_subtree_via/4" do
    defmodule HangingAdapter do
      @moduledoc false
      use Arca.Storage.TestDouble

      def list_recursive(_ctx, path), do: {:ok, [path ++ ["stuck.txt"]]}
      def list_typed(_ctx, _path), do: {:ok, []}

      def get(_ctx, _path) do
        Process.sleep(:infinity)
      end

      # Its listing always names the stuck leaf, so a prefix listing is
      # that listing; and every call that reads first — a conditional
      # replace, the versioned read — is the read that never returns.
      def list_prefix(ctx, path), do: list_recursive(ctx, path)
      def put_if_match(ctx, path, _content, _precondition), do: get(ctx, path)
      def get_for_update(ctx, path), do: get(ctx, path)
    end

    test "a leaf read that hangs past the deadline is a typed error, not an exit" do
      # The callers of a bulk read are request handlers; a hung adapter must
      # answer as an error tuple — never kill the caller.
      actor = Arca.Test.Actor.in_athanor("ath_x")

      assert {:error, {:subtree_read_failed, ["data", "sub", "stuck.txt"], :timeout}} =
               Storage.read_subtree_via(HangingAdapter, actor, ["data", "sub"], timeout: 50)
    end
  end
end

defmodule Arca.StorageLocatorWiringTest do
  # Mutates the global unit-locator port — must not run beside the async
  # suites that call locate/1.
  use ExUnit.Case, async: false

  alias Arca.Storage.UnitLocator

  test "install!/1 fails loud on a registry that does not match the layout" do
    original = UnitLocator.impl!()
    on_exit(fn -> UnitLocator.install!(original) end)

    # A missing root is a boot error, not a first-touch surprise. The
    # failed install never clobbers the previously installed registry, so
    # locate/1 keeps answering while this raises.
    assert_raise ArgumentError, ~r/must name exactly the overlaid roots/, fn ->
      UnitLocator.install!(Map.delete(original, "aqua"))
    end

    assert UnitLocator.impl!() == original
    assert {:file, _} = Arca.Storage.locate(["aqua", "crew", "a.md"])

    # A root wired to a module without locate/1 is refused too.
    assert_raise ArgumentError, ~r/does not implement/, fn ->
      UnitLocator.install!(%{original | "aqua" => String})
    end

    assert UnitLocator.impl!() == original
  end

  test "an overlaid path asked before the boot write raises, and a plain one does not" do
    original = UnitLocator.impl!()
    on_exit(fn -> UnitLocator.install!(original) end)

    UnitLocator.reset()

    error =
      assert_raise UnitLocator.NotInstalledError, fn ->
        Arca.Storage.locate(["aqua", "crew", "a.md"])
      end

    assert error.message =~ "Arca.Storage.UnitLocator.install!/1"
    assert_raise UnitLocator.NotInstalledError, fn -> UnitLocator.impl!() end

    # A path no locator shapes needs none installed to say so.
    assert Arca.Storage.locate(["data", "x"]) == :not_overlaid
  end
end

defmodule Arca.StorageOffersSweepTest do
  @moduledoc """
  The offers' snapshots and the receipts' custody copies are not the
  staging sweep's, whatever their age, and the facade's conditional
  create is a capped, accounted tenant write that never overwrites.
  """

  use ExUnit.Case, async: false

  defmodule Refusing do
    @moduledoc false
    @behaviour Prima.Caps
    @impl Prima.Caps
    def check_counted(%Prima.Actor{}, _key, count) when is_function(count, 0), do: :ok
    @impl Prima.Caps
    def check_storage(%Prima.Actor{}, _incoming),
      do: {:error, {:limit_reached, :athanor_storage_bytes, 0}}
  end

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    athanor = "ath_offers_sweep_#{System.unique_integer([:positive])}"

    actor = %Prima.Actor{
      instance: Arca.Test.Actor.instance(),
      athanor_id: athanor,
      user_id: "usr_offers_sweep"
    }

    # Resolved here, in the test's process, entered into the suite's CYFR:
    # the on_exit process is bound to none.
    root = Arca.Adapters.Local.build_path(actor, [])
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, actor: actor}
  end

  test "a snapshot and a custody copy older than fifteen minutes are untouched by the staging sweep",
       %{actor: actor} do
    snapshot = Arca.Storage.offers_prefix() ++ ["ofr_old", "a.txt"]
    custody = Arca.Storage.receipts_prefix() ++ ["ofr_old", "a.txt"]

    for path <- [snapshot, custody] do
      :ok = Arca.Overlay.with_internal_writes(fn -> Arca.put(actor, path, "held") end)
      full = Arca.Adapters.Local.build_path(actor, path)
      :ok = File.touch!(full, System.os_time(:second) - 3600)
    end

    sweeper = %{Arca.Test.Actor.platform() | athanor_id: actor.athanor_id, scope: :athanor}
    assert {:ok, 0} = Arca.Retention.FencedStaging.prune(sweeper, 1, false)

    assert {:ok, "held"} = Arca.get(actor, snapshot)
    assert {:ok, "held"} = Arca.get(actor, custody)
  end

  test "put_if_none_match/4 creates once, answers exists after, and is capped like put/4",
       %{actor: actor} do
    path = ["data", "inbox", "once.txt"]

    assert :ok = Arca.put_if_none_match(actor, path, "first")
    assert {:error, :exists} = Arca.put_if_none_match(actor, path, "second")
    assert {:ok, "first"} = Arca.get(actor, path)

    installed = Prima.Caps.impl!()
    Prima.Caps.install!(Refusing)

    try do
      assert {:error, {:limit_reached, :athanor_storage_bytes, 0}} =
               Arca.put_if_none_match(actor, ["data", "inbox", "capped.txt"], "x")

      assert :ok =
               Arca.put_if_none_match(actor, ["data", "inbox", "exempt.txt"], "x", cap: :exempt)
    after
      Prima.Caps.install!(installed)
    end

    assert {:error, :not_found} = Arca.get(actor, ["data", "inbox", "capped.txt"])
  end
end
