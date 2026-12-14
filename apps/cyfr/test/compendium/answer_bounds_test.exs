# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.AnswerBoundsTest do
  @moduledoc """
  What the entry, registry, build, canvas, layout and source tools declare
  they answer is what their handlers guarantee: a value no handler gives
  fails the declaration, and each entry's examples are answers its own
  branch gives.
  """

  use ExUnit.Case, async: false

  alias Prima.Operation

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  defp op(name),
    do: Enum.find(Mix.Tasks.Ops.Gen.Cli.all_operations(), &("#{&1.tool}.#{&1.action}" == name))

  defp example(name, entry, size \\ :least), do: Operation.example_answer(op(name), entry, size)

  defp refused!(name, entry, answer) do
    assert is_binary(Operation.answer_error(op(name), entry, answer)),
           "#{name} #{entry} accepted #{inspect(answer)}"
  end

  describe "a value no handler gives fails the declaration" do
    test "a restored canvas has a working version" do
      answer = example("canvas.restore", "restored")
      refused!("canvas.restore", "restored", put_in(answer, [:document, :working], nil))
    end

    test "a signed request's body carries the keys its operation requires" do
      for name <- ~w(registry.sync registry.claim_publisher registry.verify_publisher
                     registry.appeal),
          entry <- ~w(request sign_page) do
        answer = example(name, entry)
        operation = answer.request.registry_request.operation
        {required, _optional} = Prima.RegistryRequest.body_keys(operation)
        body = answer.request.registry_request.body

        assert Enum.sort(Enum.map(Map.keys(body), &Atom.to_string/1)) == Enum.sort(required)

        refused!(name, entry, put_in(answer, [:request, :registry_request, :body], %{}))
      end
    end

    test "an entry's source and a dependency's kind are their vocabularies' own" do
      refused!("entry.inspect", "entry", %{example("entry.inspect", "entry") | source: "x"})

      refused!("entry.pull", "registry", %{
        example("entry.pull", "registry")
        | source: Compendium.Source.filesystem()
      })

      answer = example("entry.inspect", "with_dependencies", :full)

      refused!(
        "entry.inspect",
        "with_dependencies",
        put_in(answer, [:dependencies, Access.at(0), :dep_kind], "x")
      )

      refused!("build.compile", "compiled", %{
        example("build.compile", "compiled")
        | target_type: "x"
      })
    end

    test "a compiled build's result and a layout's document are never null" do
      refused!("build.status", "compiled", %{example("build.status", "compiled") | result: nil})
      refused!("layout.get", "layout", %{example("layout.get", "layout") | document: nil})
    end

    test "counts hold their handlers' floors and caps" do
      refused!("entry.delete", "receipt", %{
        example("entry.delete", "receipt")
        | answers_forgotten: -1
      })

      %{matches: [match]} = full = example("source.grep", "matches", :full)

      refused!("source.grep", "matches", %{
        full
        | count: 201,
          matches: List.duplicate(match, 201)
      })

      refused!("source.tree", "listing", %{
        example("source.tree", "listing")
        | files: List.duplicate("file", 501)
      })
    end
  end

  describe "each entry's examples are answers its branch gives" do
    test "a build's status and a validation's verdict are the entry's own" do
      for name <- ~w(build.compile build.status),
          entry <- Enum.map(Operation.entries(op(name)), & &1.name),
          size <- [:full, :least] do
        assert example(name, entry, size).status == entry, "#{name} #{entry} #{size}"
      end

      for entry <- ~w(valid invalid refused), size <- [:full, :least] do
        assert example("build.validate", entry, size).valid == (entry == "valid"),
               "build.validate #{entry} #{size}"
      end

      assert example("build.compile", "compiled").target_type in Enum.map(
               Prima.BuilderProtocol.target_types(),
               &Atom.to_string/1
             )
    end

    test "an incomplete search, a modified copy and an asset say so" do
      for size <- [:full, :least] do
        assert example("entry.search", "incomplete", size).incomplete == true
        assert example("entry.read_resource", "asset", size).mimeType == Prima.MediaType.binary()
        assert example("entry.read_resource", "metadata", size).mimeType == Prima.MediaType.json()

        for entry <- Enum.map(Operation.entries(op("entry.status")), & &1.name),
            String.starts_with?(entry, "modified") do
          assert %{drift: "modified", provenance: "bundled_modified"} =
                   example("entry.status", entry, size)
        end

        for entry <- Enum.map(Operation.entries(op("entry.status")), & &1.name),
            entry != "overview",
            not String.starts_with?(entry, ["modified", "pristine"]) do
          assert example("entry.status", entry, size).provenance in ["user", "remote"], entry
        end
      end
    end
  end

  # The public credential store keeps a push token with no label, and
  # whoami answers that label as null.
  test "whoami answers a token stored with no label" do
    ctx = Sanctum.TestContext.local()

    :ok =
      Sanctum.RegistryCredentials.put_push_token(
        ctx,
        Compendium.RegistryHost.canonical_host(),
        "alice",
        "test",
        "personal"
      )

    result = Compendium.Provider.handle("registry", ctx, %{"action" => "whoami"})
    assert {:ok, %{push_tokens: [%{label: nil}]}} = result
    Prima.Test.Answers.assert_answer(Compendium.Provider, "registry", "whoami", "held", result)
  end
end
