# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.SeedContractTest do
  @moduledoc """
  The shipped seed and the registry agree about what a chat may call.

  Two lists describe one surface. The soul names what the model is
  offered (`tools`), which every crew member is offered too, its catalog
  actions by exact `tool.action`; the registry names what a running
  chain can reach at all (`planes`). A name on the soul's list the
  registry cannot serve is dropped silently by `expand_tools/1`, so a
  turn reaches less than its list claims. This pins the two to each
  other and the soul's list itself; the seed ships the soul and no crew
  member.

  Hands (`files`, `storage`, `http`) and the
  `native_search` gate are the loop's own and not MCP actions — they must
  not appear in caps, and are not checked against them here.
  """
  use ExUnit.Case, async: true

  alias Cyfr.Test.Instances

  alias Aqua.Hands

  @seed Path.expand("../../../../seed/aqua", __DIR__)
  @packs_source Path.expand("../../lib/aqua/files/packs.ex", __DIR__)

  # The soul's list as it ships. A tool added or dropped is a change to
  # what every member is offered, made here and in `aqua.md` together.
  @shipped_tools ~w(
    aqua.get aqua.list aqua.share_offer aqua.skill_create aqua.skill_file aqua.skill_get
    aqua.skill_list aqua.skill_pack aqua.skill_update aqua.wait
    browser.click browser.close browser.key browser.open browser.page browser.read
    browser.screenshot browser.status browser.turn_off browser.type
    build.compile build.toolchains
    canvas.catalog canvas.versions canvas.write
    card.put card.read
    crew.ask crew.list
    entry.create entry.inspect entry.list entry.pull entry.search
    execution.logs execution.run
    feed.bind feed.list feed.remove
    files.delete files.edit files.grep files.list files.read files.search files.tree files.write
    http.delete http.get http.head http.links http.metadata http.options http.patch http.post
    http.put http.read
    layout.edit layout.get
    native_search
    notes.forget notes.keep notes.list notes.pin notes.read notes.search
    program.list program.read program.send program.start program.stop program.wait
    schedule.create
    schedule.delete
    schedule.get
    schedule.list
    schedule.pause
    schedule.resume
    schedule.update
    share.list share.offered share.usage
    source.edit source.grep source.read source.tree source.write
    storage.delete storage.list storage.read
    system.status
    thread.events thread.post thread.search
    threads.list threads.page threads.put threads.read threads.search threads.state
    workspace.canvas workspace.list workspace.open workspace.report
  )

  test "the shipped soul leaves the chat out of a share's offer only when its person asks to " <>
         "share with everyone" do
    text = String.replace(soul_body(), ~r/\s+/, " ")

    assert text =~
             "Only when the person asks to share it with everyone, leave the thread out: " <>
               "the offer is then a share with everyone on this CYFR."
  end

  # A scroll Aqua writes is kept at once: the soul promises no Save and
  # no wait for one.
  test "the shipped soul says a scroll it writes is kept at once, with no Save" do
    text = String.replace(soul_body(), ~r/\s+/, " ")

    assert text =~ "a note names you as its keeper, and a scroll you wrote is kept at once."
    refute text =~ "Save as scroll"
    refute text =~ "until the person saves it"
    refute text =~ "which waits the same way"
  end

  # Edit prompt shows the soul's prompt in a box that wraps it to its
  # width: a paragraph or a list item broken into lines would be broken
  # again there, into ragged lines.
  test "the shipped soul's prompt holds each paragraph and list item on one line" do
    broken =
      soul_body()
      |> String.split("\n")
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.filter(fn [above, line] ->
        prose?(above) and line != "" and not String.starts_with?(line, ["#", "|", "- ", "```"])
      end)
      |> Enum.map(&List.last/1)

    assert broken == []
  end

  defp prose?(line), do: line != "" and not String.starts_with?(line, ["#", "|", "```"])

  test "the shipped soul is offered exactly its shipped list" do
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", File.read!(soul_file()))

    assert soul.tools == @shipped_tools
    assert length(soul.tools) == 104
    # The browser's switch is the person's alone: no member is offered it.
    refute "browser.turn_on" in soul.tools
  end

  test "the shipped soul's list names no tool the catalog lacks" do
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", File.read!(soul_file()))

    # Every entry is an exact `tool.action` of a catalogued tool, a hand's
    # among them, or the provider's own search: no glob, nothing a turn
    # would drop from what it offers.
    missing =
      for key <- soul.tools,
          key != "native_search",
          {tool, action} = split(key),
          action not in Aqua.Kinds.actions_of(tool),
          do: key

    assert missing == [], "the soul names tools no catalog serves: #{inspect(missing)}"

    assert Aqua.Offered.resolve(soul.tools, {:ok, true}) |> Map.keys() |> Enum.sort() ==
             soul.tools
  end

  test "every action the seed may call is offered to a turn and reachable in-chain" do
    granted = MapSet.new(granted())

    failures =
      for {file, key} <- seed_keys(),
          {tool, action} = split(key),
          problem <- problems(tool, action, granted),
          do: "#{file}: #{key} #{problem}"

    assert failures == [], Enum.join(failures, "\n")
  end

  test "what a turn is offered names nothing the registry cannot serve" do
    caps = caps()
    granted = granted()

    dropped = caps -- granted
    assert dropped == [], "caps name actions no provider serves: #{inspect(dropped)}"
    assert length(granted) == length(caps)

    # A launch is Aqua's own to run (`Aqua.Launch`), never the in-chain
    # catalog's: the loop hands an `execution.run` to it.
    refused =
      for key <- granted,
          {tool, action} = split(key),
          not Aqua.turn_reachable?(tool, action),
          do: key

    assert refused == [], "caps grant actions a chain cannot reach: #{inspect(refused)}"
  end

  test "what a turn is offered names nothing the seed does not ask for" do
    asked = seed_keys() |> Enum.map(&elem(&1, 1)) |> MapSet.new()
    unasked = Enum.reject(caps(), &MapSet.member?(asked, &1))
    assert unasked == [], "caps grant actions no shipped file names: #{inspect(unasked)}"
  end

  test "the seed ships no crew member: a new athanor's crew is the person's to make" do
    # The person makes each member, under a name they give it; the seed
    # lays none.
    refute File.exists?(Path.join(@seed, Aqua.Files.Path.crew_dirname()))
    assert Enum.map(seed_agents(), & &1.name) == [Aqua.Files.Path.soul_name()]
  end

  test "the shipped soul is offered its crew, and the search gate passes through as written" do
    # The soul hands a job to a crew member with `crew.ask` and reads who
    # there is with `crew.list`; no glob stands in for them. `native_search`
    # is not a tool action and passes through `Aqua.Offered.resolve/2`
    # untouched.
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", File.read!(soul_file()))

    offered = Aqua.Offered.resolve(soul.tools, {:ok, true})
    assert offered["crew.ask"] == "offered" and offered["crew.list"] == "offered"
    assert offered["native_search"] == "offered"
    assert Enum.filter(soul.tools, &String.ends_with?(&1, ".*")) == []
  end

  test "the shipped soul names every browser action, and the person's setting, not its list, decides whether they run" do
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", File.read!(soul_file()))

    family =
      for action <- Aqua.Kinds.actions_of("browser"),
          Sanctum.Catalog.follows_setting?("browser", action),
          do: "browser." <> action

    assert length(family) == 8
    assert family -- soul.tools == []

    on = Aqua.Offered.resolve(soul.tools, {:ok, true})
    off = Aqua.Offered.resolve(soul.tools, {:ok, false})
    assert Map.take(on, family) == Map.new(family, &{&1, "offered"})
    assert Map.take(off, family) == Map.new(family, &{&1, "off"})
    assert Map.drop(on, family) == Map.drop(off, family)

    # The setting's own switch: a turn reads it and turns it off; turning
    # it on reaches no chain, so the soul is offered no such tool.
    assert ~w(browser.status browser.turn_off) -- soul.tools == []
    assert Sanctum.Catalog.chain_reachable?("browser", "turn_off")
    refute Sanctum.Catalog.chain_reachable?("browser", "turn_on")
  end

  # A tool the soul is offered that no shipped prose ever exercises is a
  # line of its list for nothing. Every key of a catalogued MCP
  # action the soul's file offers is named in what Aqua is taught
  # (`taught/0`), or rostered here with the reason it is granted untaught.
  @granted_but_untaught %{
    # An execution's logs, named in CYFR's part as "a run's logs", not by key.
    "execution.logs" => "the check after a change, in CYFR's part"
  }

  test "every offered tool is taught, or rostered as granted untaught" do
    untaught =
      for {name, key} <- seed_tools(),
          mcp_action?(key),
          not Map.has_key?(@granted_but_untaught, key),
          body = taught(),
          not String.contains?(body, key),
          not String.contains?(body, taught_form(key)),
          do: "#{name}: #{key}"

    assert untaught == [], Enum.join(untaught, "\n")

    # The roster is exact: nothing on it is taught.
    assert for(key <- Map.keys(@granted_but_untaught), String.contains?(taught(), key), do: key) ==
             []
  end

  # A pack from a GitHub repository is offered by `aqua.skill_pack`, and
  # the shipped scroll `cyfr:packs` teaches its format, so the soul says
  # nothing more of it. The scroll's words of what a pack is and how large
  # it may be are the code's: the plugin manifests `Aqua.Files.Packs`
  # reads, and the bounds it and `Aqua.Files.PackArchive` hold.
  test "cyfr ships packs, which teaches the offer and the list, the manifests read and the bounds" do
    path = Path.join([@seed, "scrolls", "cyfr", "skills", "packs", "SKILL.md"])
    {:ok, meta, body} = Aqua.Files.Agent.parse_frontmatter(File.read!(path))

    assert meta["name"] == "packs"
    refute soul_body() =~ "skill_pack"

    text = String.replace(body, ~r/\s+/, " ")
    for key <- ~w(aqua.skill_pack aqua.skill_list), do: assert(text =~ key, key)

    [manifests] =
      Regex.run(~r/@manifests \[(.*?)\]/s, File.read!(@packs_source), capture: :all_but_first)

    manifests = ~r/"([^"]+)"/ |> Regex.scan(manifests, capture: :all_but_first) |> List.flatten()
    assert length(manifests) == 3
    for manifest <- manifests, do: assert(text =~ "`#{manifest}`", manifest)

    bounds = Aqua.Files.Packs.bounds()
    archive = Aqua.Files.PackArchive

    for words <- [
          "at most #{thousands(bounds.pack_files)} files, each file at most #{thousands(bounds.file_bytes)} bytes",
          "each path inside it at most #{bounds.path_bytes} bytes",
          "no `#{Aqua.Files.Path.record_name()}` at its top",
          "at most #{mib(archive.max_input())}, #{mib(archive.max_expanded())} unpacked and " <>
            "#{thousands(archive.max_entries())} entries",
          "together hold at most #{thousands(bounds.set_files)} files and #{mib(bounds.set_bytes)}",
          "at most #{bounds.name_bytes} bytes"
        ] do
      assert text =~ words, words
    end
  end

  # A canvas is the soul's own to write: it is offered what a canvas may
  # read and the write, never the browser's activation or the way back,
  # and the scroll it follows ships beside the capability-acquisition one.
  test "the soul is offered a canvas's reads and its write, and ships the scroll" do
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", File.read!(soul_file()))

    assert ~w(canvas.catalog canvas.versions canvas.write) -- soul.tools == []
    refute "canvas.activate" in soul.tools
    refute "canvas.restore" in soul.tools

    skills = Path.join(@seed, "scrolls/cyfr/skills")
    assert "canvas" in File.ls!(skills)
    assert "capability-acquisition" in File.ls!(skills)

    {:ok, meta, body} =
      Aqua.Files.Agent.parse_frontmatter(File.read!(Path.join([skills, "canvas", "SKILL.md"])))

    assert Map.keys(meta) |> Enum.sort() == ["description", "name"]
    assert meta["name"] == "canvas"
    assert is_binary(meta["description"]) and meta["description"] != ""

    for taught <- ["canvas.catalog", "feed.list", "layout.edit"], do: assert(body =~ taught)
  end

  # The soul's list, the canvas scroll and the artisan scroll say one
  # thing: a canvas is written as a page's files, the next version whole,
  # with nobody asked; the artisan scroll teaches no canvas write, and
  # nothing teaches the module, tree or toolkit a canvas no longer has.
  # Aqua's own prompt leaves canvases to the scroll its index lists.
  test "the list, the canvas scroll and the artisan scroll agree on writing a canvas" do
    refute soul_body() =~ ~r/canvas/i

    body = String.replace(canvas_scroll(), ~r/\s+/, " ")
    assert body =~ "Write with `canvas.write` what the person asked for"
    assert body =~ "Each write is the next version, whole"

    artisan = File.read!(Path.join([@seed, "scrolls", "cyfr", "skills", "artisan", "SKILL.md"]))
    refute artisan =~ ~r/canvas\.(write|catalog|versions)/

    for {file, text} <- [{"scrolls/cyfr/skills/canvas/SKILL.md", body}] do
      refute text =~ ~r/\b(module|modules|toolkit|tree|trees|render)\b/i, file
      refute text =~ ~r/\bglass(es)?\b/i, file
      refute text =~ "says yes", file
    end
  end

  # Nothing asks Aqua's leave: every tool a member is offered runs as it
  # is called. So no prose the Aqua tree ships, the soul's or a
  # scroll's, promises a yes, a standing yes or an answer to
  # wait for, or tells a member to propose a call for one. A frame's
  # request to the person (`cyfr.request`) is the person's own prompt and
  # is not this.
  test "no shipped prose promises the person's yes before a call, or proposes a call for one" do
    files =
      [
        soul_file()
        | Prima.Test.SourceTree.files!(
            Path.join([@seed, "scrolls", "cyfr", "skills", "*", "SKILL.md"])
          )
      ]

    assert length(files) > 3

    for file <- files do
      text = file |> File.read!() |> String.replace(~r/\s+/, " ")
      name = Path.relative_to(file, @seed)

      for promise <- [
            ~r/\bpropos(e|es|ed|ing)\b/i,
            ~r/\bsays? yes\b/i,
            ~r/\bperson's yes\b/i,
            ~r/\bevery start of\b/i,
            ~r/\bthe person is asked each time\b/i
          ] do
        refute text =~ promise, "#{name}: #{inspect(promise)}"
      end
    end
  end

  # The scroll's write call names exactly the arguments `canvas.write`
  # declares, its templates the operation's, and the SDK calls it teaches
  # are a canvas page's.
  test "the canvas scroll's call and SDK are the tool's and the page's" do
    body = canvas_scroll()

    [call] =
      Regex.run(~r/canvas\(action: "write", ([^)]*)\)/, body, capture: :all_but_first)

    named = ~r/(\w+): / |> Regex.scan(call, capture: :all_but_first) |> List.flatten()
    {:ok, {_provider, tool}} = Sanctum.Catalog.lookup("canvas")
    write = Enum.find(tool.operations, &(&1.action == "write"))

    assert Enum.sort(named) == Enum.sort(Enum.map(write.args, & &1.name))
    assert Enum.find(write.args, &(&1.name == "template")).enum == ~w(vanilla react)
    for template <- ~w(vanilla react), do: assert(body =~ "`#{template}`")

    for call <- ~w(cyfr.stream cyfr.on cyfr.open cyfr.ready),
        do: assert(body =~ "`#{call}(", call)

    # Every stream a canvas may read (one that declares a shape) is named.
    for %Prima.Provider.Stream{shape: shape, name: name} <- Sanctum.Catalog.streams(),
        not is_nil(shape),
        do: assert(body =~ "`#{name}`", name)
  end

  # `canvas.write` answers a reference pinned to the version it wrote, and
  # the layout refuses a pinned reference, so the scroll's step that names
  # a canvas in the layout names it without its version.
  test "the canvas scroll adds a written canvas to the layout by its versionless reference" do
    body = canvas_scroll()
    [step] = Regex.run(~r/^4\. .*?(?=\n\n)/ms, body)

    assert step =~ "layout.edit"
    assert step =~ "pinned"

    # The step's own example: the daily thread's canvas it names is the
    # write's pinned reference with the version dropped, and the layout
    # takes it, where it refuses the pinned one.
    [pinned] = Regex.run(~r/`(t:[^`]+:[0-9][^`]*)`/, step, capture: :all_but_first)
    [entry] = Regex.run(~r/`(\{"daily".*?\})`/, step, capture: :all_but_first)
    entry = Jason.decode!(entry)

    assert {:ok, %Prima.EntryRef{version: version} = parsed} =
             Prima.EntryRef.parse(pinned)

    assert is_binary(version)
    assert entry["daily"] == Prima.EntryRef.to_string(%{parsed | version: nil})

    default = Prima.Layout.to_json(Prima.Layout.default())
    layout = &Prima.Layout.validate(Map.merge(default, &1))
    assert {:ok, _} = layout.(entry)
    assert {:error, _} = layout.(%{entry | "daily" => pinned})
  end

  # An error the page does not catch before its ready puts the standard
  # canvas in its place, so the scroll's example catches a refused open,
  # calls ready once after it, and draws what a stream carries as text.
  test "the canvas scroll's example catches a refused stream, is ready once, and draws text" do
    [example] = Regex.run(~r/```js\n(.*?)```/s, canvas_scroll(), capture: :all_but_first)
    [stream] = Regex.run(~r/cyfr\s*\.stream\("runs\.changes".*/s, example)

    assert stream =~ ".catch("
    assert [_one] = Regex.scan(~r/cyfr\.ready\(\)/, example)
    assert stream =~ ".finally(() => cyfr.ready())"
    assert example =~ "textContent"
    refute example =~ "innerHTML"
  end

  defp canvas_scroll do
    {:ok, _meta, body} =
      Aqua.Files.Agent.parse_frontmatter(
        File.read!(Path.join([@seed, "scrolls", "cyfr", "skills", "canvas", "SKILL.md"]))
      )

    body
  end

  # A feed is the person's: the soul is offered the list and the binding
  # and removal of one, and no press. Listing is a read, which runs beside
  # other reads; binding is external in kind, and runs alone
  # (`Aqua.Loop.Policy.overlap/1`).
  test "the soul is offered the feeds' list, binding and removal, and no press" do
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", File.read!(soul_file()))

    assert ~w(feed.bind feed.list feed.remove) -- soul.tools == []
    refute "feed.press" in soul.tools
    assert Aqua.Kinds.kind_for("feed", "list") == :read
    assert Aqua.Kinds.kind_for("feed", "bind") == :external

    # What a turn is offered names each exactly, which is the only way it
    # reaches a feed write.
    assert ~w(feed.bind feed.list feed.remove) -- granted() == []

    # The canvas scroll teaches each, and that a feed bound runs on its own.
    for key <- ~w(feed.bind feed.list feed.remove), do: assert(canvas_scroll() =~ key)
  end

  # The layout is the person's arrangement: the soul is offered its read
  # and its edit. The layout's write is an agent's alone and only by its
  # exact name, so the soul's list names both.
  test "the soul is offered the layout's read and edit" do
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", File.read!(soul_file()))

    assert ~w(layout.edit layout.get) -- soul.tools == []
    assert ~w(layout.edit layout.get) -- granted() == []

    # The canvas scroll teaches both: the read, then the edit that adds a
    # canvas from the revision it answered.
    body = canvas_scroll()
    assert body =~ ~s|layout(action: "get")| and body =~ "layout.edit"
  end

  # ---------------------------------------------------------------------------

  defp problems(tool, action, granted) do
    key = "#{tool}.#{action}"

    [
      if(not MapSet.member?(granted, key), do: "is not offered to a turn"),
      if(
        match?({:ok, _}, Sanctum.Catalog.get_tool(tool)) and
          not Aqua.turn_reachable?(tool, action),
        do: "is not reachable from a chain"
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp granted do
    caps() |> Sanctum.Authority.Manifest.expand_tools()
  end

  # What a turn of the shipped soul is offered: the catalog actions of
  # Aqua's own list as written, its outside entries (`server:tool`) aside,
  # under which every crew member's turn runs too. Its brains add no tools.
  defp caps do
    {:ok, soul} = Aqua.Files.Agent.parse("aqua", File.read!(Path.join(@seed, "aqua.md")))

    soul.tools
    |> Enum.reject(&String.contains?(&1, ":"))
    |> Enum.uniq()
    # The provider's own search is a tool by its name, no catalog action.
    |> Enum.reject(&(&1 == "native_search"))
    |> Enum.reject(fn key -> key |> split() |> elem(0) |> Hands.hand?() end)
  end

  # Each shipped agent as its file is written: the soul alone, since the
  # seed ships no crew member.
  defp seed_agents do
    {:ok, soul} =
      Aqua.Files.Agent.parse(Aqua.Files.Path.soul_name(), File.read!(soul_file()))

    [soul]
  end

  # Every `tool.action` key a shipped file holds that names an MCP action:
  # not the search gate, not a tool the loop serves itself.
  defp seed_keys do
    for {name, key} <- seed_tools(), mcp_action?(key), do: {name, key}
  end

  # Every entry of every shipped file's list.
  defp seed_tools do
    for agent <- seed_agents(), key <- agent.tools, do: {agent.name, key}
  end

  defp soul_file, do: Path.join(@seed, "aqua.md")

  # A bound as the scroll writes it: a count with its thousands, and bytes
  # in whole MiB.
  defp thousands(n),
    do: n |> Integer.to_string() |> String.replace(~r/\B(?=(\d{3})+$)/, ",")

  defp mib(bytes) do
    assert rem(bytes, 1024 * 1024) == 0
    "#{div(bytes, 1024 * 1024)} MiB"
  end

  defp soul_body do
    {:ok, _meta, body} = Aqua.Files.Agent.parse_frontmatter(File.read!(soul_file()))
    body
  end

  # What Aqua is taught: its file's body, which opens its prompt, CYFR's
  # part that follows it on every brain (`Aqua.Prompt.briefing/6`), and
  # each shipped scroll, which the prompt's scroll index lists and Aqua
  # reads before doing what it describes.
  defp taught do
    scrolls =
      for path <-
            Prima.Test.SourceTree.files!(
              Path.join([@seed, "scrolls", "cyfr", "skills", "*", "SKILL.md"])
            ) do
        {:ok, _meta, body} = Aqua.Files.Agent.parse_frontmatter(File.read!(path))
        body
      end

    Enum.join(
      [soul_body(), Aqua.Prompt.briefing(Instances.a(), true, true, false, true, true) | scrolls],
      "\n"
    )
  end

  # `entry(action: "search")` is how a body teaches `entry.search`.
  defp taught_form(key) do
    [tool, action] = String.split(key, ".", parts: 2)
    ~s(#{tool}(action: "#{action}")
  end

  defp mcp_action?("native_search"), do: false

  defp mcp_action?(key) do
    case String.split(key, ".", parts: 2) do
      [tool, _action] -> not Hands.hand?(tool)
      _ -> false
    end
  end

  defp split(key) do
    [tool, action] = String.split(key, ".", parts: 2)
    {tool, action}
  end
end
