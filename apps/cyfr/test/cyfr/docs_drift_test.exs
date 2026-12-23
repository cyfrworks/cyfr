# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.DocsDriftTest do
  @moduledoc """
  Checks the README's glossary, the guides and the env examples against
  the tree and the runtime definitions they document.

  README and guide checks use tracked files and run in every checkout.
  """
  use ExUnit.Case, async: true

  alias Cyfr.Platform.Settings.Roster
  alias Cyfr.Platform.Settings.Roster.{Entry, Machine}
  alias Mix.Tasks.Cyfr.Gen.ConfigurationGuide
  alias Prima.Test.SourceTree

  @repo_root Path.expand("../../../..", __DIR__)
  @readme Path.join(@repo_root, "README.md")
  @configuration_guide Path.join(@repo_root, "configuration-guide.md")

  test "README's crew sentence says a member is made from the Aqua page's New crew member and Add crew member, the form's own buttons, and offers none by itself" do
    doc = SourceTree.read(@readme)

    form =
      SourceTree.read(
        Path.join(@repo_root, "apps/cyfr/lib/prism_web/live/aqua_live/agents_component.ex")
      )

    [sentence] = Regex.run(~r/No crew member ships[^\n]*/, doc)
    assert sentence =~ "**New crew member** opens the form that makes one"
    assert form =~ ~r/phx-click="new_member"[^>]*>\s*New crew member\s*</
    assert sentence =~ "press **Add crew member**"
    assert form =~ ~s({if @setup, do: "Add and make default", else: "Add crew member"})
    refute sentence =~ "offers one for each brain"
    refute sentence =~ "+ New crew member"

    # The paragraph names the page's controls as the page draws them: a
    # program row's Set up, the two steps by their titles, and the
    # second's press.
    page = SourceTree.read(Path.join(@repo_root, "apps/cyfr/lib/prism_web/live/aqua_live.ex"))
    [paragraph] = Regex.run(~r/\*\*Set Aqua up\.\*\*[^\n]*/, doc)
    assert paragraph =~ "press **Set up** on OpenCode's row"
    assert paragraph =~ "the first step, **Connect a program or a key**,"
    assert page =~ ~s(title="Connect a program or a key")
    assert paragraph =~ "the second step, **Add a crew member**,"
    assert form =~ ~s(else: "Add a crew member"})
    assert paragraph =~ "press **Add and make default**"
    refute paragraph =~ "Set up Aqua"
    refute paragraph =~ "tick OpenCode"
  end

  test "README's invitation paragraph says, as the link made says, that a browser opens a link only on the computer that runs CYFR until the CYFR has a browser address" do
    doc = SourceTree.read(@readme)

    made =
      SourceTree.read(
        Path.join(@repo_root, "apps/cyfr/lib/prism_web/live/settings_live/invitation_links.ex")
      )

    [paragraph] = Regex.run(~r/\*\*Let someone else in\.\*\*[^\n]*/, doc)

    assert paragraph =~
             "until `cyfr access browser` gives it one, a browser opens an invitation link only on the computer that runs CYFR"

    assert made =~
             ~r/data-test="invitation-local">\s*This address opens only on the computer that runs CYFR/
  end

  # README's opening says what the switches bind, as the Aqua page's
  # header does, and that a key is attached to the request that uses it and
  # never handed to the model, as `Opus.Host.AttachedFetch` attaches it;
  # no switch sends a key anywhere.
  test "README says the switches bind tools and servers, and a key is attached, never given to the model" do
    [sentence] =
      Regex.run(
        ~r/CYFR controls what reaches a model through CYFR[^\n]*/,
        SourceTree.read(@readme)
      )

    page =
      SourceTree.read(
        Path.join(@repo_root, "apps/cyfr/lib/prism_web/live/aqua_live/tools_component.ex")
      )

    attach = SourceTree.read(Path.join(@repo_root, "apps/cyfr/lib/opus/host/attached_fetch.ex"))

    assert sentence =~ "the tools and servers you switch on."
    assert page =~ "These switches bind CYFR's tools and your MCP servers"
    assert sentence =~ "attaches it to the request that uses it and never gives it to the model."
    assert attach =~ "CYFR attaches the credential the connection's"
    refute sentence =~ "keys you switch on"
  end

  # A card a run left keeps no no: its Don't allow answers deny, once, so
  # the next run asks again.
  test "README says a no on a left card decides that run only, as Don't allow answers it" do
    doc = SourceTree.read(@readme)

    card =
      SourceTree.read(
        Path.join(@repo_root, "apps/cyfr/lib/prism_web/live/system_layer/question.ex")
      )

    assert doc =~
             "A no on a card a run left decides that run only, and the next run asks again."

    assert card =~ ~s(def dismissal, do: %{"effect" => "deny", "lasts" => "once"})
  end

  # The MCP servers page adds a row from a name and one field, a URL or a
  # command, so README's outside server is a URL there and its headers go in
  # through Edit, never a JSON definition pasted into that field; Edit's
  # tick lets its tools be called from the command line. A connection's
  # create asks no confirmation; a program's definition does.
  test "README adds an outside MCP server as the MCP servers page takes it, and confirms only a program's definition" do
    doc = SourceTree.read(@readme)

    page =
      SourceTree.read(Path.join(@repo_root, "apps/cyfr/lib/prism_web/live/mcp_servers_live.ex"))

    section = readme_section("## External MCP Servers")

    assert page =~ ~s(label="URL or command")
    assert section =~ "under **URL or command**, its URL"
    assert page =~ ~s|label="Headers (Name: value per line)"|
    assert section =~ "one `Name: value` per line"
    assert page =~ ~s|label="Its tools may be called from the command line (cyfr call)"|
    assert section =~ "Edit's **Its tools may be called from the command line** is ticked"
    refute section =~ "the page does not set"
    refute section =~ ~s({"url")

    refute doc =~ "You confirm every definition"
    assert doc =~ "a connection is added and changed by a person signed in, with no confirmation"
  end

  # The glossary names each part once, with the environment prefixes it
  # owns. The prefixes are this roster, each named by one row.
  @env_prefixes ~w(CYFR_ CYFR_OPUS_ CYFR_HOST_API_ CYFR_LOCUS_RUNTIME_ CYFR_LOCUS_BUILDS_
                   CYFR_LOCUS_BACKENDS_ LOCUS_RUNTIME_ LOCUS_BUILDS_ LOCUS_BACKENDS_ LOCUS_LOG_
                   KEEPER_ RUNTIME_)
  @glossary_names ~w(Prima Arca Sanctum Cyfr Compendium Aqua Opus Emissary Prism Codex Locus
                     actor athanor)

  # The files that read the releases' environment: the control plane's
  # configuration (the `CYFR_*` variables `config/runtime.exs` reads into
  # the operator keys of `Cyfr.Boundaries.config_key_classes/0`, the
  # resolvers it calls, and the platform settings roster whose variables it
  # reads), the runner program's reader of its `RUNTIME_*`, and the keeper's
  # own sources (`keeper_sources/0`), whose role settings read every Locus
  # role's names and the log's.
  @env_readers ~w(config/runtime.exs apps/cyfr/lib/cyfr/runtime_config.ex
                  apps/cyfr/lib/cyfr/platform/settings/roster.ex
                  apps/locus/runner/src/control.rs)

  # Spelled in the keeper's Go and no variable: the egress guard's iptables
  # chains (apps/locus/keeper/guard/rules.go).
  @not_variables ~w(CYFR_GUARD CYFR_GUARD_REFUSE CYFR_GUARD_PRIVATE CYFR_GUARD_ROUTES
                    CYFR_GUARD_REPLIES CYFR_GUARD_R CYFR_GUARD_P CYFR_GUARD_ROLES)

  # The names the roster spells that no release reads: those other
  # programs own (`Roster.foreign/0`), which their owners document, and
  # those a deployment's `.env` carries for compose or `cyfr up` alone
  # (`Roster.compose_only/0`).
  defp spelled_not_read do
    MapSet.new(Enum.map(Roster.foreign(), &elem(&1, 0)) ++ Roster.compose_only())
  end

  # The keeper's Go sources other than its tests, relative to the root.
  defp keeper_sources do
    @repo_root
    |> Path.join("apps/locus/keeper/**/*.go")
    |> Path.wildcard()
    |> Enum.reject(&String.ends_with?(&1, "_test.go"))
    |> Enum.map(&Path.relative_to(&1, @repo_root))
  end

  defp glossary do
    [_, section] = Regex.run(~r/^## Glossary\n(.*?)(?=^## )/ms, SourceTree.read(@readme))

    [header, _rule | rows] =
      for line <- String.split(section, "\n"),
          String.starts_with?(line, "|"),
          do: line |> String.trim("|") |> String.split("|") |> Enum.map(&String.trim/1)

    {header, rows}
  end

  # The backquoted names in one column of the glossary, every row's.
  defp glossary_column(title, pattern \\ ~r/`([^`]+)`/) do
    {header, rows} = glossary()
    column = Enum.find_index(header, &(&1 == title))
    assert column, "the glossary has no #{title} column"

    for row <- rows,
        captures <- Regex.scan(pattern, Enum.at(row, column), capture: :all_but_first),
        name <- captures,
        name != "",
        do: name
  end

  # Nobody watches a key's run (`Opus.Provider`), so README's first
  # `cyfr run` stops at its http line, its card left for the person, and
  # answers the one sentence such a run answers; the card's "Always" lets
  # the next run through.
  test "README's first run from the command line stops at its card, in the sentence the run answers" do
    doc = SourceTree.read(@readme)

    [run] =
      Regex.run(~r/^\*\*Run a reagent\.\*\*.*?(?=^\*\*)/ms, doc) ||
        flunk("README.md has no **Run a reagent.** paragraph")

    assert String.contains?(run, "> " <> first_stop()),
           "README's first run does not quote the sentence a run nobody watches stops with"

    assert run =~ "**Always**", "README's first run does not name the card's answer"
    refute run =~ "run at once", "README says a key's first run runs straight through"

    # API Keys is an icon of Settings, which the strip's foot opens.
    assert run =~
             "on the **API Keys** page, in **Settings**, at the foot of the strip on the left,",
           "README's first run does not say where the API Keys page is"

    refute run =~ "behind the gear", "README sends a person to the gear for API Keys"
  end

  # Settings holds the pages of the person's Mode
  # (`PrismWeb.Nav.items/2`), which differ: Lite's has no icon for
  # some pages that still open at their address.
  test "README says Settings lists every page at its left, and tells of no Mode" do
    doc = SourceTree.read(@readme)

    [prism] =
      Regex.run(~r/^## Prism\n(.*?)(?=^## )/ms, doc, capture: :all_but_first) ||
        flunk("README.md has no ## Prism section")

    assert prism =~ "with every page listed at its left",
           "README's Prism section does not say Settings lists every page"

    refute doc =~ "**Mode**", "README tells of a Mode, and there is one mode"

    # About follows Developer in Settings' list (`PrismWeb.Nav`).
    assert doc =~ "in the **Developer** group of **Settings**"
    refute doc =~ "the last group"
    assert PrismWeb.Nav.sections(false) |> List.last() |> elem(0) == "About"
  end

  # What README's first run says as it stops: the http reagent, reaching
  # example.com.
  defp first_stop, do: Opus.Close.stopped_at_line("r:local.http", {:http, "example.com"})

  # What a client of a key's stopped run receives, its answer and its
  # stream's terminal event, is that one sentence: the integration guide
  # quotes it once and points there from every other mention.
  test "the integration guide quotes once the sentence a key's stopped run answers" do
    guide = SourceTree.read(Path.join(@repo_root, "integration-guide.md"))
    quotes = length(String.split(guide, "> " <> first_stop())) - 1

    assert quotes == 1, "integration-guide.md quotes the stopped run's sentence #{quotes} times"
  end

  # The canvas proof's README names each shipped canvas at the one version
  # the seed ships of it.
  test "the canvas proof's README names each shipped canvas at its shipped version" do
    doc = SourceTree.read(Path.join(@repo_root, "tests/canvas-proof/README.md"))
    named = Regex.scan(~r/`t:local\.(\w+)` \(([\d.]+)/, doc, capture: :all_but_first)

    assert Enum.map(named, &hd/1) == ~w(canvas kanban overview village)

    for [name, version] <- named,
        do: assert({name, version} == {name, Cyfr.Test.SeedBundle.local_unit!("t", name).version})
  end

  test "README's glossary names every part, and its prefix column is the environment roster" do
    {header, rows} = glossary()

    assert Enum.all?(rows, &(length(&1) == length(header))), "a glossary row has the wrong width"

    names = Enum.map(rows, &hd/1)

    for name <- @glossary_names do
      assert name in names, "the glossary has no row for #{name}"
    end

    column = Enum.find_index(header, &(&1 == "Environment prefix"))
    assert column, "the glossary has no environment prefix column"

    prefixes =
      for row <- rows,
          [prefix] <-
            Regex.scan(~r/`([A-Z][A-Z0-9_]*)`/, Enum.at(row, column), capture: :all_but_first),
          do: prefix

    assert Enum.sort(prefixes) == Enum.sort(@env_prefixes),
           "the glossary's environment prefixes #{inspect(prefixes)} are not the roster " <>
             "#{inspect(@env_prefixes)}, each once"
  end

  # ARCHITECTURE.md owns what each part is responsible for and the glossary
  # names the same parts, so the two cannot describe different sets.
  @architecture Path.join(@repo_root, "ARCHITECTURE.md")
  @part_names @glossary_names -- ~w(actor athanor)

  test "ARCHITECTURE.md describes exactly the parts the glossary names" do
    described =
      Regex.scan(~r/^### (\w+)(?: \([^)]*\))?: /m, SourceTree.read(@architecture),
        capture: :all_but_first
      )
      |> List.flatten()

    assert Enum.sort(described) == Enum.sort(@part_names),
           "ARCHITECTURE.md's module sections #{inspect(described)} are not the glossary's " <>
             "parts #{inspect(@part_names)}"
  end

  @architecture_words 5_000
  @part_words 120
  @to_its_owner "ARCHITECTURE.md says who owns a thing, who may reach or trust whom, which " <>
                  "channel joins two parts and what two parts must both keep. A sentence " <>
                  "about one part's behaviour belongs in its owner's documentation: move " <>
                  "it there, and leave the ceiling as it is."

  defp words(text), do: text |> String.split(~r/\s+/u, trim: true) |> length()

  defp part_words(doc) do
    for [section, part] <-
          Regex.scan(~r/^### (\w+)(?: \([^)]*\))?: [^\n]*\n.*?(?=^[#]{2,3} |\z)/ms, doc),
        do: {part, words(section)}
  end

  test "ARCHITECTURE.md holds at most #{@architecture_words} words" do
    total = words(SourceTree.read(@architecture))

    assert total <= @architecture_words,
           "ARCHITECTURE.md holds #{total} words, over its #{@architecture_words}. " <>
             @to_its_owner
  end

  test "each part's section of ARCHITECTURE.md holds at most #{@part_words} words" do
    doc = SourceTree.read(@architecture)
    parts = part_words(doc)

    # Guards against the scan quietly matching nothing.
    assert length(parts) == length(@part_names)

    over = Enum.filter(parts, fn {_part, count} -> count > @part_words end)

    assert over == [],
           "these part sections of ARCHITECTURE.md hold more than #{@part_words} words: " <>
             "#{inspect(over)}. " <> @to_its_owner
  end

  test "a part's section runs through a nested heading and a fenced line to the next part" do
    sample = """
    ## 3. Modules

    ### One (Alias): first

    one two

    #### Nested

    three

    ```
    # four
    ```

    ### Two: second

    five

    ## 4. Next

    six
    """

    assert part_words(sample) == [{"One", 13}, {"Two", 4}]
  end

  test "ARCHITECTURE.md's six ports are the port roster" do
    [section] =
      Regex.run(~r/^### 4\.2 The six ports\n(.*?)(?=^### )/ms, SourceTree.read(@architecture),
        capture: :all_but_first
      )

    # Each row's upward need, as the roster words what the port carries.
    documented =
      for line <- String.split(section, "\n"),
          String.starts_with?(line, "| "),
          [need, behaviour] <-
            Regex.scan(~r/^\| ([^|]*?) \(`([A-Za-z.]+)`\)/, line, capture: :all_but_first),
          do: {behaviour, need}

    rostered =
      Enum.map(Cyfr.Boundaries.ports(), fn port ->
        {first, rest} = String.split_at(port.what, 1)
        {port.behaviour, String.upcase(first) <> rest}
      end)

    assert length(documented) == 6

    assert Enum.sort(documented) == Enum.sort(rostered),
           "ARCHITECTURE.md documents the ports #{inspect(documented)}; " <>
             "Cyfr.Boundaries.ports/0 rosters #{inspect(rostered)}"
  end

  defp read_variables do
    not_read = MapSet.union(spelled_not_read(), MapSet.new(@not_variables))

    for file <- @env_readers ++ keeper_sources(),
        [name] <-
          Regex.scan(
            ~r/"((?:CYFR|LOCUS|KEEPER|RUNTIME)_[A-Z0-9_]*[A-Z0-9])"/,
            SourceTree.read(Path.join(@repo_root, file)),
            capture: :all_but_first
          ),
        not MapSet.member?(not_read, name),
        uniq: true,
        do: name
  end

  # A variable belongs to the longest prefix of the roster it begins with.
  defp owning_prefix(variable) do
    @env_prefixes
    |> Enum.filter(&String.starts_with?(variable, &1))
    |> Enum.max_by(&String.length/1, fn -> nil end)
  end

  test "the environment prefixes are the ones the releases' readers name, each in use" do
    read = read_variables()

    # Guards against the scan quietly matching nothing.
    assert "CYFR_LOCUS_BACKENDS_KEY" in read and "LOCUS_BACKENDS_KEY" in read
    assert "LOCUS_RUNTIME_KEY" in read and "KEEPER_CHANNEL" in read
    assert length(read) >= 100, "the scan found only #{length(read)} variables"

    unowned = Enum.filter(read, &is_nil(owning_prefix(&1)))

    assert unowned == [],
           "these variables are read under a prefix the glossary does not name: " <>
             inspect(unowned)

    unused = @env_prefixes -- Enum.map(read, &owning_prefix/1)

    assert unused == [],
           "the glossary names these prefixes, and no reader reads a variable under them: " <>
             inspect(unused)
  end

  # The scans tell this repository's modules from the rest by their root
  # namespace: each capitalised part the glossary gives a directory, and
  # the web tier of each part whose directory has one.
  test "the boundary catalog's product roots are the glossary's parts" do
    {header, rows} = glossary()
    column = Enum.find_index(header, &(&1 == "Directory"))

    parts =
      for [name | _] = row <- rows,
          name =~ ~r/^[A-Z]/,
          Enum.at(row, column) != "—",
          do: name

    web =
      for dir <- glossary_column("Directory"),
          String.ends_with?(dir, "_web"),
          do: dir |> Path.basename() |> Macro.camelize()

    assert Enum.sort(Cyfr.Boundaries.product_roots()) == Enum.sort(parts ++ web),
           "Cyfr.Boundaries' product roots are not the glossary's parts and their web tiers"
  end

  test "the env template states the CORS allowlist's contract as the boot holds it" do
    # Unset or blank is the empty allowlist; the boot refuses the wildcard
    # once sign-in is configured (runtime_config_wiring_test.exs holds the
    # readings).
    lines = Path.join(@repo_root, ".env.example") |> SourceTree.read() |> String.split("\n")
    at = Enum.find_index(lines, &(&1 == "CYFR_CORS_ALLOWED_ORIGINS="))
    assert at, ".env.example assigns no empty CYFR_CORS_ALLOWED_ORIGINS"

    comment =
      lines
      |> Enum.take(at)
      |> Enum.reverse()
      |> Enum.take_while(&String.starts_with?(&1, "#"))
      |> Enum.reverse()
      |> Enum.map_join(" ", &String.trim_leading(&1, "# "))

    assert comment =~ "Empty or unset admits no cross-origin client"
    assert comment =~ "refuses to boot on the wildcard `*` alone"
  end

  test "the glossary's directories, compose services and images are the tree's" do
    # The source-available zone is absent from the ordinary release's tree,
    # and its row stays.
    zone = Path.dirname(Cyfr.Boundaries.fsl_zone().lib)

    for dir <- glossary_column("Directory"), dir != zone do
      assert File.dir?(Path.join(@repo_root, dir)),
             "the glossary names #{dir}, which is not a directory"
    end

    compose = SourceTree.read(Path.join(@repo_root, "docker-compose.yml"))
    services = compose_services(compose)

    assert Enum.sort(glossary_column("Compose service")) == Enum.sort(Map.keys(services)),
           "the glossary's compose services are not docker-compose.yml's"

    # The images the tag pipeline publishes, each from its Dockerfile.
    built =
      ~r/- image: ([a-z][a-z0-9-]*)\n\s+file: (\S+)/
      |> Regex.scan(SourceTree.read(Path.join(@repo_root, ".github/workflows/release.yml")),
        capture: :all_but_first
      )
      |> Map.new(fn [image, file] -> {image, file} end)

    for {image, file} <- built do
      assert File.regular?(Path.join(@repo_root, file)),
             "release.yml builds #{image} from #{file}, which is missing"
    end

    images =
      glossary_column(
        "Binary or image",
        ~r/image `([a-z][a-z0-9-]*)`|`([a-z][a-z0-9-]*)` and `([a-z][a-z0-9-]*)` images/
      )

    assert Enum.sort(Enum.uniq(images)) == Enum.sort(Map.keys(built)),
           "the glossary's images #{inspect(images)} are not the ones release.yml builds"

    # Every image of ours compose runs is one the workflow publishes, built
    # from the Dockerfile the workflow builds it from.
    for {name, service} <- services,
        image = service.image,
        String.starts_with?(image, "ghcr.io/cyfrworks/") do
      published = image |> String.trim_leading("ghcr.io/cyfrworks/") |> String.split(":") |> hd()

      assert Map.has_key?(built, published),
             "compose's #{name} runs #{image}, which release.yml does not build"

      if service.dockerfile do
        assert service.dockerfile == built[published],
               "compose builds #{name} from #{service.dockerfile}, release.yml from #{built[published]}"
      end
    end
  end

  # ==========================================================================
  # One vocabulary
  #
  # The glossary names each namespace once, and the retired name of the
  # tenancy unit appears in no tracked file of the tree, the seed, the
  # image suites or the root guides. The pattern is the vocabulary-gate
  # job's, read from its script, which owns it.
  # ==========================================================================

  @workflow Path.join(@repo_root, ".github/workflows/test.yml")
  # The vocabulary script spells every pattern it refuses, so it exempts
  # itself: the one exempted path outside the scanned trees, listed beside
  # them so that it too must be tracked.
  @vocabulary_path "scripts/ci/vocabulary.sh"
  @vocabulary Path.join(@repo_root, @vocabulary_path)

  # The directories that are namespaces: each application under apps/, and
  # each directory under the control plane's lib/ with a facade module
  # beside it, less the web tiers, which belong to their namespace.
  defp namespace_directories do
    apps =
      for path <- Path.wildcard(Path.join(@repo_root, "apps/*")),
          File.dir?(path),
          do: Path.basename(path)

    lib = Path.join(@repo_root, "apps/cyfr/lib")

    control_plane =
      for path <- Path.wildcard(Path.join(lib, "*")),
          File.dir?(path),
          name = Path.basename(path),
          File.regular?(Path.join(lib, name <> ".ex")),
          not String.ends_with?(name, "_web"),
          do: name

    Enum.uniq(apps ++ control_plane)
  end

  test "the glossary names every namespace directory under apps/ exactly once" do
    {_header, rows} = glossary()
    names = Enum.map(rows, &(&1 |> hd() |> String.downcase()))
    directories = namespace_directories()

    # Guards against the scan quietly matching nothing.
    assert "locus" in directories and "codex" in directories and "compendium" in directories

    counts =
      for directory <- directories,
          n = Enum.count(names, &(&1 == directory)),
          n != 1,
          do: {directory, n}

    assert counts == [],
           "each namespace directory is one glossary row; these are not ({directory, rows}): " <>
             inspect(counts)
  end

  # The retired-name pattern of the vocabulary-gate job: the one pattern of
  # its fossil loop that spells the capitalised form of the retired name.
  defp retired_name_pattern do
    patterns =
      for [pattern] <- Regex.scan(~r/^\s+'([^']+)' \\$/m, fossil_loop(), capture: :all_but_first),
          pattern =~ "[Ee]state",
          do: pattern

    case patterns do
      [pattern] -> Regex.compile!(pattern)
      other -> flunk("the fossil loop holds #{length(other)} retired-name patterns, not one")
    end
  end

  # The fossil loop of the vocabulary-gate job: its script up to the
  # loop's `do`.
  defp fossil_loop do
    [_, run] =
      Regex.run(~r/\A(.*?)\n\s+; do\n/s, SourceTree.read(@vocabulary)) ||
        flunk("scripts/ci/vocabulary.sh has no fossil loop")

    run
  end

  # The exact paths the gate's fossil loop excludes (its `excl=` pathspecs
  # without a glob), each holding a third party's words, not CYFR's, or the
  # script's own patterns; the exclusion list lives in the script and is
  # read here, not copied.
  defp retired_name_exempt do
    [_, excl] =
      Regex.run(~r/^excl='([^']*)'/m, fossil_loop()) ||
        flunk("the fossil loop has no excl= pathspec list")

    for ":(exclude)" <> path <- String.split(excl), not String.contains?(path, "*"), do: path
  end

  test "the retired-name pattern is read from the gate and reads the name, not English words" do
    pattern = retired_name_pattern()
    name = "e" <> "state"

    for line <- ["an #{name}", String.capitalize(name) <> "s", "my" <> String.capitalize(name)],
        do: assert(line =~ pattern, "the pattern misses #{inspect(line)}")

    for line <- ["re" <> name <> "d", "inter" <> name, "athanor"],
        do: refute(line =~ pattern, "the pattern reads #{inspect(line)}")
  end

  test "no tracked file under apps/, seed/, tests/ or the root guides says the retired name" do
    pattern = retired_name_pattern()

    {listing, 0} =
      System.cmd(
        "git",
        ["ls-files", "-z", "--", "apps", "seed", "tests", ":(glob)*.md", @vocabulary_path],
        cd: @repo_root,
        env: [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}, {"GIT_INDEX_FILE", nil}]
      )

    files = String.split(listing, <<0>>, trim: true)
    assert "README.md" in files and Enum.any?(files, &String.starts_with?(&1, "seed/"))
    exempt = retired_name_exempt()

    assert exempt != [] and Enum.all?(exempt, &(&1 in files)),
           "the gate exempts a path that is not tracked: #{inspect(exempt)}"

    hits =
      for rel <- files -- exempt,
          path = Path.join(@repo_root, rel),
          File.regular?(path),
          text = SourceTree.read(path),
          not String.contains?(text, <<0>>),
          {line, n} <- text |> String.split("\n") |> Enum.with_index(1),
          line =~ pattern,
          do: {rel, n}

    assert hits == [],
           "these lines say the retired name of the athanor: " <>
             Enum.map_join(hits, ", ", fn {rel, n} -> "#{rel}:#{n}" end)
  end

  # Check storage trees in the three compile-embedded operator guides.
  @guides ~w(reagent-guide.md tincture-guide.md integration-guide.md)

  test "every guide that draws the athanor tree names every tenant root" do
    for guide <- @guides do
      source = SourceTree.read(Path.join(@repo_root, guide))

      # Only guides that actually draw the per-athanor tree are held to it.
      if source =~ "athanors/{athanor_id}/\n" or source =~ "└── athanors" or
           source =~ "athanors/{athanor_id}/`" do
        for root <- Arca.Storage.tenant_roots() do
          assert source =~ "#{root}/",
                 "tenant root #{root}/ is missing from #{guide}'s storage tree"
        end
      end
    end
  end

  test "reagent-guide's manifest field table documents the closed key roster" do
    source = SourceTree.read(Path.join(@repo_root, "reagent-guide.md"))

    for key <- Prima.Manifest.known_keys() do
      assert source =~ "| `#{key}` |",
             "manifest key `#{key}` (Prima.Manifest.known_keys/0) is missing " <>
               "from reagent-guide.md's field table"
    end
  end

  # What a feed accepts is the function's result in its JSON form, held to
  # the function's result shape: a reagent's author writes a function's
  # result against this row, so the row itself says it.
  test "reagent-guide's results row says a result shape describes the function's result" do
    source = SourceTree.read(Path.join(@repo_root, "reagent-guide.md"))

    [_, section] =
      Regex.run(~r/^### Field Reference\n(.*?)(?=^#)/ms, source) ||
        flunk("reagent-guide.md has no ### Field Reference section")

    assert [row] =
             for(
               line <- String.split(section, "\n"),
               String.starts_with?(line, "| `results` |"),
               do: line
             ),
           "reagent-guide.md's field table has no single `results` row"

    assert row =~ "| `results` | object | Optional |"
    assert row =~ "`results[function]` describes the function's result in its JSON form"
    assert row =~ "a feed accepts only a result that matches"
  end

  # ==========================================================================
  # integration-guide's two reference tables
  #
  # These are what an integrator writes their client against, and a wrong
  # reference is worse than a missing one, because it is followed: a client
  # waits for a code no producer mints, never backs off on a code the table
  # omits (`-33304 rate_limited`), and calls a tool the table publishes
  # without the credential it needs. So both tables are derived from the
  # code and checked in both directions.
  # ==========================================================================

  @integration_guide Path.join(@repo_root, "integration-guide.md")

  defp guide_error_codes do
    @integration_guide
    |> SourceTree.read()
    |> then(&Regex.scan(~r/^\| (-33\d{3}) \| `(\w+)`/m, &1))
    |> Map.new(fn [_, code, name] -> {String.to_integer(code), name} end)
  end

  test "every CYFR error code in the guide's table is one the server can mint" do
    for {code, name} <- guide_error_codes() do
      atom = String.to_existing_atom(name)

      assert Prima.MCP.Message.error_code(atom) == code,
             "integration-guide documents #{code} `#{name}`, which " <>
               "Prima.MCP.Message does not define under that name — a client " <>
               "branching on it waits for a code that never arrives"
    end
  end

  test "every code a client could receive is in the guide's table" do
    documented = guide_error_codes() |> Map.keys() |> MapSet.new()

    missing =
      for {name, code} <- Prima.MCP.Message.cyfr_error_codes(),
          not MapSet.member?(documented, code),
          do: "#{code} #{name}"

    assert missing == [],
           "these codes reach clients but integration-guide's error table omits " <>
             "them: #{inspect(Enum.sort(missing))}"
  end

  # The standard codes' table is held to `Prima.MCP.Message`'s table of
  # them, read from its source and checked against the module, so a code
  # the server can send and the guide omits fails as one it lists wrongly.
  defp guide_standard_codes do
    @integration_guide
    |> SourceTree.read()
    |> then(&Regex.scan(~r/^\| (-32\d{3}) \| `(\w+)`/m, &1))
    |> Map.new(fn [_, code, name] -> {name, String.to_integer(code)} end)
  end

  defp message_standard_codes do
    [_, block] =
      Regex.run(
        ~r/@error_codes %\{(.*?)\n  \}/s,
        SourceTree.read(Path.join(@repo_root, "apps/prima/lib/prima/mcp/message.ex"))
      )

    ~r/(\w+): (-\d+)/
    |> Regex.scan(block)
    |> Map.new(fn [_, name, code] -> {name, String.to_integer(code)} end)
  end

  test "the guide's standard codes are every one the server sends" do
    sent = message_standard_codes()

    for {name, code} <- sent do
      assert Prima.MCP.Message.error_code(String.to_existing_atom(name)) == code
    end

    assert map_size(sent) > 0
    assert guide_standard_codes() == sent
  end

  # Every action a provider annotates `auth: :anonymous` — the actions that
  # answer without a session, which is exactly what the table claims to list.
  defp anonymous_actions do
    for provider <- Sanctum.Catalog.configured_providers(),
        tool <- provider.tools(),
        {action, meta} <- get_in(tool, [Access.key(:annotations, %{}), :actions]) || %{},
        meta[:auth] == :anonymous,
        do: {tool.name, action}
  end

  # Just the "Public Tools" section's table, so the check reads the rows
  # that make the claim and not every pipe-delimited row in the document
  # (permission scopes and HTTP headers are tables too).
  defp public_tools_rows do
    [_, section] =
      Regex.run(
        ~r/### Public Tools \(No Auth Required\)\n(.*?)\n### /s,
        SourceTree.read(@integration_guide)
      )

    section
    |> then(&Regex.scan(~r/^\| `(\w+)` \| (.+?) \|/m, &1))
    |> Map.new(fn [_, tool, actions] -> {tool, actions} end)
  end

  test "the guide's public-tools table lists exactly the actions that need no session" do
    rows = public_tools_rows()
    anonymous = MapSet.new(anonymous_actions())

    # A guard against the check quietly matching nothing: the anonymous
    # surface is small but it is never empty, and neither is the table.
    assert MapSet.size(anonymous) > 0
    assert map_size(rows) > 0

    undocumented =
      for {tool, action} <- anonymous,
          row = Map.get(rows, tool),
          is_nil(row) or not String.contains?(row, "`#{action}`"),
          do: "#{tool}.#{action}"

    assert undocumented == [],
           """
           These actions answer with no credential at all, and
           integration-guide's "Public Tools" table does not list them:

           #{Enum.map_join(Enum.sort(undocumented), "\n", &"  #{&1}")}

           Either document them or drop the `auth: :anonymous` annotation —
           an anonymous action nobody wrote down is a surface nobody reviews.
           """

    # The other direction: an action the table lists as needing no auth
    # that needs a credential answers a client written from it `-33001` on
    # its first call. `auth: :signed_in` is NOT public — it serves a live
    # session, with or without an athanor to work in.
    overclaimed =
      for {tool, row} <- rows,
          [_, action] <- Regex.scan(~r/`(\w+)`/, row),
          not MapSet.member?(anonymous, {tool, action}),
          do: "#{tool}.#{action}"

    assert overclaimed == [],
           """
           These are listed as needing no authentication, but the dispatcher
           refuses them to an uncredentialed caller:

           #{Enum.map_join(Enum.sort(overclaimed), "\n", &"  #{&1}")}
           """
  end

  # cyfr's side of the worker wire, as `config/runtime.exs` and the
  # resolvers it calls read it, is documented in the configuration guide.
  test "every worker variable of cyfr's that the runtime configuration reads is in the configuration guide" do
    read =
      for file <-
            ~w(config/runtime.exs apps/cyfr/lib/cyfr/runtime_config.ex
               apps/cyfr/lib/cyfr/platform/settings/roster.ex),
          [name] <-
            Regex.scan(
              ~r/"(CYFR_LOCUS_RUNTIME_[A-Z0-9_]+|CYFR_HOST_API_[A-Z0-9_]+)"/,
              SourceTree.read(Path.join(@repo_root, file)),
              capture: :all_but_first
            ),
          uniq: true,
          do: name

    assert length(read) >= 6, "the scan found only #{inspect(read)}"

    guide = documented_in_guide(SourceTree.read(@configuration_guide))
    undocumented = Enum.reject(read, &MapSet.member?(guide, &1))

    assert undocumented == [],
           "config/runtime.exs reads these worker variables, and configuration-guide.md " <>
             "does not document them: #{inspect(undocumented)}"
  end

  # ==========================================================================
  # Where each setting of the worker and the builder is documented
  #
  # Compose hands a service the values its `environment:` names, over
  # anything its own env file sets: the locus service gets the runtime's
  # id, key and host URL interpolated from the project .env and its fixed
  # bind address and port, the builds and backends keys from .env's
  # CYFR_LOCUS_BUILDS_KEY and CYFR_LOCUS_BACKENDS_KEY, and each role's
  # bounds. So a variable Locus reads has one place an operator
  # sets it, and the documentation is there alone:
  #
  #   * `.env.example`, for what compose interpolates from the project .env;
  #   * the services' own example (`.env.locus.example`, one file for every
  #     role), for what its env file can set;
  #   * integration-guide.md's "Running a worker outside Compose", for what
  #     compose fixes and a release run without it is given itself.
  #
  # Every name the `cyfr` boot reads has its home in `configuration-guide.md`,
  # rendered from `Cyfr.Platform.Settings.Roster`; `.env.example` is the
  # starting `.env`, a selection of the guide's names, so a name the guide
  # documents counts there alone.
  #
  # The rules are functions of the files' text, so the planted violations
  # below prove each one fails.
  # ==========================================================================

  @outside_compose "Running a worker outside Compose"

  # The names an env example documents: its assignment lines, commented or
  # not.
  defp documented(text) do
    ~r/^#?[ \t]*([A-Z][A-Z0-9_]*)=/m
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
    |> MapSet.new()
  end

  # The names configuration-guide.md documents: the first cell of each row
  # of its tables, where it is one backquoted name.
  defp documented_in_guide(guide) do
    ~r/^\| `([A-Z][A-Z0-9_]*)` \|/m
    |> Regex.scan(guide, capture: :all_but_first)
    |> List.flatten()
    |> MapSet.new()
  end

  # The names integration-guide.md's section on running a worker outside
  # Compose documents: the first cell of each row of its tables.
  defp documented_outside_compose(guide) do
    case Regex.run(~r/^### #{@outside_compose}\n(.*?)(?=^[#]{2,3} |\z)/ms, guide) do
      [_, section] ->
        for [cell] <- Regex.scan(~r/^\| (`[A-Z].*?) \|/m, section, capture: :all_but_first),
            [name] <- Regex.scan(~r/`([A-Z][A-Z0-9_]*)`/, cell, capture: :all_but_first),
            into: MapSet.new(),
            do: name

      nil ->
        MapSet.new()
    end
  end

  # Each service's env files other than the project .env, and the names its
  # `environment:` sets, from docker-compose.yml.
  defp compose_services(compose) do
    [_, services | _] = Regex.split(~r/^services:\s*$/m, compose)
    [services | _] = Regex.split(~r/^[a-z]/m, services)

    for [name, block] <-
          Regex.scan(~r/^  ([a-z][a-z0-9_-]*):\s*\n(.*?)(?=^  [a-z]|\z)/ms, services,
            capture: :all_but_first
          ),
        into: %{} do
      env_files =
        for [path] <-
              Regex.scan(~r/^      - (?:path: )?(\.env[^\s]*)$/m, list_block(block, "env_file"),
                capture: :all_but_first
              ),
            path != ".env",
            do: path

      set =
        for [var] <-
              Regex.scan(~r/^      - ([A-Z][A-Z0-9_]*)=/m, list_block(block, "environment"),
                capture: :all_but_first
              ),
            do: var

      image = with [_, image] <- Regex.run(~r/^    image: (\S+)$/m, block), do: image
      dockerfile = with [_, file] <- Regex.run(~r/^      dockerfile: (\S+)$/m, block), do: file

      {name, %{env_files: env_files, environment: set, image: image, dockerfile: dockerfile}}
    end
  end

  defp list_block(block, key) do
    case Regex.split(~r/^    #{key}:\s*$/m, block) do
      [_, rest | _] -> rest |> then(&Regex.split(~r/^    [a-z]/m, &1)) |> hd()
      _ -> ""
    end
  end

  # The documentation texts the rules read, by the name a failure shows.
  defp homes do
    Map.new(
      ~w(.env.example .env.locus.example integration-guide.md configuration-guide.md),
      &{&1, SourceTree.read(Path.join(@repo_root, &1))}
    )
  end

  # Rule 1: every variable a release reads is documented in exactly one
  # home. Answers the violations, `{variable, homes}`.
  defp misplaced(variables, homes) do
    guide = documented_in_guide(homes["configuration-guide.md"])

    documented_in = %{
      ".env.example" => MapSet.difference(documented(homes[".env.example"]), guide),
      ".env.locus.example" => documented(homes[".env.locus.example"]),
      "integration-guide.md" => documented_outside_compose(homes["integration-guide.md"]),
      "configuration-guide.md" => guide
    }

    for variable <- variables,
        found = for({home, names} <- documented_in, variable in names, do: home),
        length(found) != 1,
        do: {variable, Enum.sort(found)}
  end

  # Rule 2: no service's own example documents a variable compose's
  # `environment:` for that service overrides. Answers `{example, variable}`.
  defp overridden(services, homes) do
    for {_service, %{env_files: files, environment: set}} <- services,
        file <- files,
        example = file <> ".example",
        variable <- set,
        variable in documented(Map.fetch!(homes, example)),
        do: {example, variable}
  end

  # Rule 3: `.env.example` documents a worker or builder variable only when
  # compose interpolates it from the project .env; any other reaches no
  # service from there. Answers the variables.
  defp stranded(compose, homes) do
    interpolated =
      ~r/\$\{([A-Z][A-Z0-9_]*)/ |> Regex.scan(compose, capture: :all_but_first) |> List.flatten()

    for variable <- documented(homes[".env.example"]),
        String.starts_with?(variable, [
          "LOCUS_RUNTIME_",
          "LOCUS_BUILDS_",
          "LOCUS_BACKENDS_",
          "LOCUS_LOG_"
        ]),
        variable not in interpolated,
        do: variable
  end

  defp placement_inputs do
    compose = SourceTree.read(Path.join(@repo_root, "docker-compose.yml"))

    settings = SourceTree.read(Path.join(@repo_root, "tests/fixtures/locus_settings.json"))

    # The Locus roles' variables, which their settings vector names: the
    # runtime's at its top, the builds and backends roles' in their
    # sections; the runner's RUNTIME_* are its service's and the keeper's,
    # set on a runner, not an operator's.
    vector = Jason.decode!(settings)

    variables =
      Enum.uniq(
        for %{"name" => name} <-
              vector["variables"] ++
                vector["builds"]["variables"] ++ vector["backends"]["variables"],
            do: name
      )

    {compose, compose_services(compose), variables, homes()}
  end

  test "every worker and builder variable is documented where an operator sets it, and only there" do
    {compose, services, variables, homes} = placement_inputs()

    # Guards against the scans quietly matching nothing.
    assert "LOCUS_RUNTIME_KEY" in variables and "LOCUS_RUNTIME_BIND" in variables
    assert "LOCUS_BUILDS_KEY" in variables and "LOCUS_BUILDS_TIMEOUT_MS" in variables
    assert "LOCUS_BACKENDS_KEY" in variables and "LOCUS_BACKENDS_PORT" in variables
    # S1 removed the backends' in-flight and timeout settings, which only
    # their MCP handshake read.
    assert length(variables) >= 20, "the scan found only #{inspect(variables)}"
    assert "LOCUS_LOG_LEVEL" in variables
    locus = services[Prima.LocusRoles.release().service]
    assert locus.env_files == [".env.locus"]
    assert "LOCUS_RUNTIME_BIND" in locus.environment

    for key <- ~w(LOCUS_RUNTIME_KEY LOCUS_BUILDS_KEY LOCUS_BACKENDS_KEY),
        do: assert(key in locus.environment, key)

    for {_service, %{env_files: files}} <- services, file <- files do
      assert Map.has_key?(homes, file <> ".example"),
             "docker-compose.yml names #{file}, and no #{file}.example documents it"
    end

    assert misplaced(variables, homes) == [],
           """
           Each of these is documented in no home or in more than one: an \
           operator must find one place to set it (.env.example for what \
           compose interpolates from .env, the service's own example for what \
           its env file sets, integration-guide.md's "#{@outside_compose}" \
           for what compose fixes):

           #{inspect(misplaced(variables, homes))}
           """

    assert overridden(services, homes) == [],
           "these service examples document a variable docker-compose.yml's `environment:` " <>
             "for that service overrides, so setting it there does nothing: " <>
             inspect(overridden(services, homes))

    assert stranded(compose, homes) == [],
           ".env.example documents these, and docker-compose.yml takes none of them from " <>
             ".env: #{inspect(stranded(compose, homes))}"
  end

  test "a variable documented in the wrong home fails the rules" do
    {compose, services, variables, homes} = placement_inputs()

    plant = fn file, line -> Map.update!(homes, file, &(&1 <> "\n" <> line <> "\n")) end

    # The key compose hands the worker from .env, documented in its own
    # file as well: there twice, and overridden where it was planted.
    planted = plant.(".env.locus.example", "# LOCUS_RUNTIME_KEY=")

    assert {"LOCUS_RUNTIME_KEY", [".env.example", ".env.locus.example"]} in misplaced(
             variables,
             planted
           )

    assert {".env.locus.example", "LOCUS_RUNTIME_KEY"} in overridden(services, planted)

    # A fixed value documented in the project .env: there twice, and read
    # from .env by nothing.
    planted = plant.(".env.example", "# LOCUS_RUNTIME_BIND=0.0.0.0")

    assert {"LOCUS_RUNTIME_BIND", [".env.example", "integration-guide.md"]} in misplaced(
             variables,
             planted
           )

    assert "LOCUS_RUNTIME_BIND" in stranded(compose, planted)

    # The builder's key in its own file, which compose overrides.
    planted = plant.(".env.locus.example", "# LOCUS_BUILDS_KEY=")
    assert {".env.locus.example", "LOCUS_BUILDS_KEY"} in overridden(services, planted)

    # The backends key likewise, which compose hands Locus too.
    planted = plant.(".env.locus.example", "# LOCUS_BACKENDS_KEY=")
    assert {".env.locus.example", "LOCUS_BACKENDS_KEY"} in overridden(services, planted)

    assert {"LOCUS_BACKENDS_KEY", [".env.locus.example", "integration-guide.md"]} in misplaced(
             variables,
             planted
           )

    # A backends setting documented in the project .env as well: there
    # twice, and read from .env by nothing.
    planted = plant.(".env.example", "# LOCUS_BACKENDS_PORT=4101")

    assert {"LOCUS_BACKENDS_PORT", [".env.example", ".env.locus.example"]} in misplaced(
             variables,
             planted
           )

    assert "LOCUS_BACKENDS_PORT" in stranded(compose, planted)

    # A platform setting of the control plane's documented in a service's
    # example as well as in the guide.
    planted = plant.(".env.locus.example", "# CYFR_SESSION_TTL_HOURS=720")

    assert {"CYFR_SESSION_TTL_HOURS", [".env.locus.example", "configuration-guide.md"]} in misplaced(
             ["CYFR_SESSION_TTL_HOURS"],
             planted
           )

    # A setting documented nowhere.
    unplanted =
      Map.update!(
        homes,
        ".env.locus.example",
        &String.replace(&1, "# LOCUS_RUNTIME_IDLE_TTL_MS=", "#")
      )

    assert {"LOCUS_RUNTIME_IDLE_TTL_MS", []} in misplaced(variables, unplanted)

    # A guide section that loses its table documents nothing.
    renamed =
      Map.update!(
        homes,
        "integration-guide.md",
        &String.replace(&1, @outside_compose, "Elsewhere")
      )

    assert {"LOCUS_RUNTIME_PORT", []} in misplaced(variables, renamed)
  end

  # Compose reads the variables it interpolates from the project .env, so
  # each is documented where an operator looks for it: the service settings
  # in the env example or the guide that owns them, and the containers' own
  # limits, which no release reads, in `.env.example` beside the settings
  # they hold.
  test "every variable docker-compose.yml interpolates is documented in an env example or the guide" do
    compose = SourceTree.read(Path.join(@repo_root, "docker-compose.yml"))

    interpolated =
      ~r/\$\{([A-Z][A-Z0-9_]*)(?::?-[^}]*)?\}/
      |> Regex.scan(compose, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()

    assert length(interpolated) >= 15, "the scan found only #{inspect(interpolated)}"

    documented =
      for example <- Path.wildcard(Path.join(@repo_root, ".env*.example"), match_dot: true),
          [_, name] <- Regex.scan(~r/^#?\s*([A-Z][A-Z0-9_]*)=/m, SourceTree.read(example)),
          into: documented_in_guide(SourceTree.read(@configuration_guide)),
          do: name

    undocumented = Enum.reject(interpolated, &MapSet.member?(documented, &1))

    assert undocumented == [],
           "docker-compose.yml reads these from the project .env, and neither an env " <>
             "example nor configuration-guide.md documents them: #{inspect(undocumented)}"

    # The containers' limits are compose's alone: documented where compose
    # reads them, and read by no release.
    project = SourceTree.read(Path.join(@repo_root, ".env.example"))
    runtime = SourceTree.read(Path.join(@repo_root, "config/runtime.exs"))

    runtime_settings =
      SourceTree.read(Path.join(@repo_root, "apps/locus/keeper/internal/role/settings.go"))

    for limit <- Enum.filter(interpolated, &String.ends_with?(&1, "_LIMIT")) do
      assert project =~ ~r/^# #{limit}=/m, "#{limit} is not documented in .env.example"
      refute runtime =~ limit, "config/runtime.exs reads the compose-only #{limit}"
      refute runtime_settings =~ limit, "the roles' settings read the compose-only #{limit}"
    end
  end

  # The builds role is one variable of the control plane's, its key, read by
  # one resolver beside the backends URL
  # (`Cyfr.RuntimeConfig.resolve_locus_builds/1`), which `.env.example`
  # assigns for `cyfr up` to mint. The configuration guide documents it.
  test "the builds role's key is assigned in .env.example and documented in the guide" do
    read =
      @repo_root
      |> Path.join("apps/cyfr/lib/cyfr/runtime_config.ex")
      |> SourceTree.read()
      |> then(&Regex.scan(~r/"(CYFR_LOCUS_BUILDS_[A-Z0-9_]+)"/, &1, capture: :all_but_first))
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.sort()

    assert read == ["CYFR_LOCUS_BUILDS_KEY"]

    project = SourceTree.read(Path.join(@repo_root, ".env.example"))
    configuration = documented_in_guide(SourceTree.read(@configuration_guide))

    for name <- read do
      assert project =~ ~r/^#{name}=/m, "#{name} is not assigned in .env.example"
      assert name in configuration, "#{name} is not in configuration-guide.md"
    end

    assert project =~ ~r/^CYFR_LOCUS_BUILDS_KEY=$/m
  end

  # The backends service is four variables of the control plane's, read by
  # `config/runtime.exs` (its two periods through the platform settings
  # roster), documented in the configuration guide; `.env.example` assigns
  # the key for `cyfr up` to mint, and compose sets the URL.
  test "the backends service's variables are documented in the guide, its key in .env.example" do
    read =
      ~w(config/runtime.exs apps/cyfr/lib/cyfr/platform/settings/roster.ex)
      |> Enum.map_join("\n", &SourceTree.read(Path.join(@repo_root, &1)))
      |> then(&Regex.scan(~r/"(CYFR_LOCUS_BACKENDS_[A-Z0-9_]+)"/, &1, capture: :all_but_first))
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.sort()

    assert read == [
             "CYFR_LOCUS_BACKENDS_IDLE_MS",
             "CYFR_LOCUS_BACKENDS_KEY",
             "CYFR_LOCUS_BACKENDS_LEASE_MS",
             "CYFR_LOCUS_BACKENDS_URL"
           ]

    project = SourceTree.read(Path.join(@repo_root, ".env.example"))
    configuration = documented_in_guide(SourceTree.read(@configuration_guide))

    for name <- read do
      assert name in configuration, "#{name} is not in configuration-guide.md"
    end

    assert project =~ ~r/^CYFR_LOCUS_BACKENDS_KEY=$/m

    assert SourceTree.read(Path.join(@repo_root, "docker-compose.yml")) =~
             "CYFR_LOCUS_BACKENDS_URL=${CYFR_LOCUS_BACKENDS_URL:-http://locus:4101}"
  end

  # Every build and every runner is bounded by a cgroup of its own, which
  # the host provides only with Docker Engine 28 or later on cgroup v2 and
  # the containers' option: the integration guide says so, and what an
  # operator sees without it and what `OOMKilled` means; README's
  # prerequisites name the requirement and point there.
  test "the deployment guides state the Docker requirement, what fails without it, and OOMKilled" do
    text = SourceTree.read(Path.join(@repo_root, "integration-guide.md"))

    for needle <- [
          "Docker Engine 28 or later",
          "cgroup v2",
          "writable-cgroups=true",
          "refused as `unavailable`",
          "OOMKilled"
        ] do
      assert text =~ needle, "integration-guide.md does not say #{inspect(needle)}"
    end

    readme = SourceTree.read(@readme)

    for needle <- [
          "Docker Engine 28 or later",
          "cgroup v2",
          "integration-guide.md#docker-requirement"
        ],
        do: assert(readme =~ needle, "README.md does not say #{inspect(needle)}")

    # README's stack names Locus and its guard, each by its compose service.
    release = Prima.LocusRoles.release()

    for service <- [release.service, release.guard],
        do: assert(readme =~ "`#{service}`", service)
  end

  # What `describe` may answer, as Aqua reads it (`Aqua.ModelChat`'s
  # `description/1`, whose reading `Aqua.Models` sizes every request by),
  # is what the guide documents for a model reagent's author, in WIT's own
  # spelling.
  test "every field Aqua reads from describe is in the reagent guide" do
    [_, description] =
      Regex.run(
        ~r/^  def description\(%\{"ok" =>(.*?)^  def description\(/ms,
        SourceTree.read(Path.join(@repo_root, "apps/cyfr/lib/aqua/model_chat.ex"))
      ) || flunk("Aqua.ModelChat has no description/1 reading an ok result")

    read =
      ~r/\b(?:ok|model)\["([a-z-]+)"\]/
      |> Regex.scan(description, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()

    assert "max-input-tokens" in read and "context-window" in read

    guide = SourceTree.read(Path.join(@repo_root, "reagent-guide.md"))

    for field <- read do
      assert guide =~ "`#{field}`" or guide =~ ~s("#{field}"),
             "reagent-guide.md does not document describe's #{field}"
    end
  end

  # The kinds an HTTP request's refusal carries are the guest error
  # vectors' `fetch_types`, which the runner's crate holds its HTTP
  # import, a refused pin's words among them, to: the reagent guide's
  # refusal kinds line for `send` names exactly them.
  test "reagent-guide's HTTP refusal kinds are the guest error vectors' fetch_types" do
    types =
      @repo_root
      |> Path.join("tests/fixtures/guest_error.json")
      |> SourceTree.read()
      |> Jason.decode!()
      |> Map.fetch!("fetch_types")

    guide = SourceTree.read(Path.join(@repo_root, "reagent-guide.md"))

    [section] =
      Regex.run(~r/^### `cyfr:host\/http` — `send`\n.*?(?=^##)/ms, guide) ||
        flunk("reagent-guide.md has no ### `cyfr:host/http` — `send` section")

    [_, kinds] =
      Regex.run(~r/^\*\*Refusal kinds:\*\* `([a-z_|]+)`$/m, section) ||
        flunk("reagent-guide.md's `cyfr:host/http` section has no **Refusal kinds:** line")

    assert Enum.sort(String.split(kinds, "|")) == Enum.sort(types)
  end

  # A host call that does not succeed reaches a guest as `cyfr:host/types`'
  # `error`, a refusal record of kind, message and remediation. The
  # reagent guide's Invoke Refusal Kinds table is the guest error vectors'
  # invoke kinds (held by `Compendium.GuideProtocolDriftTest`); here, its
  # row for the vectors' fallback kind. A model reagent's `declined`, with
  # its `provider` member, is its own result, not this refusal.
  test "reagent-guide's invoke refusal fallback is the guest error vectors'" do
    vectors =
      @repo_root
      |> Path.join("tests/fixtures/guest_error.json")
      |> SourceTree.read()
      |> Jason.decode!()

    %{"member" => member, "fields" => [type, _message]} = vectors["envelope"]

    guide = SourceTree.read(Path.join(@repo_root, "reagent-guide.md"))

    [invoke] =
      Regex.run(~r/^#### Invoke Refusal Kinds\n.*?(?=^##)/ms, guide) ||
        flunk("reagent-guide.md has no #### Invoke Refusal Kinds section")

    fallback = vectors["fallback"]["answer"][member][type]

    assert invoke =~ ~r/^\| `#{fallback}` \| A tool's result could not be encoded as JSON \|$/m,
           "reagent-guide.md's Invoke Refusal Kinds have no #{fallback} row"
  end

  # Guide table rows that quote a refusal's sentence, each held to
  # `Prima.Refusal`: exactly one row whose first cell is the entry's,
  # quoting the sentence the person or guest reads. `{class}` in a cell is
  # the refusal's class, so a row that names its class holds that too.
  # A write into a version directory no committed revision names reaches a
  # storage guest as `storage_path_denied` with the `:no_unit` sentence
  # (`Opus.GuestStorage`). An in-chain call whose handler stopped once it
  # may have acted reaches a reagent as the WIT's `uncertain` case naming
  # only the operation; the gate's sentence
  # (`Sanctum.Dispatch.uncertain_message/2`) goes to CYFR's log, so the
  # guide's `uncertain` row quotes no sentence.
  @quoted_refusals [
    {{:reserved_path, ["aqua", ".staging"]}, "`{class}` (reserved path)"},
    {:no_unit, "`storage_path_denied`"}
  ]

  test "reagent-guide's rows that quote a refusal hold its class and sentence" do
    guide = SourceTree.read(Path.join(@repo_root, "reagent-guide.md"))

    for {reason, cell} <- @quoted_refusals do
      %Prima.Refusal{class: class, message: message} = Prima.Refusal.classify(reason)
      cell = String.replace(cell, "{class}", Atom.to_string(class))

      rows =
        Regex.scan(~r/^\| #{Regex.escape(cell)} \|(.*)\|$/m, guide, capture: :all_but_first)

      assert length(rows) == 1,
             "reagent-guide.md has #{length(rows)} rows whose first cell is #{cell}, not one"

      [[row]] = rows

      assert row =~ ~s("#{message}"),
             "reagent-guide.md's #{cell} row does not quote #{inspect(reason)}'s sentence"
    end
  end

  # ==========================================================================
  # Every variable the releases read has one home, and every documented
  # name is read
  #
  # The rules above place the worker and builder variables; this holds the
  # whole set, every `CYFR_*`, `LOCUS_*`, `KEEPER_*` and `RUNTIME_*` name the
  # releases' readers and the keeper read, to the shipped examples, and
  # each example to what something reads.
  # ==========================================================================

  # Read by a release, set by no operator: the process that starts the
  # reader hands each over, so no example documents it.
  @set_by_the_starter %{
    # The keeper sets it for the client it starts; an inherited value is
    # replaced, never read.
    "KEEPER_CHANNEL" => :keeper,
    # The role's run folder, where its client attaches its spawns' relays,
    # which the keeper names to each role process it starts.
    "KEEPER_RUN_DIR" => :keeper,
    # The worker service hands each runner its identities (the Go
    # runtime's `RunnerEnvironment`). cyfr-locus places
    # the control channel and the relay on file descriptors 3 and 4, which
    # a runner reads by contract; the test build's direct launcher names
    # its control descriptor and a relay socket in their place.
    "RUNTIME_RUNNER_ID" => :worker_service,
    "RUNTIME_SERVICE_ID" => :worker_service,
    "RUNTIME_BOOT_ID" => :worker_service,
    "RUNTIME_CONTROL_FD" => :keeper,
    "RUNTIME_RELAY_SOCKET" => :keeper,
    # Compose hands the egress guard cyfr's fixed address, core's host API
    # and its control's socket (docker-compose.yml's locus-guard); the
    # guest's first process hands its own guard the first and the last.
    "CYFR_GUARD_CONTROL_PLANE" => :compose,
    "CYFR_GUARD_HOST_API" => :compose,
    "CYFR_GUARD_CONTROL" => :compose,
    # A person's VM's first process hands its own guard the host's guard
    # as its resolver (cmd/cyfr-guest); unset, every other guard asks
    # Docker's.
    "CYFR_GUARD_RESOLVER" => :guest,
    # The same first process tells its keeper's step it serves a person:
    # it found their disk and their card (cmd/cyfr-guest).
    "CYFR_GUEST_PERSON" => :guest
  }

  # Every quoted upper-case name the releases' readers spell: what a
  # documented name must be read as, whatever its prefix.
  defp spelled_by_readers do
    not_read = spelled_not_read()

    for file <- @env_readers ++ keeper_sources(),
        [name] <-
          Regex.scan(
            ~r/"([A-Z][A-Z0-9_]*[A-Z0-9])"/,
            SourceTree.read(Path.join(@repo_root, file)),
            capture: :all_but_first
          ),
        not MapSet.member?(not_read, name),
        into: MapSet.new(),
        do: name
  end

  test "every variable the releases read is documented in exactly one home" do
    read = read_variables()
    homes = homes()

    spelled = spelled_by_readers()

    for name <- @not_variables do
      assert name in spelled, "#{name} is on the not-a-variable roster, and nothing spells it"
    end

    for {name, _starter} <- @set_by_the_starter do
      assert name in read, "#{name} is on the set-by-the-starter roster, and nothing reads it"

      for {home, text} <- homes, home != "integration-guide.md" do
        refute name in documented(text), "#{home} documents #{name}, which no operator sets"
      end
    end

    violations =
      read
      |> Enum.reject(&Map.has_key?(@set_by_the_starter, &1))
      |> misplaced(homes)

    assert violations == [],
           """
           Each of these is read by a release and documented in no home or in \
           more than one ({variable, homes}):

           #{inspect(violations)}
           """
  end

  # The compose-only class and the deployment list are the roster's
  # (`Cyfr.Platform.Settings.Roster`), which derives the first from
  # docker-compose.yml and the tunnel key's minting owner and holds it
  # there; this reads them from their owner.
  test "every name a shipped example documents is read by a release or by compose, or minted " <>
         "by cyfr up for the link service" do
    read =
      MapSet.union(
        spelled_by_readers(),
        MapSet.new(
          Roster.compose_only() ++
            Roster.deployment() ++
            Roster.variables() ++ Enum.map(Roster.machine(), & &1.variable)
        )
      )

    unread =
      for example <- ~w(.env.example .env.locus.example),
          name <- documented(SourceTree.read(Path.join(@repo_root, example))),
          not MapSet.member?(read, name),
          do: {example, name}

    assert unread == [],
           "these examples document names no release reads, compose does not interpolate " <>
             "and cyfr up does not mint: #{inspect(unread)}"
  end

  # ==========================================================================
  # The deployment file and the configuration guide
  #
  # `.env.example` is the starting `.env`: the lines `cyfr up` rewrites
  # or completes, assigned, and the deployment's choices commented out.
  # `configuration-guide.md` is the roster's render, every name and setting
  # with its sentence.
  # ==========================================================================

  # The names `.env.example` assigns: the keys and addresses `cyfr up`
  # mints, writes or completes, and the browser address every deployment
  # decides, `none` until `cyfr up` or `cyfr access browser` writes another.
  @deployment_file_assignments ~w(
    CYFR_SECRET_KEY_BASE CYFR_CRYPTO_KEYRING CYFR_INSTANCE_ID CYFR_BROWSER CYFR_HOST CYFR_PORT CYFR_LINK_KEY
    CYFR_LINK_PUBLIC CYFR_LINK CYFR_LINK_SECRET CYFR_CORS_ALLOWED_ORIGINS CYFR_PRIVATE_EGRESS_TARGETS CYFR_LOCUS_RUNTIME_ROOT
    LOCUS_RUNTIME_KEY CYFR_LOCUS_BACKENDS_KEY
    CYFR_LOCUS_BUILDS_KEY CYFR_LOCUS_APPARMOR CYFR_LOCUS_KVM CYFR_LOCUS_TUN CYFR_SETUP_TOKEN
  )

  test "the deployment file assigns init's lines, keeps its anchor and holds no platform setting" do
    text = SourceTree.read(Path.join(@repo_root, ".env.example"))

    assigned =
      for [name] <- Regex.scan(~r/^([A-Z][A-Z0-9_]*)=/m, text, capture: :all_but_first),
          do: name

    assert Enum.sort(assigned) == Enum.sort(@deployment_file_assignments),
           ".env.example assigns #{inspect(assigned)}"

    # No line names an operator or a sign-in provider: the installation's
    # administrator is the first person setup makes, and a sign-in method
    # is offered exactly when its credentials are set.

    settings = MapSet.new(Roster.variables())

    assert Enum.filter(documented(text), &MapSet.member?(settings, &1)) == [],
           ".env.example documents platform settings, which the guide and the Settings page hold"

    declared = MapSet.new(Roster.deployment() ++ Roster.compose_only())

    stray =
      for name <- documented(text),
          String.starts_with?(name, "CYFR_"),
          not MapSet.member?(declared, name),
          do: name

    assert stray == [], ".env.example documents #{inspect(stray)}, no deployment variable"

    assert length(String.split(text, "configuration-guide.md")) == 2,
           ".env.example points at configuration-guide.md once"
  end

  test "configuration-guide.md is the roster's render" do
    assert SourceTree.read(@configuration_guide) == ConfigurationGuide.render(),
           "configuration-guide.md is stale: run `mix cyfr.gen.configuration_guide`"
  end

  test "the guide lists every name the roster declares, each once, with its sentence" do
    text = SourceTree.read(@configuration_guide)

    listed =
      ~r/^\| `([A-Z][A-Z0-9_]*)` \|/m
      |> Regex.scan(text, capture: :all_but_first)
      |> List.flatten()

    exact_foreign =
      for {name, _owner} <- Roster.foreign(), not String.ends_with?(name, "*"), do: name

    machine = Enum.map(Roster.machine(), & &1.variable)

    assert Enum.sort(listed) ==
             Enum.sort(
               Roster.deployment() ++
                 machine ++ Roster.variables() ++ Roster.compose_only() ++ exact_foreign
             )

    for {name, doc} <- Roster.deployment_docs() ++ Roster.compose_only_docs() do
      assert is_binary(doc) and String.trim(doc) != "", "#{name} has no sentence"
    end

    lines = String.split(text, "\n")

    for %Entry{} = entry <- Roster.entries() do
      assert is_binary(entry.doc) and String.trim(entry.doc) != "", "#{entry.key} has no doc"

      row =
        Enum.find(lines, &String.starts_with?(&1, "| `#{entry.variable}` | `#{entry.key}` |")) ||
          flunk("configuration-guide.md has no row for #{entry.key}")

      assert row =~ "| `#{entry.group}` | #{entry.stale} | #{entry.doc} |"
    end

    for %Machine{} = machine <- Roster.machine() do
      row =
        Enum.find(
          lines,
          &String.starts_with?(&1, "| `#{machine.variable}` | `#{machine.type}` |")
        ) ||
          flunk("configuration-guide.md has no row for #{machine.variable}")

      assert String.ends_with?(row, "| #{machine.doc} |")
    end

    [_, recovery] = String.split(text, "## Recovery without the console\n", parts: 2)
    # The running server's recipes, and the recovery with none: no store is
    # written without an opening, so the environment's pin overrules it.
    assert recovery =~ "bin/cyfr rpc"
    refute recovery =~ "bin/cyfr eval"

    assert recovery =~
             ~r/set\s+the\s+setting's\s+variable\s+in\s+`\.env`\s+and\s+restart\s+the\s+server/
  end

  # ==========================================================================
  # integration-guide's scope, preset and tool tables
  # ==========================================================================

  # The rows of the first table under `heading` in `path` (the integration
  # guide unless named), up to the next heading, each as its trimmed cells.
  defp guide_table(heading, path \\ @integration_guide) do
    guide = SourceTree.read(path)

    [_, section] =
      Regex.run(~r/^#{Regex.escape(heading)}\n(.*?)(?=^#)/ms, guide) ||
        flunk("#{Path.basename(path)} has no section #{inspect(heading)}")

    rows =
      for line <- String.split(section, "\n"),
          String.starts_with?(line, "|"),
          not (line =~ ~r/^\|[\s|:-]+\|$/),
          do: line |> String.trim("|") |> String.split(~r/(?<!\\)\|/) |> Enum.map(&String.trim/1)

    [_header | body] = rows
    assert body != [], "the table under #{heading} has no rows"
    body
  end

  defp backquoted(cell),
    do: ~r/`([^`]+)`/ |> Regex.scan(cell, capture: :all_but_first) |> List.flatten()

  test "the guide's scope table is Sanctum.ApiKey's permissions, each by what it lets a key do" do
    documented =
      for [scope, what | _] <- guide_table("### Available Scopes"),
          do: {hd(backquoted(scope)), what}

    assert documented == Sanctum.ApiKey.permissions(),
           "integration-guide.md's scopes are not Sanctum.ApiKey.permissions/0"
  end

  test "the guide's preset table is Sanctum.ApiKey's presets" do
    documented =
      for [name, scopes] <- guide_table("#### Presets"),
          do: {name, Jason.decode!(hd(backquoted(scopes)))}

    assert documented == Sanctum.ApiKey.presets(),
           "integration-guide.md's key presets are not Sanctum.ApiKey's"
  end

  # The operations of the configured tool named `tool`, by action.
  defp operations(tool) do
    definition =
      Enum.find_value(Sanctum.Catalog.configured_providers(), fn provider ->
        Enum.find(provider.tools(), &(&1.name == tool))
      end)

    assert definition, "no configured provider serves #{tool}"
    Map.new(definition.operations, &{&1.action, &1})
  end

  # A tool's action table: the actions are the tool's, each once, and every
  # name the key-args column backquotes is an argument of that action or a
  # value one of its arguments enumerates.
  defp assert_action_table(heading, tool) do
    rows = guide_table(heading)
    operations = operations(tool)
    documented = for [action | _] <- rows, do: hd(backquoted(action))

    assert Enum.sort(documented) == Enum.sort(Map.keys(operations)),
           "integration-guide.md's #{tool} actions #{inspect(documented)} are not the " <>
             "operations #{tool} declares, #{inspect(Enum.sort(Map.keys(operations)))}"

    for [action, args | _] <- rows,
        action = hd(backquoted(action)),
        %Prima.Operation{args: declared} <- [operations[action]] do
      known = Enum.flat_map(declared, &[&1.name | &1.enum || []])

      for name <- backquoted(args) do
        assert name in known,
               "integration-guide.md names `#{name}` for #{tool}.#{action}, which declares " <>
                 inspect(Enum.map(declared, & &1.name))
      end
    end
  end

  test "the guide's vault table is the vault tool's operations" do
    assert_action_table("### The vault (`vault` tool)", "vault")
  end

  test "the guide's questions table is the question tool's operations" do
    assert_action_table("### Questions (`question` tool)", "question")
  end

  test "the guide's cards table is the card tool's operations" do
    assert_action_table("### Cards (`card` tool)", "card")
  end

  test "the guide's canvas table is the canvas tool's operations, its write row naming every " <>
         "argument write takes" do
    heading = "### Canvases (`canvas` tool)"
    assert_action_table(heading, "canvas")

    [args] = for [action, args | _] <- guide_table(heading), action == "`write`", do: args

    for %Prima.Arg{name: name} <- operations("canvas")["write"].args do
      assert name in backquoted(args),
             "integration-guide.md's canvas write row does not name the argument `#{name}`"
    end
  end

  # `versions`, `activate` and `restore` name a canvas by its versionless
  # reference, of any publisher: the operations say so, and so do the
  # guide's rows and the canvas scroll.
  test "the canvas operations that name a canvas are said to take its reference" do
    heading = "### Canvases (`canvas` tool)"

    for action <- ~w(versions activate restore) do
      arg = Enum.find(operations("canvas")[action].args, &(&1.name == "canvas"))
      assert arg.description =~ "reference with no version (t:local.garden)"

      [args] = for [named, args | _] <- guide_table(heading), named == "`#{action}`", do: args

      assert args =~ "`canvas` (its reference with no version)",
             "integration-guide.md's canvas #{action} row does not say it takes a reference"
    end

    skill =
      SourceTree.read(Path.join(@repo_root, "seed/aqua/scrolls/cyfr/skills/canvas/SKILL.md"))

    assert skill =~ ~s|canvas(action: "versions", canvas: "t:local.|
  end

  # The table of what a canvas reads has a row for each stream a canvas may
  # read, every one that declares a shape, and no other, and each row names
  # every field of its stream's shape but the delivery contract's, which
  # the guide names once, before the table.
  test "the guide's canvas stream table is the streams a canvas may read" do
    guide = SourceTree.read(@integration_guide)

    [table] =
      Regex.run(~r/^\| Stream \| Subject \| Each event \|\n\|[-|]+\|\n((?:\|.*\n)+)/m, guide,
        capture: :all_but_first
      ) || flunk("integration-guide.md has no canvas stream table")

    rows =
      for line <- String.split(table, "\n", trim: true) do
        [name, _subject, event] = line |> String.trim("|") |> String.split("|")
        {hd(backquoted(name)), backquoted(event)}
      end

    readable =
      for %Prima.Provider.Stream{shape: shape, name: name} <- Sanctum.Catalog.streams(),
          not is_nil(shape),
          into: %{},
          do: {name, Map.keys(shape["fields"] || %{})}

    assert Enum.sort(Enum.map(rows, &elem(&1, 0))) == Enum.sort(Map.keys(readable)),
           "integration-guide.md's canvas streams are not the streams a canvas may read, " <>
             inspect(Enum.sort(Map.keys(readable)))

    delivery = Prima.Provider.Stream.delivery_fields()

    for {name, named} <- rows, field <- readable[name] -- delivery do
      assert field in named, "integration-guide.md's #{name} row does not name #{field}"
    end

    [contract] =
      Regex.run(~r/^.*Each keeps one delivery contract.*$/m, guide) ||
        flunk("integration-guide.md states no delivery contract before its canvas stream table")

    for field <-
          delivery ++ ~w(key removal reread stale_after snapshot resync unavailable stale denied),
        do: assert(contract =~ "`#{field}`", "the delivery contract does not name #{field}")
  end

  # reagent-guide's CLI-to-MCP table names, for each command, the tool
  # and the actions a reagent calls in its place: every pair is one the
  # catalog serves, and every argument the key-args column backquotes as a
  # bare name is one those actions declare or enumerate. A value it shows
  # in another shape (a flag, an answer's fields) is not an argument.
  test "reagent-guide's CLI-to-MCP table names only operations the catalog serves" do
    rows =
      guide_table("#### CLI → MCP Tool Reference", Path.join(@repo_root, "reagent-guide.md"))

    for [cli, tool, actions, args] <- rows do
      [tool] = backquoted(tool)
      operations = operations(tool)
      named = backquoted(actions)
      assert named != [], "reagent-guide.md's row for #{cli} names no action"

      for action <- named do
        assert Map.has_key?(operations, action),
               "reagent-guide.md maps #{cli} to #{tool}.#{action}, which the catalog does " <>
                 "not serve; #{tool} declares #{inspect(Enum.sort(Map.keys(operations)))}"
      end

      known =
        for action <- named,
            %Prima.Operation{args: declared} <- [Map.fetch!(operations, action)],
            arg <- declared,
            name <- [arg.name | arg.enum || []],
            do: name

      [asked | _returned] = String.split(args, "→")

      for name <- backquoted(asked), name =~ ~r/^[a-z_]+$/ do
        assert name in known,
               "reagent-guide.md names `#{name}` for #{cli} " <>
                 "(#{tool}.#{Enum.join(named, "/")}), which declares none such"
      end
    end
  end

  # A feed's press is an external operation and nothing narrower: the CLI
  # and the API reach it as any external operation, never from a chain, and
  # the integration guide's press row says who reaches it.
  test "a feed's press is an external operation" do
    %Prima.Operation{planes: planes} = Map.fetch!(operations("feed"), "press")

    assert planes == [:external],
           "feed.press declares the planes #{inspect(planes)}; the guides say it is external " <>
             "only, so either declare it so or say in both guides who reaches it"

    press =
      for [action | _] = row <- guide_table("### Feeds (`feed` tool)"),
          backquoted(action) == ["press"],
          do: row

    assert [row] = press, "integration-guide.md's feed table has no single `press` row"

    assert List.last(row) =~ "the CLI and the API reach it",
           "integration-guide.md's `press` row does not say the CLI and the API reach it"
  end

  # The bridge forwards a canvas's `open` while the canvas is shown and
  # live, with no input of the person's: neither the canvas skill, the
  # guides nor the SDK say it waits on one or comes from a click; and no
  # text of the canvas's rules says a canvas runs only while shown, since a
  # hidden canvas's script runs on and only its reads and acts stop.
  test "no text says a canvas's open waits on the person's input" do
    claims = [
      "within moments of the person's own input",
      "click or key in the page",
      "click handler",
      "click or key press of theirs",
      "person's click or key",
      "person's press of a",
      "person's presses of",
      "person's own press",
      "runs only while"
    ]

    skill = "seed/aqua/scrolls/cyfr/skills/canvas/SKILL.md"

    for file <- [
          skill,
          "tincture-guide.md",
          "integration-guide.md",
          "apps/cyfr/assets/js/sdk/client.js"
        ] do
      # Read as prose: line breaks, and a comment's leading `*`, are spaces.
      text =
        Path.join(@repo_root, file)
        |> SourceTree.read()
        |> String.replace(~r/[ \t]*\n[ \t]*(\*[ \t]+)?/, " ")

      for claim <- claims,
          do: refute(text =~ claim, "#{file} says a canvas's open comes from \"#{claim}\"")
    end

    rules =
      Path.join(@repo_root, "apps/cyfr/lib/compendium/tincture/rules.ex")
      |> SourceTree.read()
      |> String.replace(~r/[ \t]*\n[ \t]*(#[ \t]+)?/, " ")

    refute rules =~ ~r/runs only while/, "the canvas's rules say a canvas runs only while shown"

    assert rules =~ "an `@import`, which `style-src` bounds",
           "the canvas page policy's documentation does not say style-src bounds @import"
  end

  # No grant, profile, consent ceremony, registration step,
  # `tincture.connect` or public tincture stands, so no word a person, a
  # builder or Aqua reads says one does: the guides, Aqua's scrolls, the
  # templates a new tincture copies, the SDK, what the pages say, every
  # command of the command line and its generated catalog, and what every
  # tool declares, as `tools/list` hands it to Aqua and every MCP client.
  test "no shipped word says a grant, a public tincture or a connect list stands" do
    claims = [
      "tincture.connect",
      "consent_required",
      "public tincture",
      "makes a tincture public",
      "tool you granted",
      "may grant to what",
      "grant a webhook runs under",
      "and no grant",
      "the tincture's grant",
      "person's grant of",
      "person granted",
      "asks for consent",
      "declares more asks again",
      "asks nothing again",
      "disclosed to it at attach",
      "holds no authority",
      "Closing the card refuses",
      "Using what was granted",
      "reagents run at once",
      "each runs at once",
      "grant to their own reagents",
      "bind the profile",
      "Register or pull it",
      "no API key can",
      "failed `asked`",
      "reason `asked`"
    ]

    guides =
      ["README.md" | SourceTree.files!(Path.join(@repo_root, "*-guide.md"))] ++
        SourceTree.files!(Path.join(@repo_root, "seed/aqua/scrolls/cyfr/skills/*/SKILL.md"))

    files =
      Enum.map(guides, &Path.relative_to(&1, @repo_root)) ++
        [
          "apps/cyfr/lib/compendium/scaffold.ex",
          "apps/cyfr/assets/js/sdk/client.js",
          "apps/cyfr/assets/js/sdk/wire.js",
          "apps/cyfr/lib/prism_web/live/vault_live.ex",
          "apps/cyfr/lib/prism_web/live/api_keys_live.ex",
          "apps/sanctum/lib/sanctum/providers/key.ex",
          "apps/codex/internal/prompt/form.go",
          "apps/codex/internal/ops/catalog_gen.go",
          "apps/cyfr/lib/opus/schedules/provider.ex",
          "apps/sanctum/lib/sanctum/webhook.ex",
          "apps/prima/lib/prima/tincture_wire.ex",
          "apps/cyfr/lib/aqua/providers/browser.ex",
          "apps/sanctum/lib/sanctum/call_log.ex",
          "apps/cyfr/lib/prism_web/display_helpers.ex"
        ]

    commands =
      for path <- SourceTree.files!(Path.join(@repo_root, "apps/codex/cmd/*.go")),
          not String.ends_with?(path, "_test.go"),
          do: Path.relative_to(path, @repo_root)

    assert length(guides) > 10, "the scrolls' glob read #{length(guides)} files"

    assert "apps/codex/cmd/schedule.go" in commands,
           "the commands' glob read #{inspect(commands)}"

    # Read as prose: line breaks, and a comment's leader, are spaces.
    read =
      for file <- files ++ commands,
          do:
            {file,
             Path.join(@repo_root, file)
             |> SourceTree.read()
             |> String.replace(~r/[ \t]*\n[ \t]*((\*|#|\/\/)[ \t]+)?/, " ")}

    declared =
      for provider <- Sanctum.Catalog.configured_providers(),
          tool <- provider.tools(),
          do: {"the #{tool.name} tool's declaration", tool |> declared_words() |> Enum.join(" ")}

    assert Enum.any?(declared, fn {_tool, words} -> words =~ "Keys shared between people" end),
           "the declarations read hold no tool's description"

    said =
      for {where, text} <- read ++ declared,
          claim <- claims,
          String.contains?(text, claim),
          do: {where, claim}

    assert said == [], "these still say what no longer stands: #{inspect(said)}"
  end

  # The words a tool declares: its description and title, each action's
  # description and its words (title, sentence, labels), and each
  # argument's description, nested ones included.
  defp declared_words(%_{} = struct), do: struct |> Map.from_struct() |> declared_words()

  defp declared_words(map) when is_map(map) do
    Enum.flat_map(map, fn
      {key, text} when key in [:description, :title, :sentence] and is_binary(text) -> [text]
      {:labels, labels} when is_list(labels) -> Enum.map(labels, &elem(&1, 1))
      {:input_schema, _derived} -> []
      {_key, value} -> declared_words(value)
    end)
  end

  defp declared_words(list) when is_list(list), do: Enum.flat_map(list, &declared_words/1)

  defp declared_words(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> declared_words()

  defp declared_words(_other), do: []

  # ==========================================================================
  # integration-guide's typed-errors table and the paragraph under it
  #
  # The typed errors are the consent signals, `Prima.ConsentSignal`'s tags,
  # each with the payload `Prima.ConsentSignal.data/1` carries for it: a fresh
  # confirmation's `confirmation_required` alone, since no run waits on a
  # grant. The table names each once with those keys; the paragraph under
  # it names each tag's MCP code and the HTTP status
  # `confirmation_required` answers.
  # ==========================================================================

  # The keys `Prima.ConsentSignal.data/1` carries in `tag`'s payload, sorted,
  # read from a payload that names a field beyond them, so a key the wire
  # drops cannot stand in for one it carries.
  defp consent_payload_keys(tag) do
    payload = %{
      id: "cnf_drift",
      operation: "vault.create",
      expires_at: "2026-12-11T00:00:00Z",
      unread: "dropped"
    }

    %{"payload" => carried} =
      Prima.ConsentSignal.data({String.to_existing_atom(tag), payload})

    carried |> Map.keys() |> Enum.sort()
  end

  test "the guide's typed-errors table is the consent signals, each with its payload" do
    tags = Enum.map(Prima.ConsentSignal.tags(), &Atom.to_string/1)
    assert tags == ["confirmation_required"]

    documented =
      for [error, payload | _] <- guide_table("### Typed errors") do
        [tag] = backquoted(error)
        [keys] = backquoted(payload)
        {tag, keys |> String.trim_leading("{") |> String.trim_trailing("}") |> split_keys()}
      end

    assert Enum.sort(Enum.map(documented, &elem(&1, 0))) == Enum.sort(tags),
           "integration-guide.md's typed errors #{inspect(Enum.map(documented, &elem(&1, 0)))} " <>
             "are not the consent signals #{inspect(tags)}, each once"

    for {tag, keys} <- documented do
      assert Enum.sort(keys) == consent_payload_keys(tag),
             "integration-guide.md documents #{tag}'s payload as #{inspect(keys)}; " <>
               "Prima.ConsentSignal carries #{inspect(consent_payload_keys(tag))}"
    end

    [_, section] =
      Regex.run(
        ~r/^### Typed errors\n(.*?)(?=^### )/ms,
        SourceTree.read(@integration_guide)
      )

    [paragraph] =
      Regex.run(~r/^On the MCP wire it arrives .*$/m, section) ||
        flunk("the typed errors have no paragraph naming their MCP codes")

    pairs = Regex.scan(~r/`(-335\d\d)` \(`(\w+)`\)/, paragraph, capture: :all_but_first)

    assert Enum.sort(for [_code, tag] <- pairs, do: tag) == Enum.sort(tags),
           "the paragraph names the codes of #{inspect(for [_code, tag] <- pairs, do: tag)}, " <>
             "not of every consent signal once"

    for [code, tag] <- pairs do
      assert Prima.MCP.Message.error_code(String.to_existing_atom(tag)) == String.to_integer(code),
             "the paragraph gives #{tag} the code #{code}, which Prima.MCP.Message does not"
    end

    [_, status] =
      Regex.run(~r/`confirmation_required` at `(\d{3}) /, paragraph) ||
        flunk("the paragraph names no HTTP status for confirmation_required")

    assert String.to_integer(status) == Prima.Refusal.http_status(:confirmation_required),
           "the paragraph's HTTP status for confirmation_required is not Prima.Refusal's"
  end

  defp split_keys(keys), do: keys |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

  # ==========================================================================
  # reagent-guide's host functions and wit/host.wit
  # ==========================================================================

  @host_wit Path.join(@repo_root, "wit/host.wit")

  # The function lines of a WIT text, each trimmed: `name: async func(…);`.
  defp function_lines(text) do
    for [line] <-
          Regex.scan(~r/^\s*(%?[a-z][a-z0-9-]*: (?:async )?func\(.*)$/m, text,
            capture: :all_but_first
          ),
        do: String.trim(line)
  end

  # wit/host.wit's interfaces, each by name to the names of the functions
  # it declares. An interface's body runs to the brace that closes it at
  # the start of a line; the records and variants inside it close indented.
  defp host_interfaces do
    for [name, body] <-
          Regex.scan(~r/^interface ([\w-]+) \{\n(.*?)^\}/ms, SourceTree.read(@host_wit),
            capture: :all_but_first
          ),
        into: %{} do
      functions =
        for line <- function_lines(body),
            do: line |> String.split(":", parts: 2) |> hd() |> String.trim_leading("%")

      {name, functions}
    end
  end

  # The guide's Host Functions show every function of `cyfr:host` as
  # wit/host.wit declares it; a block that declares a package of its own is
  # a reagent's world, not CYFR's.
  test "reagent-guide's host function lines are wit/host.wit's, each shown" do
    guide = SourceTree.read(Path.join(@repo_root, "reagent-guide.md"))

    [_, section] =
      Regex.run(~r/^## Host Functions\n(.*?)(?=^## )/ms, guide) ||
        flunk("reagent-guide.md has no ## Host Functions section")

    shown =
      for [block] <- Regex.scan(~r/^```wit\n(.*?)^```/ms, section, capture: :all_but_first),
          not (block =~ ~r/^package /m),
          line <- function_lines(block),
          do: line

    declared = function_lines(SourceTree.read(@host_wit))

    # Guards against the scan quietly matching nothing.
    assert declared != [], "the scan found no function in wit/host.wit"

    assert shown -- declared == [],
           "reagent-guide.md shows #{inspect(shown -- declared)}, which wit/host.wit " <>
             "does not declare"

    assert declared -- shown == [],
           "reagent-guide.md does not show wit/host.wit's #{inspect(declared -- shown)}"
  end

  # Each `### `cyfr:host/<interface>` — …` heading names an interface
  # wit/host.wit declares, and backquotes only functions it declares.
  test "reagent-guide's host interface headings name only what their interfaces declare" do
    guide = SourceTree.read(Path.join(@repo_root, "reagent-guide.md"))
    interfaces = host_interfaces()

    headings =
      Regex.scan(~r/^### `cyfr:host\/([a-z-]+)` — (.*)$/m, guide, capture: :all_but_first)

    # Guards against the scan quietly matching nothing.
    assert Enum.any?(headings, fn [_interface, rest] -> backquoted(rest) != [] end)

    for [interface, rest] <- headings do
      assert Map.has_key?(interfaces, interface),
             "reagent-guide.md heads cyfr:host/#{interface}, which wit/host.wit does not declare"

      for function <- backquoted(rest) do
        assert function in interfaces[interface],
               "reagent-guide.md heads cyfr:host/#{interface} with #{function}, which it " <>
                 "does not declare"
      end
    end
  end

  # ==========================================================================
  # The tincture lists: tincture-guide.md and the artisan scroll, from the
  # frame's rules and the wire
  #
  # Each list is a block between `<!-- tincture:NAME -->` and
  # `<!-- /tincture:NAME -->`, written as `tincture_list/1` renders it from
  # `Compendium`'s tincture rules and `Prima.TinctureWire`. A block that
  # differs fails with the rendering to paste, so a list the rules grow
  # reaches the guide and the scroll before any reader meets a stale one.
  # ==========================================================================

  @tincture_list_files ["tincture-guide.md", "seed/aqua/scrolls/cyfr/skills/artisan/SKILL.md"]
  @tincture_lists ~w(served-types frame-capabilities templates declaration wire-routes sdk canvas)

  # The SDK's call for each request kind and for the stream connection,
  # and the arguments of each shell verb: the JavaScript names of what the
  # wire names.
  @sdk_requests %{
    invoke: {"invoke", "ref, function, args"},
    action: {"action", "name, args"}
  }
  @sdk_stream {"stream", "name, subject, onEvent"}
  # The stream connection's own messages beside its subscriptions, each
  # the SDK's call of the same name.
  @sdk_connection [{"put", "key, value, {base, send}"}, {"tell", "value"}]
  @sdk_verb_args %{
    open: "ref, subject",
    title: "title",
    credential: "name",
    prefs: "document",
    settings: "page, ref",
    request: "operation, args",
    show: "file",
    card: "acts"
  }

  defp tincture_list("served-types") do
    rows =
      for {extension, type} <- Enum.sort(Compendium.tincture_served_types()),
          do: "| `#{extension}` | `#{type}` |"

    ["| Extension | Served as |", "|---|---|" | rows]
  end

  defp tincture_list("frame-capabilities") do
    # What a capability adds beside the tokens every frame carries.
    {:ok, always} = Compendium.tincture_sandbox_tokens([])

    rows =
      for capability <- Compendium.Tincture.Rules.frame_capabilities() do
        {:ok, tokens} = Compendium.tincture_sandbox_tokens([capability])
        sandbox = tokens -- always
        {:ok, allow} = Compendium.tincture_allow_attribute([capability])

        "| `#{capability}` | #{code_or_none(Enum.join(sandbox, " "))} | #{code_or_none(allow)} |"
      end

    ["| Capability | `sandbox` adds | `allow` adds |", "|---|---|---|" | rows]
  end

  defp tincture_list("templates") do
    rows =
      for %{name: name, build: build, entry: entry} <- Compendium.tincture_templates(),
          do: "| `#{name}` | #{code_or_none(build || "")} | `#{entry}` |"

    ["| Template | Build | Entry |", "|---|---|---|" | rows]
  end

  defp tincture_list("declaration") do
    keys = fn struct -> struct |> Map.from_struct() |> Map.keys() |> Enum.sort() end
    list = fn names -> Enum.map_join(names, ", ", &"`#{&1}`") end

    pixels_from..pixels_to//_ = Prima.Manifest.Tincture.size_pixels()
    parts_from..parts_to//_ = Prima.Manifest.Tincture.aspect_parts()
    bounds = Prima.Manifest.Tincture.desktop_bounds()
    string_from..string_to//_ = bounds.string_max
    values_from..values_to//_ = bounds.enum_values

    [
      "| Block | Keys |",
      "|---|---|",
      "| `frame` | #{list.(keys.(%Prima.Manifest.Tincture.Frame{}))} |",
      "| `frame.size` | #{list.(Enum.sort(Prima.Manifest.Tincture.size_keys()))}: `min` and " <>
        "`preferred` each `w` and `h`, #{pixels_from} to #{pixels_to} CSS pixels; `aspect` " <>
        "`w` and `h`, whole numbers #{parts_from} to #{parts_to}; `tile` one of " <>
        "#{list.(Prima.Manifest.Tincture.tiles())} |",
      "| `streams[]` | #{list.(keys.(%Prima.Manifest.Tincture.Stream{name: ""}))} |",
      "| `actions[]` | an operation name, `tool.action` |",
      "| `subjects[]` | one of #{list.(Prima.Manifest.Tincture.subject_kinds())} |",
      "| `canvas` | #{list.(keys.(%Prima.Manifest.Tincture.Desktop{}))}, each optional |",
      "| `canvas.data[]`, `canvas.feeds[]` | at most #{bounds.names} each: a stream's name, " <>
        "a feed's name |",
      "| `canvas.prefs` | `canvas`, `widgets`: at most #{bounds.widgets} widgets, each section " <>
        "at most #{bounds.fields} `fields` of #{list.(Prima.Manifest.Tincture.field_types())}; " <>
        "`string` `max` #{string_from} to #{string_to}; `enum` #{values_from} to #{values_to} " <>
        "`values`; never a widget field #{list.(Prima.Manifest.Tincture.widget_fixed_fields())} |",
      "| `canvas.chrome` | a relative path to a `.css` file in the version |",
      "| `canvas.params` | a shape, as a stream's shape is written: what the canvas reads of " <>
        "a card's `params` |",
      "| `canvas.acts[]` | one of #{list.(Prima.Manifest.Tincture.card_acts())}, each once |",
      "| `canvas.playground` | where the thread's playground window first opens: #{list.(~w(x y w h))} " <>
        "in hundredths of a percent, as a layout window's; it grants nothing |"
    ]
  end

  defp tincture_list("wire-routes") do
    rows =
      for kind <- Prima.TinctureWire.kinds(),
          do: "| `#{kind}` | `POST #{Prima.TinctureWire.route(kind)}` |"

    connection =
      "| the stream connection | `GET #{Prima.TinctureWire.socket_path()}`, a WebSocket |"

    ["| Request | Route |", "|---|---|" | rows ++ [connection]]
  end

  defp tincture_list("sdk") do
    requests =
      for kind <- Prima.TinctureWire.kinds() do
        {name, args} = Map.fetch!(@sdk_requests, kind)
        "| `cyfr.#{name}(#{args})` | `POST #{Prima.TinctureWire.route(kind)}` |"
      end

    {name, args} = @sdk_stream

    stream =
      "| `cyfr.#{name}(#{args})` | the stream connection, `GET #{Prima.TinctureWire.socket_path()}` |"

    connection =
      for {name, args} <- @sdk_connection,
          do: "| `cyfr.#{name}(#{args})` | the stream connection, `#{name}` |"

    # Every frame's verbs; a canvas's own are the guide's canvas section's.
    # `key` is no call: the SDK sends it itself on the person's key press,
    # and its row names the press.
    verbs =
      for verb <- Prima.TinctureWire.verbs() -- Prima.TinctureWire.canvas_verbs() do
        call =
          if verb == :key,
            do: "Ctrl+Alt with the left or the right arrow, pressed in the frame",
            else: "`cyfr.#{verb}(#{Map.get(@sdk_verb_args, verb, "")})`"

        "| #{call} | the shell's port, `#{verb}` |"
      end

    ["| Call | Carried by |", "|---|---|" | requests ++ [stream | connection] ++ verbs]
  end

  # A canvas's own calls, and what `installed` carries of each tincture;
  # `failed` and `denied` are the SDK's own reports, never a call. A card's link is opened
  # by the shell's `open`, naming the card instead of a tincture.
  defp tincture_list("canvas") do
    calls =
      for verb <- Prima.TinctureWire.canvas_verbs() -- [:failed, :denied],
          do:
            "| `cyfr.#{verb}(#{Map.fetch!(@sdk_verb_args, verb)})` | the shell's port, `#{verb}` |"

    link = "| `cyfr.openLink(card, revision, url)` | the shell's port, `open` |"

    fields = Enum.map_join(Prima.TinctureWire.installed_keys(), ", ", &"`#{&1}`")

    installed =
      "| `cyfr.on(\"installed\", handler)` | the shell's port, `installed`: each tincture's " <>
        "#{fields} |"

    ["| Call | Carried by |", "|---|---|" | calls ++ [link, installed]]
  end

  defp code_or_none(""), do: "—"
  defp code_or_none(value), do: "`#{value}`"

  defp tincture_block(text, name) do
    case Regex.run(~r/<!-- tincture:#{name} -->\n(.*?)\n<!-- \/tincture:#{name} -->/s, text,
           capture: :all_but_first
         ) do
      [block] -> block
      nil -> nil
    end
  end

  test "the tincture guide's and the artisan scroll's lists are the rules' and the wire's" do
    for file <- @tincture_list_files, name <- @tincture_lists do
      text = SourceTree.read(Path.join(@repo_root, file))
      expected = Enum.join(tincture_list(name), "\n")

      assert tincture_block(text, name) == expected,
             """
             #{file}'s #{name} list is not the rules' (or it has no block). It reads:

             <!-- tincture:#{name} -->
             #{expected}
             <!-- /tincture:#{name} -->
             """
    end
  end

  # Each guide says one of CYFR's words first in the paragraph that holds
  # the word's plain sentence, the one `Prima.Glossary` holds, word for
  # word. A use is prose: a paragraph, a list item or a table row, with
  # fenced code, inline code, link targets and comments taken out, so a
  # name in code (`cyfr:canvas`, a file tree) is none. The Compendium is a
  # name, so only its capitalised spelling is a use.
  @glossary_words %{
    reagent: ~r/\breagents?\b/i,
    tincture: ~r/\btinctures?\b/i,
    canvas: ~r/\bcanvas(es)?\b/i,
    scroll: ~r/\bscrolls?\b/i,
    compendium: ~r/\bCompendium\b/
  }

  # Words the guides also use in other senses (a vault entry, a log entry,
  # a tincture's entry page), so a use of them is no sign of the glossary's
  # word: their sentences go with the Compendium's, in its paragraph.
  @glossary_beside %{compendium: [:entry, :reference]}

  defp glossary_guides do
    [
      "README.md"
      | Enum.map(SourceTree.files!(Path.join(@repo_root, "*-guide.md")), &Path.basename/1)
    ]
    |> Enum.sort()
  end

  test "each guide says its words first where it says their glossary sentences" do
    unsaid =
      for file <- glossary_guides(),
          paragraphs = file |> then(&SourceTree.read(Path.join(@repo_root, &1))) |> paragraphs(),
          {word, use} <- @glossary_words,
          first = Enum.find(paragraphs, &Regex.match?(use, prose(&1))),
          first != nil,
          said <- [word | Map.get(@glossary_beside, word, [])],
          not String.contains?(first, Prima.Glossary.sentence(said)),
          do: {file, said}

    assert unsaid == [],
           "each of these guides lacks the named sentence in the paragraph that first says " <>
             "its word: #{inspect(unsaid)}"
  end

  # A guide's paragraphs, each one line: its prose split at blank lines,
  # headings and HTML lines, a list item or a table row each its own, and
  # fenced code and comments taken out.
  defp paragraphs(text) do
    lines =
      text
      |> String.replace(~r/```.*?```/s, "")
      |> String.replace(~r/<!--.*?-->/s, "")
      |> String.split("\n")

    {done, open} =
      Enum.reduce(lines, {[], []}, fn line, {done, open} ->
        stripped = String.trim(line)

        cond do
          stripped == "" or String.starts_with?(stripped, ["#", "<"]) ->
            {close(done, open), []}

          String.starts_with?(stripped, "|") ->
            {[stripped | close(done, open)], []}

          Regex.match?(~r/^\s*([-*]|\d+\.)\s/, line) ->
            {close(done, open), [stripped]}

          true ->
            {done, [stripped | open]}
        end
      end)

    done |> close(open) |> Enum.reverse()
  end

  defp close(done, []), do: done
  defp close(done, open), do: [open |> Enum.reverse() |> Enum.join(" ") | done]

  defp prose(paragraph) do
    paragraph
    |> String.replace(~r/`[^`]*`/, "")
    |> String.replace(~r/\]\([^)]*\)/, "]")
  end

  test "the SDK's calls are the wire's request kinds and shell verbs" do
    client = SourceTree.read(Path.join(@repo_root, "apps/cyfr/assets/js/sdk/client.js"))
    [_, api] = Regex.run(~r/const api = \{(.*?)\n  \}\n/s, client)

    methods =
      ~r/^    ([a-z]+)\(/m
      |> Regex.scan(api, capture: :all_but_first)
      |> List.flatten()
      |> Enum.sort()

    # `failed` is the SDK's own report of a page that fails before it is
    # ready, `denied` its own report of a canvas's denied stream, and `key`
    # its own forward of the person's key press, none of them a call; `on` hears what the shell sends a canvas; `links` finds a text's
    # links for the page to draw, sending nothing; `put` and `tell` are the
    # stream connection's own messages beside its subscriptions.
    wire =
      Enum.map(Prima.TinctureWire.kinds(), &elem(Map.fetch!(@sdk_requests, &1), 0)) ++
        [elem(@sdk_stream, 0)] ++
        Enum.map(Prima.TinctureWire.verbs() -- [:failed, :key, :denied], &Atom.to_string/1) ++
        ["on", "links"] ++ Enum.map(@sdk_connection, &elem(&1, 0))

    assert methods == Enum.sort(wire),
           "the SDK's calls #{inspect(methods)} are not the wire's #{inspect(Enum.sort(wire))}"
  end

  # A layout is published only through the layout tool: `layout.edit`
  # (`Compendium.Providers.Layout`) is `Arca.Layouts.publish/4`'s one
  # caller, and the canvas and the fallback only read the layout.
  # The tincture guide names that tool as how a layout is published, and
  # the writers the code admits.
  test "a layout is published only through the layout tool" do
    publisher = "apps/cyfr/lib/compendium/providers/layout.ex"

    callers =
      for path <- Path.wildcard(Path.join(@repo_root, "apps/*/lib/**/*.ex")),
          SourceTree.read(path) =~
            ~r/\bLayouts\.publish\b|alias Arca\.Layouts,\s*as:|import Arca\.Layouts\b/,
          do: Path.relative_to(path, @repo_root)

    assert callers == [publisher],
           "Arca.Layouts.publish is reached from #{inspect(callers)}, not from #{publisher} " <>
             "alone: publish a layout only through the layout tool's edit"

    guide = SourceTree.read(Path.join(@repo_root, "tincture-guide.md"))

    [paragraph] =
      Regex.run(~r/^The person's \*\*layout\*\* .*$/m, guide) ||
        flunk("tincture-guide.md has no paragraph beginning \"The person's **layout**\"")

    assert paragraph =~ "A layout is published only through the `layout` tool's `edit`",
           "tincture-guide.md's layout paragraph does not say a layout is published only " <>
             "through the `layout` tool's `edit`"

    # Who reaches the tool: the CLI, the API and a glass paired with the
    # person from outside, and the assistant from a run. No tincture
    # declares it, a manifest of any kind but an agent's may not name it,
    # and the shipped soul is offered it.
    %Prima.Operation{planes: planes} = Map.fetch!(operations("layout"), "edit")

    assert :external in planes and :in_chain in planes,
           "layout.edit declares the planes #{inspect(planes)}; the guide names callers from " <>
             "outside and from a run, so say in it who reaches the tool"

    manifest = %{"tincture" => %{"frame" => %{}, "actions" => ["layout.edit"]}}

    assert {:error, {:invalid_tincture, sentence}} = Compendium.tincture_declaration(manifest),
           "a tincture may declare layout.edit; say so in tincture-guide.md's " <>
             "layout paragraph"

    assert sentence =~ "layout.edit"

    # A manifest's kind is its blocks' (`Prima.Manifest.kind/1`): a
    # reagent's has neither a tincture block nor an agent block.
    not_agents = [reagent: %{}, tincture: %{"tincture" => %{}}]

    for {kind, blocks} <- not_agents do
      assert Prima.Manifest.Caps.validate(
               Map.put(blocks, "caps", %{"tools" => ["layout.edit"]}),
               &Arca.Storage.valid_guest_path?/1
             ) == {:error, {:invalid_caps, {:agent_only_tool, "layout.edit"}}},
             "a #{kind}'s caps may name layout.edit; say so in tincture-guide.md's " <>
               "layout paragraph"
    end

    assert :ok =
             Prima.Manifest.Caps.validate(
               %{"agent" => %{}, "caps" => %{"tools" => ["layout.edit"]}},
               &Arca.Storage.valid_guest_path?/1
             )

    # A schedule's writes are an agent's alone too, as the tincture guide's
    # refused actions and the reagent guide's `caps.tools` row say.
    for tool <- ["schedule.create", "schedule.update"] do
      manifest = %{"tincture" => %{"frame" => %{}, "actions" => [tool]}}

      assert {:error, {:invalid_tincture, sentence}} = Compendium.tincture_declaration(manifest),
             "a tincture may declare #{tool}; say so in tincture-guide.md's actions"

      assert sentence =~ tool

      for {kind, blocks} <- not_agents do
        assert Prima.Manifest.Caps.validate(
                 Map.put(blocks, "caps", %{"tools" => [tool]}),
                 &Arca.Storage.valid_guest_path?/1
               ) == {:error, {:invalid_caps, {:agent_only_tool, tool}}},
               "a #{kind}'s caps may name #{tool}; say so in reagent-guide.md"
      end

      assert :ok =
               Prima.Manifest.Caps.validate(
                 %{"agent" => %{}, "caps" => %{"tools" => [tool]}},
                 &Arca.Storage.valid_guest_path?/1
               )
    end

    # Both guides state the whole agent-only set, from its one list.
    reagent_guide = SourceTree.read(Path.join(@repo_root, "reagent-guide.md"))

    [tools_row] =
      Regex.run(~r/^\| `tools` \|.*$/m, reagent_guide) ||
        flunk("reagent-guide.md has no `tools` row")

    [feed_paragraph] =
      Regex.run(~r/^\*\*Binding a feed\.\*\*.*$/m, reagent_guide) ||
        flunk("reagent-guide.md has no paragraph beginning \"**Binding a feed.**\"")

    [refused_actions] =
      Regex.run(~r/^- An action is an operation name.*$/m, guide) ||
        flunk("tincture-guide.md has no line beginning \"- An action is an operation name\"")

    for tool <- Prima.Manifest.Caps.agent_only_tools(),
        {text, where} <- [
          {tools_row, "reagent-guide.md's `tools` row"},
          {feed_paragraph, "reagent-guide.md's feed-binding paragraph"},
          {refused_actions, "tincture-guide.md's actions line"}
        ] do
      assert text =~ "`#{tool}`", "#{where} does not name the agent-only tool #{tool}"
    end

    {:ok, soul} =
      Aqua.Files.Agent.parse(
        "aqua",
        SourceTree.read(Path.join(@repo_root, "seed/aqua/aqua.md"))
      )

    assert "layout.edit" in soul.tools,
           "the shipped soul is offered #{inspect(soul.tools)}; tincture-guide.md's layout " <>
             "paragraph says it is offered layout.edit"

    for writer <- [
          "The CLI, the API and a device paired with the person call it for the person",
          "the assistant: the shipped Aqua is offered it",
          "No tincture declares `layout.edit`"
        ] do
      assert paragraph =~ writer,
             "tincture-guide.md's layout paragraph does not say #{inspect(writer)}"
    end
  end

  # A layout is one fenced document per person per athanor: its key names
  # the person alone, and the athanor is the document's own.
  test "the tincture guide says a person has one layout in each athanor" do
    assert Arca.Layouts.key("usr_1") == "layouts/usr_1",
           "a layout's document key names more than the person; say in tincture-guide.md's " <>
             "layout paragraph how many layouts a person has"

    [paragraph] =
      Regex.run(~r/^The person's \*\*layout\*\* .*$/m, tincture_guide()) ||
        flunk("tincture-guide.md has no paragraph beginning \"The person's **layout**\"")

    assert paragraph =~ "A person has one layout in each athanor.",
           "tincture-guide.md's layout paragraph does not say a person has one layout in each " <>
             "athanor"
  end

  defp tincture_guide, do: SourceTree.read(Path.join(@repo_root, "tincture-guide.md"))

  test "the tincture guide states the lockfile, the invoke input, the referrer policy and the log rule" do
    guide = SourceTree.read(Path.join(@repo_root, "tincture-guide.md"))

    assert guide =~ "`#{Compendium.Tincture.Rules.lockfile()}`"
    assert guide =~ "`function` the function's canonical name"
    assert guide =~ "`args` its arguments by name in their JSON form"
    assert guide =~ "Referrer-Policy: no-referrer"
    assert guide =~ ~r/no proxy may log `\/_s\/` paths/i
  end

  # ==========================================================================
  # integration-guide.md and the configuration guide
  #
  # Every variable and setting of the `cyfr` server is the configuration
  # guide's, rendered from the roster. integration-guide.md points at it
  # and lists none of its names in a table of its own: a copied table is
  # one that drifts from the roster.
  # ==========================================================================

  # The configuration guide's names that a table row of `guide` begins
  # with, each once.
  defp repeated_settings(guide, configuration) do
    for line <- String.split(guide, "\n"),
        String.starts_with?(line, "| `"),
        [first | _] = line |> String.trim_leading("|") |> String.split("|"),
        [name] <- Regex.scan(~r/`([A-Z][A-Z0-9_]*)`/, first, capture: :all_but_first),
        MapSet.member?(configuration, name),
        uniq: true,
        do: name
  end

  test "integration-guide.md points at the configuration guide and repeats none of its names" do
    guide = SourceTree.read(@integration_guide)
    configuration = documented_in_guide(SourceTree.read(@configuration_guide))

    assert guide =~ "[configuration-guide.md](configuration-guide.md)",
           "integration-guide.md does not point at configuration-guide.md"

    assert repeated_settings(guide, configuration) == [],
           "integration-guide.md's tables repeat what configuration-guide.md documents: " <>
             inspect(repeated_settings(guide, configuration))

    # A planted row of the server's is caught, and so is one of two names.
    planted = guide <> "\n| `CYFR_HOST` | `localhost` | The host |\n"
    assert repeated_settings(planted, configuration) == ["CYFR_HOST"]

    planted = guide <> "\n| `CYFR_S3_BUCKET` / `CYFR_S3_REGION` | — | For S3 |\n"
    assert repeated_settings(planted, configuration) == ["CYFR_S3_BUCKET", "CYFR_S3_REGION"]
  end

  # ==========================================================================
  # The shipped guides
  #
  # The scaffold tarball's items (scripts/scaffold-tarball.sh) are the
  # guides a project ships, and every guide at the repository's root is
  # one of them; codex's managed list holds the same set (`scaffold.Guides`,
  # under its own test). Every other copy of the list names the same
  # guides: README's documentation table; the workflow's path filters, so a
  # change to a guide runs the suite that reads it; and the vocabulary
  # gate's paths.
  # ==========================================================================

  defp shipped_guides do
    script = SourceTree.read(Path.join(@repo_root, "scripts/scaffold-tarball.sh"))

    [_, items] =
      Regex.run(~r/\nITEMS=\((.*?)\n\)/s, script) ||
        flunk("scaffold-tarball.sh has no ITEMS list")

    items
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim(&1), "#"))
    |> Enum.flat_map(&String.split/1)
    |> Enum.filter(&String.ends_with?(&1, "-guide.md"))
    |> Enum.sort()
  end

  defp readme_section(heading) do
    [_, section] =
      Regex.run(~r/^#{Regex.escape(heading)}\n(.*?)(?=^## )/ms, SourceTree.read(@readme)) ||
        flunk("README.md has no section #{inspect(heading)}")

    section
  end

  defp guide_names(text, pattern),
    do: pattern |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.sort()

  test "every copy of the shipped-guide list names the guides the scaffold ships" do
    shipped = shipped_guides()
    assert "identity-guide.md" in shipped and "devices-guide.md" in shipped

    root =
      @repo_root
      |> Path.join("*-guide.md")
      |> Path.wildcard()
      |> Enum.map(&Path.basename/1)
      |> Enum.sort()

    assert root == shipped,
           "the root guides #{inspect(root)} are not the ones the scaffold ships #{inspect(shipped)}"

    copies = [
      {"README.md's documentation table", readme_section("## Documentation"),
       ~r/^\| \[[^\]]+\]\(([a-z-]+-guide\.md)\)/m}
    ]

    [triggers | _] = String.split(SourceTree.read(@workflow), "\njobs:\n", parts: 2)

    [_, push, pull_request] =
      Regex.run(~r/^  push:\n(.*?)^  pull_request:\n(.*?)^  [a-z_]+:/ms, triggers) ||
        flunk("test.yml has no push and pull_request triggers")

    filters = ~r/^      - '([a-z-]+-guide\.md)'$/m

    copies =
      copies ++
        [
          {"test.yml's push paths", push, filters},
          {"test.yml's pull_request paths", pull_request, filters}
        ]

    for {copy, text, pattern} <- copies do
      assert guide_names(text, pattern) == shipped,
             "#{copy} names #{inspect(guide_names(text, pattern))}, " <>
               "not the guides the scaffold ships #{inspect(shipped)}"
    end

    # The vocabulary gate's two file lists: the retired names' paths, and
    # the guides its storage-diagram check reads.
    vocabulary = SourceTree.read(@vocabulary)

    gate_lists = [
      {"the vocabulary gate's paths", ~r/^paths='([^']+)'$/m},
      {"the vocabulary gate's storage-diagram files",
       ~r/^python3 -I scripts\/ci\/storage-diagrams\.py ([^|]+) \|\| fail=1$/m}
    ]

    for {copy, pattern} <- gate_lists do
      [_, files] =
        Regex.run(pattern, vocabulary) || flunk("scripts/ci/vocabulary.sh has no #{copy}")

      guides =
        files |> String.split() |> Enum.filter(&String.ends_with?(&1, "-guide.md")) |> Enum.sort()

      assert guides == shipped,
             "#{copy} name #{inspect(guides)}, not the guides the scaffold ships #{inspect(shipped)}"
    end
  end

  # ==========================================================================
  # identity-guide.md and devices-guide.md
  #
  # The guides a person reads name the settings that bound what they see
  # and the variables an operator sets for them. Each name is the roster's,
  # a value a guide gives a variable is one the roster accepts, and each
  # default a guide states is the roster's.
  # ==========================================================================

  @people_guides ~w(identity-guide.md devices-guide.md)

  # The spans the guides spell a default in, in seconds. A default spelled
  # any other way fails until it is read here.
  @spelled_spans %{"five minutes" => 300, "one hour" => 3_600}

  defp stated_default(phrase) do
    case Integer.parse(phrase) do
      {seconds, ""} ->
        seconds

      _ ->
        Map.get(@spelled_spans, phrase) ||
          flunk("a guide states a default as #{inspect(phrase)}, which this test does not read")
    end
  end

  test "the identity and devices guides name the roster's settings and variables, with its defaults" do
    entries = Map.new(Roster.entries(), &{&1.key, &1})
    by_variable = Map.new(Roster.entries(), &{&1.variable, &1})
    declared = MapSet.new(Roster.deployment() ++ Roster.variables())

    seen =
      for guide <- @people_guides, reduce: %{keys: 0, variables: MapSet.new(), defaults: 0} do
        seen ->
          text = SourceTree.read(Path.join(@repo_root, guide))

          # Every backquoted snake-case name that is a setting's, and every
          # one spelled like a duration setting: a misspelt key fails.
          keys =
            for [token] <-
                  Regex.scan(~r/`([a-z][a-z0-9]*(?:_[a-z0-9]+)+)`/, text, capture: :all_but_first),
                Map.has_key?(entries, token) or String.ends_with?(token, "_seconds"),
                uniq: true,
                do: token

          for key <- keys do
            assert Map.has_key?(entries, key),
                   "#{guide} names the setting #{key}, which the roster lacks"
          end

          # A variable, with the value a guide gives it when it gives one.
          variables =
            for [name | value] <-
                  Regex.scan(~r/`(CYFR_[A-Z0-9_]+)(?:=([^`]*))?`/, text, capture: :all_but_first),
                do: {name, List.first(value, "")}

          for {name, value} <- variables do
            assert MapSet.member?(declared, name),
                   "#{guide} names #{name}, which the roster lacks"

            if value != "" and Map.has_key?(by_variable, name) do
              assert match?({:ok, _}, by_variable[name].validator.(value)),
                     "#{guide} sets #{name}=#{value}, which the roster refuses"
            end
          end

          defaults =
            Regex.scan(~r/`([a-z][a-z0-9_]*)`(?: \(|, )([a-z0-9 ]+?) by default/, text,
              capture: :all_but_first
            )

          for [key, phrase] <- defaults do
            entry =
              Map.get(entries, key) || flunk("#{guide} states a default for #{key}, no setting")

            assert stated_default(phrase) == entry.default,
                   "#{guide} says #{key} defaults to #{phrase}; " <>
                     "the roster's default is #{inspect(entry.default)}"
          end

          %{
            keys: seen.keys + length(keys),
            variables: MapSet.union(seen.variables, MapSet.new(variables, &elem(&1, 0))),
            defaults: seen.defaults + length(defaults)
          }
      end

    # Guards against the scans quietly matching nothing. The guides name two
    # variables since no CYFR serves accounts: the account service's
    # address (`CYFR_DIRECTORY_URL`) and the browser address's kind
    # (`CYFR_BROWSER`).
    assert seen.keys >= 5 and seen.defaults >= 5, inspect(seen)

    assert MapSet.subset?(MapSet.new(~w(CYFR_DIRECTORY_URL CYFR_BROWSER)), seen.variables),
           inspect(seen)
  end

  # The identity guide's loss table has no owner in code to drift from; it
  # is held as the contract it states: every row says what was lost, what
  # still works and how the person comes back, and the last row is the one
  # loss no recovery answers, which only starting again as a new person does.
  test "the identity guide's loss table keeps its columns and its last row" do
    guide = SourceTree.read(Path.join(@repo_root, "identity-guide.md"))

    [_, section] =
      Regex.run(~r/^## What Each Loss Costs\n(.*?)(?=^## |\z)/ms, guide) ||
        flunk("identity-guide.md has no section What Each Loss Costs")

    [header, _rule | rows] =
      for line <- String.split(section, "\n"),
          String.starts_with?(line, "|"),
          do: line |> String.trim("|") |> String.split("|") |> Enum.map(&String.trim/1)

    assert header == ["You lost", "What still works", "How you come back"]
    assert length(rows) >= 8, "the loss table has #{length(rows)} rows"
    assert Enum.all?(rows, &(length(&1) == 3)), "a loss row does not have three cells"

    [lost, works, back] = List.last(rows)
    assert lost =~ "every recovery code" and lost =~ "every device"
    assert works =~ "Nothing"
    assert back =~ "new person" and back =~ "new name"
  end
end
