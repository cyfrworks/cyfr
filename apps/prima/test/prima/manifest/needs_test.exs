# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Manifest.NeedsTest do
  @moduledoc """
  A credential need names how its value is attached (`attach`), where it
  is sent (`hosts`, `paths`) and whether the reagent reads it itself
  (`disclose`). A credential need names its hosts; a need without
  `attach` is disclose-only, OAuth included; an OAuth need whose rule
  names no template takes the bearer header; a rule's template holds
  `{value}` once and its header name is a token; a `reagent` need takes
  none of the four. `fit/2` reads whether an entry's destination
  covers what a need declares. A `login` need is no need type.
  """

  use ExUnit.Case, async: true

  alias Prima.Manifest.Needs

  defp manifest(entry), do: %{"needs" => %{"api_key" => entry}}

  defp need(extra \\ %{}),
    do:
      Map.merge(
        %{
          "type" => "api_key:openai.com",
          "reason" => "to call OpenAI",
          "hosts" => ["api.openai.com"]
        },
        extra
      )

  defp login(extra \\ %{}),
    do:
      Map.merge(
        %{"type" => "login", "program" => "claude", "reason" => "to run Claude Code"},
        extra
      )

  defp normalized(entry) do
    [need] = Needs.from_manifest(manifest(entry))
    need
  end

  # The fit of a need declaring `hosts` (and `paths` when given) to an
  # entry whose destination `destination` spells.
  defp fit(hosts, paths \\ nil, destination) do
    declared = if paths, do: %{"hosts" => hosts, "paths" => paths}, else: %{"hosts" => hosts}
    {:ok, outer} = Prima.Destination.from_map(destination)
    Needs.fit(normalized(need(declared)), outer)
  end

  # A needs refusal as a person reads it: the manifest's refusal, as the
  # one validator answers it.
  defp message(detail),
    do: Prima.Refusal.message({:invalid_manifest, [{:invalid_needs, detail}]})

  defp refused(entry) do
    assert {:error, {:invalid_needs, reason}} = Needs.validate(manifest(entry))
    reason
  end

  describe "attach" do
    test "a header rule, a query rule, and a need that both attaches and discloses" do
      header = %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}

      assert normalized(need(%{"attach" => header})).attach ==
               %{in: "header", name: "x-api-key", template: "{value}"}

      query = %{"in" => "query", "name" => "key", "template" => "{value}"}
      assert normalized(need(%{"attach" => query})).attach.in == "query"

      both = normalized(need(%{"attach" => header, "disclose" => true}))
      assert both.disclose and not Needs.disclose_only?(both)
    end

    test "a need without attach is disclose-only, OAuth included" do
      plain = normalized(need())
      assert plain.attach == nil and Needs.disclose_only?(plain)
      assert plain.disclose == false

      oauth =
        normalized(%{
          "type" => "oauth:google",
          "reason" => "r",
          "scopes" => ["a"],
          "hosts" => ["www.googleapis.com"]
        })

      assert oauth.attach == nil and Needs.disclose_only?(oauth)

      assert normalized(need(%{"attach" => nil})).attach == nil
    end

    test "an OAuth need's rule without a template takes the bearer header" do
      bearer = %{in: "header", name: "Authorization", template: "Bearer {value}"}
      oauth = %{"type" => "oauth:google", "reason" => "r", "hosts" => ["www.googleapis.com"]}

      assert normalized(Map.put(oauth, "attach", %{})).attach == bearer

      assert normalized(Map.put(oauth, "attach", %{"in" => "header", "name" => "Authorization"})).attach ==
               bearer

      assert {:invalid_attach, "api_key", :template_required} =
               refused(Map.put(oauth, "attach", %{"in" => "query", "name" => "access_token"}))

      # Only an OAuth need's template defaults.
      assert {:invalid_attach, "api_key", :malformed_attach} = refused(need(%{"attach" => %{}}))
    end

    test "a template without {value}, with it twice, or with a control character is refused" do
      for template <- [
            "Bearer",
            "{value}{value}",
            "{value} and {value}",
            "Bearer {value}\r\nX: y",
            ""
          ] do
        rule = %{"in" => "header", "name" => "Authorization", "template" => template}

        assert {:invalid_attach, "api_key", {:invalid_template, ^template}} =
                 refused(need(%{"attach" => rule})),
               inspect(template)
      end
    end

    test "a header name that is not a token, a query key outside the unreserved set" do
      for name <- ["x api key", "x-api-key:", "", "x\nkey", "é"] do
        rule = %{"in" => "header", "name" => name, "template" => "{value}"}

        assert {:invalid_attach, "api_key", {:invalid_name, ^name}} =
                 refused(need(%{"attach" => rule}))
      end

      for name <- ["a&b", "a=b", "a b", ""] do
        rule = %{"in" => "query", "name" => name, "template" => "{value}"}

        assert {:invalid_attach, "api_key", {:invalid_name, ^name}} =
                 refused(need(%{"attach" => rule}))
      end
    end

    test "a header that routes or frames a request is no rule's header, in any case" do
      for name <- [
            "Host",
            "Content-Length",
            "Transfer-Encoding",
            "Connection",
            "Keep-Alive",
            "TE",
            "Trailer",
            "Upgrade",
            "Proxy-Connection",
            "Expect"
          ],
          spelled <- [name, String.downcase(name), String.upcase(name)] do
        rule = %{"in" => "header", "name" => spelled, "template" => "{value}"}

        assert {:invalid_attach, "api_key", {:reserved_header, ^spelled}} =
                 refused(need(%{"attach" => rule})),
               spelled
      end

      # A query key of that spelling is no header.
      rule = %{"in" => "query", "name" => "host", "template" => "{value}"}
      assert %{attach: %{in: "query", name: "host"}} = normalized(need(%{"attach" => rule}))
    end

    test "a method, target or forwarded-origin override is no rule's header, in any case" do
      for name <- [
            "X-HTTP-Method-Override",
            "X-HTTP-Method",
            "X-Method-Override",
            "X-Original-URL",
            "X-Rewrite-URL",
            "X-Original-Host",
            "X-Host",
            "X-Forwarded-Host",
            "X-Forwarded-Proto",
            "X-Forwarded-Port",
            "X-Forwarded-Prefix",
            "X-Forwarded-Server",
            "Forwarded",
            "Via",
            "X-Real-IP",
            "True-Client-IP",
            "X-Forwarded-For",
            "X-Forwarded-Ssl"
          ],
          spelled <- [name, String.downcase(name), String.upcase(name)] do
        rule = %{"in" => "header", "name" => spelled, "template" => "{value}"}

        assert {:invalid_attach, "api_key", {:reserved_header, ^spelled}} =
                 refused(need(%{"attach" => rule})),
               spelled
      end
    end

    test "an unknown place, an unknown member and a rule that is no object" do
      rule = %{"in" => "body", "name" => "k", "template" => "{value}"}

      assert {:invalid_attach, "api_key", {:invalid_in, "body"}} =
               refused(need(%{"attach" => rule}))

      extra = %{"in" => "header", "name" => "k", "template" => "{value}", "prefix" => "x"}

      assert {:invalid_attach, "api_key", {:unknown_keys, ["prefix"]}} =
               refused(need(%{"attach" => extra}))

      assert {:invalid_attach, "api_key", :malformed_attach} =
               refused(need(%{"attach" => "Authorization: Bearer {value}"}))
    end

    test "render_attach places the value where the template holds {value}" do
      rule = %{in: "header", name: "Authorization", template: "Bearer {value}"}
      assert Needs.render_attach(rule, "sk-1") == "Bearer sk-1"
      assert Needs.render_attach(%{rule | template: "{value}"}, "{value}") == "{value}"
    end

    test "read_attach reads a wire rule whole, with no default" do
      wire = %{"in" => "header", "name" => "Authorization", "template" => "Bearer {value}"}
      assert {:ok, rule} = Needs.read_attach(wire)
      assert Needs.attach_to_map(rule) == wire
      assert {:error, :malformed_attach} = Needs.read_attach(Map.delete(wire, "template"))
      assert {:error, :malformed_attach} = Needs.read_attach(nil)
      assert {:error, {:invalid_template, "x"}} = Needs.read_attach(%{wire | "template" => "x"})
    end
  end

  describe "hosts, paths and disclose" do
    test "are read, the lists de-duplicated and sorted" do
      read =
        normalized(
          need(%{
            "hosts" => ["b.example.com", "*.example.com", "b.example.com"],
            "paths" => ["/v1/b", "/v1/a"],
            "disclose" => true
          })
        )

      assert read.hosts == ["*.example.com", "b.example.com"]
      assert read.paths == ["/v1/a", "/v1/b"]
      assert read.disclose
      assert normalized(need()).paths == []
    end

    test "a credential need without hosts is refused" do
      for type <- ["api_key:openai.com", "oauth:google", "bundle:acme.example"] do
        entry = %{"type" => type, "reason" => "r"}
        assert {:hosts_required, "api_key"} = refused(entry), type
        assert {:hosts_required, "api_key"} = refused(Map.put(entry, "paths", ["/v1"])), type
        assert Needs.from_manifest(manifest(entry)) == nil
      end

      # A `reagent` need still takes no hosts.
      reagent = %{"type" => "reagent:local.files", "reason" => "r"}
      assert [%{hosts: []}] = Needs.from_manifest(manifest(reagent))

      assert {:not_a_credential, "api_key", ["hosts"]} =
               refused(Map.put(reagent, "hosts", ["api.openai.com"]))
    end

    test "a host or a path outside the destination grammar is refused" do
      for host <- ["*", "https://api.example.com", "api.example.com/v1", "API.example.com"] do
        assert {:invalid_host, "api_key", ^host} = refused(need(%{"hosts" => [host]}))
      end

      for path <- [
            "v1",
            "/v1/../x",
            "/v1//x",
            "/v1/%2e%2e",
            "/v1/%2F",
            "/v1/./x",
            "/v1/models/..;/files",
            "/v1;x",
            "/v1/%3b",
            "/v1/%3B/x",
            "/v1/%252e",
            "/v1/%253b",
            "/v1/%c0%ae",
            "/v1/%C1"
          ] do
        assert {:invalid_path, "api_key", ^path} = refused(need(%{"paths" => [path]}))
      end

      assert {:invalid_list, "api_key", :hosts} = refused(need(%{"hosts" => []}))
      assert {:invalid_list, "api_key", :paths} = refused(need(%{"paths" => "/v1"}))
      assert {:invalid_disclose, "api_key", "yes"} = refused(need(%{"disclose" => "yes"}))
    end

    test "a host or a path that is no string is refused as itself, wherever it stands" do
      for {hosts, bad} <- [
            {[nil], nil},
            {[nil, "API.example.com"], nil},
            {["a.example.com", nil, "b.example.com"], nil},
            {["a.example.com", false], false},
            {["a.example.com", 1], 1}
          ] do
        entry = need(%{"hosts" => hosts})
        assert {:invalid_host, "api_key", ^bad} = refused(entry), inspect(hosts)
        assert Needs.from_manifest(manifest(entry)) == nil
      end

      for {paths, bad} <- [
            {[nil], nil},
            {[nil, "/v1/../admin"], nil},
            {["/v1/a", nil, "/v1/b"], nil},
            {["/v1/a", false], false},
            {[:"/v1"], :"/v1"}
          ] do
        entry = need(%{"paths" => paths})
        assert {:invalid_path, "api_key", ^bad} = refused(entry), inspect(paths)
        assert Needs.from_manifest(manifest(entry)) == nil
      end
    end

    test "more than 32 distinct hosts or 32 distinct paths, a destination's own bound" do
      hosts = Enum.map(1..33, &"h#{&1}.example.com")
      paths = Enum.map(1..33, &"/p#{&1}")

      assert {:too_many, "api_key", :hosts} = refused(need(%{"hosts" => hosts}))
      assert {:too_many, "api_key", :paths} = refused(need(%{"paths" => paths}))

      # 32 distinct entries, spelled once each or with a repeat, are read.
      for {hosts, paths} <- [
            {Enum.take(hosts, 32), Enum.take(paths, 32)},
            {Enum.take(hosts, 32) ++ ["h1.example.com"], Enum.take(paths, 32) ++ ["/p1"]}
          ] do
        read = normalized(need(%{"hosts" => hosts, "paths" => paths}))
        assert length(read.hosts) == 32 and length(read.paths) == 32

        assert {:ok, %Prima.Destination{}} =
                 Prima.Destination.from_map(%{"hosts" => read.hosts, "paths" => read.paths})
      end

      assert Prima.Destination.max_entries() == 32
    end

    test "a reagent need takes none of the credential members, and no other kind names one" do
      for key <- ["attach", "hosts", "paths", "disclose"] do
        entry = %{"type" => "reagent:local.files", "reason" => "r", key => nil}
        assert {:not_a_credential, "api_key", [^key]} = refused(entry)
      end

      for type <- ~w(entry:local.files x:local.files tincture:local.files r:local.files) do
        assert {:invalid_type, "api_key", ^type} = refused(%{"type" => type, "reason" => "r"})
      end
    end
  end

  describe "required_credential/1" do
    test "answers the first required credential need, passing over an optional one and a " <>
           "reagent; a manifest with none answers nil" do
      needs =
        Needs.from_manifest(%{
          "needs" => %{
            "a_dep" => %{"type" => "reagent:local.helper", "reason" => "to call the helper"},
            "b_spare" => need(%{"required" => false}),
            "c_key" => need(%{"fields" => ["OPENAI_API_KEY"]})
          }
        })

      assert %{name: "c_key", fields: ["OPENAI_API_KEY"]} = Needs.required_credential(needs)

      assert Needs.required_credential(
               Needs.from_manifest(manifest(need(%{"required" => false})))
             ) == nil

      assert Needs.required_credential(Needs.from_manifest(%{})) == nil
    end
  end

  describe "fit/2" do
    test "an exact host fits exactly" do
      assert fit(["api.x.ai"], %{"hosts" => ["api.x.ai"]}) == :exact
      # An entry naming more hosts than the need still fits.
      assert fit(["api.x.ai"], %{"hosts" => ["api.x.ai", "other.example.com"]}) == :exact
    end

    test "`api.x.ai` fits `*.x.ai` as wildcard" do
      assert fit(["api.x.ai"], %{"hosts" => ["*.x.ai"]}) == :wildcard
      # One host matched only by a pattern makes the whole fit wildcard.
      assert fit(["api.x.ai", "x.ai"], %{"hosts" => ["*.x.ai", "x.ai"]}) == :wildcard
    end

    test "`x.ai` does not fit `*.x.ai`" do
      assert fit(["x.ai"], %{"hosts" => ["*.x.ai"]}) == :none
    end

    test "a need's `*.a.example.com` fits `*.example.com`" do
      assert fit(["*.a.example.com"], %{"hosts" => ["*.example.com"]}) == :wildcard
      assert fit(["*.example.com"], %{"hosts" => ["*.example.com"]}) == :exact
      assert fit(["*.example.com"], %{"hosts" => ["a.example.com"]}) == :none
    end

    test "every host must fit" do
      assert fit(["api.x.ai", "api.openai.com"], %{"hosts" => ["api.x.ai"]}) == :none
      assert fit(["api.x.ai", "api.openai.com"], %{"hosts" => ["*.x.ai"]}) == :none

      assert fit(["api.x.ai", "api.openai.com"], %{"hosts" => ["api.openai.com", "api.x.ai"]}) ==
               :exact
    end

    test "a need without paths fits an entry with paths" do
      assert fit(["api.x.ai"], %{"hosts" => ["api.x.ai"], "paths" => ["/v1"]}) == :exact
      assert fit(["api.x.ai"], %{"hosts" => ["*.x.ai"], "paths" => ["/v1/chat"]}) == :wildcard
    end

    test "`/v1/chat` fits `/v1` and `/v1x` does not fit `/v1`" do
      entry = %{"hosts" => ["api.x.ai"], "paths" => ["/v1"]}
      assert fit(["api.x.ai"], ["/v1/chat"], entry) == :exact
      assert fit(["api.x.ai"], ["/v1x"], entry) == :none
      # Every declared path needs a covering entry path.
      assert fit(["api.x.ai"], ["/v1/chat", "/v2"], entry) == :none
      # An entry with no paths admits every path.
      assert fit(["api.x.ai"], ["/v1/chat"], %{"hosts" => ["api.x.ai"]}) == :exact
    end

    test "an entry's methods, scheme and port do not decide the fit" do
      for destination <- [
            %{"hosts" => ["api.x.ai"], "methods" => ["POST"]},
            %{"hosts" => ["api.x.ai"], "scheme" => "http"},
            %{"hosts" => ["api.x.ai"], "port" => 8443},
            %{"hosts" => ["api.x.ai"], "scheme" => "http", "port" => 8080, "methods" => ["GET"]}
          ] do
        assert fit(["api.x.ai"], destination) == :exact, inspect(destination)
        assert fit(["api.x.ai"], ["/v1"], destination) == :exact, inspect(destination)
      end
    end
  end

  describe "login" do
    # A program's sign-in lives in its row's kept folder, which no need
    # reaches: a manifest declaring a `login` need is refused.
    test "is no need type: a manifest declaring one is refused, saying which key or type" do
      assert {:unknown_keys, "api_key", ["program"]} = refused(login())
      assert {:invalid_type, "api_key", "login"} = refused(Map.delete(login(), "program"))
      refute "login" in Needs.binding_kinds()

      keys = "type, reason, fields, scopes, required, attach, hosts, paths, disclose"
      kinds = Enum.join(Prima.CredentialKinds.all() ++ ["reagent"], ", ")

      assert message(refused(login())) ==
               "The manifest is refused: needs.api_key has no key program; its keys are #{keys}."

      assert message(refused(Map.delete(login(), "program"))) ==
               "The manifest is refused: needs.api_key has the type \"login\", which is no " <>
                 "need type; a type is a kind and a provider, such as api_key:openai.com, " <>
                 "its kind one of #{kinds}."

      assert message({:not_a_map, 7}) ==
               "The manifest is refused: needs must be an object of need names, each to the " <>
                 "need it declares."
    end
  end
end
