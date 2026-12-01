# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.UnscopedQuerySeamTest do
  @moduledoc """
  Every row-plane query over a tenant-keyed table either scopes itself or
  says why it does not.

  Discovers unscoped queries directly, including calls without exemption tags.

  What makes the check possible without drowning in false positives is that
  the tenant-keyed tables name themselves: a schema with `field :athanor_id`
  is a tenant table, and one without is not. Sessions, users, door entries
  and registry tokens are addressed by credential or by person, so they are
  simply out of scope rather than exceptions to be listed. The roster is
  derived, not written down.

  A query counts as scoped if it filters or stamps the athanor column
  itself: `where_tenant`, `where_athanor`, `stamp_tenant!`, or `athanor_id`
  compared or bound outside a join condition and a select — the last
  covers the bare-athanor storage APIs, which filter on the column
  directly. A join on the athanor column relates two rows of whatever
  athanors they are in, and a select key reads the column back; neither
  narrows the query to one athanor. Anything else carries
  `# arca:unscoped-ok <why>` on or above the function head.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  # The functions of Arca.Repo that read or write rows: Ecto.Repo's
  # queries and Ecto.Adapters.SQL's, explain among them, which under
  # `analyze: true` runs the query it plans. Every other function Arca.Repo
  # has is in @not_queries, and a test holds the two to Arca.Repo's
  # functions exactly, so an Ecto release that adds a query fails here
  # rather than slipping past the scan.
  @queries ~w(aggregate all all_by delete delete! delete_all exists? explain get get! get_by
              get_by! insert insert! insert_all insert_or_update insert_or_update! one one!
              preload query query! query_many query_many! reload reload! stream transact
              transaction update update! update_all)
  @not_queries %{
    "__adapter__" => "the adapter module",
    "adapter" => "the configured adapter module",
    "busy_timeout_ms" => "a configuration read",
    "checked_out?" => "whether this process holds a connection",
    "checkout" => "holds one connection for a function, whose own queries the scan reads",
    "child_spec" => "the supervisor's start specification",
    "committed" => "unwraps a result inside a transaction, or rolls it back",
    "config" => "the repository's configuration",
    "default_options" => "the options every operation starts from",
    "disconnect_all" => "closes the pool's connections",
    "get_dynamic_repo" => "the process's repository",
    "in_transaction?" => "whether this process is inside a transaction",
    "init" => "the start hook, which opens a SQLite file once before the pool",
    "load" => "builds a struct from data already read",
    "locking_transaction" => "a transaction, whose own queries the scan reads",
    "migrations_path" => "where the migrations live",
    "owned" => "runs a write under an ownership fence, whose own queries the scan reads",
    "prepare_query" => "the query hook",
    "prepare_transaction" => "the transaction hook",
    "put_dynamic_repo" => "sets the process's repository",
    "read_transaction" => "a transaction, whose own queries the scan reads",
    "rollback" => "ends a transaction",
    "start_link" => "starts the repository",
    "stop" => "stops the repository",
    "to_sql" => "renders a query without running it",
    "transaction_lock" => "takes an advisory lock inside a transaction"
  }
  # Longest first, and no name character after, so `get` is never read as
  # `get_by` and `exists?` and `query!` match with their punctuation.
  @repo_verbs_source "\\bRepo\\.(?:" <>
                       (@queries
                        |> Enum.sort_by(&(-String.length(&1)))
                        |> Enum.map_join("|", &Regex.escape/1)) <> ")(?![\\w?!])"
  defp repo_verbs, do: Regex.compile!(@repo_verbs_source)

  # Scoped means the athanor column is USED — compared, bound or set —
  # not merely mentioned. `stamp_tenant!` is the write-side spelling
  # (Arca.QueryHelpers). It is read with every join condition and select
  # blanked out first (`own_clauses/1`), so `on: c.athanor_id ==
  # p.athanor_id` and `select: %{athanor_id: p.athanor_id}` scope nothing.
  @scoped ~r/where_tenant|where_athanor|stamp_tenant!|athanor_id ==|athanor_id:/
  @tag_marker ~r/#\s*arca:unscoped-ok\s+\S/

  # All apps, not just cyfr: locus holds no Repo call today, so the
  # wider glob costs nothing — and the first engine-side query would
  # otherwise escape the roster by construction.
  defp sources do
    [@root, "apps/*/lib", "**/*.ex"] |> Path.join() |> Prima.Test.SourceTree.files!()
  end

  # Modules whose schema declares an athanor column — the tables a query can
  # be scoped to in the first place. Both spellings count: `field
  # :athanor_id` and `belongs_to :athanor` declare the same column;
  # detecting only the first would let a future `belongs_to` schema
  # silently leave the roster.
  defp tenant_schemas do
    for path <- sources(),
        source = Prima.Test.SourceTree.read(path),
        source =~ ~r/^\s*(field :athanor_id|belongs_to :athanor)\b/m,
        [_, module] = Regex.run(~r/^defmodule ([\w.]+) do/m, source),
        into: MapSet.new(),
        do: module
  end

  # Top-level function bodies, paired with the line their head is on. The
  # contiguous `#` comment lines directly above the head come with it, since
  # that is where the tag goes — `@doc` blocks stay out, so prose mentioning
  # an athanor cannot pass for scoping.
  defp functions(lines) do
    starts = for {line, i} <- Enum.with_index(lines), line =~ ~r/^  defp? /, do: i

    # A function ends where the NEXT one's comment preamble begins, so a tag
    # is counted once — against the function it sits above, not also against
    # the one it happens to follow.
    bounds =
      Enum.zip(
        starts,
        Enum.map(Enum.drop(starts, 1), &(&1 - length(comments_above(lines, &1)))) ++
          [length(lines)]
      )

    for {from, to} <- bounds do
      preamble = comments_above(lines, from)
      body = Enum.slice(lines, from, max(to - from, 1))
      {from + 1, Enum.join(preamble ++ body, "\n")}
    end
  end

  defp comments_above(lines, index) do
    lines
    |> Enum.take(index)
    |> Enum.reverse()
    |> Enum.take_while(&(&1 =~ ~r/^\s*#/))
    |> Enum.reverse()
  end

  # The body with each join condition (`on:`) and each select (`select:`,
  # `select_merge:`, `select(…)`, `select_merge(…)`) blanked out to the end
  # of its expression: a keyword clause ends at a comma at its own depth or
  # at the bracket closing the list it sits in, and a call at its closing
  # parenthesis.
  @own_clause_starts [~r/\Aon:\s/, ~r/\Aselect(?:_merge)?:\s/, ~r/\Aselect(?:_merge)?\(/]

  defp own_clauses(body), do: own_clauses(body, [])

  defp own_clauses("", acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp own_clauses(<<c::utf8, rest::binary>> = text, acc) do
    starts? = acc == [] or not (hd(acc) =~ ~r/[\w.:]/)
    start = starts? && Enum.find(@own_clause_starts, &Regex.match?(&1, text))

    if start do
      [keyword] = Regex.run(start, text)
      call? = String.ends_with?(keyword, "(")
      rest = binary_part(text, byte_size(keyword), byte_size(text) - byte_size(keyword))
      own_clauses(skip_clause(rest, if(call?, do: 1, else: 0), call?), [" " | acc])
    else
      own_clauses(rest, [<<c::utf8>> | acc])
    end
  end

  defp skip_clause("", _depth, _call?), do: ""

  defp skip_clause(<<c, rest::binary>>, depth, call?) when c in [?(, ?[, ?{],
    do: skip_clause(rest, depth + 1, call?)

  defp skip_clause(<<c, rest::binary>> = text, depth, call?) when c in [?), ?], ?}] do
    cond do
      call? and depth == 1 -> rest
      not call? and depth == 0 -> text
      true -> skip_clause(rest, depth - 1, call?)
    end
  end

  defp skip_clause(<<?,, _::binary>> = text, 0, false), do: text
  defp skip_clause(<<_, rest::binary>>, depth, call?), do: skip_clause(rest, depth, call?)

  # A name aliased `as:` another module names that module, never the
  # tenant-keyed schema whose last segment it happens to spell, within the
  # alias's own scope (`renamed_in/3`); the scan does not follow it to the
  # module it names.
  defp queried_schemas(body, enclosing, tenant_schemas, by_short, renamed) do
    named = Regex.scan(~r/\b([A-Z][\w.]*)\b/, body) |> Enum.map(&Enum.at(&1, 1))

    from_self =
      if String.contains?(body, "__MODULE__") and enclosing in tenant_schemas,
        do: [enclosing],
        else: []

    named
    |> Enum.map(fn name ->
      cond do
        MapSet.member?(tenant_schemas, name) -> name
        MapSet.member?(renamed, name) -> nil
        true -> Map.get(by_short, name |> String.split(".") |> List.last())
      end
    end)
    |> Enum.concat(from_self)
    |> Enum.filter(&(&1 && MapSet.member?(tenant_schemas, &1)))
    |> Enum.uniq()
  end

  # The names aliased `as:` another module in scope in the function whose
  # head is on `line`, as Elixir scopes an alias: one at the module's top
  # level (indented once) from its line to the module's end, and one inside
  # a function for that function alone.
  @alias_as ~r/^( *)alias [\w.]+, as: (\w+)/

  defp renamed_in(source, line, body) do
    top_level =
      for {text, at} <- Enum.with_index(String.split(source, "\n"), 1),
          at < line,
          [_, "  ", name] <- [Regex.run(@alias_as, text)],
          do: name

    own =
      for text <- String.split(body, "\n"),
          [_, indent, name] <- [Regex.run(@alias_as, text)],
          indent != "  ",
          do: name

    MapSet.new(top_level ++ own)
  end

  # The unscoped queries over a tenant-keyed table among `files`, each a
  # path and its source, as `path:line: head (tables)`.
  defp offenders(files, schemas) do
    by_short = for s <- schemas, into: %{}, do: {s |> String.split(".") |> List.last(), s}
    verbs = repo_verbs()

    for {path, source} <- files,
        [_, enclosing] = Regex.run(~r/^defmodule ([\w.]+) do/m, source) || [nil, nil],
        {line, body} <- functions(String.split(source, "\n")),
        body =~ verbs,
        not (own_clauses(body) =~ @scoped),
        not (body =~ @tag_marker),
        renamed = renamed_in(source, line, body),
        tables = queried_schemas(body, enclosing, schemas, by_short, renamed),
        tables != [] do
      head = body |> String.split("\n") |> hd() |> String.trim()
      "#{Path.relative_to(path, @root)}:#{line}: #{head} (#{Enum.join(tables, ", ")})"
    end
  end

  test "the scan's verbs are every query Arca.Repo has" do
    functions =
      Arca.Repo.__info__(:functions) |> Enum.map(&to_string(elem(&1, 0))) |> MapSet.new()

    named = MapSet.union(MapSet.new(@queries), MapSet.new(Map.keys(@not_queries)))

    assert MapSet.disjoint?(MapSet.new(@queries), MapSet.new(Map.keys(@not_queries)))
    assert MapSet.difference(functions, named) |> Enum.sort() == []
    assert MapSet.difference(named, functions) |> Enum.sort() == []

    verbs = repo_verbs()

    for verb <- @queries do
      assert "Repo.#{verb}(x)" =~ verbs, "the scan does not read Repo.#{verb}"
    end

    for name <- Map.keys(@not_queries) do
      refute "Repo.#{name}(x)" =~ verbs, "the scan reads Repo.#{name} as a query"
    end
  end

  # Planted: each unscoped query over a tenant-keyed table, in a module the
  # scan reads as it reads lib, is found; the same function tagged or
  # scoped is not.
  test "the scan finds a planted unscoped query of every verb" do
    schemas = tenant_schemas()
    table = schemas |> Enum.sort() |> hd()
    short = table |> String.split(".") |> List.last()

    planted = fn verb, extra ->
      {"apps/arca/lib/arca/planted_#{String.replace(verb, ~r/[?!]/, "")}.ex",
       """
       defmodule Arca.Planted do
         alias #{table}

       #{extra}  def planted(x) do
           Repo.#{verb}(from(r in #{short}, where: r.id == ^x))
         end
       end
       """}
    end

    for verb <- @queries do
      found = offenders([planted.(verb, "")], schemas)
      assert length(found) == 1, "a planted unscoped Repo.#{verb} over #{table} was not found"
      assert hd(found) =~ "planted_" and hd(found) =~ table
      assert offenders([planted.(verb, "  # arca:unscoped-ok planted\n")], schemas) == []

      {path, source} = planted.(verb, "")
      scoped = String.replace(source, "where: r.id", "where: r.athanor_id == ^x and r.id")
      assert offenders([{path, scoped}], schemas) == []
    end
  end

  # Planted: a module that aliases a table outside the tenant roster `as:`
  # a tenant-keyed table's last segment queries that table, not the
  # tenant-keyed one, as Arca.Doors queries ServerAllowlistEntry as Entry.
  test "a name aliased as: another module is read as that module" do
    schemas = tenant_schemas()
    table = schemas |> Enum.sort() |> hd()
    short = table |> String.split(".") |> List.last()

    planted = fn alias_line ->
      {"apps/arca/lib/arca/aliased_probe.ex",
       """
       defmodule Arca.AliasedProbe do
         #{alias_line}
         def planted(x) do
           Repo.all(from(r in #{short}, where: r.id == ^x))
         end
       end
       """}
    end

    assert offenders([planted.("alias Arca.Schemas.ServerAllowlistEntry, as: #{short}")], schemas) ==
             []

    assert length(offenders([planted.("alias #{table}")], schemas)) == 1

    # An alias inside one function is that function's alone: a sibling
    # that names the tenant-keyed table by the same short name still
    # queries it, and is found.
    scoped =
      {"apps/arca/lib/arca/aliased_probe.ex",
       """
       defmodule Arca.AliasedProbe do
         alias #{table}

         def label do
           alias Arca.Schemas.ServerAllowlistEntry, as: #{short}
           #{short}
         end

         def planted(x) do
           Repo.all(from(r in #{short}, where: r.id == ^x))
         end
       end
       """}

    assert [found] = offenders([scoped], schemas)
    assert found =~ "aliased_probe.ex:9: def planted(x) do (#{table})"
  end

  # Planted: explain under `analyze: true` executes the query it plans, a
  # delete as much as a read, so an unscoped one is found as the same query
  # through Repo.all is.
  test "an unscoped explain, which runs its query under analyze, is a row query" do
    schemas = tenant_schemas()
    table = schemas |> Enum.sort() |> hd()
    short = table |> String.split(".") |> List.last()

    planted = fn call ->
      {"apps/arca/lib/arca/explain_probe.ex",
       """
       defmodule Arca.ExplainProbe do
         alias #{table}
         def planted(x) do
           #{call}
         end
       end
       """}
    end

    ordinary = "Repo.all(from(r in #{short}, where: r.id == ^x))"
    assert length(offenders([planted.(ordinary)], schemas)) == 1

    explained =
      "Repo.explain(:delete_all, from(r in #{short}, where: r.id == ^x), " <>
        "analyze: true, wrap_in_transaction: false)"

    found = offenders([planted.(explained)], schemas)
    assert length(found) == 1, "an unscoped Repo.explain(analyze: true) was not found"
  end

  test "an unscoped query over a tenant-keyed table says why" do
    schemas = tenant_schemas()

    assert MapSet.size(schemas) > 10,
           "expected the tenant-keyed schemas to be found, got #{MapSet.size(schemas)}"

    offenders = offenders(Enum.map(sources(), &{&1, Prima.Test.SourceTree.read(&1)}), schemas)

    assert offenders == [],
           """
           These query a tenant-keyed table without scoping it and without
           saying why:

           #{Enum.map_join(Enum.sort(offenders), "\n", &"  #{&1}")}

           Scope it through `Arca.QueryHelpers.where_tenant/2` or
           `where_athanor/2`. If crossing tenants is genuinely this site's
           job, put `# arca:unscoped-ok <why>` on the function head so the
           reason is greppable and reviewed — a prose docstring is not the
           marker, because nothing can grep for the absence of one.
           """
  end

  test "a join condition or a select key scopes nothing; the query's own where does" do
    joined = """
      def heads(after_id) do
        from(p in Profile,
          join: c in Consent,
          on: c.id == p.head_consent_id and c.athanor_id == p.athanor_id,
          where: p.id > ^after_id,
          select: %{athanor_id: p.athanor_id, id: p.id}
        )
        |> Repo.all()
      end
    """

    # The loose reading counted both; the query's own clauses hold neither.
    assert joined =~ @scoped
    refute own_clauses(joined) =~ @scoped
    assert own_clauses(joined) =~ "where: p.id > ^after_id"

    scoped = String.replace(joined, "where: p.id", "where: p.athanor_id == ^athanor_id and p.id")
    assert own_clauses(scoped) =~ @scoped

    piped = """
        Profile
        |> join(:inner, [p], c in Consent, on: c.athanor_id == p.athanor_id)
        |> select([p], %{athanor_id: p.athanor_id})
        |> select_merge([p], %{other: p.athanor_id})
        |> Repo.all()
    """

    refute own_clauses(piped) =~ @scoped
    assert own_clauses(piped) =~ "|> Repo.all()"

    keyword = "Repo.get_by(Profile, id: id, athanor_id: athanor_id)"
    assert own_clauses(keyword) =~ @scoped
  end

  test "the tag is only on functions that actually query" do
    verbs = repo_verbs()

    stale =
      for path <- sources(),
          source = Prima.Test.SourceTree.read(path),
          {line, body} <- functions(String.split(source, "\n")),
          body =~ @tag_marker,
          not (body =~ verbs) do
        head = body |> String.split("\n") |> hd() |> String.trim()
        "#{Path.relative_to(path, @root)}:#{line}: #{head}"
      end

    assert stale == [],
           """
           `# arca:unscoped-ok` on a function that does not query:

           #{Enum.map_join(Enum.sort(stale), "\n", &"  #{&1}")}

           Remove the tag — a marker that outlives its query trains readers
           to ignore it.
           """
  end

  # The queries that cross athanors to reach a share, each by its one key
  # (`Arca.Shares`' moduledoc). Every one carries its tag; in the two
  # share modules no other function does, so a new crossing is named here
  # with its reason before it lands.
  @share_crossings %{
    {"apps/arca/lib/arca/shares.ex", "offered_to"} =>
      "the shares whose audience holds one person, by their seats in shared threads",
    {"apps/arca/lib/arca/shares.ex", "active_member?"} =>
      "one seat in a shared thread, read when a thread share is made, moved and used",
    {"apps/arca/lib/arca/shares.ex", "lock_thread"} =>
      "the shared thread a thread audience names, locked by its id after the owner's athanor",
    {"apps/arca/lib/arca/shares.ex", "get_for_source"} =>
      "one share and its source entry, by the bare id a binding names",
    {"apps/arca/lib/arca/shares.ex", "administrator_shares"} =>
      "the administrator's shares to everyone, a newcomer's candidates",
    {"apps/arca/lib/arca/shares.ex", "revoke_all"} => "the declared restore revokes every share",
    {"apps/arca/lib/arca/share_usage.ex", "sweep"} => "use rows swept by age in every athanor",
    {"apps/arca/lib/arca/consent_storage.ex", "share_sources"} =>
      "the shares a revision binds, by id",
    {"apps/arca/lib/arca/consent_storage.ex", "lock_vault_entries"} =>
      "a revision's own entries and its shares' sources, by `{athanor_id, id}` pair",
    {"apps/arca/lib/arca/consent_storage.ex", "lock_shares"} =>
      "the shares a revision binds, locked by id",
    {"apps/arca/lib/arca/consent_storage.ex", "binding_heads"} =>
      "the heads binding a share, in every athanor (`block_dependents/4`)",
    {"apps/arca/lib/arca/consent_storage.ex", "lock_unrevoked"} =>
      "the dependents `block_dependents/4` locks, by `{athanor_id, id}` pair"
  }

  defp tagged_functions(path) do
    for {_line, body} <- functions(String.split(Prima.Test.SourceTree.read(path), "\n")),
        body =~ @tag_marker,
        [_, name] <- [Regex.run(~r/^\s*defp?\s+([a-z_]+[?!]?)/m, body)],
        into: MapSet.new(),
        do: name
  end

  test "every crossing to a share is rostered with its reason and carries its tag" do
    by_file = Enum.group_by(Map.keys(@share_crossings), &elem(&1, 0), &elem(&1, 1))

    for {file, names} <- by_file do
      tagged = tagged_functions(Path.join(@root, file))

      for name <- names do
        assert name in tagged, "#{file}: #{name} crosses athanors with no arca:unscoped-ok"
      end

      if file in ~w(apps/arca/lib/arca/shares.ex apps/arca/lib/arca/share_usage.ex) do
        assert MapSet.equal?(tagged, MapSet.new(names)),
               "#{file} tags #{inspect(MapSet.to_list(tagged))}; the roster names #{inspect(names)}"
      end
    end
  end

  # List schemas without athanor_id explicitly. Identity and platform rows
  # are globally addressed; webhook_deliveries are scoped through their
  # tenant-owned webhook and cascade when it is deleted.
  @athanor_less %{
    "Arca.Schemas.Athanor" => "the tenant itself — it cannot carry a reference to itself",
    "Arca.Schemas.User" => "a person, addressed by their own id; people are not tenant-owned",
    "Arca.Schemas.RegistryToken" => "keyed by user_id — the identity plane, not a tenant's",
    "Arca.Schemas.ServerAllowlistEntry" => "the door: who may sign in at all, before any tenant",
    "Arca.Schemas.CellLease" =>
      "a member slot of the cell, keyed by the node holding it — the deployment's shape, " <>
        "and a cell has no athanor",
    "Arca.Schemas.JobClaim" =>
      "a mutual-exclusion token for one of the cell's singleton jobs, keyed by (kind, key); " <>
        "several kinds have no athanor at all, and a key naming one grants no reach into it",
    "Arca.Schemas.MemoryEndpoint" =>
      "an endpoint the host asks who used what of, keyed by its name: a machine's numbers " <>
        "and its report's cursor, the host's own, which no athanor holds",
    "Arca.Schemas.ServerMeta" =>
      "the server's own facts (the schema and keyring fingerprints) — one row per key, no tenant",
    "Arca.PlatformSettings" =>
      "the cell's platform settings and each member's pins of them, keyed by setting and " <>
        "member — node facts every member reads alike, no tenant",
    "Arca.Schemas.WebhookDelivery" =>
      "an idempotency claim keyed by a webhooks FK (on_delete: :delete_all), so it is " <>
        "reachable only through its tenant-owned parent and cascade-deleted with it; the " <>
        "unique index is (webhook_id, idempotency_key), so keys cannot collide across athanors",
    "Arca.Schemas.PersonIdentity" =>
      "a person's identity, keyed by their user_id and identifier; a person's " <>
        "identity is not an athanor's to delete",
    "Arca.Schemas.DirectoryHead" =>
      "this home's cache of an account's head, keyed by its identifier",
    "Arca.Schemas.RequestRateWindow" =>
      "a pre-authentication limit, keyed by bucket and hashed key; no session, and so no " <>
        "athanor, stands behind the requests it bounds",
    "Arca.Schemas.SharedThread" =>
      "a place several people talk in, keyed by its id, or a pair by its two people; " <>
        "no athanor holds it",
    "Arca.Schemas.SharedThreadMember" =>
      "a person's seat or an identifier's invitation in a shared thread, keyed by the " <>
        "thread and the person or identifier; deleted with the thread, never with an athanor",
    "Arca.Schemas.SharedMessage" =>
      "a message in a shared thread, keyed by the thread and its seq; deleted with the " <>
        "thread, never with an athanor",
    "Arca.Schemas.Invitation" =>
      "an invitation to this CYFR, keyed by its id and the hash of its code, listed by its " <>
        "issuer; it names at most a shared thread, which no athanor holds"
  }

  test "every schema without an athanor column is classified" do
    schemas =
      for path <- sources(),
          source = Prima.Test.SourceTree.read(path),
          source =~ ~r/^\s*schema "/m,
          not (source =~ ~r/^\s*(field :athanor_id|belongs_to :athanor)\b/m),
          [_, module] = Regex.run(~r/^defmodule ([\w.]+) do/m, source),
          into: MapSet.new(),
          do: module

    unclassified = MapSet.difference(schemas, MapSet.new(Map.keys(@athanor_less)))

    assert MapSet.to_list(unclassified) == [],
           """
           These schemas carry no athanor column, so every query over them is
           invisible to this seam:

           #{Enum.map_join(Enum.sort(unclassified), "\n", &"  #{&1}")}

           If the table is tenant-owned, give it `athanor_id` and the seam
           will hold its queries to scoping. If it is addressed by something
           else — a person, a credential, a tenant-owned parent — add it to
           `@athanor_less` with the line saying what addresses it, so the
           choice is on the record instead of implied by an absence.
           """

    stale = MapSet.difference(MapSet.new(Map.keys(@athanor_less)), schemas)

    assert MapSet.to_list(stale) == [],
           """
           `@athanor_less` names schemas that do not exist or that carry an
           athanor column:

           #{Enum.map_join(Enum.sort(stale), "\n", &"  #{&1}")}

           Remove them — a roster that outlives its rows misdescribes the
           tenancy fabric.
           """
  end
end
