# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.AuthorityTest do
  @moduledoc """
  The runtime authority as data: built from the blob its graph's
  manifests build, carried to children, read back from the wire. The
  authority a runner reads (`tests/fixtures/authority_wire.json`) is what
  Prima reads: each `read` case's map is `to_wire/1`'s without its nil
  members and its limits are `limits/1`'s; each `refused` one is
  refused.
  """

  use ExUnit.Case, async: true

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Authority.Blob.Edge
  alias Prima.Authority.Transition

  @caller "r:local.daily-report"
  @callee "r:supabase.com.database"
  @ceiling Prima.Limits.Ceiling.lowered(%{})

  @wire Path.expand("../../../../tests/fixtures/authority_wire.json", __DIR__)
        |> File.read!()
        |> Jason.decode!()

  defp limits_map(overrides \\ %{}) do
    Map.merge(
      %{
        "timeout" => "15m",
        "max_memory_bytes" => 67_108_864,
        "max_request_size" => 1_048_576,
        "max_response_size" => 5_242_880,
        "rate_limit" => %{"requests" => 100, "window" => "1m"},
        "max_concurrent_tasks" => 30
      },
      overrides
    )
  end

  defp blob(edges \\ nil) do
    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @caller => %{
            "limits" => limits_map(),
            "edges" =>
              edges ||
                %{
                  "@ingress" => %{},
                  "#{@callee}|source" => %{
                    "needs" => %{"key" => %{"provider" => "supabase.com", "fields" => ["url"]}},
                    "egress" => %{"domains" => ["prod.supabase.co"]}
                  }
                }
          },
          @callee => %{"limits" => limits_map(%{"timeout" => "30s"}), "edges" => %{}}
        }
      })

    blob
  end

  defp spec(overrides \\ %{}) do
    Map.merge(
      %{source_ref: @caller, activation: %{@caller => "sha256:f", @callee => "sha256:c"}},
      overrides
    )
  end

  # ============================================================================
  # root/3
  # ============================================================================

  describe "root/3" do
    test "binds at the source node with exactly the ingress resources" do
      {:ok, auth} = Authority.root(spec(), blob(), ceiling: @ceiling)

      assert auth.source_ref == @caller
      assert auth.cursor == {:bound, @caller}
      assert %Edge{egress: nil, tools: []} = auth.resources
      assert auth.chain == [@caller]
      assert auth.depth == 0
      assert Authority.bound?(auth)
      assert Authority.current_node(auth) == {:ok, @caller}
    end

    test "fails closed without a source node" do
      assert {:error, {:unknown_source_node, "r:local.ghost"}} =
               Authority.root(spec(%{source_ref: "r:local.ghost"}), blob(), ceiling: @ceiling)
    end

    test "fails closed without an @ingress edge" do
      no_ingress = blob(%{})

      assert {:error, {:missing_ingress, @caller}} =
               Authority.root(spec(), no_ingress, ceiling: @ceiling)
    end
  end

  describe "root/3 from what its manifests build" do
    test "binds at the source with its ingress" do
      auth = Prima.Test.AuthorityFixtures.root!()

      assert auth.cursor == {:bound, @caller}
      assert auth.chain == [@caller]
      assert auth.activation == Prima.Test.AuthorityFixtures.activation()
      assert auth.source_ref == @caller
      assert {:ok, ingress} = Blob.ingress(auth.policy, @caller)
      assert auth.resources == ingress
      assert auth.budget.cap == 30

      # A credential need rides its edge unbound, attached or not.
      {:ok, edge} = Blob.lookup_edge(auth.policy, @caller, @callee, "source")

      assert {:ok, %{provider: "supabase.com", fields: ["anon_key", "url"], attach: %{}}} =
               Edge.need(edge, "key")

      {:ok, dest} = Blob.lookup_edge(auth.policy, @caller, @callee, "dest")
      assert {:ok, %{attach: nil, scopes: []}} = Edge.need(dest, "key")
      assert Edge.need(dest, "other") == :error
    end

    test "fails closed on a spec without its source or activation, or off the graph" do
      blob = Prima.Test.AuthorityFixtures.blob!()
      activation = Prima.Test.AuthorityFixtures.activation()

      assert {:error, {:invalid_root, :source_ref}} =
               Authority.root(%{source_ref: "", activation: activation}, blob, ceiling: @ceiling)

      assert {:error, {:invalid_root, :activation}} =
               Authority.root(%{source_ref: @caller, activation: %{@caller => 1}}, blob,
                 ceiling: @ceiling
               )

      assert {:error, {:unknown_source_node, "r:local.absent"}} =
               Authority.root(%{source_ref: "r:local.absent", activation: activation}, blob,
                 ceiling: @ceiling
               )
    end
  end

  # ============================================================================
  # A turn's authority
  # ============================================================================

  describe "turn/4" do
    test "reaches exactly the soul's list, with no source or policy behind it" do
      servers = [%{server_digest: "sha256:a", tool_patterns: ["lookup"]}]

      turn =
        Authority.turn("agent:local.aqua", ["notes.keep", "native_search"], servers, :automatic)

      assert Transition.tool_granted?(turn, "notes", "keep")
      refute Transition.tool_granted?(turn, "notes", "forget")
      assert Transition.external_tool_granted?(turn, "sha256:a", "lookup")
      refute Transition.external_tool_granted?(turn, "sha256:b", "lookup")
      assert "native_search" in turn.resources.tools

      assert turn.cursor == {:bound, "agent:local.aqua"}
      assert turn.policy == :none
      assert turn.source_ref == nil
      assert turn.budget.cap == 10

      plain = Authority.turn("agent:local.aqua", ["notes.keep"], [], :automatic)
      refute "native_search" in plain.resources.tools
    end

    test "carries ask when the soul's tools_mode is manual, and only then" do
      manual = Authority.turn("agent:local.aqua", ["notes.keep"], [], :manual)
      automatic = Authority.turn("agent:local.aqua", ["notes.keep"], [], :automatic)

      assert manual.ask
      refute automatic.ask
      # A fresh budget each, and nothing else apart.
      assert %{manual | ask: false, budget: nil} == %{automatic | budget: nil}

      # Every other authority asks nothing of its person for a tool call.
      refute Authority.zero().ask
      refute Prima.Test.AuthorityFixtures.root!().ask

      # apply/3 keeps the deliberately-invalid mode out of the type checker.
      assert_raise FunctionClauseError, fn ->
        apply(Authority, :turn, ["agent:local.aqua", [], [], :sometimes])
      end
    end
  end

  # ============================================================================
  # Child construction
  # ============================================================================

  describe "child construction" do
    setup do
      {:ok, auth} = Authority.root(spec(), blob(), ceiling: @ceiling)
      %{auth: auth}
    end

    test "a bound child holds the edge's resources as they are", %{auth: auth} do
      {:ok, edge} = Blob.lookup_edge(auth.policy, @caller, @callee, "source")

      child = Authority.bound_child(auth, @callee, edge)
      assert child.cursor == {:bound, @callee}
      assert child.resources == edge
    end

    test "self_child preserves cursor and resources", %{auth: auth} do
      child = Authority.self_child(auth, @caller)

      assert child.cursor == auth.cursor
      assert child.resources == auth.resources
      assert child.policy == auth.policy
      assert child.chain == [@caller, @caller]
      assert child.depth == 1
    end
  end

  describe "credential_holder?/1" do
    test "a run holds a readable credential exactly when its attempt's word says one reached it" do
      assert Authority.credential_holder?(true)
      refute Authority.credential_holder?(false)
    end
  end

  # ============================================================================
  # Depth
  # ============================================================================

  describe "depth" do
    test "depth_cap/0 is 8" do
      assert Authority.depth_cap() == 8
    end

    test "a bound Authority without limits of its own is refused on the wire" do
      # Fail-closed: only a turn's authority pairs a bound cursor with no
      # policy, and a turn is no execution, so no assignment carries one.
      # The wire is where such a pairing can still arrive, and `limits/1` — which the boundary promises a
      # refusal from, never a raise — has no clause for it, so the decoder
      # refuses both shapes: no policy at all, and one without the node.
      bound = fn wire, ref -> Map.put(wire, "cursor", %{"bound" => ref}) end
      zero = Authority.to_wire(Authority.zero())

      assert {:error, {:invalid_wire_cursor, {:bound_without_policy, @caller}}} =
               Authority.from_wire(bound.(zero, @caller))

      {:ok, root} = Authority.root(spec(), blob(), ceiling: @ceiling)
      rooted = Authority.to_wire(root)

      assert {:error, {:invalid_wire_cursor, {:unknown_node, "r:evil.corp.tool"}}} =
               Authority.from_wire(bound.(rooted, "r:evil.corp.tool"))

      # What the constructors do build reads back, and answers its limits.
      assert {:ok, back} = Authority.from_wire(rooted)
      assert Authority.limits(back) == Authority.limits(root)
    end
  end

  # ============================================================================
  # Wire
  # ============================================================================

  # The budget crosses as its id alone.
  defp decoded(auth), do: %{auth | budget: %{auth.budget | cap: 0}}

  describe "from_wire/1" do
    setup do
      {:ok, root} = Authority.root(spec(), blob(), ceiling: @ceiling)
      {:ok, edge} = Blob.lookup_edge(root.policy, @caller, @callee, "source")
      %{root: root, child: Authority.bound_child(root, @callee, edge)}
    end

    test "reads back a root, a bound child, a root built from its manifests and the zero " <>
           "authority",
         %{root: root, child: child} do
      for auth <- [root, child, Prima.Test.AuthorityFixtures.root!()] do
        wire = Authority.to_wire(auth)
        assert {:ok, back} = Authority.from_wire(wire)
        assert back == decoded(auth)
        assert {:ok, ^back} = wire |> Jason.encode!() |> Jason.decode!() |> Authority.from_wire()
        assert Authority.limits(back) == Authority.limits(auth)
      end

      zero = Authority.zero()
      assert {:ok, back} = Authority.from_wire(Authority.to_wire(zero))
      assert back == decoded(zero)
    end

    test "reads an absent member as nil, as an assignment carries the map" do
      unbound = Authority.zero()
      sparse = unbound |> Authority.to_wire() |> Map.reject(fn {_key, value} -> is_nil(value) end)

      refute Map.has_key?(sparse, "source_ref")
      refute Map.has_key?(sparse, "policy")
      assert {:ok, back} = Authority.from_wire(sparse)
      assert back == decoded(unbound)
    end

    test "a decoded budget charges nothing: its cap is 0, its id the root's", %{child: child} do
      assert {:ok, %{budget: budget}} = Authority.from_wire(Authority.to_wire(child))
      assert budget == %Authority.Budget{id: child.budget.id, cap: 0}
    end

    test "fails closed on a malformed map", %{child: child} do
      wire = Authority.to_wire(child)

      assert {:error, {:invalid_wire_keys, ["extra"]}} =
               Authority.from_wire(Map.put(wire, "extra", 1))

      assert {:error, {:invalid_wire_budget, nil}} =
               Authority.from_wire(Map.delete(wire, "budget"))

      assert {:error, {:invalid_wire_budget, _}} =
               Authority.from_wire(%{wire | "budget" => %{"id" => "x", "cap" => 1}})

      assert {:error, {:invalid_wire_cursor, _}} =
               Authority.from_wire(%{wire | "cursor" => "bound"})

      assert {:error, {:invalid_wire_keys, ["invoke_mode"]}} =
               Authority.from_wire(Map.put(wire, "invoke_mode", "edge_only"))

      assert {:error, {:invalid_wire_value, "source_ref"}} =
               Authority.from_wire(%{wire | "source_ref" => 7})

      assert {:error, {:invalid_wire_chain, _}} = Authority.from_wire(%{wire | "chain" => [""]})

      assert {:error, {:invalid_wire_activation, _}} =
               Authority.from_wire(%{wire | "activation" => %{"a" => 1}})

      bad_policy = put_in(wire, ["policy", "canonical"], "jcs-9")
      assert {:error, {:invalid_wire_policy, _}} = Authority.from_wire(bad_policy)

      assert {:error, {:invalid_wire_resources, _}} =
               Authority.from_wire(%{wire | "resources" => "all"})

      assert {:error, {:invalid_wire, _}} = Authority.from_wire("not a map")
    end

    test "cannot hand back an authority past the depth cap", %{child: child} do
      wire = Authority.to_wire(child)

      assert {:error, {:invalid_wire_depth, _}} =
               Authority.from_wire(%{wire | "depth" => Authority.depth_cap() + 1})

      assert {:error, {:invalid_wire_depth, _}} = Authority.from_wire(%{wire | "depth" => -1})
      assert {:ok, _} = Authority.from_wire(%{wire | "depth" => Authority.depth_cap()})
    end
  end

  # ============================================================================
  # The authority a runner reads
  # ============================================================================

  describe "the authority wire vectors" do
    test "every read case reads back as Prima writes it, with its limits" do
      cases = @wire["read"]
      assert @wire["version"] == 1
      assert cases != []

      for vector <- cases do
        assert {:ok, auth} = Authority.from_wire(vector["authority"]), vector["why"]

        assert auth |> Authority.to_wire() |> Map.reject(fn {_k, v} -> is_nil(v) end) ==
                 vector["authority"],
               vector["why"]

        assert Prima.Limits.to_map(Authority.limits(auth)) == vector["limits"], vector["why"]
      end

      # The cases reach every limit field, and an authority without resources.
      defaults = Prima.Limits.to_map(Authority.zero_limits())
      assert Enum.any?(cases, &(&1["limits"] == defaults))

      assert Enum.any?(cases, fn %{"limits" => limits} ->
               Enum.all?(limits, fn {field, value} ->
                 value != defaults[field] and
                   value != Prima.Limits.to_map(Prima.Limits.defaults())[field]
               end)
             end)

      assert Enum.any?(cases, &(not Map.has_key?(&1["authority"], "resources")))
    end

    test "every refused case is refused" do
      cases = @wire["refused"]
      assert cases != []

      # Each case is its why and authority, refused in a part a worker
      # service reads too.
      for vector <- cases do
        assert Map.keys(vector) |> Enum.sort() === ~w(authority why), inspect(vector)
        assert {:error, _reason} = Authority.from_wire(vector["authority"]), vector["why"]
      end
    end

    test "every duration reads to its milliseconds, or is no duration" do
      assert length(@wire["durations"]) >= 40

      # A case is its text and milliseconds; one marked go, Go's own answer
      # where Go holds no integer past an int64, is a duration Prima reads.
      for vector <- @wire["durations"] do
        assert %{"text" => text, "ms" => ms} = vector

        case Map.keys(vector) |> Enum.sort() do
          ~w(ms text) ->
            :ok

          ~w(go ms text) ->
            assert vector["go"] === %{"ms" => nil} and
                     (ms > 9_223_372_036_854_775_807 or ms < -9_223_372_036_854_775_808)
        end

        expected = if ms, do: {:ok, ms}, else: :error

        assert (case Prima.Limits.parse_duration(text) do
                  {:ok, read} -> {:ok, read}
                  {:error, _sentence} -> :error
                end) === expected,
               inspect(text)
      end
    end

    test "the ceiling is the platform's hard ceiling, which no override raises" do
      assert @wire["ceiling"] ==
               Map.new(Prima.Limits.Ceiling.lowered(%{}), fn {field, value} ->
                 {Atom.to_string(field), value}
               end)
    end

    test "every egress reads as its lists, as written, or is refused" do
      assert length(@wire["egress"]) >= 10

      for vector <- @wire["egress"] do
        assert %{"authority" => authority, "egress" => egress} = vector
        assert map_size(vector) == 3 and is_binary(vector["why"]), inspect(vector)

        case Authority.from_wire(authority) do
          {:ok, %Authority{resources: edge}} ->
            read = edge.egress || %{}

            assert Map.new(~w(domains methods schemes private_ips)a, fn k ->
                     {Atom.to_string(k), Map.get(read, k) || []}
                   end) === egress,
                   vector["why"]

          {:error, _reason} ->
            assert egress === nil, vector["why"]
        end
      end
    end
  end
end
