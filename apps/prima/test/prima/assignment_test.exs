# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.AssignmentTest do
  @moduledoc """
  An assignment signs to one canonical token that verifies back to it under
  the assign key only. A token is refused when its MAC or payload was
  changed, when it was MAC'd with a worker service's dispatch key (a worker
  cannot mint one), when its claim deadline has passed, when its version is unknown,
  and when its payload has an unknown, missing or mistyped field: an
  authority `Prima.Authority.from_wire/1` refuses, a reference that is not
  a reagent's, not canonical or unbounded, a need outside its grammar, an
  address that is not a base URL a route appends to, or a list or actor
  field over its bound. Its actor is a wire actor: a live actor, which
  names a CYFR, does not sign, and none comes back from a token. The
  member that issued an assignment and the address its host calls go to
  are inside the MAC like every other field, so neither can be pointed
  somewhere else by anything but the holder of the assign key. A worker
  reads a token without the assign key, and reading grants nothing.
  """
  use ExUnit.Case, async: true

  alias Prima.Actor
  alias Prima.Assignment
  alias Prima.Authority
  alias Prima.Test.AuthorityFixtures
  alias Prima.WorkerAuth

  @root :binary.list_to_bin(Enum.to_list(0..31))
  @now 1_789_305_249_602

  setup_all do
    {:ok,
     assign_key: WorkerAuth.assign_key(@root),
     authority: Authority.to_wire(AuthorityFixtures.root!())}
  end

  defp assignment(authority, overrides \\ %{}) do
    struct!(
      Assignment,
      Map.merge(
        %{
          generation: 7,
          service: "wrk_1",
          boot: "boot_1",
          member: "cyfr@10.0.0.1#boot_01a09fee-0000-7000-8000-00000000000a",
          host_url: "http://cyfr-1:4300",
          issued_at: @now,
          claim_by: @now + 30_000,
          execution_id: "exec_01a09fee-07cc-791f-a598-e7f90608c9e2",
          attempt: "att_01a09fee-0a31-7a2b-8f0c-3d1e5b7c9a42",
          fence: 1,
          parent_execution_id: "exec_01a09fee-0000-7000-8000-000000000001",
          root_execution_id: "exec_01a09fee-0000-7000-8000-000000000001",
          step: %{id: "stp_01a09fee-0000-7000-8000-000000000002", generation: 0},
          athanor_id: "ath_01a09fee-045b-770b-b745-a62792bb8798",
          actor: %Actor.Wire{
            user_id: "usr_01a09fee-0000-7000-8000-000000000003",
            request_id: "req_7d3e9a",
            authenticated: true,
            client_ip: "203.0.113.7"
          },
          authority: authority,
          reagent: %{
            ref: AuthorityFixtures.callee_ref() <> ":0.1.0",
            digest: Prima.Digest.sha256("artifact"),
            declared_needs: ["source"],
            activation_digest: Prima.Digest.sha256("activation")
          },
          input_digest:
            Prima.Digest.sha256(~s({"function":"api#query","args":{"query":"select 1"}})),
          timeout_ms: 30_000,
          deadline: @now + 60_000,
          lease_until: @now + 180_000
        },
        overrides
      )
    )
  end

  defp sign!(assignment, key) do
    {:ok, token} = Assignment.sign(assignment, key)
    token
  end

  defp payload(token) do
    [payload, _mac] = String.split(token, ".")
    Base.url_decode64!(payload, padding: false)
  end

  # A token over any payload bytes, MAC'd with `key`: what only a holder of
  # that key can produce.
  defp token_over(bytes, key) do
    mac = :crypto.mac(:hmac, :sha256, key, bytes)
    Base.url_encode64(bytes, padding: false) <> "." <> Base.url_encode64(mac, padding: false)
  end

  defp resigned(token, key, change) do
    token |> payload() |> Jason.decode!() |> change.() |> Jason.encode!() |> token_over(key)
  end

  describe "sign and verify" do
    test "round-trip an assignment", %{assign_key: key, authority: authority} do
      assignment = assignment(authority)

      assert {:ok, ^assignment} = Assignment.verify(sign!(assignment, key), key, @now)
    end

    test "round-trip a root with an unset actor, no step and the zero authority",
         %{assign_key: key} do
      zero = Authority.to_wire(Authority.zero())

      root =
        assignment(zero, %{
          parent_execution_id: nil,
          step: nil,
          actor: %Actor.Wire{},
          reagent: %{
            ref: "r:local.ta:0.1.0",
            digest: Prima.Digest.sha256("reagent"),
            declared_needs: [],
            activation_digest: nil
          }
        })

      assert {:ok, verified} = Assignment.verify(sign!(root, key), key, @now)
      assert verified == %{root | authority: Map.reject(zero, fn {_k, v} -> is_nil(v) end)}
      refute Map.has_key?(verified.authority, "source_ref")
    end

    test "carry the actor as a wire actor: a live actor does not sign, and none comes back",
         %{assign_key: key, authority: authority} do
      instance = %Prima.Instance{
        id: Prima.Instance.new_id(),
        activation: Prima.Instance.new_activation()
      }

      live = %{
        Actor.in_athanor(instance, "ath_01a09fee-045b-770b-b745-a62792bb8798")
        | user_id: "usr_01a09fee-0000-7000-8000-000000000003",
          authenticated: true
      }

      assert {:error, :invalid_assignment} =
               Assignment.sign(assignment(authority, %{actor: live}), key)

      token = sign!(assignment(authority, %{actor: Actor.wire(live)}), key)
      wire = %Actor.Wire{user_id: "usr_01a09fee-0000-7000-8000-000000000003", authenticated: true}

      assert {:ok, %Assignment{actor: ^wire}} = Assignment.verify(token, key, @now)
      assert {:ok, %Assignment{actor: ^wire}} = Assignment.read(token)
    end

    test "the encoding is canonical: the same assignment signs to the same token",
         %{assign_key: key, authority: authority} do
      token = sign!(assignment(authority), key)
      bytes = payload(token)

      assert sign!(assignment(authority), key) == token
      assert {:ok, bytes} == Prima.JCS.encode(Jason.decode!(bytes))

      {:ok, verified} = Assignment.verify(token, key, @now)
      assert sign!(verified, key) == token
    end

    test "a claim is accepted until claim_by and refused after it",
         %{assign_key: key, authority: authority} do
      token = sign!(assignment(authority), key)

      assert {:ok, _} = Assignment.verify(token, key, @now + 30_000)
      assert {:error, :claim_expired} = Assignment.verify(token, key, @now + 30_001)
    end

    test "sign refuses an assignment verify would refuse", %{
      assign_key: key,
      authority: authority
    } do
      invalid = [
        %{v: 2},
        %{fence: 0},
        %{generation: nil},
        %{service: ""},
        %{boot: ""},
        %{member: ""},
        %{member: nil},
        %{host_url: "cyfr-1:4300"},
        %{host_url: "http://cyfr-1:4300/"},
        %{host_url: "http://cyfr-1:4300/host"},
        %{host_url: "ftp://cyfr-1:4300"},
        %{host_url: "http://"},
        %{host_url: 4300},
        %{attempt: "att 1"},
        %{input_digest: "sha256:ABC"},
        %{step: %{id: "stp_1"}},
        %{actor: %{user_id: "usr_1"}},
        %{actor: %Actor.Wire{user_id: ""}},
        %{
          reagent: %{
            ref: "t:local.x:0.1.0",
            digest: Prima.Digest.sha256("x"),
            declared_needs: []
          }
        },
        %{authority: "unbound"}
      ]

      for overrides <- invalid do
        assert {:error, :invalid_assignment} =
                 Assignment.sign(assignment(authority, overrides), key),
               inspect(overrides)
      end
    end
  end

  describe "a forged token" do
    test "is refused when its MAC was changed", %{assign_key: key, authority: authority} do
      [payload64, _mac] = String.split(sign!(assignment(authority), key), ".")
      forged = payload64 <> "." <> Base.url_encode64(:binary.copy(<<7>>, 32), padding: false)

      assert {:error, :bad_mac} = Assignment.verify(forged, key, @now)
    end

    test "is refused when its payload was changed", %{assign_key: key, authority: authority} do
      token = sign!(assignment(authority), key)
      [_payload64, mac64] = String.split(token, ".")

      {:ok, widened} =
        token |> payload() |> Jason.decode!() |> Map.put("fence", 2) |> Prima.JCS.encode()

      forged = Base.url_encode64(widened, padding: false) <> "." <> mac64

      assert {:error, :bad_mac} = Assignment.verify(forged, key, @now)
    end

    test "is refused when MAC'd with a worker service's key: a worker cannot mint one",
         %{assign_key: key, authority: authority} do
      {:ok, worker_key} = WorkerAuth.worker_key(@root, "wrk_1")
      dispatch_key = WorkerAuth.dispatch_key(worker_key)
      assignment = assignment(authority)

      assert {:error, :bad_mac} = Assignment.verify(sign!(assignment, dispatch_key), key, @now)
      assert {:error, :bad_mac} = Assignment.verify(sign!(assignment, key), dispatch_key, @now)
    end

    test "is refused when it is not a token", %{assign_key: key, authority: authority} do
      [payload64, mac64] = String.split(sign!(assignment(authority), key), ".")
      short_mac = Base.url_encode64(:binary.copy(<<7>>, 16), padding: false)

      for token <- [
            nil,
            "",
            payload64,
            payload64 <> "." <> mac64 <> "." <> mac64,
            payload64 <> "." <> short_mac,
            "!!!." <> mac64,
            payload64 <> "=." <> mac64
          ] do
        assert {:error, :malformed} = Assignment.verify(token, key, @now), inspect(token)
      end
    end
  end

  describe "a payload MAC'd with the assign key" do
    test "is refused at an unknown version", %{assign_key: key, authority: authority} do
      token = sign!(assignment(authority), key)

      assert {:error, :unknown_version} =
               Assignment.verify(resigned(token, key, &Map.put(&1, "v", 2)), key, @now)

      assert {:error, :malformed} =
               Assignment.verify(resigned(token, key, &Map.put(&1, "v", "1")), key, @now)

      assert {:error, :malformed} =
               Assignment.verify(resigned(token, key, &Map.delete(&1, "v")), key, @now)
    end

    test "is refused with an unknown, missing or mistyped member",
         %{assign_key: key, authority: authority} do
      token = sign!(assignment(authority), key)

      changes = [
        &Map.put(&1, "priority", 1),
        &Map.delete(&1, "athanor_id"),
        &Map.delete(&1, "claim_by"),
        &Map.delete(&1, "member"),
        &Map.put(&1, "member", nil),
        &Map.put(&1, "host_url", nil),
        &Map.delete(&1, "authority"),
        &Map.put(&1, "fence", "1"),
        &Map.put(&1, "timeout_ms", 1.5),
        &Map.put(&1, "parent_execution_id", nil),
        &Map.put(&1, "step", %{"id" => "stp_1", "generation" => 0, "turn" => "t"}),
        &put_in(&1, ["actor", "anonymous"], true),
        &put_in(&1, ["reagent", "size"], 1),
        &put_in(&1, ["reagent", "type"], "reagent"),
        &Map.update!(&1, "reagent", fn c -> Map.delete(c, "digest") end),
        &put_in(&1, ["reagent", "declared_needs"], [1]),
        &Map.put(&1, "intercepted", []),
        &Map.put(&1, "authority", [])
      ]

      for change <- changes do
        assert {:error, :malformed} = Assignment.verify(resigned(token, key, change), key, @now)
      end

      assert {:error, :malformed} = Assignment.verify(token_over("[1]", key), key, @now)
      assert {:error, :malformed} = Assignment.verify(token_over("not json", key), key, @now)
    end

    test "reads without the assign key, and what it reads still does not verify forged",
         %{assign_key: key, authority: authority} do
      assignment = assignment(authority)
      token = sign!(assignment, key)

      assert {:ok, ^assignment} = Assignment.read(token)
      assert {:ok, ^assignment} = Assignment.read(token_over(payload(token), "any key"))
      assert {:ok, _} = Assignment.read(sign!(assignment(authority, %{claim_by: 0}), key))

      widened = resigned(token, "a worker's key", &Map.put(&1, "fence", 2))
      assert {:ok, %Assignment{fence: 2}} = Assignment.read(widened)
      assert {:error, :bad_mac} = Assignment.verify(widened, key, @now)

      assert {:error, :unknown_version} =
               Assignment.read(resigned(token, key, &Map.put(&1, "v", 2)))

      assert {:error, :malformed} = Assignment.read(resigned(token, key, &Map.delete(&1, "v")))
      assert {:error, :malformed} = Assignment.read(token_over("not json", key))
      assert {:error, :malformed} = Assignment.read(nil)
    end

    test "is refused with a member outside its shape or its bound",
         %{assign_key: key, authority: authority} do
      token = sign!(assignment(authority), key)
      long = String.duplicate("a", 257)

      changes = [
        &put_in(&1, ["authority", "invoke_mode"], "everything"),
        &put_in(&1, ["authority", "cursor"], "bound:"),
        &put_in(&1, ["authority", "widened"], true),
        &put_in(&1, ["reagent", "ref"], "t:local.x:0.1.0"),
        &put_in(&1, ["reagent", "ref"], "agent:local.x"),
        &put_in(&1, ["reagent", "ref"], "reagent:local.x:0.1.0"),
        &put_in(&1, ["reagent", "ref"], "r:local." <> long <> ":0.1.0"),
        &put_in(&1, ["reagent", "ref"], "r:local.x:0.1.0 "),
        &put_in(&1, ["reagent", "declared_needs"], ["Source"]),
        &put_in(&1, ["reagent", "declared_needs"], ["src|dest"]),
        &put_in(&1, ["reagent", "declared_needs"], List.duplicate("source", 257)),
        &put_in(&1, ["actor", "client_ip"], long),
        &Map.put(&1, "host_url", "http://cyfr-1:4300/"),
        &Map.put(&1, "host_url", "https://cyfr-1/host/v1"),
        &Map.put(&1, "host_url", "cyfr-1:4300")
      ]

      for change <- changes do
        changed = resigned(token, key, change)
        assert {:error, :malformed} = Assignment.verify(changed, key, @now)
        assert {:error, :malformed} = Assignment.read(changed)
      end
    end

    test "decodes an absent optional field as nil", %{assign_key: key, authority: authority} do
      token = sign!(assignment(authority), key)

      unparented =
        resigned(token, key, &Map.drop(&1, ["parent_execution_id", "step", "host_url"]))

      assert {:ok, %Assignment{parent_execution_id: nil, step: nil, host_url: nil}} =
               Assignment.verify(unparented, key, @now)
    end

    test "cannot have its member or its address moved without the assign key",
         %{assign_key: key, authority: authority} do
      token = sign!(assignment(authority), key)
      peer = "cyfr@10.0.0.2#boot_01a09fee-0000-7000-8000-00000000000b"

      # An attacker who can rewrite the unsigned part rewrites nothing: the
      # payload is what the MAC covers, so a redirected assignment is
      # `:bad_mac` before a single call is made to the address it names.
      for change <- [
            &Map.put(&1, "host_url", "http://attacker.example"),
            &Map.put(&1, "member", peer)
          ] do
        redirected = resigned(token, "a worker's key", change)
        assert {:error, :bad_mac} = Assignment.verify(redirected, key, @now)
      end

      # And one the assign key did sign reads back as itself, so a member
      # can compare what it issued with what a runner presents.
      moved = sign!(assignment(authority, %{member: peer}), key)
      assert {:ok, %Assignment{member: ^peer}} = Assignment.verify(moved, key, @now)
      assert moved != token
    end
  end
end
