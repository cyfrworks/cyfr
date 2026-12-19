# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ConfirmationTest do
  @moduledoc """
  The pending confirmation as data (`tests/fixtures/confirmation.json`):
  the record reads, writes back and digests over its whole JCS form, the
  protocol, home, RP and preview included, so a record changed in any one
  field digests differently; a preview carrying a secret, a preview of
  another home or operation and an RP that is not the home's are refused;
  and a record's public ref is derived one way from its secret.
  """

  use ExUnit.Case, async: true

  alias Prima.Confirmation
  alias Prima.Confirmation.Preview

  @vectors Path.expand("../../../../tests/fixtures/confirmation.json", __DIR__)

  defp vectors, do: @vectors |> File.read!() |> Jason.decode!()

  defp tag({:error, reason}), do: tag(reason)
  defp tag({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp tag(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp jcs_digest(map) do
    {:ok, bytes} = Prima.JCS.encode(map)
    "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  end

  test "the record reads, writes back and digests over its whole JCS form" do
    v = vectors()
    assert v["protocol"] == Confirmation.protocol()
    assert v["record"]["protocol"] == Confirmation.protocol()

    assert {:ok, record} = Confirmation.decode(v["record"])
    assert Confirmation.encode(record) == v["record"]
    assert Confirmation.digest(record) == v["digest"]
    assert jcs_digest(v["record"]) == v["digest"]
  end

  test "a record changed in any one field digests differently" do
    v = vectors()

    for %{"name" => name, "record" => map, "digest" => digest} <- v["variations"] do
      assert {:ok, record} = Confirmation.decode(map), name
      assert Confirmation.digest(record) == digest, name
      assert jcs_digest(map) == digest, name
      refute digest == v["digest"], name
    end

    changed =
      v["variations"]
      |> Enum.flat_map(fn %{"record" => map} ->
        for {field, value} <- map, value != v["record"][field], do: field
      end)
      |> MapSet.new()

    assert MapSet.equal?(
             changed,
             v["record"] |> Map.keys() |> MapSet.new() |> MapSet.delete("protocol")
           )
  end

  test "a record's ref is derived one way from its secret, as the vector pins it" do
    %{"id" => id, "protocol" => protocol, "ref" => ref} = vectors()["ref"]

    assert protocol == "cyfr-confirmation-ref/v1"
    assert Confirmation.ref(id) == ref

    assert ref ==
             "cnr_" <> Base.url_encode64(:crypto.hash(:sha256, protocol <> id), padding: false)

    # The secret is 256 bits spelled cnf_ and 43 base64url characters, a
    # valid id; the ref is spelled apart from it, and a ref's own ref is
    # another name, so presenting a ref as a secret names no record.
    assert "cnf_" <> body = id
    assert {:ok, <<_::256>>} = Base.url_decode64(body, padding: false)
    assert Prima.Identity.Encoding.id?(id) and Prima.Identity.Encoding.id?(ref)
    assert Confirmation.ref?(ref)
    refute Confirmation.ref?(id)
    refute Confirmation.ref(ref) == ref
    refute Confirmation.ref(id <> "x") == ref
  end

  test "every refusal is refused with its reason" do
    for %{"name" => name, "record" => map, "error" => error} <- vectors()["refusals"] do
      assert tag(Confirmation.decode(map)) == error, name
    end
  end

  test "new/1 builds the fixture's record from its fields" do
    map = vectors()["record"]
    {:ok, challenge} = Base.url_decode64(map["challenge"], padding: false)

    attrs = [
      id: map["id"],
      home: map["home"],
      rp_id: map["rp_id"],
      athanor: map["athanor"],
      person: map["person"],
      operation: map["operation"],
      args_digest: map["args_digest"],
      action: map["action"],
      preview: [
        home: map["preview"]["home"],
        athanor: map["preview"]["athanor"],
        operation: map["preview"]["operation"],
        resource: map["preview"]["resource"]
      ],
      challenge: challenge,
      expires_at: map["expires_at"]
    ]

    assert {:ok, record} = Confirmation.new(attrs)
    assert Confirmation.encode(record) == map
    assert Confirmation.digest(record) == vectors()["digest"]
    assert byte_size(record.challenge) == Confirmation.challenge_bytes()

    assert {:ok, %Preview{} = preview} = Preview.decode(map["preview"])
    assert Confirmation.new(Keyword.put(attrs, :preview, preview)) == {:ok, record}

    assert Confirmation.new(Keyword.delete(attrs, :preview)) ==
             {:error, {:missing_field, "preview"}}
  end

  test "a preview's details are public facts, never a secret" do
    preview = vectors()["record"]["preview"]

    assert {:ok,
            %Preview{details: %{"recovery_keys" => ["AAAA"], "genesis_digest" => "sha256:00"}}} =
             Preview.decode(
               Map.put(preview, "details", %{
                 "recovery_keys" => ["AAAA"],
                 "genesis_digest" => "sha256:00"
               })
             )

    for secret <- [
          "recovery_secret",
          "password",
          "api_key",
          "token",
          "private_key",
          "seed_secret"
        ] do
      assert Preview.decode(Map.put(preview, "details", %{secret => "x"})) ==
               {:error, :secret_in_preview},
             secret
    end

    assert Preview.decode(Map.put(preview, "details", %{"Name" => "x"})) ==
             {:error, {:invalid_field, "details"}}

    assert Preview.decode(Map.put(preview, "details", %{"n" => 1})) ==
             {:error, {:invalid_field, "details"}}
  end

  test "a preview's labels are one for each detail, in the order they are read, bound by the digest" do
    record = vectors()["record"]
    details = %{"hosts" => ["api.example.com"], "disclosed" => "no"}
    labels = [["hosts", "May be sent to"], ["disclosed", "Reagents may read it"]]
    preview = Map.merge(record["preview"], %{"details" => details, "labels" => labels})

    assert {:ok, %Preview{labels: [{"hosts", "May be sent to"}, {"disclosed", _}]} = read} =
             Preview.decode(preview)

    assert Preview.encode(read) == preview

    assert Preview.new(
             home: read.home,
             athanor: read.athanor,
             operation: read.operation,
             resource: read.resource,
             details: details,
             labels: read.labels
           ) == {:ok, read}

    digest = fn preview ->
      {:ok, record} = Confirmation.decode(%{record | "preview" => preview})
      Confirmation.digest(record)
    end

    digests =
      for labels <- [labels, Enum.reverse(labels), [["hosts", "Hosts"], Enum.at(labels, 1)]],
          do: digest.(%{preview | "labels" => labels})

    assert length(Enum.uniq(digests)) == 3

    # A record stored before its labels were has none, and still reads.
    assert {:ok, %Preview{labels: [], details: ^details}} =
             Preview.decode(Map.delete(preview, "labels"))

    for {name, bad} <- %{
          "a detail with no label" => tl(labels),
          "a label with no detail" => labels ++ [["port", "Port"]],
          "a detail labelled twice" => labels ++ [["hosts", "Hosts"]],
          "a label that is empty" => [["hosts", ""], Enum.at(labels, 1)],
          "a label past its bound" => [["hosts", String.duplicate("l", 256)], Enum.at(labels, 1)],
          "a label that is not text" => [["hosts", 1], Enum.at(labels, 1)],
          "no list" => %{"hosts" => "May be sent to"},
          "an empty list" => []
        } do
      assert Preview.decode(%{preview | "labels" => bad}) == {:error, {:invalid_field, "labels"}},
             name
    end
  end

  test "a preview's detail that could not be drawn as it is is refused by its name" do
    preview = vectors()["record"]["preview"]

    for value <- ["", "two\nlines", "a\ttab", ["fine", "two\nlines"], [""], "\u007f"] do
      assert Preview.decode(Map.put(preview, "details", %{"note" => value, "ok" => "x"})) ==
               {:error, {:not_shown, "note"}},
             inspect(value)
    end
  end

  test "a preview too long to show whole is refused by its longest detail's name" do
    preview = vectors()["record"]["preview"]
    text = &String.duplicate("x", &1)
    read = &Preview.decode(Map.put(preview, "details", &1))

    # One text is as long as the whole has room for.
    assert {:ok, _} = read.(%{"note" => text.(20_000), "list" => List.duplicate("x", 64)})
    assert {:ok, _} = read.(%{"list" => [text.(20_000)]})
    assert read.(%{"note" => text.(Preview.max_bytes())}) == {:error, {:too_long, "note"}}
    assert read.(%{"list" => [text.(Preview.max_bytes())]}) == {:error, {:too_long, "list"}}
    assert read.(%{"list" => List.duplicate("x", 65)}) == {:error, {:too_long, "list"}}

    assert {:ok, _} = read.(Map.new(1..32, &{"d#{&1}", "x"}))
    assert read.(Map.new(1..33, &{"d#{&1}", "x"})) == {:error, {:too_long, nil}}

    # Each detail within its own bound, and the whole past the preview's.
    details = %{"paths" => List.duplicate(text.(1_000), 20), "hosts" => List.duplicate("h", 64)}
    assert {:ok, _} = read.(details)

    assert read.(Map.put(details, "hosts", List.duplicate(text.(100), 64))) ==
             {:error, {:too_long, "paths"}}
  end
end
