# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.CrossLanguageDriftTest do
  @moduledoc """
  Mechanical drift guards for logic implemented more than once across
  languages. The suites (mix / go test) run in mutually exclusive
  path-filtered CI workflows, so nothing else can notice when a port and
  its original stop agreeing. Companion to
  `Emissary.MCP.ClientProtocolDriftTest`, which pins the protocol revision.

  Style follows `Cyfr.IngressInventoryTest`: read the sources, compare
  literals. Coarse on purpose — a failure here means "the port drifted, go
  look", never a behavioural assertion.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  defp read!(rel), do: File.read!(Path.join(@root, rel))

  defp fixture!(name), do: "tests/fixtures/#{name}" |> read!() |> Jason.decode!()

  test "the Go ref grammar matches Prima.EntryRef" do
    elixir = read!("apps/prima/lib/prima/entry_ref.ex")
    go = read!("apps/codex/internal/ref/ref.go")

    # Grammar bodies match across languages. Whole-input anchors are
    # \A…\z in Elixir and ^…$ in Go. Name-length checks have separate tests.
    shared = [
      "[a-z0-9]+(-[a-z0-9]+)*",
      "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?",
      "(0|[1-9]\\d*)\\.(0|[1-9]\\d*)\\.(0|[1-9]\\d*)(-(0|[1-9]\\d*|\\d*[a-zA-Z-][0-9a-zA-Z-]*)(\\.(0|[1-9]\\d*|\\d*[a-zA-Z-][0-9a-zA-Z-]*))*)?(\\+[0-9a-zA-Z-]+(\\.[0-9a-zA-Z-]+)*)?"
    ]

    for body <- shared do
      assert String.contains?(elixir, body),
             "expression missing from entry_ref.ex: #{body}"

      assert String.contains?(go, "^" <> body <> "$"),
             "expression missing from ref.go (anchored ^..$): #{body}"
    end

    # And the Elixir side anchors them the strict way, everywhere — the
    # property the bodies above cannot show. `Prima.EntryRefTest`
    # covers the behaviour ("alice\n" is refused); this is the spelling.
    refute elixir =~ ~r/~r\/\^/,
           "entry_ref.ex anchors a grammar with `^`; PCRE's `$` also " <>
             "matches before a trailing newline — use \\A..\\z"
  end

  test "the access engine's refusal sentences are Prima.Refusal's, as rendered" do
    # The section and refusals_gen.go are rendered from Prima.Refusal
    # (`mix cyfr.gen.access_refusals`), so a row that changes without the
    # render fails here; Go renders every example back to its sentence.
    alias Mix.Tasks.Cyfr.Gen.AccessRefusals
    {vectors, go} = AccessRefusals.targets()
    json = read!(vectors)

    assert json == AccessRefusals.render_fixture(json),
           "#{vectors}'s refusals section is stale: run `mix cyfr.gen.access_refusals`"

    assert Mix.Tasks.Ops.Gen.Cli.current?({:ok, read!(go)}, AccessRefusals.render_go()),
           "#{go} is stale: run `mix cyfr.gen.access_refusals`"

    for %{"code" => code, "class" => class, "variants" => variants} <-
          fixture!("access.json")["refusals"],
        %{"example" => %{"payload" => payload, "sentence" => sentence}} <- variants do
      reason =
        {String.to_existing_atom(code),
         Map.new(payload, fn
           {"why", why} -> {:why, String.to_existing_atom(why)}
           {key, value} -> {String.to_existing_atom(key), value}
         end)}

      assert %Prima.Refusal{class: refused, message: ^sentence} = Prima.Refusal.classify(reason)
      assert Atom.to_string(refused) == class, code
    end
  end

  # ==========================================================================
  # EntryRef: verdict-level binding + the constants the regex test skips
  # ==========================================================================

  test "the shared ref fixture reaches the same verdicts here as in Go" do
    # Go's twin is apps/codex/internal/ref/ref_fixture_test.go, reading the
    # same file. The regex-literal test above proves the sources SPELL the
    # same rules; this proves they REACH the same verdicts — a divergence in
    # how a rule is applied fails one side's run.
    %{"cases" => cases} =
      "tests/fixtures/entry_refs.json"
      |> (&Path.join(@root, &1)).()
      |> File.read!()
      |> Jason.decode!()

    for case_ <- cases do
      ref = case_["ref"]

      # normalize_flexible/1 is the strict verdict on a reference at a
      # version or at its name; it answers the parts the fixture pins.
      case Prima.EntryRef.normalize_flexible(ref) do
        {:ok, parsed} ->
          assert case_["valid"], "#{ref} validated but the fixture says invalid"
          assert parsed.kind == case_["kind"], "#{ref}: kind #{parsed.kind}"
          assert parsed.namespace == case_["namespace"], "#{ref}: ns #{parsed.namespace}"
          assert parsed.name == case_["name"], "#{ref}: name #{parsed.name}"
          assert parsed.version == case_["version"], "#{ref}: version #{parsed.version}"

        {:error, why} ->
          refute case_["valid"], "#{ref} refused (#{why}) but the fixture says valid"
      end
    end
  end

  test "the shared version-ordering fixture ranks the same here as in Go" do
    # Go's twin is TestVersionOrderingFixture in ref_fixture_test.go. The
    # verdict cases above cover PARSING; this covers ORDERING, mixed pairs
    # included: both sides rank the parsable side of a pair higher and
    # byte-compare only when both fail the grammar.
    %{"version_ordering" => cases} =
      "tests/fixtures/entry_refs.json"
      |> (&Path.join(@root, &1)).()
      |> File.read!()
      |> Jason.decode!()

    assert cases != []

    for %{"a" => a, "b" => b, "expect" => expect} <- cases do
      assert Compendium.Semver.compare(a, b) == String.to_existing_atom(expect),
             "compare(#{a}, #{b}) expected #{expect}"
    end
  end

  test "the entry path grammar is the ref grammar the Go side reads, through one parser" do
    # A version directory's segments are validated by the same rules a ref
    # is (`Prima.EntryRef`), which ref_fixture_test.go holds the Go CLI
    # to: every valid ref of the shared fixture names a directory the one
    # parser reads back to the same parts.
    valid =
      for %{"valid" => true, "version" => version} = case_ <-
            fixture!("entry_refs.json")["cases"],
          is_binary(version),
          do: case_

    assert valid != []

    for %{"kind" => kind, "namespace" => ns, "name" => name, "version" => version} <- valid do
      segments = Compendium.EntryPath.version_dir(kind, ns, name, version)

      assert {:ok, %{kind: ^kind, publisher: ^ns, name: ^name, version: ^version, rest: []}} =
               Compendium.EntryPath.parse(segments),
             "#{Enum.join(segments, "/")} does not parse back to its ref's parts"
    end

    # The source tool reads a path through that parser and restates no
    # shape of its own.
    source = read!("apps/cyfr/lib/compendium/providers/source.ex")
    assert source =~ "Compendium.EntryPath.parse("
    refute source =~ ~s(["entries", ), "source.ex matches the entry layout by hand"
  end

  test "the Go ref constants match Prima.EntryRef's" do
    go = read!("apps/codex/internal/ref/ref.go")

    # The length caps the regex test cannot see: Go's named constants, and
    # Prima's verdict at each one and one past it, so either side's cap
    # moving alone fails here.
    cap = fn const ->
      [_, n] = Regex.run(~r/\b#{const}\s*=\s*(\d+)/, go)
      String.to_integer(n)
    end

    slug = &String.duplicate("a", &1)

    # A dotted publisher namespace of exactly `len` bytes, in labels of at
    # most 63.
    host = fn len ->
      len
      |> Stream.unfold(fn
        0 -> nil
        rest when rest <= 63 -> {slug.(rest), 0}
        rest -> {slug.(min(63, rest - 2)), rest - min(63, rest - 2) - 1}
      end)
      |> Enum.join(".")
    end

    personal = cap.("personalSlugMaxLen")
    assert Prima.EntryRef.valid_personal_slug?(slug.(personal))
    refute Prima.EntryRef.valid_personal_slug?(slug.(personal + 1))

    publisher = cap.("publisherSlugMaxLen")
    assert :ok = Prima.EntryRef.validate("r:#{host.(publisher)}.widget:1.0.0")
    assert {:error, _} = Prima.EntryRef.validate("r:#{host.(publisher + 1)}.widget:1.0.0")

    name = cap.("nameMaxLen")
    assert :ok = Prima.EntryRef.validate("r:alice.#{slug.(name)}:1.0.0")
    assert {:error, _} = Prima.EntryRef.validate("r:alice.#{slug.(name + 1)}:1.0.0")

    # Derived, not spelled: the CLI's kind letters are Prima's entry kinds,
    # and the word it shows for each is the one the glossary's reference
    # sentence gives that letter, so a third kind on either side alone
    # fails here.
    [_, words] = Regex.run(~r/var kindWords = map\[string\]string\{(.*?)\}/s, go)
    go_words = ~r/"([a-z])": "([a-z]+)"/ |> Regex.scan(words, capture: :all_but_first)

    assert Enum.sort(Enum.map(go_words, &hd/1)) == Enum.sort(Prima.EntryRef.kinds())

    for [kind, word] <- go_words do
      assert Prima.Glossary.sentence(:reference) =~ "#{kind}: for a #{word}",
             "the CLI calls #{kind}: a #{word}, and the glossary does not"
    end
  end

  # The form offers the generated catalog's list (ops.gen.cli renders it
  # from Sanctum.ApiKey), each option by its label.
  test "the CLI's key form offers Sanctum.ApiKey's permissions, each by what it lets a key do" do
    form = read!("apps/codex/internal/prompt/form.go")
    assert form =~ "range ops.KeyPermissions"
    assert form =~ "huh.NewOption(p[1], p[0])"

    [_, listed] =
      Regex.run(
        ~r/var KeyPermissions = \[\]\[2\]string\{(.*?)\n\}/s,
        read!("apps/codex/internal/ops/catalog_gen.go")
      )

    offered =
      ~r/\{"([a-z_]+)", "([^"]+)"\}/
      |> Regex.scan(listed, capture: :all_but_first)
      |> Enum.map(fn [name, what] -> {name, what} end)

    assert offered == Sanctum.ApiKey.permissions()
  end

  # Authority error tags must agree across language boundaries.

  test "the consent signal agrees across Prima, the MCP boundary and the CLI" do
    # Prima.ConsentSignal declares the one signal, confirmation_required;
    # the wire router promotes it to its -335xx code (Prima.MCP.Message),
    # its payload in error.data, and codex recovers it from the code and
    # data (mcp.ConfirmationError). A tag or code renamed on one side
    # silently stops crossing the boundary: this pins every roster.
    execution_mcp = read!("apps/cyfr/lib/opus/provider.ex")
    signal = read!("apps/prima/lib/prima/consent_signal.ex")
    message = read!("apps/prima/lib/prima/mcp/message.ex")
    root_go = read!("apps/codex/cmd/root_v1.go")
    client_go = read!("apps/codex/internal/mcp/client.go")

    # The roster is Prima.Refusal's, read from Prima.ConsentSignal; every
    # other side is held to it.
    assert Prima.Refusal.signal_tags() == Prima.ConsentSignal.tags()
    assert Prima.ConsentSignal.tags() == [:confirmation_required]

    go_tags = Regex.scan(~r/-335\d\d: "(\w+)"/, client_go, capture: :all_but_first)

    assert List.flatten(go_tags) == ["confirmation_required"],
           "client.go's consentTagByCode is not the roster"

    assert message =~ "confirmation_required: -33505",
           "code -33505 for confirmation_required missing from Prima.MCP.Message"

    assert client_go =~ ~s(-33505: "confirmation_required"),
           "code -33505 for confirmation_required missing from client.go's consentTagByCode"

    # The error.data envelope keys, spelled the same on both ends.
    assert signal =~ ~s("tag") and signal =~ ~s("payload")
    assert client_go =~ ~s(data["tag"]) and client_go =~ ~s(data["payload"])

    # Opus.Provider keeps the signal typed on format_root_result/1.
    assert execution_mcp =~
             ~r/defp format_root_result\(\{:error, \{:confirmation_required, payload\}\} = refused\)/

    # A pending confirmation's payload is its id, operation and expiry; the
    # CLI names the record by the id's ref, never the id, and sends the
    # person to Prism to confirm it before repeating the change.
    [confirmation_go] =
      Regex.run(~r/\nfunc confirmationSentence\(.*?\n\}/s, root_go, capture: :first)

    assert signal =~ "~w(id operation expires_at)",
           "Prima.ConsentSignal's confirmation payload must be exactly id, operation, expires_at"

    for key <- ~w(id operation) do
      assert confirmation_go =~ ~s(payload["#{key}"]),
             "payload key #{key} not read by root.go's confirmation_required case"
    end

    # The expiry has one parser, which the case and the terminal's wait
    # both call.
    [expiry_go] =
      Regex.run(~r/\nfunc confirmationExpiry\(.*?\n\}/s, root_go, capture: :first)

    assert confirmation_go =~ "confirmationExpiry(payload)",
           "root.go's confirmation_required case does not read the expiry"

    assert expiry_go =~ ~s(payload["expires_at"]),
           "payload key expires_at not read by root.go's confirmationExpiry"

    assert confirmation_go =~ "Prism", "root.go does not send the person to Prism to confirm"
  end

  # ==========================================================================
  # The readers of the shared vector files
  # ==========================================================================

  # One vector file consumed by a test on every side: every vector file
  # under tests/fixtures, each with every file that reads it, on any side
  # (a suite, a test support module, an image harness, a proof), and every
  # section that reader holds its side to. The values are each reader's own
  # assertions; this roster fails when a vector file has no row, a row
  # names a file that is gone, or a reader stops reading its file or a
  # section of it. A section is a top-level key, read as the reader's
  # language spells a read of it (`sections_read/3`); `a.b` is the nested
  # path `.a.b` a JavaScript reader names.
  #
  # It also fails when a file under a test path names a vector file and has
  # no row for it (`naming/2`), unless @named_not_read says what that file
  # does with the name. The scan finds a reader by the vector file's name in
  # its text, so a reader that builds the name at runtime (from parts, or by
  # listing tests/fixtures) is out of its reach, as is one outside a test
  # path. A Rust source is a test path, since its tests sit in the file they
  # test (a reagent's `src/`); its rows name the reagent's version
  # directory, so a new version of a reagent that reads a vector is a new
  # row, which the scan asks for.
  @vector_readers %{
    "access.json" => [
      {"apps/codex/internal/access/head_test.go", ~w(derive boot profiles names words heads)},
      {"apps/codex/internal/access/refusals_test.go", ~w(refusals)},
      {"apps/cyfr/test/cyfr/cross_language_drift_test.exs", ~w(refusals)},
      {"apps/cyfr/test/cyfr/runtime_config_test.exs", ~w(derive boot profiles names heads)},
      {"apps/cyfr/test/cyfr/runtime_config_wiring_test.exs", ~w(boot)},
      {"apps/cyfr/test/cyfr/stack_shape_test.exs", ~w(boot profiles)},
      {"tests/compose-proof/predicates.sh", ~w(derive profiles words)},
      {"tests/compose-proof/run.sh", ~w(refusals boot)},
      {"tests/compose-proof/v2.sh", ~w(refusals boot)},
      {"tests/release-boot/access-test.sh", ~w(boot)},
      {"tests/release-boot/boot.sh", ~w(boot)}
    ],
    "addresses.json" => [
      {"apps/codex/desktop/test/policy.test.mjs", ~w(addresses)},
      {"apps/codex/internal/account/discover_test.go", ~w(addresses)},
      {"apps/cyfr/assets/test/account/identity.test.mjs", ~w(addresses)},
      {"apps/prima/test/prima/identity_test.exs", ~w(addresses)}
    ],
    "app_sign_in.json" => [
      {"apps/codex/desktop/test/main.test.mjs", ~w(user_agents opens dones nones)},
      {"apps/codex/desktop/test/policy.test.mjs",
       ~w(user_agents opens refused_opens dones nones)},
      {"apps/codex/desktop/test/states.test.mjs", ~w(opens refused_opens dones nones)},
      {"apps/codex/internal/account/bycode_test.go", ~w(answers)},
      {"apps/codex/internal/desktop/signin_test.go", ~w(opens dones nones)},
      {"apps/cyfr/assets/test/account/pages.test.mjs",
       ~w(user_agents opens refused_opens answers dones nones)}
    ],
    "authority_wire.json" => [
      {"apps/locus/keeper/internal/wire/authority/authority_test.go",
       ~w(version read refused egress)},
      {"apps/locus/keeper/internal/wire/limits/limits_test.go", ~w(version durations ceiling)},
      {"apps/locus/runner/tests/engine.rs", ~w(read refused)},
      {"apps/locus/runner/tests/process.rs", ~w(read)},
      {"apps/prima/test/prima/authority_test.exs",
       ~w(version read refused durations egress ceiling)},
      {"tests/locus-runtime-image/memory.py", ~w(ceiling)},
      {"tests/locus-runtime-image/runners.py", ~w(read)}
    ],
    "brain_wire.json" => [
      {"apps/cyfr/test/opus/brain/wire_test.exs",
       ~w(version max_line_bytes max_id_bytes max_list max_detail_bytes reason_cut version_wait_ms update_wait_ms config counts accountings stops phases kinds accounts error_types media_types native commands events read refuse program_version)},
      {"apps/locus/keeper/internal/brainwire/wire_test.go",
       ~w(version max_line_bytes max_id_bytes max_list max_detail_bytes reason_cut version_wait_ms update_wait_ms config counts accountings stops phases kinds accounts error_types blocks media_types native commands events uuid read refuse program_version)},
      {"tests/locus-backends-image/brain_antigravity.py", ~w(version events refuse)},
      {"tests/locus-backends-image/brain_claude_code.py", ~w(version events refuse)},
      {"tests/locus-backends-image/brain_openai_codex.py", ~w(version events refuse)},
      {"tests/locus-backends-image/brain_opencode.py", ~w(version events)},
      {"tests/locus-backends-image/brain_grok.py", ~w(version events)}
    ],
    "browser_frames.json" => [
      {"apps/cyfr/test/opus/browser/frame_test.exs",
       ~w(start max_to_host max_to_driver max_response screen put encode decode messages person)},
      {"apps/cyfr/test/opus/browser_test.exs", ~w(plain_entry messages person)},
      {"apps/cyfr/test/aqua/reading_test.exs", ~w(person)},
      {"apps/cyfr/assets/test/browser_screen/browser_screen.test.mjs", ~w(screen)},
      {"apps/cyfr/assets/test/sdk/client.test.mjs", ~w(page_event)},
      {"apps/locus/keeper/cmd/cyfr-browser/frame_test.go",
       ~w(start max_to_host max_to_driver max_response screen put call messages encode decode person)},
      {"tests/locus-backends-image/browser.py",
       ~w(start max_to_host max_to_driver screen put call plain_entry encode decode messages person)}
    ],
    "canvas_shape.json" => [
      {"apps/prima/test/prima/canvas/shape_test.exs",
       ~w(types max_depth reasons shapes canonical spellings times values results)},
      {"apps/prima/test/prima/manifest/results_test.exs", ~w(values results)},
      {"web/prism/sdk/test/surface.test.ts", ~w(shapes values)}
    ],
    "cards_stream.json" => [
      {"apps/cyfr/assets/test/canvas/card_pieces.test.mjs", ~w(stream envelope bindings)},
      {"apps/cyfr/assets/test/canvas/kanban.test.mjs", ~w(stream envelope bindings)},
      {"apps/cyfr/assets/test/canvas/overview.test.mjs", ~w(stream envelope bindings)},
      {"apps/cyfr/assets/test/canvas/shipped_canvas.test.mjs", ~w(stream envelope bindings)},
      {"apps/cyfr/assets/test/canvas/village.test.mjs", ~w(stream envelope bindings)},
      {"apps/cyfr/test/cyfr/providers/cards_test.exs", ~w(stream envelope bindings)},
      {"crates/aqua/tests/aqua/cards.rs", ~w(bindings)},
      {"web/prism/sdk/test/streams.test.ts", ~w(stream envelope bindings)},
      {"web/prism/test/tincture-seeds.ts", ~w(bindings)}
    ],
    "operation_contract.json" => [
      {"apps/codex/cmd/answer_test.go", ~w(operations)},
      {"apps/codex/cmd/call_test.go", ~w(operations)},
      {"apps/codex/internal/ops/contract_test.go", ~w(operations)},
      {"apps/codex/internal/ops/field_test.go", ~w(operations)},
      {"apps/codex/internal/prompt/fetch_test.go", ~w(operations)},
      {"apps/codex/internal/shell/shell_test.go", ~w(operations)},
      {"apps/cyfr/test/emissary/operation_contract_test.exs", ~w(operations)},
      {"apps/cyfr/test/sanctum/gate/answer_views_test.exs", ~w(operations)},
      {"apps/prima/test/prima/operation_name_test.exs", ~w(operations)}
    ],
    "reagent_features.json" => [
      {"apps/locus/runner/tests/engine.rs", ~w(refused families sentences cases)},
      {"apps/locus/runner/tests/process.rs", ~w(sentences cases)},
      {"apps/prima/test/prima/reagent_features_test.exs", ~w(refused families sentences cases)}
    ],
    "entry_refs.json" => [
      {"apps/codex/internal/ref/ref_fixture_test.go", ~w(cases version_ordering)},
      {"apps/prima/test/prima/entry_ref_test.exs", ~w(cases)},
      {"apps/cyfr/assets/test/sdk/wire.test.mjs", ~w(tincture_urls)},
      {"apps/prima/test/prima/tincture_wire_test.exs", ~w(tincture_urls)},
      {"contracts/gen/src/written.rs", ~w(cases)}
    ],
    "confirmation.json" => [
      {"apps/codex/cmd/consent_error_test.go", ~w(ref signal)},
      {"apps/codex/internal/account/confirmation_v2_test.go",
       ~w(digest record refusals variations)},
      {"apps/codex/internal/confirmation/confirmation_test.go", ~w(protocol ref)},
      {"apps/cyfr/test/cyfr_web/controllers/api_error_test.exs", ~w(signal)},
      {"apps/prima/test/prima/confirmation_test.exs",
       ~w(digest protocol record ref refusals variations)},
      {"apps/prima/test/prima/consent_signal_test.exs", ~w(record ref signal)},
      {"apps/prima/test/prima/mcp/message_test.exs", ~w(signal)},
      {"apps/prima/test/prima/operation_name_test.exs", ~w(record)}
    ],
    "confirm_words.json" => [
      {"apps/cyfr/assets/test/account/pages.test.mjs", ~w(cases max_preview_bytes)},
      {"apps/cyfr/test/sanctum/providers/confirmation_test.exs", ~w(cases)},
      {"apps/prima/test/prima/confirm_words_test.exs", ~w(cases max_preview_bytes)}
    ],
    "confirmation_pending.json" => [
      {"apps/codex/internal/shell/shell_test.go", ~w(cases)},
      {"apps/cyfr/test/sanctum/providers/confirmation_test.exs",
       ~w(entry_fields words_fields cases)}
    ],
    "desktop-process.json" => [
      {"apps/codex/cmd/setup_project_test.go", ~w(external_pages)},
      {"apps/codex/desktop/test/main.test.mjs", ~w(go_to_main)},
      {"apps/codex/desktop/test/process.test.mjs",
       ~w(version run_header go_to_main main_to_go refused)},
      {"apps/codex/desktop/test/states.test.mjs", ~w(endings external_pages)},
      {"apps/codex/cmd/screen_app_test.go", ~w(endings)},
      {"apps/codex/internal/account/discover_test.go", ~w(account_services)},
      {"apps/codex/internal/desktop/process_test.go",
       ~w(version run_header go_to_main main_to_go refused)}
    ],
    "device.json" => [
      {"apps/codex/internal/shell/close_reason_test.go", ~w(close_codes)},
      {"apps/codex/internal/shell/device_test.go", ~w(keys messages refusals)},
      {"apps/cyfr/test/emissary/web/device_channel_test.exs", ~w(close_codes messages refusals)},
      {"apps/prima/test/prima/device_test.exs",
       ~w(close_codes continuous_fields keys messages protocol refusals types)}
    ],
    "device_cert.json" => [
      {"apps/codex/internal/shell/proof_test.go", ~w(challenges keys proofs verify)},
      {"apps/prima/test/prima/device_cert_test.exs",
       ~w(certificate_protocol certificates challenge_refusals challenges issued_at keys lifetime_ms proof_cases proof_protocol proofs purposes refusals verify)}
    ],
    "device_unlock.json" => [
      {"apps/codex/internal/shell/proof_test.go",
       ~w(protocol common_fields purpose_fields keys proofs verify)},
      {"apps/codex/internal/shell/server_test.go", ~w(exchange)},
      {"apps/codex/internal/shell/signin_test.go", ~w(exchange)},
      {"apps/codex/desktop/test/policy.test.mjs", ~w(exchange)},
      {"apps/cyfr/assets/test/device_unlock/complete.test.mjs", ~w(exchange)},
      {"apps/cyfr/test/prism_web/controllers/device_unlock_controller_test.exs", ~w(exchange)},
      {"apps/prima/test/prima/device_cert_test.exs", ~w(keys proofs purpose_fields verify)},
      {"apps/prima/test/prima/device_unlock_test.exs",
       ~w(protocol common_fields purpose_fields keys proofs verify exchange)},
      {"web/prism/kernel/test/shell.test.ts", ~w(exchange)}
    ],
    "feed.json" => [
      {"apps/cyfr/test/opus/feeds_test.exs", ~w(bindings inputs outputs)},
      {"apps/prima/test/prima/canvas/shape_test.exs", ~w(reasons bindings results)},
      {"apps/prima/test/prima/feed_test.exs",
       ~w(intervals args_max_bytes result_max_bytes reasons bindings binding_ids inputs crons results envelopes bounds)}
    ],
    "guest_error.json" => [
      {"apps/cyfr/test/compendium/guide_protocol_drift_test.exs", ~w(invoke_types)},
      {"apps/cyfr/test/cyfr/docs_drift_test.exs", ~w(envelope fallback fetch_types)},
      {"apps/locus/runner/tests/requests.rs", ~w(fetch_refusals)},
      {"apps/locus/runner/tests/vectors.rs",
       ~w(fetch_types any_types import_types invoke_types invoke_passed_on)},
      {"apps/prima/test/prima/wit_response_vectors_test.exs",
       ~w(envelope fallback encode_error safe_encode render)}
    ],
    "host_api.json" => [
      {"apps/cyfr/test/opus/host/attached_fetch_test.exs", ~w(version calls)},
      {"apps/cyfr/test/opus/host/question_test.exs", ~w(question_cases)},
      {"apps/cyfr/test/opus/host_egress_test.exs",
       ~w(egress_pin_cases egress_policy_cases pinned_urls)},
      {"apps/cyfr/test/opus/host_listener_test.exs",
       ~w(calls pre_body_refusals body_refusals events_report)},
      {"apps/cyfr/test/opus/host_test.exs", ~w(version calls report connection_cases)},
      {"apps/locus/keeper/internal/runtime/fetch_test.go",
       ~w(egress_pin_cases egress_policy_cases pinned_urls guarded_cases)},
      {"apps/locus/keeper/internal/runtime/reports_test.go", ~w(keys report events_report)},
      {"apps/locus/keeper/internal/wire/authority/authority_test.go",
       ~w(edge_checks request_sizes method_bytes upcase_special)},
      {"apps/locus/keeper/internal/wire/hostapi/hostapi_test.go",
       ~w(version routes retries timeouts_ms max_body_bytes max_answer_bytes max_report_events uncertain_ops keys calls answer_outcomes frames_content_types answer_bounds guarded_cases)},
      {"apps/locus/keeper/internal/wire/network/network_test.go",
       ~w(domain_cases domain_bytes urls header_rules framing_headers override_headers override_prefixes credential_headers host_headers attached_requests connect_timeout_ms)},
      {"apps/locus/keeper/internal/wire/pinned/pinned_test.go",
       ~w(pin_answer_refusals pin_expiry pin_requests pin_purposes pin_refusal_names)},
      {"apps/locus/keeper/internal/wire/workerauth/frames_test.go",
       ~w(frame_cases frame_splits frame_body_bytes)},
      {"apps/locus/runner/tests/imports.rs", ~w(question_cases guarded_cases)},
      {"apps/locus/runner/tests/invoke.rs", ~w(connection_cases)},
      {"apps/locus/runner/tests/requests.rs", ~w(calls)},
      {"apps/locus/runner/tests/vectors.rs",
       ~w(version max_body_bytes retries timeouts_ms uncertain_ops keys calls connection_cases question_cases answer_outcomes frame_cases framing_headers override_headers override_prefixes credential_headers pin_answer_refusals guarded_cases pinned_urls)},
      {"apps/prima/test/prima/host_api_test.exs",
       ~w(routes retries timeouts_ms max_body_bytes max_answer_bytes max_report_events uncertain_ops window_ms standing keys calls pre_body_refusals report events_report retry_identity connection_cases question_cases egress_pin_cases egress_policy_cases egress_pin_internal_purposes frame_cases frame_splits frame_body_bytes frames_content_types domain_cases domain_bytes urls upcase_special header_rules host_headers attached_requests pin_expiry pin_requests pin_purposes pin_refusal_names guarded_cases)},
      {"apps/prima/test/prima/network_test.exs",
       ~w(framing_headers override_headers override_prefixes credential_headers connect_timeout_ms)},
      {"apps/prima/test/prima/pinned_target_test.exs", ~w(pin_answer_refusals)},
      {"apps/prima/test/prima/runner_relay_test.exs", ~w(version max_body_bytes keys calls)},
      {"apps/prima/test/prima/worker_auth_test.exs", ~w(keys report)},
      {"apps/prima/test/prima/worker_protocol_test.exs",
       ~w(calls max_answer_bytes max_body_bytes retries standing timeouts_ms window_ms)},
      {"apps/prima/test/prima/worker_wire_test.exs",
       ~w(version auth_header routes calls body_refusals report events_report egress_pin_cases egress_pin_internal_purposes)},
      {"tests/locus-runtime-image/control_plane.py", ~w(guarded_cases)},
      {"tests/locus-runtime-image/memory.py", ~w(max_answer_bytes)},
      {"tests/locus-runtime-image/runners.py", ~w(report)},
      {"tests/locus-runtime-image/worker_auth.py",
       ~w(version auth_header routes retries timeouts_ms uncertain_ops window_ms standing keys calls pre_body_refusals body_refusals report events_report retry_identity connection_cases question_cases egress_pin_cases egress_policy_cases egress_pin_internal_purposes frame_cases framing_headers override_headers override_prefixes credential_headers guarded_cases)}
    ],
    "directory_wire.json" => [
      {"apps/codex/internal/account/wire_test.go", ~w(keys scenarios)},
      {"apps/sanctum/test/sanctum/directory/client_wire_test.exs", ~w(entries scenarios)},
      {"tests/handle-proof/models-test.mjs", ~w(entries)},
      {"tests/lib/home-test.mjs", ~w(entries keys)},
      {"tests/registry-stand-in/standin_test.py", ~w(directory entries handles scenarios)}
    ],
    # cyfr.run reads its vendored copy too (internal/identity/vectors_test.go,
    # beside internal/identity/testdata/SOURCE, which names this file's
    # SHA-256), outside this roster's reach.
    "identity.json" => [
      {"apps/codex/internal/account/approve_test.go", ~w(chains entries keys)},
      {"apps/codex/internal/account/bycode_test.go", ~w(keys)},
      {"apps/codex/internal/account/identity_test.go",
       ~w(chains entries identifiers keys kits user_ids webauthn)},
      {"apps/cyfr/assets/test/account/identity.test.mjs",
       ~w(chains entries identifiers keys kits user_ids webauthn)},
      {"apps/cyfr/assets/test/account/pages.test.mjs", ~w(directory entries identifiers keys)},
      {"apps/prima/test/prima/identity_test.exs",
       ~w(chains directory entries identifiers keys kinds kits max_entry_bytes max_keys max_recovery prefix protocol user_ids webauthn)},
      {"tests/registry-stand-in/standin_test.py", ~w(chains directory entries)}
    ],
    "instance_wire.json" => [
      {"apps/locus/keeper/internal/home/instance_wire_test.go",
       ~w(encode encode_home home_over_bound)},
      {"apps/locus/keeper/internal/protocol/instance_wire_test.go", ~w(encode over_bound)},
      {"apps/locus/runner/tests/instance_wire.rs", ~w(assignments encode over_bound)},
      {"apps/prima/test/prima/instance_wire_test.exs",
       ~w(assignments decode_home_refused decode_refused encode encode_home home_over_bound instances over_bound)}
    ],
    "invitation_qr.json" => [
      {"apps/codex/desktop/test/chooser.test.mjs", ~w(codes)},
      {"apps/codex/internal/desktop/invitation_test.go", ~w(codes)},
      {"apps/cyfr/assets/test/invitation_qr/invitation_qr.test.mjs", ~w(codes)},
      {"apps/cyfr/test/prism_web/qr_test.exs", ~w(codes)},
      {"tests/desktop-proof/connect/proof.js", ~w(codes)}
    ],
    "json_form.json" => [
      {"apps/codex/cmd/run_test.go", ~w(types)},
      {"apps/cyfr/assets/test/sdk/client.test.mjs", ~w(types)},
      {"apps/locus/runner/tests/boundary.rs", ~w(types functions schemas)},
      {"apps/prima/test/prima/json_form_test.exs", ~w(types functions mismatches schemas)},
      {"tests/wasm/json_form/build.sh", ~w(types)}
    ],
    "keeper_protocol.json" => [
      {"apps/codex/cmd/snapshot_homes_test.go", ~w(athanor_ids)},
      {"apps/cyfr/test/aqua/files/packs_test.exs", ~w(pack_bounds pack_archive pack_paths)},
      {"apps/cyfr/test/opus/programs/definition_test.exs",
       ~w(reserved_env_prefixes request_bounds)},
      {"apps/cyfr/test/opus/programs/session_test.exs", ~w(pack_waits)},
      {"apps/locus/keeper/internal/builds/spawnline_test.go", ~w(valid_requests)},
      {"apps/locus/keeper/internal/protocol/protocol_test.go",
       ~w(reserved_env_prefixes reserved_env signals bounds request_bounds rlimits kept_unbounded_rlimits frames control_frames relay_frames valid_requests invalid_requests home_requests replies home_replies home_elsewhere homes_no_disk_holds packs_requests packs_replies invalid_replies athanor_ids)},
      {"apps/locus/keeper/internal/packview/packview_test.go",
       ~w(pack_bounds pack_waits pack_archive pack_paths)},
      {"apps/locus/keeper/internal/relay/relay_test.go", ~w(relay_streams)},
      {"apps/locus/keeper/internal/serve/disk_linux_test.go",
       ~w(home_elsewhere homes_no_disk_holds)},
      {"apps/locus/keeper/internal/serve/serve_linux_test.go", ~w(home_requests)},
      {"apps/prima/test/prima/keeper_protocol_test.exs",
       ~w(reserved_env_prefixes reserved_env request_bounds athanor_ids)},
      {"apps/prima/test/prima/locus_pool_test.exs", ~w(replies invalid_replies)}
    ],
    "layout.json" => [
      {"apps/prima/test/prima/layout_test.exs", ~w(valid canonical digest invalid unsupported)},
      {"web/prism/app/test/layout.test.ts", ~w(valid)}
    ],
    "link.json" => [
      {"apps/codex/desktop/test/link.test.mjs", ~w(names)},
      {"apps/codex/internal/desktop/link_test.go", ~w(links)},
      {"apps/codex/internal/link/name_test.go",
       ~w(names refused links link_refusals control messages message_refusals requests request_refusals) ++
         ~w(secrets secret_refusals)},
      {"apps/codex/internal/shell/homes_link_test.go", ~w(links)},
      {"apps/cyfr/test/cyfr/locus_dev_stack_task_test.exs", ~w(names)},
      {"apps/cyfr/test/cyfr/platform_settings_roster_test.exs", ~w(names)},
      {"apps/cyfr/test/cyfr/runtime_config_test.exs", ~w(names refused secrets secret_refusals)},
      {"apps/cyfr/test/cyfr/runtime_config_wiring_test.exs", ~w(names)},
      {"apps/cyfr/test/sanctum/link_test.exs",
       ~w(names control messages requests request_refusals)},
      {"apps/cyfr/test/cyfr_web/endpoint_http2_test.exs", ~w(names)},
      {"apps/cyfr/test/cyfr_web/ingress_test.exs", ~w(names)},
      {"apps/cyfr/test/cyfr_web/plugs/api_origin_test.exs", ~w(names)}
    ],
    "program_logins.json" => [
      {"apps/cyfr/test/support/scripted_backends.ex", ~w(logins)},
      {"apps/locus/keeper/internal/brainwire/signin_test.go", ~w(logins)}
    ],
    "link_code.json" => [
      {"apps/codex/desktop/test/chooser.test.mjs", ~w(link codes)},
      {"apps/codex/internal/setup/qr_test.go", ~w(link codes)},
      {"tests/desktop-proof/connect/proof.js", ~w(link codes)}
    ],
    "locus_backends.json" => [
      {"apps/cyfr/test/opus/programs/definition_test.exs",
       ~w(reserved_env_prefixes literal_env_names)},
      {"apps/cyfr/test/opus/programs_test.exs", ~w(bounds)},
      {"apps/locus/keeper/internal/backends/sequences_test.go",
       ~w(key_hex sync listener control_sequences session_sequences fence_rejected)},
      {"apps/locus/keeper/internal/builds/listener_test.go", ~w(status open)},
      {"apps/locus/keeper/internal/wire/locusbackends/functions_test.go",
       ~w(buffer keeper_refusals spawns environments)},
      {"apps/locus/keeper/internal/wire/locusbackends/fuzz_test.go", ~w()},
      {"apps/locus/keeper/internal/wire/locusbackends/keys_test.go",
       ~w(version domain service label auth_header boot_header window_ms routes bounds terminal_type literal_env_names key_hex control_key_hex seal_key_hex owner_key_hex builds_key_hex owner seal lifetime header_parse auth_rejected masking masking_stream masking_order hello reconcile sync renew release status home homes remove_disk open open_terminal open_packs send recv input output resize packs_hold packs_put close)},
      {"apps/locus/keeper/internal/wire/locusbackends/messages_test.go",
       ~w(version owner hello reconcile sync renew release status home homes remove_disk open open_terminal open_packs send recv input output resize packs_hold packs_put close statuses invalid_messages invalid_closes refusals capacity_held ended_by)},
      {"apps/locus/keeper/internal/wire/locusbackends/sequences_test.go",
       ~w(key_hex listener control_sequences session_sequences)},
      {"apps/prima/test/prima/locus_backends_test.exs",
       ~w(version domain service label auth_header boot_header window_ms routes statuses bounds reserved_env_prefixes literal_env_names key_hex control_key_hex seal_key_hex owner owner_key_hex builds_key_hex key_text hello sync release status open recv open_terminal output resize open_packs packs_hold packs_put seal header_parse valid_fields invalid_fields invalid_messages auth_rejected fence_rejected refusals capacity_held terminal_type listener control_sequences session_sequences buffer keeper_refusals spawns environments invalid_closes )},
      {"tests/locus-backends-image/harness.py",
       ~w(version service label auth_header boot_header window_ms routes statuses bounds key_hex control_key_hex seal_key_hex owner owner_key_hex release status home seal refusals open_terminal input output resize open_packs packs_hold packs_put)}
    ],
    "locus_builds.json" => [
      {"apps/cyfr/test/cyfr/path_safety_test.exs", ~w(paths)},
      {"apps/cyfr/test/support/scripted_builder.ex", ~w(key_hex request_key_hex lines)},
      {"apps/locus/keeper/internal/builds/listener_test.go",
       ~w(key_hex backends_request_key_hex request health_request lines invalid_requests invalid_health_requests auth_rejected listener)},
      {"apps/locus/keeper/internal/builds/log_test.go", ~w(log counted)},
      {"apps/locus/keeper/internal/builds/service_test.go", ~w(key_hex)},
      {"apps/locus/keeper/internal/wire/builderprotocol/builderprotocol_test.go",
       ~w(version domain service label auth_header window_ms routes statuses bounds languages language_for stages reagent_wasm reagent_lockfile reagent_wit key_hex request_key_hex key_text request health_request lines auth_rejected auth_accepted invalid_requests invalid_health_requests request_reads writes log invalid_lines)},
      {"apps/locus/keeper/internal/wire/pathsafety/pathsafety_test.go", ~w(paths)},
      {"apps/prima/test/prima/builder_protocol_test.exs",
       ~w(version domain service label auth_header window_ms routes statuses bounds languages language_for stages reagent_wasm reagent_lockfile reagent_wit key_hex request_key_hex backends_key_hex backends_request_key_hex key_text request health_request lines invalid_requests invalid_health_requests request_reads invalid_lines auth_rejected auth_accepted writes)},
      {"tests/builder-image/stack.py",
       ~w(version service label auth_header routes statuses key_hex request_key_hex request)},
      {"tests/builder-image/stack_test.py", ~w(lines)}
    ],
    "locus_pool.json" => [
      {"apps/locus/keeper/internal/wire/locuspool/locuspool_test.go",
       ~w(kinds counter_kinds wire)},
      {"apps/locus/keeper/internal/admission/size_test.go",
       ~w(allowance_bytes allowance_ms cap_bytes counter_kinds counters floor_bytes floor_runners kinds least_cap_bytes machine_bytes machine_ceiling_bytes processors room_wait_ms stale_ms)},
      {"apps/locus/keeper/internal/backends/pool_test.go", ~w(wire)},
      {"apps/locus/keeper/internal/builds/listener_test.go", ~w(wire)},
      {"apps/locus/keeper/internal/listener/pool_test.go", ~w(wire)},
      {"apps/locus/keeper/internal/runtime/poolroute_test.go", ~w(wire)},
      {"apps/prima/test/prima/locus_pool_test.exs",
       ~w(allowance_bytes allowance_ms cap_bytes counter_kinds counters floor_bytes floor_runners kinds least_cap_bytes machine_bytes machine_ceiling_bytes processors room_wait_ms stale_ms wire)},
      {"tests/imagesuite.py",
       ~w(allowance_ms cap_bytes counters floor_runners kinds least_cap_bytes machine_bytes wire)},
      {"tests/locus-backends-image/roles.py", ~w(floor_bytes)}
    ],
    "locus_roles.json" => [
      {"apps/locus/keeper/internal/wire/locusroles/locusroles_test.go", ~w(roles)},
      {"apps/prima/test/prima/locus_roles_test.exs", ~w(release roles)},
      {"tests/builder-image/stack.py", ~w(release roles)},
      {"tests/compose-proof/run.sh", ~w(release)},
      {"tests/imagesuite_test.py", ~w(release)},
      {"tests/locus-backends-image/harness.py", ~w(release roles)},
      {"tests/locus-backends-image/roles.py", ~w(roles)},
      {"tests/locus-backends-image/roles_update.py", ~w(roles)},
      {"tests/locus-runtime-image/stack.py", ~w(release roles)}
    ],
    "locus_settings.json" => [
      {"apps/cyfr/test/cyfr/docs_drift_test.exs", ~w(variables builds backends)},
      {"apps/cyfr/test/cyfr/platform_settings_roster_test.exs", ~w(variables builds backends)},
      {"apps/cyfr/test/cyfr/stack_shape_test.exs", ~w(variables builds backends)},
      {"apps/locus/keeper/internal/role/backends_test.go", ~w(backends)},
      {"apps/locus/keeper/internal/role/builds_test.go", ~w(builds)},
      {"apps/locus/keeper/internal/role/role_test.go", ~w(variables environment reads refusals)},
      {"tests/builder-image/headroom.py", ~w(builds)}
    ],
    "locus_test_control.json" => [
      {"apps/cyfr/test/cyfr/test_runtime_service_test.exs", ~w(answers states)},
      {"apps/cyfr/test/support/runtime_service.ex", ~w(prefix routes states signals)},
      {"apps/locus/keeper/internal/runtime/control_directlaunch_test.go",
       ~w(prefix routes states signals answers)}
    ],
    "login_directory.json" => [
      {"apps/codex/internal/account/discover_test.go", ~w(path attribute pages)},
      {"apps/cyfr/test/prism_web/live/login_directory_test.exs", ~w(path attribute rendered)},
      {"web/prism/kernel/test/login.test.ts", ~w(path attribute pages rendered)}
    ],
    "mcp_wire.json" => [
      {"apps/codex/internal/mcp/wire_vectors_test.go",
       ~w(protocol_version supported meta header_values named_subject error_codes consent_tags consent_errors tool_errors protocol_errors)},
      {"apps/prima/test/prima/mcp/wire_vectors_test.exs",
       ~w(protocol_version supported meta header_values header_refused named_subject error_codes consent_tags consent_errors tool_errors protocol_errors)}
    ],
    "model_chat.json" => [
      {"apps/cyfr/test/aqua/model_chat_test.exs", ~w(calls results normalizations)},
      {"apps/locus/runner/tests/model_reagents.rs", ~w(calls)},
      {"apps/prima/test/prima/model_test.exs",
       ~w(option_kinds valid_describes invalid_describes valid_chat_requests invalid_chat_requests)},
      {"seed/entries/local/r/openai/2.0.3/src/src/form.rs", ~w(calls results normalizations)}
    ],
    "prose_links.json" => [
      {"apps/cyfr/assets/test/sdk/client.test.mjs", ~w(texts)},
      {"apps/prima/test/prima/links_test.exs", ~w(texts)},
      {"crates/aqua-core/src/links.rs", ~w(texts)},
      {"web/prism/sdk/test/surface.test.ts", ~w(texts)}
    ],
    "recovery_code.json" => [
      {"apps/codex/internal/account/wire_test.go", ~w(refused spellings valid)},
      {"apps/cyfr/assets/test/account/recovery_code.test.mjs", ~w(refused spellings valid)},
      {"apps/prima/test/prima/recovery_code_test.exs", ~w(protocol refused spellings valid)}
    ],
    # cyfr.run reads its vendored copy too (internal/identity/vectors_test.go,
    # and internal/api/components_wire_test.go its components, beside
    # internal/identity/testdata/SOURCE, which names this file's SHA-256),
    # outside this roster's reach.
    "registry_wire.json" => [
      {"apps/codex/internal/account/wire_test.go", ~w(answers envelopes keys requests slugs)},
      {"apps/cyfr/assets/test/account/registry.test.mjs",
       ~w(answers codes envelopes keys requests)},
      {"apps/cyfr/test/compendium/oci/manifest_test.exs", ~w(oci)},
      {"apps/cyfr/test/compendium/registry/client_sync_test.exs", ~w(entries)},
      {"apps/prima/test/prima/handle_answer_test.exs", ~w(answers identity slugs)},
      {"apps/prima/test/prima/registry_request_test.exs",
       ~w(answers codes envelopes identity keys refusals requests slugs verify)},
      {"apps/sanctum/test/sanctum/handle_test.exs", ~w(answers)},
      {"tests/registry-stand-in/standin_test.py", ~w(answers requests)}
    ],
    "release_manifest.json" => [
      {"apps/codex/cmd/backup_test.go", ~w(versions)},
      {"apps/codex/cmd/lifecycle_test.go", ~w(valid signature)},
      {"apps/codex/internal/release/manifest_test.go",
       ~w(valid valid_prerelease refused versions signature)},
      {"apps/codex/internal/release/release_test.go", ~w(selection)},
      {"apps/codex/internal/scaffold/scaffold_test.go", ~w(signature)},
      {"apps/cyfr/test/cyfr/release_channel_test.exs", ~w(versions selection)},
      {"scripts/v2/release/release_test.py", ~w(versions)},
      {"tests/ci-release-graph.py", ~w(valid valid_prerelease refused versions signature)},
      {"tests/install-verify-test.sh", ~w(selection)},
      {"tests/release-boot-test.sh", ~w(versions)},
      {"web/prism/kernel/test/shell.test.ts", ~w(versions)}
    ],
    "restore_barrier.json" => [
      {"apps/codex/cmd/restore_test.go",
       ~w(barred_exit declare_expr declared_prefix count_prefix id_pattern outputs name)},
      {"apps/cyfr/test/cyfr/release_test.exs",
       ~w(declare_expr declared_prefix count_prefix id_pattern)},
      {"apps/cyfr/test/cyfr/platform_settings_roster_test.exs", ~w(name)},
      {"enterprise/internal/homes/operator_test.go",
       ~w(name declared_prefix count_prefix id_pattern)},
      {"tests/compose-proof/run.sh", ~w()},
      {"tests/pairing-proof/run.sh", ~w()}
    ],
    "runner_control.json" => [
      {"apps/cyfr/test/opus/telemetry_test.exs", ~w(events)},
      {"apps/locus/keeper/internal/runnerwire/control_test.go",
       ~w(version max_line_bytes max_input_bytes max_input_depth max_open valid invalid decode_only events)},
      {"apps/locus/keeper/internal/runtime/environment_test.go", ~w(environment)},
      {"apps/locus/runner/tests/process.rs", ~w(max_line_bytes invalid environment)},
      {"apps/locus/runner/tests/vectors.rs",
       ~w(version max_line_bytes max_input_bytes max_input_depth max_open valid invalid decode_only environment events)},
      {"apps/prima/test/prima/runner_control_test.exs",
       ~w(version max_line_bytes max_input_bytes max_open valid invalid decode_only events)},
      {"tests/locus-runtime-image/namespace_test.py", ~w(valid)}
    ],
    "runner_relay.json" => [
      {"apps/locus/keeper/internal/runnerwire/relay_test.go",
       ~w(version attempt max_body_bytes max_frame_bytes initial_credit max_headers max_header_name_bytes max_header_value_bytes max_signed_header_bytes max_attached_frame_bytes ops methods purposes max_path_bytes max_url_bytes max_calls max_fetches max_call_depth codes counted exchange refusals encode_refusals)},
      {"apps/locus/keeper/internal/runtime/relay_test.go", ~w(call_checks)},
      {"apps/locus/keeper/internal/wire/hostapi/hostapi_test.go", ~w(ops codes)},
      {"apps/locus/keeper/internal/wire/network/network_test.go", ~w(methods)},
      {"apps/locus/keeper/internal/wire/workerauth/workerauth_test.go",
       ~w(max_signed_header_bytes)},
      {"apps/locus/runner/tests/process.rs", ~w(refusals)},
      {"apps/locus/runner/tests/vectors.rs",
       ~w(version attempt max_body_bytes max_frame_bytes initial_credit max_headers max_header_name_bytes max_header_value_bytes max_signed_header_bytes max_attached_frame_bytes ops methods purposes max_path_bytes max_url_bytes max_calls max_fetches max_call_depth codes exchange refusals encode_refusals)},
      {"apps/prima/test/prima/runner_relay_test.exs",
       ~w(version attempt max_body_bytes max_frame_bytes initial_credit max_headers max_header_name_bytes max_header_value_bytes max_signed_header_bytes max_attached_frame_bytes ops methods purposes max_path_bytes max_url_bytes max_calls max_fetches max_call_depth codes counted exchange refusals encode_refusals)},
      {"tests/locus-runtime-image/namespace_test.py", ~w(exchange)},
      {"tests/locus-runtime-image/runners.py", ~w(initial_credit)},
      {"tests/locus-runtime-image/worker_auth.py", ~w(ops codes)}
    ],
    "sign_in.json" => [
      {"apps/codex/internal/account/wire_test.go",
       ~w(answer_refusals answers keys request_refusals requests)},
      {"apps/cyfr/assets/test/account/pages.test.mjs",
       ~w(answers directory fragments identity keys max_fragment_bytes requests verify)},
      {"apps/cyfr/assets/test/account/sign_in.test.mjs",
       ~w(answers directory fragments identity max_fragment_bytes registry_output request_refusals requests)},
      {"apps/prima/test/prima/sign_in_test.exs",
       ~w(answer_refusals answers challenge_bytes directory fragments home identity keys lifetime_ms max_fragment_bytes protocol purposes registry_output request_refusals requests verify)}
    ],
    "tincture_wire.json" => [
      {"apps/cyfr/assets/test/canvas/hook.test.mjs", ~w(shell shell_invalid canvas.handshake)},
      {"apps/cyfr/assets/test/canvas/shipped_canvas.test.mjs",
       ~w(stream_rejections stream_events)},
      {"apps/cyfr/assets/test/sdk/client.test.mjs",
       ~w(streams connection connection.final_close_codes stream_rejections delivery)},
      {"apps/cyfr/assets/test/sdk/support.mjs", ~w()},
      {"apps/cyfr/assets/test/sdk/wire.test.mjs",
       ~w(version bearer_header route requests answers refusal streams connection connection.final_close_codes delivery shell shell_invalid canvas state shared)},
      {"apps/cyfr/test/aqua/streams_test.exs", ~w(stream_events)},
      {"apps/cyfr/test/cyfr_web/controllers/api_error_test.exs", ~w(stream_rejections)},
      {"apps/cyfr/test/emissary/web/frame_socket_test.exs", ~w(stream_rejections)},
      {"apps/cyfr/test/opus/providers/feed_test.exs", ~w(stream_events)},
      {"apps/cyfr/test/opus/tincture_test.exs", ~w(requests answers)},
      {"apps/prima/test/prima/tincture_wire_test.exs",
       ~w(version bearer_header route requests public_request answers refusal streams connection stream_rejections delivery shell shell_invalid canvas function_names state shared)},
      {"crates/opus/src/canvas/tests.rs", ~w(stream_events)},
      {"web/prism/kernel/test/frames.test.ts", ~w(shell shell_invalid state)},
      {"web/prism/sdk/test/streams.test.ts", ~w(delivery stream_rejections state shared)},
      {"web/prism/sdk/test/surface.test.ts",
       ~w(shell canvas shared shell_invalid function_names state)},
      {"web/prism/test/tincture-seeds.ts", ~w(stream_events)}
    ],
    "wire_json.json" => [
      {"apps/locus/keeper/internal/wire/macenvelope/macenvelope_test.go", ~w(base64url base64)},
      {"apps/locus/runner/tests/vectors.rs", ~w(version max_integer_chars reads refused)},
      {"apps/locus/keeper/internal/wire/wirejson/wirejson_test.go",
       ~w(version max_integer_chars reads refused writes)},
      {"apps/prima/test/prima/wire_json_test.exs",
       ~w(reads max_integer_chars refused writes base64url base64)}
    ],
    "worker_api.json" => [
      {"apps/cyfr/test/opus/start_refusal_test.exs", ~w(keeper_refusals)},
      {"apps/cyfr/test/opus/worker_client_test.exs", ~w(requests status keeper_refusals)},
      {"apps/locus/keeper/internal/role/role_test.go", ~w(window_ms nonces)},
      {"apps/locus/keeper/internal/runtime/listener_test.go", ~w(listener starts)},
      {"apps/locus/keeper/internal/wire/workerapi/workerapi_test.go",
       ~w(version routes retries timeouts_ms status keeper_refusals report_refusals)},
      {"apps/locus/keeper/internal/wire/workerwire/workerwire_test.go",
       ~w(version routes max_body_bytes max_report_attempts requests request_bodies answers answer_writes base_urls host_urls keeper_refusals)},
      {"apps/locus/runner/tests/vectors.rs", ~w(host_urls)},
      {"apps/prima/test/prima/worker_api_test.exs",
       ~w(version routes retries timeouts_ms requests max_body_bytes window_ms keeper_refusals report_refusals)},
      {"apps/prima/test/prima/worker_protocol_test.exs", ~w(retries timeouts_ms status)},
      {"apps/prima/test/prima/worker_wire_test.exs",
       ~w(version routes requests request_bodies answers answer_writes base_urls host_urls max_report_attempts)},
      {"tests/desktop-proof/media/proof.js", ~w(version routes status)},
      {"tests/locus-runtime-image/runners.py", ~w()},
      {"tests/locus-runtime-image/worker_auth.py",
       ~w(version routes retries timeouts_ms requests status request_bodies answers)}
    ],
    "worker_auth.json" => [
      {"apps/codex/cmd/lifecycle_test.go", ~w(keys root_hex root_text service)},
      {"apps/cyfr/test/cyfr/locus_dev_stack_task_test.exs", ~w(keys root_hex service)},
      {"apps/cyfr/test/cyfr/locus_runtime_key_task_test.exs",
       ~w(keys root_hex root_text service)},
      {"apps/locus/keeper/internal/runnerwire/control_test.go",
       ~w(assignment attempt call keys sealed_attempt_keys service)},
      {"apps/locus/keeper/internal/wire/assignment/assignment_test.go",
       ~w(assignment assignment_reads assignment_service_reads)},
      {"apps/locus/keeper/internal/wire/macenvelope/macenvelope_test.go",
       ~w(attempt boot call keys member sealed_attempt_keys sealed_call)},
      {"apps/locus/keeper/internal/wire/workerauth/workerauth_test.go",
       ~w(attempt boot body_checks call headers keys member open_attempt_keys open_call report request root_hex root_text sealed_attempt_keys sealed_call service verify)},
      {"apps/locus/runner/tests/instance_wire.rs", ~w(assignment)},
      {"apps/locus/runner/tests/vectors.rs",
       ~w(assignment assignment_reads attempt boot call host_url keys member sealed_attempt_keys sealed_call)},
      {"apps/prima/test/prima/runner_control_test.exs",
       ~w(attempt call keys root_hex sealed_attempt_keys service)},
      {"apps/prima/test/prima/runner_relay_test.exs", ~w(attempt call keys service)},
      {"apps/prima/test/prima/worker_api_test.exs", ~w(keys root_hex service)},
      {"apps/prima/test/prima/worker_auth_test.exs",
       ~w(assignment assignment_reads assignment_service_reads attempt body_checks boot call headers host_url keys member open_attempt_keys open_call report request root_hex root_text sealed_attempt_keys sealed_call sealed_frames service verify)},
      {"enterprise/internal/locus/locus_test.go", ~w(root_hex)},
      {"tests/locus-runtime-image/runners.py", ~w(attempt boot report service)},
      {"tests/locus-runtime-image/worker_auth.py",
       ~w(assignment attempt boot call host_url keys member report root_hex root_text sealed_attempt_keys sealed_call sealed_frames service)}
    ]
  }

  # The files under tests/fixtures that are no vector file.
  @not_vectors %{
    "canvas_assets" =>
      "the models, textures and pictures a canvas takes and refuses, with an index of what a " <>
        "home finds in each: files that crates/canvas/src/inspect/fixtures.rs makes, not " <>
        "sections two sides read",
    "residue-canary.go" =>
      "the residue probe the image suites build and run inside the image " <>
        "(tests/locus-backends-image/residue.py, tests/builder-image/stack.py): a program, " <>
        "not data two sides read"
  }

  # The files under a test path that name a vector file outside a comment
  # line and read none of it, each with what it does with the name. Exact:
  # an entry the scan no longer finds fails as well.
  @named_not_read Map.merge(
                    %{
                      {"keeper_protocol.json", "tests/builder-image/memory.py"} =>
                        "its docstring names the protocol its keeper client speaks",
                      {"locus_builds.json", "apps/cyfr/test/cyfr/stack_shape_test.exs"} =>
                        "a planted harness text that reads it, for the drift check's own case",
                      {"locus_roles.json", "apps/cyfr/test/cyfr/stack_shape_test.exs"} =>
                        "the drift check holds every image harness to reading it",
                      {"wire_json.json", "tests/wasm/hostile/big_integer.wat"} =>
                        "its comment names the bound its guest answers past"
                    },
                    Map.new(
                      ~w(
                        access.json
                        authority_wire.json
                        brain_wire.json
                        browser_frames.json
                        host_api.json
                        keeper_protocol.json
                        link.json
                        locus_backends.json
                        locus_builds.json
                        locus_pool.json
                        locus_roles.json
                        locus_settings.json
                        restore_barrier.json
                        runner_control.json
                        runner_relay.json
                        worker_api.json
                        worker_auth.json
                      ),
                      fn vector ->
                        {{vector, "crates/workspace-check/src/affected.rs"},
                         "the V2 CI suite router names this fixture path to trigger its suite and reads no vector data"}
                      end
                    )
                  )

  # Every tracked or new file under a test path (a test/ or tests/
  # directory, a Go `_test.go`, a `.test.mjs` or a Rust `.rs` file), but
  # this roster, the vector files themselves and Markdown.
  defp test_path_files do
    {listing, 0} =
      System.cmd("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        cd: @root,
        env: [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}, {"GIT_INDEX_FILE", nil}]
      )

    for rel <- String.split(listing, <<0>>, trim: true),
        rel != "apps/cyfr/test/cyfr/cross_language_drift_test.exs",
        not String.starts_with?(rel, "tests/fixtures/"),
        Path.extname(rel) != ".md",
        test_path?(rel),
        File.regular?(Path.join(@root, rel)),
        do: rel
  end

  defp test_path?(rel) do
    segments = Path.split(rel)

    Enum.any?(Enum.drop(segments, -1), &(&1 in ["test", "tests"])) or
      String.ends_with?(rel, ["_test.go", ".test.mjs", ".rs"])
  end

  # The vector files of `vectors` that `source` names on a line that is not
  # a comment line, each as a whole name (setup-device.json does not name
  # device.json). One pass over the source: the comment lines blanked by one
  # multiline replace, then one scan for an alternation of every name, so a
  # file costs a read and two linear passes whatever the number of vectors.
  defp naming(source, vectors) do
    names = vectors |> Enum.sort_by(&(-byte_size(&1))) |> Enum.map_join("|", &Regex.escape/1)

    ~r/^[ \t]*(#|\/\/|\/?\*).*$/m
    |> Regex.replace(source, "")
    |> then(&Regex.scan(~r/(?<![\w-])(#{names})/, &1, capture: :all_but_first))
    |> List.flatten()
    |> MapSet.new()
  end

  # The spellings of a read of `section` in a reader of `path`'s language.
  defp section_reads(path, vectors, section) do
    key = Regex.escape(section)

    case Path.extname(path) do
      ".go" ->
        [~r/json:"#{key}"/]

      ext when ext in [".py", ".sh"] ->
        [~r/\["#{key}"\]/, ~r/\.get\("#{key}"/]

      ext when ext in [".mjs", ".ts"] ->
        vector = Regex.escape(vectors)

        [
          ~r/\.#{key}\b/,
          ~r/\["#{key}"\]/,
          ~r/^[ \t]*const\s+\{\s*#{key}\s*\}\s*=\s*fixture\("tests\/fixtures\/#{vector}"\)/m
        ]

      ".rs" ->
        [~r/\["#{key}"\]/, ~r/\("#{key}"\)/]

      _elixir ->
        [~r/\["#{key}"\]/, ~r/"#{key}" =>/, ~r/"#{key}"\)/, ~r/\bcases!\("#{key}",/]
    end
  end

  # Every row of `readers` whose file does not read its vector file or a
  # section it names, as `file what`.
  defp unread(readers) do
    for {vectors, files} <- readers,
        {file, sections} <- files,
        missing <- unread(file, vectors, sections),
        do: "#{file} #{missing}"
  end

  defp unread(file, vectors, sections) do
    if File.exists?(Path.join(@root, file)) do
      source = read!(file)

      if(String.contains?(source, vectors), do: [], else: ["does not read #{vectors}"]) ++
        for section <- sections,
            not Enum.any?(section_reads(file, vectors, section), &Regex.match?(&1, source)),
            do: "does not read #{vectors}'s #{section}"
    else
      ["is gone"]
    end
  end

  test "every file under tests/fixtures is a vector file with its readers, or says what it is" do
    files = File.ls!(Path.join(@root, "tests/fixtures")) |> Enum.sort()
    named = Enum.sort(Map.keys(@vector_readers) ++ Map.keys(@not_vectors))

    assert files -- named == [], "no row for: #{inspect(files -- named)}"
    assert named -- files == [], "rows for files that are gone: #{inspect(named -- files)}"

    for {vectors, readers} <- @vector_readers do
      assert String.ends_with?(vectors, ".json"), "#{vectors} is not a vector file"
      assert readers != [], "#{vectors} names no reader"
    end
  end

  test "each side's test reads the shared vectors it is held to" do
    assert unread(@vector_readers) == []

    destructured = ~S|const { texts } = fixture("tests/fixtures/prose_links.json")|

    assert Enum.any?(
             section_reads("reader.ts", "prose_links.json", "texts"),
             &Regex.match?(&1, destructured)
           )

    refute Enum.any?(
             section_reads("reader.ts", "other.json", "texts"),
             &Regex.match?(&1, destructured)
           )

    # Planted: a reader of another file, a section it does not read, and a
    # file that is gone are each reported.
    planted = %{
      "recovery_code.json" => [
        {"apps/prima/test/prima/layout_test.exs", ~w(spellings)},
        {"apps/prima/test/prima/recovery_code_test.exs", ~w(no_such_section)},
        {"apps/prima/test/prima/planted_test.exs", ~w(spellings)}
      ]
    }

    assert unread(planted) == [
             "apps/prima/test/prima/layout_test.exs does not read recovery_code.json",
             "apps/prima/test/prima/layout_test.exs does not read recovery_code.json's spellings",
             "apps/prima/test/prima/recovery_code_test.exs does not read recovery_code.json's no_such_section",
             "apps/prima/test/prima/planted_test.exs is gone"
           ]
  end

  test "every file under a test path that names a vector file is a row of it" do
    files = test_path_files()
    assert "apps/codex/internal/shell/device_test.go" in files

    rows = for {vectors, readers} <- @vector_readers, {file, _} <- readers, do: {vectors, file}

    vectors = Map.keys(@vector_readers)

    named =
      for file <- files,
          vector <- naming(read!(file), vectors),
          do: {vector, file}

    assert Enum.sort(named -- rows) == Enum.sort(Map.keys(@named_not_read)),
           "a file names a vector file and has no row: #{inspect(Enum.sort((named -- rows) -- Map.keys(@named_not_read)))}; " <>
             "an exemption the scan no longer finds: #{inspect(Enum.sort(Map.keys(@named_not_read) -- (named -- rows)))}"

    # Planted: a read names its file; a comment line, a longer name and
    # another file's name do not.
    planted = ["device.json", "device_cert.json", "device_unlock.json"]

    assert naming(~S|  fixture(t, "device.json", &v)|, planted) == MapSet.new(["device.json"])

    assert naming(~S|for file <- ~w(device_unlock.json),|, planted) ==
             MapSet.new(["device_unlock.json"])

    assert naming("  # tests/fixtures/device.json pins it", planted) == MapSet.new()
    assert naming("  // close (device.json's refused vector).", planted) == MapSet.new()
    assert naming(~S|path = Path.join(dir, "setup-device.json")|, planted) == MapSet.new()

    assert naming(~S|fixture(t, "device_cert.json", &v)|, planted) ==
             MapSet.new(["device_cert.json"])

    # A comment line among code lines blanks only itself.
    assert naming("x = 1\n  # device.json\nread(\"device_unlock.json\")\n", planted) ==
             MapSet.new(["device_unlock.json"])

    refute test_path?("apps/codex/internal/shell/device.go")
    assert test_path?("apps/cyfr/assets/test/account/pages.test.mjs")
    assert test_path?("tests/compose-proof/predicates.sh")
    assert test_path?("seed/entries/local/r/openai/2.0.3/src/src/chat.rs")
    assert "seed/entries/local/r/openai/2.0.3/src/src/chat.rs" in files
  end

  # ==========================================================================
  # The MAC names: domains, service labels and the auth header
  # ==========================================================================

  test "the MAC names are Prima.MacEnvelope's in every vector file and on every side" do
    alias Prima.MacEnvelope

    # The Locus services, as the vector files the builds and backends image
    # harnesses read them from, and as the protocol modules answer them.
    for {file, service, protocol} <- [
          {"locus_builds.json", :builds, Prima.BuilderProtocol},
          {"locus_backends.json", :backends, Prima.LocusBackends}
        ] do
      wire = fixture!(file)
      assert wire["domain"] == MacEnvelope.domain(), file
      assert wire["service"] == MacEnvelope.service(service), file
      assert wire["label"] == MacEnvelope.label(service), file
      assert wire["auth_header"] == MacEnvelope.auth_header(), file
      assert protocol.domain() == MacEnvelope.domain()
      assert protocol.service() == MacEnvelope.service(service)
      assert protocol.auth_header() == MacEnvelope.auth_header()
    end

    assert Prima.LocusBackends.label() == MacEnvelope.label(:backends)

    # The pool wire, as its vector file and the image suites' signer spell
    # it: each service's pool label under that service's own.
    pool = fixture!("locus_pool.json")["wire"]
    assert pool["auth_header"] == MacEnvelope.auth_header()

    for {service, %{"label" => label}} <- pool["services"] do
      assert label == MacEnvelope.label(String.to_existing_atom(service)) <> "/pool"
      assert label == Prima.LocusPool.label(String.to_existing_atom(service))
    end

    assert read!("tests/imagesuite.py") =~ ~s(f"#{MacEnvelope.domain()}/{service}/pool")

    # The worker wire's header, as its vector file and the worker image's
    # harness and control plane spell it.
    assert fixture!("host_api.json")["auth_header"] == MacEnvelope.auth_header()
    assert Prima.WorkerWire.auth_header() == MacEnvelope.auth_header()

    worker_auth_py = read!("tests/locus-runtime-image/worker_auth.py")
    control_plane_py = read!("tests/locus-runtime-image/control_plane.py")
    assert worker_auth_py =~ ~s(["auth_header"] == "#{MacEnvelope.auth_header()}")
    assert control_plane_py =~ ~s("#{MacEnvelope.auth_header()}")

    # The runtime: every canonical string of the worker vector file is under
    # its label, and the worker key the Go CLI mints reproduces the file's
    # over that label.
    vectors = fixture!("worker_auth.json")

    canonicals =
      for {_section, %{"canonical" => canonical}} <- vectors, do: canonical

    assert canonicals != []

    for canonical <- canonicals do
      assert String.starts_with?(canonical, MacEnvelope.label(:runtime) <> "/"), canonical
    end

    assert worker_auth_py =~ ~s(PREFIX = "#{MacEnvelope.label(:runtime)}")

    {:ok, root} = MacEnvelope.decode_root(vectors["root_hex"])

    {:ok, worker_key} =
      MacEnvelope.derive(root, MacEnvelope.label(:runtime), [service: :string], %{
        service: vectors["service"]
      })

    assert Base.encode16(worker_key, case: :lower) == vectors["keys"]["worker_hex"]
    assert Prima.WorkerAuth.worker_key(root, vectors["service"]) == {:ok, worker_key}

    assert read!("apps/codex/cmd/lifecycle.go") =~ ~s("#{MacEnvelope.label(:runtime)}\\n),
           "apps/codex/cmd/lifecycle.go derives the runtime's worker key over another label"

    # The protocol modules hold no spelling of their own.
    for module <- ~w(builder_protocol locus_backends worker_wire) do
      source = read!("apps/prima/lib/prima/#{module}.ex")

      for literal <- [
            ~s(@domain "),
            ~s(@service "),
            ~s(@label "),
            ~s(@auth_header ")
          ] do
        refute source =~ literal, "#{module}.ex spells #{literal}… itself"
      end
    end
  end

  # ==========================================================================
  # MCP conformance vocabulary — the literals beyond the protocol revision
  # ==========================================================================

  test "the MCP conformance vocabulary is spelled the same in every client" do
    # Check shared metadata keys, request headers and binary sentinels across
    # bundled clients: the Go CLI's literals and the codec's. The backends
    # service carries lines and speaks no MCP, so neither it nor its vector
    # file is a source.
    protocol = read!("apps/prima/lib/prima/mcp/protocol.ex")
    message = read!("apps/prima/lib/prima/mcp/message.ex")

    client_go = read!("apps/codex/internal/mcp/client.go")
    types_go = read!("apps/codex/internal/mcp/types.go")
    go = client_go <> types_go
    request_metadata = read!("apps/cyfr/lib/emissary/web/plugs/mcp_request_metadata.ex")

    # {literal, [sources that must carry it]} — a source is listed only
    # where it genuinely speaks that part of the vocabulary.
    vocabulary = [
      {"io.modelcontextprotocol/protocolVersion", [protocol, go]},
      {"io.modelcontextprotocol/clientCapabilities", [protocol, go]},
      {"io.modelcontextprotocol/clientInfo", [protocol, go]},
      {"io.modelcontextprotocol/serverInfo", [protocol]},
      # The key a repeated change carries its confirmation's secret under:
      # spelled apart, the server would ignore it and every repeat would
      # open a new record.
      {"cyfr/confirmationId", [request_metadata, go]},
      {"=?base64?", [protocol, go]},
      {"-32020", [message]},
      {"-32022", [message]},
      # The auth sentinel: the Go CLI keys `errors.Is(err, ErrAuthRequired)`
      # on this number, but both define it independently and nothing else
      # holds them together.
      {"-33001", [message, go]}
    ]

    for {literal, sources} <- vocabulary,
        {source, index} <- Enum.with_index(sources) do
      assert String.contains?(source, literal),
             "conformance literal #{inspect(literal)} missing from source ##{index} " <>
               "(order: as listed in the vocabulary table)"
    end

    # The three request headers, case-insensitively — Go title-cases them.
    for header <- ["mcp-protocol-version", "mcp-method", "mcp-name"] do
      for {name, source} <- [{"protocol.ex", protocol}, {"go", go}] do
        assert String.contains?(String.downcase(source), header),
               "request header #{header} missing from #{name}"
      end
    end
  end

  # ==========================================================================
  # WIT: one definition of what CYFR offers a reagent, and of model:chat
  # ==========================================================================

  defp tracked(pattern) do
    {out, 0} =
      System.cmd(
        "git",
        ["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", pattern],
        cd: @root,
        env: [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}, {"GIT_INDEX_FILE", nil}]
      )

    String.split(out, <<0>>, trim: true)
  end

  test "every copy of cyfr:host outside the shipped reagents is wit/'s, byte for byte" do
    # A reagent's crate keeps CYFR's WIT under wit/deps/cyfr-host/ (the
    # scaffold and the build sandbox write it from Prima.WIT, the test
    # guests carry it): a copy that drifts builds a reagent against
    # interfaces the runner does not offer. A shipped version under
    # seed/entries/ is immutable and keeps the WIT it was built with.
    copies =
      "**/deps/cyfr-host/*.wit"
      |> tracked()
      |> Enum.reject(&String.starts_with?(&1, "seed/entries/"))

    assert length(copies) >= 3, "the test guests' copies are missing: #{inspect(copies)}"

    for copy <- copies do
      assert read!(copy) == read!(Path.join("wit", Path.basename(copy))),
             "#{copy} is not wit/#{Path.basename(copy)}"
    end
  end

  test "an end that is no failure is the same set of causes, called the same, on the canvas, on CYFR's pages and at the command line" do
    canvas =
      "seed/entries/local/t/canvas/*/src/model.ts"
      |> tracked()
      |> Enum.max_by(&(&1 |> Path.split() |> Enum.at(5)), Version)
      |> read!()

    for class <- Cyfr.Bus.Execution.no_failure() do
      words = Cyfr.Bus.Execution.no_failure(class)
      assert canvas =~ ~s(["#{Cyfr.Bus.Payload.cause(class)}", "#{words}"])
    end

    [_, listed] = Regex.run(~r/^const NO_FAILURE = \[([^\]]*)\];$/m, canvas)

    excluded =
      for [_, cause] <- Regex.scan(~r/"([a-z_]+)"/, listed), into: MapSet.new(), do: cause

    assert excluded ==
             MapSet.new(Cyfr.Bus.Execution.no_failure(), &to_string(Cyfr.Bus.Payload.cause(&1)))

    # The command line's run says the same words, for the same classes
    # (apps/codex/cmd/run.go badInput, badInputClasses).
    run = read!("apps/codex/cmd/run.go")
    [_, words] = Regex.run(~r/^const badInput = "([^"]*)"$/m, run)
    [_, classes] = Regex.run(~r/^var badInputClasses = \[\]string\{([^}]*)\}$/m, run)
    said = for [_, class] <- Regex.scan(~r/"([a-z_]+)"/, classes), do: class

    assert said != [] and
             Enum.sort(said) ==
               Cyfr.Bus.Execution.no_failure()
               |> Enum.filter(&(Cyfr.Bus.Execution.no_failure(&1) == words))
               |> Enum.map(&to_string/1)
               |> Enum.sort(),
           "the command line calls #{inspect(said)} #{inspect(words)}, which the server does not"
  end

  test "every copy of model:chat is the model crate's, byte for byte" do
    # The interface is the model reagents' own; a guest that speaks it (the
    # chat fixture, a later model reagent) copies the crate's file.
    own = "seed/entries/local/r/openai/2.0.3/src/wit/chat.wit"
    assert read!(own) =~ "package model:chat@1.0.0;"

    for file <- tracked("**/*.wit"),
        file != own,
        read!(file) =~ ~r/^package model:chat@/m do
      assert read!(file) == read!(own), "#{file} is not #{own}"
    end
  end
end
