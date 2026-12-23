# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SchemaBaselineTest do
  @moduledoc """
  The database's schema is the one the baseline migration declares: the
  same tables, each with the same columns, every `null: false` column
  `NOT NULL`. The expectations are read from the migration's source,
  so a table or column added there is checked without a second list here.

  The athanor is the only tenant column: the tables that carry `athanor_id`
  are exactly `Arca.TenantTables`'s roster, only `sessions`,
  `decision_logs`, and a shared thread's `threads`, `messages` and
  `frame_state` rows may leave it null, and the tables without it are the
  ones the roster names as not athanor-scoped or reached through a
  parent, the athanors themselves, and the server's people and door.

  The cases that exercise a claim — the file's one lease row, its job
  claims, a thread's active turn — are about rows this case made: the
  lease row, which the suite's own opening never takes, and the others
  under keys nothing else in the suite uses. A shared table is measured
  by its own delta and never by an absolute count, or the case would be
  testing the order the suite happened to run in.
  """

  use ExUnit.Case, async: false

  require Arca.Repo.Errors

  @migration Path.expand("../../../arca/priv/repo/migrations/*_baseline.exs", __DIR__)

  # The retired vocabularies, spelled split so the vocabulary gate does not
  # trip on the assertions that prove they are gone, and the account
  # service's tables, which no CYFR keeps: it serves no accounts.
  @retired_tables [
    "orgs",
    "projects",
    "conver" <> "sations",
    "identity_log_entries",
    "directory_handles",
    "directory_nonces"
  ]
  @retired_columns ["org" <> "_id", "project" <> "_id", "conver" <> "sation_id"]

  setup_all do
    [path] = Prima.Test.SourceTree.files!(@migration)
    {:ok, declared: path |> Prima.Test.SourceTree.read() |> declared_tables()}
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  test "the live tables are exactly the migration's", %{declared: declared} do
    assert map_size(declared) > 0

    assert Enum.sort(table_names()) == Enum.sort(Map.keys(declared))

    for retired <- @retired_tables, do: refute(Map.has_key?(declared, retired))
  end

  test "every table has exactly the migration's columns, NOT NULL where declared",
       %{declared: declared} do
    for {table, columns} <- declared do
      live = Map.new(columns(table), &{&1.name, &1})

      assert Enum.sort(Map.keys(live)) == Enum.sort(Map.keys(columns)),
             "#{table}: live columns differ from the migration"

      for {name, %{not_null?: true}} <- columns do
        assert live[name].not_null?, "#{table}.#{name} is declared null: false"
      end

      for {name, %{not_null?: false, primary_key?: false}} <- columns do
        refute live[name].not_null?, "#{table}.#{name} is not declared null: false"
      end

      for retired <- @retired_columns, do: refute(Map.has_key?(live, retired))
    end
  end

  test "the tables carrying athanor_id are Arca.TenantTables's roster, NOT NULL but five",
       %{declared: declared} do
    scoped = for {table, %{"athanor_id" => column}} <- declared, into: %{}, do: {table, column}

    assert Enum.sort(Map.keys(scoped)) == Enum.sort(Arca.TenantTables.roster())

    nullable = for {table, %{not_null?: false}} <- scoped, do: table

    assert Enum.sort(nullable) == [
             "decision_logs",
             "frame_state",
             "messages",
             "sessions",
             "threads"
           ]

    for table <- Map.keys(scoped) do
      athanor = Enum.find(columns(table), &(&1.name == "athanor_id"))
      assert athanor.default == nil, "#{table}.athanor_id must have no default"
    end
  end

  test "a table without athanor_id is documented as such", %{declared: declared} do
    unscoped =
      for {table, columns} <- declared, not Map.has_key?(columns, "athanor_id"), do: table

    documented =
      ["athanors" | Arca.TenantTables.not_athanor_scoped()] ++
        for({table, _fk, _parent} <- Arca.TenantTables.by_parent(), do: table)

    # The server's people and its door exist before any athanor does.
    assert Enum.sort(unscoped -- documented) == ["server_allowlist", "users"]

    assert documented -- unscoped == []
  end

  test "sessions carry no scope; the person's standing is a users fact" do
    refute "scope" in Enum.map(columns("sessions"), & &1.name)
    user_names = Enum.map(columns("users"), & &1.name)

    for col <- ~w(email email_verified namespace status prefs admission),
        do: assert(col in user_names)

    # A person is made by an admission, recorded on their row; no provider
    # names them.
    refute "provider" in user_names

    # The platform administrator is a mark on the person's row, absent on
    # everyone else's.
    admin = Enum.find(columns("users"), &(&1.name == "platform_admin_at"))
    assert admin, "users.platform_admin_at is missing"
    refute admin.not_null?, "users.platform_admin_at is nullable"
  end

  test "a person and an athanor carry a positive standing generation, 1 at birth" do
    for table <- ~w(users athanors) do
      column = Enum.find(columns(table), &(&1.name == "security_generation"))
      assert column.not_null?, "#{table}.security_generation is NOT NULL"
      assert to_string(column.default) =~ "1", "#{table}.security_generation defaults to 1"
    end

    for schema <- [Arca.Schemas.User, Arca.Schemas.Athanor] do
      assert :security_generation in schema.__schema__(:fields)
    end

    now = NaiveDateTime.utc_now()

    athanor = fn generation ->
      %{
        id: "ath_gen_#{System.unique_integer([:positive])}",
        name: "Generation",
        slug: "generation-#{System.unique_integer([:positive])}",
        owner_user_id: "usr_gen_owner_#{System.unique_integer([:positive])}",
        created_by: "usr_schema",
        security_generation: generation,
        created_at: now,
        updated_at: now
      }
    end

    person = fn generation ->
      %{
        id: "usr_gen_#{System.unique_integer([:positive])}",
        admission: "open",
        security_generation: generation,
        first_seen_at: now,
        last_seen_at: now,
        created_at: now,
        updated_at: now
      }
    end

    assert :ok = insert_row("athanors", athanor.(1))
    assert :ok = insert_row("users", person.(1))

    for generation <- [0, -1] do
      assert :refused = insert_row("athanors", athanor.(generation))
      assert :refused = insert_row("users", person.(generation))
    end
  end

  test "a frame credential names its purpose, live unless minted for validation", %{
    declared: declared
  } do
    column = Enum.find(columns("frame_credentials"), &(&1.name == "purpose"))
    assert column.not_null?, "frame_credentials.purpose is NOT NULL"
    assert to_string(column.default) =~ "live", "frame_credentials.purpose defaults to live"

    fields =
      Arca.Schemas.FrameCredential.__schema__(:fields) |> Enum.map(&Atom.to_string/1)

    assert Enum.sort(fields) == Enum.sort(Map.keys(declared["frame_credentials"])),
           "Arca.Schemas.FrameCredential drifts from the frame_credentials table"

    assert %Arca.Schemas.FrameCredential{}.purpose == "live"
  end

  test "a schedule row names its kind, schedule unless a feed, and a live name is unique per kind",
       %{declared: declared} do
    columns = Map.new(columns("cron_schedules"), &{&1.name, &1})

    assert columns["kind"].not_null?, "cron_schedules.kind is NOT NULL"
    assert to_string(columns["kind"].default) =~ "schedule"

    for seq <- ~w(feed_fire_seq feed_result_seq) do
      assert columns[seq].not_null?, "cron_schedules.#{seq} is NOT NULL"
      assert to_string(columns[seq].default) =~ "0", "cron_schedules.#{seq} defaults to 0"
    end

    for optional <- ~w(feed_spec feed_result feed_result_at) do
      refute columns[optional].not_null?, "cron_schedules.#{optional} is nullable"
    end

    fields = Arca.Schemas.CronSchedule.__schema__(:fields) |> Enum.map(&Atom.to_string/1)

    assert Enum.sort(fields) == Enum.sort(Map.keys(declared["cron_schedules"])),
           "Arca.Schemas.CronSchedule drifts from the cron_schedules table"

    assert %Arca.Schemas.CronSchedule{}.kind == "schedule"

    indexes = index_names("cron_schedules")
    assert "cron_schedules_athanor_kind_name_active" in indexes
    refute "cron_schedules_athanor_name_active" in indexes
  end

  test "schedule occurrences are found by state, so recovery reads the open set and not the history" do
    # `Arca.ScheduleOccurrences.recoverable/1` reads every athanor's open
    # occurrences by state; the kept history is never scanned for them.
    assert "schedule_occurrences_state_claimed_at_index" in index_names("schedule_occurrences")
  end

  test "api_keys has no type or scope-type column, webhooks no scope-type; vault_entries has no system column" do
    fossil = "scope" <> "_type"
    refute fossil in Enum.map(columns("api_keys"), & &1.name)
    refute "type" in Enum.map(columns("api_keys"), & &1.name)
    refute fossil in Enum.map(columns("webhooks"), & &1.name)
    refute "system" in Enum.map(columns("vault_entries"), & &1.name)
  end

  # A workspace thread keeps no notes: its work stands as its cards.
  test "a thread keeps no notes column" do
    names = Enum.map(columns("threads"), & &1.name)
    assert "canvas" in names
    refute "notes" in names
  end

  test "an execution attempt is fenced and names the runner that attached to it" do
    columns = Map.new(columns("execution_attempts"), &{&1.name, &1})

    assert columns["fence"].not_null?
    refute columns["claimed_by"].not_null?
    assert columns["boot_id"].not_null?
    refute columns["service_id"].not_null?
  end

  test "an execution attempt stores the athanor standing it was admitted under, with no default" do
    column = Enum.find(columns("execution_attempts"), &(&1.name == "athanor_generation"))
    assert column.not_null?, "execution_attempts.athanor_generation is NOT NULL"
    assert is_nil(column.default), "execution_attempts.athanor_generation has no default"
    assert :athanor_generation in Arca.Schemas.ExecutionAttempt.__schema__(:fields)
  end

  test "a turn is fenced, pins its brain release and stores its recovery limit and its standing" do
    columns = Map.new(columns("turns"), &{&1.name, &1})

    assert columns["fence"].not_null?
    refute columns["brain_ref"].not_null?
    assert columns["thread_id"].not_null?

    # The limit is the assistant's policy, written when the turn starts: an
    # accepted turn has none, and storage never supplies one.
    refute columns["recovery_limit"].not_null?
    assert is_nil(columns["recovery_limit"].default)

    # The athanor's generation the turn was admitted at, taken when it
    # starts: null while it is only accepted, never storage's default.
    refute columns["athanor_generation"].not_null?
    assert is_nil(columns["athanor_generation"].default)
    assert :athanor_generation in Arca.Schemas.Turn.__schema__(:fields)

    # A turn is no execution: nothing of a root, a launch pause or its
    # reason is stored on it.
    for name <-
          ~w(root_execution_id attempt budget_id profile_id consent_id paused_reason launch_step_id) do
      refute Map.has_key?(columns, name), "turns.#{name} is gone"
    end
  end

  test "a turn writes no execution events; a schedule's occurrence names the turn its fire started" do
    refute "turn_id" in Enum.map(columns("execution_events"), & &1.name)

    column = Enum.find(columns("schedule_occurrences"), &(&1.name == "turn_id"))
    assert column, "schedule_occurrences.turn_id is missing"
    refute column.not_null?, "schedule_occurrences.turn_id is nullable"
    assert :turn_id in Arca.Schemas.ScheduleOccurrence.__schema__(:fields)
  end

  test "threads hold the messages" do
    assert Enum.find(columns("messages"), &(&1.name == "thread_id")).not_null?
    assert "turn_seq" in Enum.map(columns("threads"), & &1.name)
  end

  test "a card's rows, a thread's arrangement and canvas and a frame's thread have their columns" do
    nullable = fn table, name ->
      column = Enum.find(columns(table), &(&1.name == name))
      assert column, "#{table}.#{name} is missing"
      refute column.not_null?, "#{table}.#{name} is nullable"
    end

    for name <- ~w(card_id card_rev), do: nullable.("messages", name)
    for name <- ~w(arrangement browser_tabs canvas), do: nullable.("threads", name)
    nullable.("frame_credentials", "thread")

    # A card's rows in revision order, and a thread's cards by their first
    # rows: both partial, on SQLite.
    assert index_sql("messages_card_rows_index") =~ ~r/WHERE card_id IS NOT NULL$/

    assert index_sql("messages_card_first_rows_index") =~
             ~r/WHERE kind = 'card' AND card_id IS NULL$/

    # Only a workspace thread names a canvas, as the table's CHECK holds.
    canvas = "t:local.canvas"
    workspace = %{thread_row() | kind: "workspace", day: nil} |> Map.put(:workspace_state, "open")

    assert insert_row("threads", Map.put(workspace, :canvas, canvas)) == :ok
    assert insert_row("threads", Map.put(thread_row(), :canvas, canvas)) == :refused
  end

  test "a frame's state is one row a scope and key, found by athanor and scope; a shared thread's page and a seat's switch, archive and marks have their columns" do
    state = Map.new(columns("frame_state"), &{&1.name, &1})

    for name <- ~w(scope key revision updated_at), do: assert(state[name].not_null?, name)

    for name <- ~w(athanor_id value by by_kind sent_at),
        do: refute(state[name].not_null?, name)

    assert index_sql("frame_state_scope_key_index") =~
             ~r/^CREATE UNIQUE INDEX "?frame_state_scope_key_index"? ON "?frame_state"? \("?scope"?, "?key"?\)$/

    assert index_sql("frame_state_athanor_id_scope_index") =~
             ~r/^CREATE INDEX "?frame_state_athanor_id_scope_index"? ON "?frame_state"? \("?athanor_id"?, "?scope"?\)$/

    for name <- ~w(page_ref page_digest page_by) do
      column = Enum.find(columns("threads"), &(&1.name == name))
      assert column, "threads.#{name} is missing"
      refute column.not_null?, "threads.#{name} is nullable"
    end

    seat = Map.new(columns("thread_members"), &{&1.name, &1})

    assert seat["tell_aqua"].not_null?, "thread_members.tell_aqua is NOT NULL"
    assert seat["tell_aqua"].default in ["false", "0"], "thread_members.tell_aqua defaults off"
    refute Map.has_key?(seat, "send_mine") or Map.has_key?(seat, "send_others")

    for name <- ~w(told_seq told_revision archived_at),
        do: refute(seat[name].not_null?, name)
  end

  test "a program row is talked to one of four ways, and a connection row has a url" do
    programs = Map.new(columns("programs"), &{&1.name, &1})

    for column <- ~w(talk home console epoch created_by athanor_id),
        do: assert(programs[column].not_null?, "programs.#{column} may be null")

    for column <- ~w(command env timeout_ms tool_patterns hosts),
        do: refute(programs[column].not_null?, "programs.#{column} may not be null")

    refute Map.has_key?(programs, "url")
    refute Map.has_key?(programs, "headers")

    for talk <- ~w(terminal mcp brain browser), do: assert(:ok = insert_program(talk))

    for talk <- [nil, "driven", "http", "program", "stdio"] do
      assert :refused = insert_program(talk),
             "a program talked to as #{inspect(talk)} was accepted"
    end

    connections = Map.new(columns("connections"), &{&1.name, &1})

    for column <- ~w(url console epoch created_by athanor_id),
        do: assert(connections[column].not_null?, "connections.#{column} may be null")

    for column <- ~w(headers timeout_ms tool_patterns),
        do: refute(connections[column].not_null?, "connections.#{column} may not be null")

    for column <- ~w(command env talk home hosts),
        do: refute(Map.has_key?(connections, column), "connections carries #{column}")

    assert :ok = insert_connection("https://example.test/mcp")
    assert :refused = insert_connection(nil)
  end

  test "a storage unit is one pointer per athanor, root and key, published only by a commit" do
    columns = Map.new(columns("storage_units"), &{&1.name, &1})

    for column <- ~w(root unit_key state), do: assert(columns[column].not_null?)

    for column <- ~w(current_revision draft_writer_token),
        do: refute(columns[column].not_null?)

    # A pointer row says what is published and nothing about what was
    # published: a release's activation identity is the `entries`
    # row's, and the bytes' identity the journal's.
    refute Map.has_key?(columns, "release_digest")

    unit = unit_row("entries", "local/r/hello/1.0.0")
    assert :ok = insert_row("storage_units", unit)

    # The same key under the same root is the same unit; another root or
    # another athanor is not.
    assert :refused = insert_row("storage_units", %{unit | id: "su_twice"})
    assert :ok = insert_row("storage_units", %{unit | id: "su_aqua", root: "aqua"})
    assert :ok = insert_row("storage_units", %{unit | id: "su_theirs", athanor_id: "ath_theirs"})
  end

  test "a storage commit is appended per revision and names its unit within the athanor" do
    columns = Map.new(columns("storage_commits"), &{&1.name, &1})

    for column <- ~w(storage_unit_id new_revision content_identity commit_identity committed_at),
        do: assert(columns[column].not_null?)

    refute columns["prior_revision"].not_null?

    unit = unit_row("aqua", "roles/scribe.md")
    assert :ok = insert_row("storage_units", unit)

    # Append-only: every commit of the unit is one more row.
    assert :ok = insert_row("storage_commits", commit_row(unit, nil, "rev_1"))
    assert :ok = insert_row("storage_commits", commit_row(unit, "rev_1", "rev_2"))

    # A journal row for a unit the athanor does not hold is refused: the
    # composite key ties it to its unit's row, never across athanors.
    assert :refused = insert_row("storage_commits", commit_row(%{unit | id: "su_none"}, nil, "r"))

    assert :refused =
             insert_row(
               "storage_commits",
               commit_row(%{unit | athanor_id: "ath_theirs"}, nil, "r")
             )
  end

  test "one provisioning claim per athanor, fenced and leased, settled by an outcome" do
    columns = Map.new(columns("provisioning_claims"), &{&1.name, &1})

    for column <- ~w(owner attempt entry_kind lease_until fence),
        do: assert(columns[column].not_null?)

    for column <- ~w(outcome outcome_detail), do: refute(columns[column].not_null?)

    claim = claim_row("ath_claimed")
    assert :ok = insert_row("provisioning_claims", claim)

    # A second claim on the athanor is refused whoever takes it: the row is
    # taken over by compare-and-set, never duplicated.
    assert :refused =
             insert_row("provisioning_claims", %{
               claim
               | id: "pc_twice",
                 owner: "boot_2",
                 fence: 2
             })

    assert :ok =
             insert_row("provisioning_claims", %{claim | id: "pc_other", athanor_id: "ath_other"})
  end

  test "a storage write intent names its attempt and fence and belongs to an execution of its athanor" do
    columns = Map.new(columns("storage_write_intents"), &{&1.name, &1})

    for column <- ~w(execution_id attempt fence runner op path state inserted_at),
        do: assert(columns[column].not_null?)

    for column <- ~w(bytes reason settled_at), do: refute(columns[column].not_null?)

    {:ok, %{execution: execution, attempt: attempt}} =
      Arca.Execution.admit(
        Arca.Test.SuiteBoot.instance(),
        %{
          id: "exec_schema_#{System.unique_integer([:positive])}",
          reference: "r:local.schema:0.1.0",
          user_id: "usr_schema",
          athanor_id: "ath_schema",
          function: "api#run",
          input: "{}",
          origin: :programmatic
        },
        Arca.Test.Actor.standing("ath_schema")
      )

    intent = %{
      id: "swi_#{System.unique_integer([:positive])}",
      athanor_id: "ath_schema",
      execution_id: execution.id,
      attempt: attempt.attempt,
      fence: 1,
      runner: "runner_schema",
      op: "put",
      path: "data/a.txt",
      state: "pending",
      inserted_at: NaiveDateTime.utc_now()
    }

    # One attempt writes one path as often as it likes: each write is a row.
    assert :ok = insert_row("storage_write_intents", intent)
    assert :ok = insert_row("storage_write_intents", %{intent | id: "swi_again"})

    # An intent for an execution the athanor does not hold is refused.
    assert :refused =
             insert_row("storage_write_intents", %{
               intent
               | id: "swi_none",
                 execution_id: "exec_0"
             })

    assert :refused =
             insert_row("storage_write_intents", %{
               intent
               | id: "swi_theirs",
                 athanor_id: "ath_theirs"
             })
  end

  test "the storage, claim, server and thread schemas carry exactly their tables' columns",
       %{declared: declared} do
    for schema <- [
          Arca.Schemas.StorageUnit,
          Arca.Schemas.StorageCommit,
          Arca.Schemas.ProvisioningClaim,
          Arca.Schemas.StorageWriteIntent,
          Arca.Schemas.ObjectRevision,
          Arca.Schemas.ObjectGeneration,
          Arca.Schemas.Lease,
          Arca.Schemas.JobClaim,
          Arca.Schemas.RateWindow,
          Arca.Schemas.Program,
          Arca.Schemas.Connection,
          Arca.Schemas.Thread,
          Arca.Schemas.Turn,
          Arca.Schemas.Message,
          Arca.Schemas.SharedThreadMember,
          Arca.Schemas.FrameState
        ] do
      table = schema.__schema__(:source)
      fields = schema.__schema__(:fields) |> Enum.map(&Atom.to_string/1) |> Enum.sort()

      assert fields == Enum.sort(Map.keys(declared[table])),
             "#{inspect(schema)} drifts from the #{table} table"
    end
  end

  test "the recorded fingerprint is the digest of the migration sources on disk" do
    digest =
      @migration
      |> Prima.Test.SourceTree.files!()
      |> Enum.sort()
      |> Enum.map_join(fn path ->
        Path.basename(path) <> "\n" <> Prima.Test.SourceTree.read(path)
      end)
      |> Prima.Digest.sha256_hex()

    # The baseline is edited in place and records this digest as it builds
    # the schema, so every edit of it leaves a database built from the
    # version before carrying a
    # fingerprint that is no longer this release's.
    # `Arca.SchemaFingerprintTest` covers the refusal that follows; this
    # covers what makes the refusal fire at all.
    assert Arca.SchemaFingerprint.current() == digest
    assert {:ok, ^digest} = Arca.ServerMetaStorage.get(Arca.SchemaFingerprint.key())
  end

  test "the lease is one row, one opening's while it stands, and a takeover fences its predecessor" do
    columns = Map.new(columns("leases"), &{&1.name, &1})

    for column <- ~w(node owner generation fence lease_until taken_at),
        do: assert(columns[column].not_null?)

    assert :ok = insert_row("leases", lease_row(1, "activation_a", 60))

    # One row, whoever holds it: a successor takes its predecessor's row
    # over instead of opening a second one beside it, under the same key
    # or another.
    assert :refused = insert_row("leases", lease_row(1, "activation_b", 60))
    assert :refused = insert_row("leases", lease_row(2, "activation_b", 60))

    # A live lease is nobody else's to take.
    assert took_over("activation_b") == 0
    assert %{owner: "activation_a", generation: 1, fence: 1} = lease()

    expire()
    assert took_over("activation_b") == 1

    # The take raises both: the generation the successor stamps outward,
    # and the row's write token.
    assert %{owner: "activation_b", generation: 2, fence: 2} = lease()

    # The predecessor still believes it holds, and writes nothing: its
    # renew names the fence it read.
    assert renewed("activation_a", 1) == 0
    assert renewed("activation_b", 2) == 1
    assert %{owner: "activation_b", generation: 2, fence: 3} = lease()
  end

  test "a job claim is one per kind and key, taken over and never duplicated" do
    columns = Map.new(columns("job_claims"), &{&1.name, &1})

    for column <- ~w(kind key owner lease_until fence), do: assert(columns[column].not_null?)
    refute columns["detail"].not_null?

    key = "svc-#{System.unique_integer([:positive])}"
    claim = job_claim_row("worker_watch", key)
    assert :ok = insert_row("job_claims", claim)

    # One claim per job, whoever takes it.
    assert :refused =
             insert_row("job_claims", %{claim | id: "jcl_twice", owner: "boot_b", fence: 2})

    # The same key under another kind is another job.
    assert :ok = insert_row("job_claims", %{claim | id: "jcl_other", kind: "seed_release"})

    assert "worker_watch" in Arca.Schemas.JobClaim.kinds()
  end

  test "a rate window is one row per athanor and bucket, and is the athanor's to erase" do
    columns = Map.new(columns("rate_windows"), &{&1.name, &1})

    for column <- ~w(athanor_id bucket window_start window_ms count prior_count),
        do: assert(columns[column].not_null?)

    bucket = "local/r/rate/#{System.unique_integer([:positive])}"
    window = rate_window_row("ath_schema", bucket)
    assert :ok = insert_row("rate_windows", window)
    assert :refused = insert_row("rate_windows", %{window | id: "rw_twice"})

    # The bucket is the athanor's: another athanor's window of the same name
    # is a different row, and the roster says whose it is to delete.
    assert :ok =
             insert_row("rate_windows", %{window | id: "rw_theirs", athanor_id: "ath_theirs"})

    assert "rate_windows" in Arca.TenantTables.roster()
  end

  test "a thread claim lands once, and only on the consumed sequence the claimant read" do
    thread = thread_row()
    assert :ok = insert_row("threads", thread)

    # The claim names the turn AND the sequence it read.
    assert claimed(thread.id, "trn_first", 0) == 1
    assert %{active_turn_id: "trn_first", turn_seq: 0} = thread_state(thread.id)

    # A second member reading the same row claims nothing: the thread is
    # held, and holding it is not something a peer takes over.
    assert claimed(thread.id, "trn_second", 0) == 0

    assert released(thread.id, "trn_first") == 1
    assert %{active_turn_id: nil} = thread_state(thread.id)

    # Another member accepted the next message while this one was deciding:
    # the sequence moved, so the claim it had prepared writes nothing.
    consume(thread.id, 1)
    assert claimed(thread.id, "trn_stale", 0) == 0
    assert %{active_turn_id: nil, turn_seq: 1} = thread_state(thread.id)

    assert claimed(thread.id, "trn_fresh", 1) == 1
    assert %{active_turn_id: "trn_fresh", turn_seq: 1} = thread_state(thread.id)
  end

  # --------------------------------------------------------------------------
  # The migration's declarations

  # `%{table => %{column => %{not_null?:, primary_key?:}}}` from every
  # `create table(...) do ... end` in the migration source.
  defp declared_tables(source) do
    {_ast, tables} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk(%{}, fn
        {:create, _, [{:table, _, [name | _]}, [do: body]]} = node, acc ->
          {node, Map.put(acc, Atom.to_string(name), declared_columns(body))}

        node, acc ->
          {node, acc}
      end)

    tables
  end

  defp declared_columns({:__block__, _, statements}), do: declared_columns(statements)

  defp declared_columns(statements) when is_list(statements),
    do: Enum.reduce(statements, %{}, &column/2)

  defp declared_columns(statement), do: declared_columns([statement])

  defp column({:add, _, [name, _type | rest]}, acc) do
    opts = List.first(rest, [])

    Map.put(acc, Atom.to_string(name), %{
      not_null?: Keyword.get(opts, :null) == false,
      primary_key?: Keyword.get(opts, :primary_key, false)
    })
  end

  defp column({:timestamps, _, args}, acc) do
    opts = List.first(args, [])

    for field <- [:inserted_at, :updated_at],
        Keyword.get(opts, field) != false,
        into: acc,
        do: {Atom.to_string(field), %{not_null?: true, primary_key?: false}}
  end

  defp column(_statement, acc), do: acc

  # --------------------------------------------------------------------------
  # Introspection

  defp index_names(table) do
    Arca.Repo.query!(
      "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = ?1",
      [table]
    ).rows
    |> List.flatten()
  end

  defp index_sql(name) do
    [[sql]] = Arca.Repo.query!("SELECT sql FROM sqlite_master WHERE name = ?1", [name]).rows
    sql
  end

  defp table_names do
    rows =
      Arca.Repo.query!(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
      ).rows

    List.flatten(rows) -- ["schema_migrations"]
  end

  defp columns(table) do
    # cid, name, type, notnull, dflt_value, pk
    Arca.Repo.query!("PRAGMA table_info(#{table})").rows
    |> Enum.map(fn [_cid, name, _type, notnull, default, _pk] ->
      %{name: name, not_null?: notnull == 1, default: default}
    end)
  end

  defp insert_program(talk) do
    now = NaiveDateTime.utc_now()

    insert_row("programs", %{
      id: "mcp_#{System.unique_integer([:positive])}",
      name: "program-#{System.unique_integer([:positive])}",
      talk: talk,
      epoch: 1,
      created_by: "usr_schema",
      athanor_id: "ath_schema",
      inserted_at: now,
      updated_at: now
    })
  end

  defp insert_connection(url) do
    now = NaiveDateTime.utc_now()

    insert_row("connections", %{
      id: "mcp_#{System.unique_integer([:positive])}",
      name: "connection-#{System.unique_integer([:positive])}",
      url: url,
      epoch: 1,
      created_by: "usr_schema",
      athanor_id: "ath_schema",
      inserted_at: now,
      updated_at: now
    })
  end

  defp unit_row(root, unit_key) do
    now = NaiveDateTime.utc_now()

    %{
      id: "su_#{System.unique_integer([:positive])}",
      athanor_id: "ath_schema",
      root: root,
      unit_key: unit_key,
      state: "draft",
      inserted_at: now,
      updated_at: now
    }
  end

  defp commit_row(unit, prior_revision, new_revision) do
    %{
      id: "sc_#{System.unique_integer([:positive])}",
      athanor_id: unit.athanor_id,
      storage_unit_id: unit.id,
      prior_revision: prior_revision,
      new_revision: new_revision,
      content_identity: "sha256:#{new_revision}",
      commit_identity: "usr_schema",
      committed_at: NaiveDateTime.utc_now()
    }
  end

  defp claim_row(athanor_id) do
    now = NaiveDateTime.utc_now()

    %{
      id: "pc_#{System.unique_integer([:positive])}",
      athanor_id: athanor_id,
      owner: "boot_1",
      attempt: "att_1",
      entry_kind: "first_need",
      lease_until: NaiveDateTime.add(now, 60, :second),
      fence: 1,
      inserted_at: now,
      updated_at: now
    }
  end

  defp lease_row(id, owner, lease_seconds) do
    now = NaiveDateTime.utc_now()

    %{
      id: id,
      node: "nonode@test",
      owner: owner,
      generation: 1,
      fence: 1,
      lease_until: NaiveDateTime.add(now, lease_seconds, :second),
      taken_at: now,
      release: "0.0.0-baseline",
      inserted_at: now,
      updated_at: now
    }
  end

  defp lease do
    [[owner, generation, fence]] =
      query("SELECT owner, generation, fence FROM leases WHERE id = 1", []).rows

    %{owner: owner, generation: generation, fence: fence}
  end

  defp expire do
    past = NaiveDateTime.add(NaiveDateTime.utc_now(), -1, :second)
    query("UPDATE leases SET lease_until = ? WHERE id = 1", [past])
  end

  # The take: only past the lease, and it raises both numbers at once.
  defp took_over(owner) do
    now = NaiveDateTime.utc_now()

    query(
      """
      UPDATE leases
         SET owner = ?, generation = generation + 1, fence = fence + 1,
             lease_until = ?, taken_at = ?, updated_at = ?
       WHERE id = 1 AND lease_until <= ?
      """,
      [owner, NaiveDateTime.add(now, 60, :second), now, now, now]
    ).num_rows
  end

  # The renew: the fence the caller read is what admits it.
  defp renewed(owner, fence) do
    now = NaiveDateTime.utc_now()

    query(
      """
      UPDATE leases
         SET lease_until = ?, fence = fence + 1, updated_at = ?
       WHERE id = 1 AND owner = ? AND fence = ?
      """,
      [NaiveDateTime.add(now, 60, :second), now, owner, fence]
    ).num_rows
  end

  defp job_claim_row(kind, key) do
    now = NaiveDateTime.utc_now()

    %{
      id: "jcl_#{System.unique_integer([:positive])}",
      kind: kind,
      key: key,
      owner: "boot_a",
      lease_until: NaiveDateTime.add(now, 60, :second),
      fence: 1,
      inserted_at: now,
      updated_at: now
    }
  end

  defp rate_window_row(athanor_id, bucket) do
    now = NaiveDateTime.utc_now()

    %{
      id: "rw_#{System.unique_integer([:positive])}",
      athanor_id: athanor_id,
      bucket: bucket,
      window_start: now,
      window_ms: 60_000,
      count: 1,
      prior_count: 0,
      inserted_at: now,
      updated_at: now
    }
  end

  defp thread_row do
    now = NaiveDateTime.utc_now()

    %{
      id: "thr_#{System.unique_integer([:positive])}",
      athanor_id: "ath_schema",
      kind: "daily",
      day: Arca.Test.Days.next(),
      title: "Claimed",
      created_by: "usr_schema",
      turn_seq: 0,
      inserted_at: now,
      updated_at: now
    }
  end

  defp thread_state(thread_id) do
    [[active, seq]] =
      query("SELECT active_turn_id, turn_seq FROM threads WHERE id = ?", [thread_id]).rows

    %{active_turn_id: active, turn_seq: seq}
  end

  # The thread claim: one statement naming the turn and the consumed
  # sequence the claimant read.
  defp claimed(thread_id, turn_id, expected_seq) do
    query(
      """
      UPDATE threads SET active_turn_id = ?
       WHERE id = ? AND athanor_id = ? AND active_turn_id IS NULL AND turn_seq = ?
      """,
      [turn_id, thread_id, "ath_schema", expected_seq]
    ).num_rows
  end

  defp released(thread_id, turn_id) do
    query(
      "UPDATE threads SET active_turn_id = NULL WHERE id = ? AND active_turn_id = ?",
      [thread_id, turn_id]
    ).num_rows
  end

  defp consume(thread_id, seq) do
    query("UPDATE threads SET turn_seq = ? WHERE id = ?", [seq, thread_id])
  end

  defp query(sql, params), do: Arca.Repo.query!(sql, params)

  # One row inside its own savepoint, so a refused insert leaves the
  # sandbox's transaction usable.
  defp insert_row(table, row) do
    Arca.Repo.transaction(fn -> Arca.Repo.insert_all(table, [row]) end)
    :ok
  rescue
    _refused in Arca.Repo.Errors.db_errors() -> :refused
  end
end
