# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.PackOfferTest do
  @moduledoc """
  An Aqua's offer of a pack from a GitHub repository, read as its sheet
  (`Aqua.Files.Packs.offered_sheet/3`): the one address fetched, the
  archive read from inside GitHub's top folder, the offered folder and
  only it, the row the person's own, and the fetch held to its deadline
  (`Aqua.Files.Packs.fetch/2`).

  The archives here are in GitHub's shape: a global header carrying the
  commit, then every entry, folders too, under one top folder,
  `<repo>-<ref>/`.
  """

  use ExUnit.Case, async: false

  alias Aqua.Files.Packs

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "pack_offer_test_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, Path.join(base, "seed"))
    File.mkdir_p!(Path.join(base, "seed/aqua"))
    on_exit(fn -> File.rm_rf!(base) end)

    {ctx, other} = Sanctum.TestContext.two_contexts()
    {:ok, ctx: ctx, other: other, actor: Sanctum.Context.actor(ctx)}
  end

  @offer %{
    "pack" => "pstack",
    "owner" => "cursor",
    "repo" => "plugins",
    "ref" => "main",
    "folder" => "pstack"
  }

  # ---------------------------------------------------------------------------
  # Archives in GitHub's shape
  # ---------------------------------------------------------------------------

  defp plugins(top, plan \\ "Plan the work.\n") do
    github(top, [
      {"README.md", "# plugins\n", false},
      {"pstack/.cursor-plugin/plugin.json", ~s({"name": "pstack", "version": "1.4.0"}\n), false},
      {"pstack/skills/plan/SKILL.md", "---\nname: plan\ndescription: d\n---\n\n" <> plan, false},
      {"pstack/skills/review/SKILL.md", "---\nname: review\ndescription: d\n---\n\nRead.\n",
       false},
      {"pstack/scripts/check.sh", "#!/bin/sh\necho ok\n", true},
      {"harness/pstack/claude-code/.claude-plugin/plugin.json",
       ~s({"name": "pstack-claude", "version": "1.4.0"}\n), false},
      {"advisor/SKILL.md", "---\nname: advisor\ndescription: d\n---\n\nAdvise.\n", false}
    ])
  end

  # GitHub's archive of a repository: a global header with the commit,
  # then each folder and file under `top`.
  defp github(top, files) do
    folders =
      files
      |> Enum.flat_map(fn {path, _bytes, _x} ->
        path |> Path.split() |> Enum.drop(-1) |> Enum.scan(&Path.join(&2, &1))
      end)
      |> Enum.uniq()
      |> Enum.sort()

    comment = pax("comment", String.duplicate("0a", 20))

    tar = [
      entry(header("pax_global_header", ?g, byte_size(comment)), comment),
      entry(header(top <> "/", ?5, 0, 0o775), ""),
      for(folder <- folders, do: entry(header("#{top}/#{folder}/", ?5, 0, 0o775), "")),
      for {path, bytes, x} <- files do
        entry(
          header("#{top}/#{path}", ?0, byte_size(bytes), if(x, do: 0o775, else: 0o664)),
          bytes
        )
      end,
      <<0::size(8192)>>
    ]

    :zlib.gzip(IO.iodata_to_binary(tar))
  end

  defp entry(header, data),
    do: [header, data, :binary.copy(<<0>>, rem(512 - rem(byte_size(data), 512), 512))]

  # A name past 100 bytes is split at a `/` into the ustar prefix and
  # name, as GitHub's archive splits a commit's long paths.
  defp header(path, type, size, mode \\ 0o664) do
    {prefix, name} = ustar(path)

    block =
      IO.iodata_to_binary([
        field(name, 100),
        octal(mode, 8),
        octal(0, 8),
        octal(0, 8),
        octal(size, 12),
        octal(0, 12),
        "        ",
        <<type>>,
        field("", 100),
        "ustar\0",
        "00",
        field("root", 32),
        field("root", 32),
        octal(0, 8),
        octal(0, 8),
        field(prefix, 155),
        field("", 12)
      ])

    sum = for <<byte <- block>>, reduce: 0, do: (acc -> acc + byte)
    <<head::binary-size(148), _sum::binary-size(8), tail::binary>> = block
    head <> String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> <<0, ?\s>> <> tail
  end

  defp ustar(path) when byte_size(path) <= 100, do: {"", path}

  defp ustar(path) do
    parts = String.split(path, "/")

    Enum.find_value(1..(length(parts) - 1), fn n ->
      {head, tail} = Enum.split(parts, n)
      {prefix, name} = {Enum.join(head, "/"), Enum.join(tail, "/")}
      if byte_size(prefix) <= 155 and byte_size(name) <= 100, do: {prefix, name}
    end)
  end

  defp field(value, width), do: value <> :binary.copy(<<0>>, width - byte_size(value))

  defp octal(value, width),
    do: String.pad_leading(Integer.to_string(value, 8), width - 1, "0") <> <<0>>

  defp pax(key, value) do
    body = " #{key}=#{value}\n"
    digits = body |> byte_size() |> Integer.to_string() |> byte_size()
    total = byte_size(body) + digits
    total = if byte_size(Integer.to_string(total)) > digits, do: total + 1, else: total
    "#{total}#{body}"
  end

  # ---------------------------------------------------------------------------
  # Offers and fetches
  # ---------------------------------------------------------------------------

  # The offer as the loop keeps it on the call's result row.
  defp offer!(actor, proposal) do
    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, row} =
      Arca.ThreadStorage.append(actor, thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        kind: "tool_result",
        status: "proposed",
        content: "proposed",
        payload: %{"tool_call_id" => "c1", "name" => "aqua", "proposal" => proposal}
      })

    row.id
  end

  # A fetch handed in that serves `archive` and tells the test each
  # address it was asked.
  defp serving(archive) do
    test = self()

    fn address, opts ->
      send(test, {:fetched, address, opts})
      {:ok, archive}
    end
  end

  defp record!(actor, pack) do
    {:ok, raw} = Arca.get(actor, ["aqua", "scrolls", pack, ".cyfr-pack.json"])
    {:ok, record} = Packs.decode_record(raw)
    record
  end

  defp bring_in(ctx, %{bytes: bytes, filename: filename, root: root, sheet: sheet}) do
    Packs.bring_in(ctx, bytes, filename, %{
      "root" => root,
      "folder" => sheet.folder,
      "name" => sheet.name,
      "agreed" => sheet.agreed,
      "against" => sheet.against
    })
  end

  # One loopback listener answering one request with `response`, given
  # its port, which reports the request it read.
  defp with_server(response, run) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {_, port}} = :inet.sockname(listener)
    test = self()

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)

        try do
          {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)
          send(test, {:request, request})
          :ok = :gen_tcp.send(socket, response.(port))
        after
          :gen_tcp.close(socket)
        end
      end)

    try do
      run.(port)
      Task.await(server, 5_000)
    after
      Task.shutdown(server, :brutal_kill)
      :gen_tcp.close(listener)
    end
  end

  # ---------------------------------------------------------------------------
  # The sheet from an offer
  # ---------------------------------------------------------------------------

  test "an offer fetches GitHub's archive of its repository at its ref and nothing else, and its sheet is the offered folder's",
       %{ctx: ctx, actor: actor} do
    id = offer!(actor, @offer)

    assert {:ok, %{root: "plugins-main", filename: "cursor/plugins at main", sheet: sheet} = got} =
             Packs.offered_sheet(ctx, id, serving(plugins("plugins-main")))

    assert_received {:fetched, "https://codeload.github.com/cursor/plugins/tar.gz/main", _opts}
    refute_received {:fetched, _address, _opts}

    assert %{folder: "pstack", name: "pstack", version: "1.4.0", scripts: 1, refusal: nil} =
             sheet

    assert Enum.map(sheet.scrolls, & &1.scroll) == ["plan", "review"]

    assert Enum.map(sheet.candidates, & &1.folder) ==
             ["advisor", "harness/pstack/claude-code", "pstack"]

    assert {:ok, "pstack"} = bring_in(ctx, got)

    assert %{origin: "brought", source: "cursor/plugins at main", folder: "pstack"} =
             record = record!(actor, "pstack")

    assert record.executable == ["scripts/check.sh"]

    assert {:ok, "---\nname: plan" <> _} =
             Arca.get(actor, ~w(aqua scrolls pstack skills plan SKILL.md))
  end

  test "an offer of the repository's top reads the pack at the top folder's top, and its record's folder is empty",
       %{ctx: ctx, actor: actor} do
    archive =
      github("taste-skill-main", [
        {".codex-plugin/plugin.json", ~s({"name": "taste-skill", "version": "2.1.5"}\n), false},
        {"skills/taste/SKILL.md", "---\nname: taste\ndescription: d\n---\n\nLook.\n", false}
      ])

    id =
      offer!(actor, %{
        "pack" => "taste-skill",
        "owner" => "someone",
        "repo" => "taste-skill",
        "ref" => "main",
        "folder" => ""
      })

    assert {:ok, %{sheet: %{folder: "", name: "taste-skill", refusal: nil}} = got} =
             Packs.offered_sheet(ctx, id, serving(archive))

    assert {:ok, "taste-skill"} = bring_in(ctx, got)

    assert %{source: "someone/taste-skill at main", folder: ""} =
             record!(actor, "taste-skill")
  end

  test "offered again from a new commit's top folder, the same pack's sheet shows the changed scroll as its update",
       %{ctx: ctx, actor: actor} do
    {:ok, got} = Packs.offered_sheet(ctx, offer!(actor, @offer), serving(plugins("plugins-main")))
    {:ok, "pstack"} = bring_in(ctx, got)

    again = Map.put(@offer, "folder", record!(actor, "pstack").folder)
    commit = "plugins-4f2a9c1e0b7d3a5f6e8c9b0a1d2e3f4a5b6c7d8e"

    assert {:ok, %{root: ^commit, sheet: sheet}} =
             Packs.offered_sheet(
               ctx,
               offer!(actor, again),
               serving(plugins(commit, "Plan the work, then check it.\n"))
             )

    assert %{folder: "pstack", name: "pstack", refusal: nil} = sheet
    assert sheet.update == [%{path: "skills/plan/SKILL.md", change: :changed}]
  end

  test "a folder that holds no pack, an archive with no one top folder, a scroll's proposal and another athanor's offer are refused",
       %{ctx: ctx, other: other, actor: actor} do
    harness = offer!(actor, Map.put(@offer, "folder", "harness"))

    assert {:error, {:invalid_argument, sentence}} =
             Packs.offered_sheet(ctx, harness, serving(plugins("plugins-main")))

    assert sentence =~ "`harness` in cursor/plugins at main holds no pack"

    for folder <- ["`advisor`", "`harness/pstack/claude-code`", "`pstack`"],
        do: assert(sentence =~ folder)

    two_tops = Aqua.Files.PackArchive.tar_gz([{"a/x.md", "x", false}, {"b/y.md", "y", false}])

    assert {:error,
            {:invalid_argument, "The archive does not hold its files in one top folder" <> _}} =
             Packs.offered_sheet(ctx, offer!(actor, @offer), serving(two_tops))

    for _fetched <- 1..2, do: assert_received({:fetched, _address, _opts})

    scroll =
      offer!(actor, %{
        "name" => "mine:fern",
        "path" => "skills/fern/notes.md",
        "content" => "shade",
        "against" => "none"
      })

    theirs = offer!(Sanctum.Context.actor(other), @offer)

    for id <- [scroll, theirs] do
      assert {:error, {:not_found, "Offer", ^id}} =
               Packs.offered_sheet(ctx, id, serving(plugins("plugins-main")))
    end

    refute_received {:fetched, _address, _opts}
    assert {:error, :not_found} = Packs.pack(ctx, "pstack")
  end

  test "only a 200 is an archive: a redirect is not followed and a 404 is refused, with nothing written and no credential sent",
       %{ctx: ctx, actor: actor} do
    id = offer!(actor, @offer)

    # The redirect names this same listener: followed, it would answer
    # something other than the 302.
    responses = [
      &"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:#{&1}/again\r\nContent-Length: 0\r\n\r\n",
      fn _port -> "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nNot Found" end
    ]

    for {response, status} <- Enum.zip(responses, [302, 404]) do
      with_server(response, fn port ->
        fetch = fn _address, opts ->
          Packs.fetch(
            "http://127.0.0.1:#{port}/cursor/plugins/tar.gz/main",
            Keyword.put(opts, :private_policy, :allow_all)
          )
        end

        assert {:error, {:invalid_argument, sentence}} = Packs.offered_sheet(ctx, id, fetch)
        assert sentence =~ "answered #{status}"
      end)

      # One request, carrying no credential.
      assert_received {:request, "GET /cursor/plugins/tar.gz/main " <> _ = request}
      refute request =~ ~r/^(authorization|cookie):/im
      refute_received {:request, _}
    end

    assert {:error, :not_found} = Packs.pack(ctx, "pstack")
  end

  # A loopback server that answers its one request with headers, then one
  # byte every 100 ms until the client goes, telling the test when it has
  # read the request and when the client has closed.
  defp trickling(run) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {_, port}} = :inet.sockname(listener)
    test = self()

    trickle = fn trickle, socket ->
      with :ok <- :gen_tcp.send(socket, "x"),
           {:error, :timeout} <- :gen_tcp.recv(socket, 0, 100) do
        trickle.(trickle, socket)
      else
        _closed -> send(test, :closed)
      end
    end

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)
        send(test, :requested)
        :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n")
        trickle.(trickle, socket)
      end)

    try do
      run.("http://127.0.0.1:#{port}/a/b/tar.gz/main")
    after
      Task.shutdown(server, :brutal_kill)
      :gen_tcp.close(listener)
    end
  end

  test "the fetch is held to one deadline: a server that trickles its body is cut off and its connection closed" do
    trickling(fn address ->
      {elapsed, answer} =
        :timer.tc(fn -> Packs.fetch(address, deadline: 300, private_policy: :allow_all) end)

      assert answer == {:error, {:invalid_argument, "The archive did not come in time"}}
      assert elapsed < 1_000_000, "answered after #{div(elapsed, 1000)} ms"
      assert_receive :closed, 2_000
    end)
  end

  # The page that started a fetch closes mid-fetch: the request ends with
  # its caller, long before its own deadline.
  test "a fetch whose caller dies ends with it, and its connection is closed" do
    trickling(fn address ->
      caller =
        spawn(fn -> Packs.fetch(address, deadline: 60_000, private_policy: :allow_all) end)

      assert_receive :requested, 2_000
      Process.exit(caller, :kill)
      assert_receive :closed, 2_000
    end)
  end

  test "a 200 past 64 MiB is refused as it streams, in the words a person reads" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {_, port}} = :inet.sockname(listener)
    size = Aqua.Files.PackArchive.max_input() + 1

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)
        _sent = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: #{size}\r\n\r\n")
        chunk = :binary.copy(<<0>>, 1024 * 1024)
        Enum.each(1..64, fn _ -> :gen_tcp.send(socket, chunk) end)
        _sent = :gen_tcp.send(socket, <<0>>)
        :gen_tcp.close(socket)
      end)

    try do
      assert Packs.fetch("http://127.0.0.1:#{port}/a/b/tar.gz/main",
               deadline: 30_000,
               private_policy: :allow_all
             ) == {:error, {:invalid_argument, "The archive is larger than 64 MiB"}}
    after
      Task.shutdown(server, :brutal_kill)
      :gen_tcp.close(listener)
    end
  end
end
