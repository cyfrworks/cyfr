# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.StorageReserveTest do
  @moduledoc """
  The storage reserve (`Cyfr.StorageReserve`, `ARCHITECTURE.md` §6.9),
  under a free-space reading the test sets: the latch and the reserve
  file it keeps, and what the gate, Arca's write gate and the decision log
  do while it reads `depleted`.

  A device removal completes through the gate while depleted, its
  confirmation read by its `request`, proven and spent, while a note
  write is refused and an ordinary confirmation beside it can be neither
  read, proven nor spent. The latch stays `depleted` across the polls
  after the free and across a restart until the space is above the mark
  plus the reserve, a failed allocation is `depleted`, and a reserve
  directory the boot cannot use refuses the boot.
  """

  # The latch is the suite's opening's, read by every write: one test at a time.
  use ExUnit.Case, async: false

  # Each test's scratch directory is under System.tmp_dir!(), which the runner
  # keys per partition, so two runs in one checkout never share one. Its
  # removal is registered before it is made.
  setup do
    dir = Path.join(System.tmp_dir!(), "storage_reserve_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(dir)
    {:ok, tmp_dir: dir}
  end

  import Ecto.Query, only: [from: 2]

  alias Sanctum.Context

  # A reserve small enough for any test filesystem.
  @bytes 64 * 1024

  defmodule Disk do
    @moduledoc false
    # The free space the test sets, per path or for every path, and an
    # allocation that fails when the test says so; otherwise the real
    # allocation, so the reserve file is a real file of the real size. Set
    # for every path, they are one filesystem; set per path, each path is
    # a filesystem of its own.
    # Every allocation's file is recorded, in order, and a made file takes
    # its bytes from the free space of its directory, as a filesystem does.

    def start_link,
      do: Agent.start_link(fn -> %{free: nil, fail: false, made: []} end, name: __MODULE__)

    def set_free(free), do: Agent.update(__MODULE__, &%{&1 | free: free})
    def fail_allocation(fail?), do: Agent.update(__MODULE__, &%{&1 | fail: fail?})
    def made, do: Agent.get(__MODULE__, &Enum.reverse(&1.made))

    def free_bytes(path) do
      case Agent.get(__MODULE__, & &1.free) do
        free when is_integer(free) -> {:ok, free}
        %{^path => free} when is_integer(free) -> {:ok, free}
        _unread -> {:error, :unread}
      end
    end

    def device(path) do
      case Agent.get(__MODULE__, & &1.free) do
        free when is_map(free) -> {:ok, path}
        _one -> {:ok, :one}
      end
    end

    def allocate(file, bytes) do
      Agent.update(__MODULE__, &%{&1 | made: [file | &1.made]})

      cond do
        Agent.get(__MODULE__, & &1.fail) -> {:error, :enospc}
        Cyfr.StorageReserve.Disk.allocate(file, bytes) == :ok -> take(Path.dirname(file), bytes)
      end
    end

    defp take(directory, bytes) do
      Agent.update(__MODULE__, fn
        %{free: free} = disk when is_integer(free) ->
          %{disk | free: free - bytes}

        %{free: %{^directory => free} = free_at} = disk ->
          %{disk | free: %{free_at | directory => free - bytes}}
      end)
    end
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Prima.Test.RateLimiter.reset!()
    # Restores registered before anything changes them.
    on_exit(fn ->
      Arca.StorageReserve.put(instance(), :ok)
      Prima.Test.RateLimiter.reset!()
    end)

    start_supervised!(%{id: Disk, start: {Disk, :start_link, []}})
    :ok
  end

  # The suite's opening's monitor over `directory`, polling only when asked.
  defp monitor(directory, opts \\ []) do
    opts =
      Keyword.merge(
        [
          instance: Arca.Test.SuiteBoot.instance(),
          name: __MODULE__.Monitor,
          bytes: @bytes,
          directory: directory,
          roots: [],
          disk: Disk,
          interval: :infinity
        ],
        opts
      )

    {Cyfr.StorageReserve, opts}
  end

  defp start!(directory, opts \\ []) do
    spec = monitor(directory, opts)
    pid = start_supervised!(spec)
    {pid, spec}
  end

  defp reserve_file(directory), do: Cyfr.StorageReserve.file(directory)

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp held?(directory),
    do: match?({:ok, %File.Stat{size: @bytes}}, File.stat(reserve_file(directory)))

  defp reserve_refusal?({:error, %Prima.Refusal{class: :unavailable, reason: reason}}),
    do: reason == {:unavailable, :storage_reserve}

  defp reserve_refusal?(_answer), do: false

  describe "the latch" do
    test "a boot with room preallocates the reserve file and reads ok", %{tmp_dir: dir} do
      Disk.set_free(10 * @bytes)
      {pid, _spec} = start!(dir)

      assert Arca.StorageReserve.state(instance()) == :ok
      assert held?(dir)
      assert Cyfr.StorageReserve.poll(pid) == :ok
    end

    test "below the mark the latch is depleted and the file freed; the polls after stay depleted",
         %{tmp_dir: dir} do
      Disk.set_free(10 * @bytes)
      {pid, _spec} = start!(dir)

      Disk.set_free(@bytes - 1)
      assert Cyfr.StorageReserve.poll(pid) == :depleted
      assert Arca.StorageReserve.depleted?(instance())
      refute File.exists?(reserve_file(dir))

      # The freed file's bytes are back on the filesystem: the reading
      # rises by the reserve, and is still not headroom.
      Disk.set_free(2 * @bytes - 1)
      assert Cyfr.StorageReserve.poll(pid) == :depleted
      assert Cyfr.StorageReserve.poll(pid) == :depleted
      Disk.set_free(2 * @bytes)
      assert Cyfr.StorageReserve.poll(pid) == :depleted
      refute File.exists?(reserve_file(dir))
    end

    test "a restart while depleted stays depleted", %{tmp_dir: dir} do
      Disk.set_free(10 * @bytes)
      {pid, spec} = start!(dir)
      Disk.set_free(@bytes - 1)
      assert Cyfr.StorageReserve.poll(pid) == :depleted

      :ok = stop_supervised(Cyfr.StorageReserve)
      # A new opening's latch, before its monitor derives it.
      Arca.StorageReserve.put(instance(), :ok)

      # Back above the mark, but not above the mark plus the reserve.
      Disk.set_free(2 * @bytes - 1)
      start_supervised!(spec)
      assert Arca.StorageReserve.state(instance()) == :depleted
      refute File.exists?(reserve_file(dir))
    end

    test "replenishment above the mark plus the reserve allocates the file and returns to ok",
         %{tmp_dir: dir} do
      Disk.set_free(10 * @bytes)
      {pid, _spec} = start!(dir)
      Disk.set_free(@bytes - 1)
      assert Cyfr.StorageReserve.poll(pid) == :depleted

      Disk.set_free(2 * @bytes + 1)
      assert Cyfr.StorageReserve.poll(pid) == :ok
      assert Arca.StorageReserve.state(instance()) == :ok
      assert held?(dir)
    end

    test "a boot under the mark, a failed reading and a failed allocation are each depleted",
         %{tmp_dir: dir} do
      Disk.set_free(@bytes - 1)
      start!(dir)
      refute File.exists?(reserve_file(dir))
      assert Arca.StorageReserve.state(instance()) == :depleted
      :ok = stop_supervised(Cyfr.StorageReserve)

      # A local root whose reading fails (the reserve's own directory
      # refuses the boot instead, below).
      Arca.StorageReserve.put(instance(), :ok)
      Disk.set_free(nil)
      start!(nil, roots: [dir])
      assert Arca.StorageReserve.state(instance()) == :depleted
      :ok = stop_supervised(Cyfr.StorageReserve)

      Arca.StorageReserve.put(instance(), :ok)
      Disk.set_free(10 * @bytes)
      Disk.fail_allocation(true)
      {pid, _spec} = start!(dir)
      assert Arca.StorageReserve.state(instance()) == :depleted
      refute File.exists?(reserve_file(dir))

      # Allocated once the filesystem takes it.
      Disk.fail_allocation(false)
      assert Cyfr.StorageReserve.poll(pid) == :ok
      assert held?(dir)

      # A reading that fails while ok is depleted too.
      Disk.set_free(nil)
      assert Cyfr.StorageReserve.poll(pid) == :depleted
      refute File.exists?(reserve_file(dir))
    end

    test "a held file at boot keeps the latch ok between the mark and the mark plus the reserve",
         %{tmp_dir: dir} do
      Disk.set_free(10 * @bytes)
      start!(dir)
      :ok = stop_supervised(Cyfr.StorageReserve)
      assert held?(dir)

      Disk.set_free(@bytes + 1)
      start!(dir)
      assert Arca.StorageReserve.state(instance()) == :ok
    end

    test "a stray message is dropped, and the monitor keeps its latch", %{tmp_dir: dir} do
      Disk.set_free(10 * @bytes)
      {pid, _spec} = start!(dir)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(pid, {:unexpected, "a value"})
          assert Cyfr.StorageReserve.poll(pid) == :ok
        end)

      assert log =~ "[Cyfr.StorageReserve] unexpected message"
      refute log =~ "a value"
    end

    test "with no directory the local roots alone are read, and with none nothing is" do
      Disk.set_free(@bytes - 1)
      start!(nil, roots: ["/a/root"])
      assert Arca.StorageReserve.state(instance()) == :depleted
      :ok = stop_supervised(Cyfr.StorageReserve)

      start!(nil, roots: [])
      assert Arca.StorageReserve.state(instance()) == :ok
    end
  end

  describe "the boot's refusals" do
    test "a directory that does not exist, is not writable or reports no free space",
         %{tmp_dir: dir} do
      Disk.set_free(10 * @bytes)
      Process.flag(:trap_exit, true)

      missing = Path.join(dir, "missing")

      assert {:error, {{:storage_reserve_path, :not_found}, _}} =
               start_supervised(monitor(missing))

      locked = Path.join(dir, "locked")
      File.mkdir_p!(locked)
      on_exit(fn -> File.chmod(locked, 0o700) end)
      File.chmod!(locked, 0o500)

      assert {:error, {{:storage_reserve_path, :not_writable}, _}} =
               start_supervised(monitor(locked))

      Disk.set_free(nil)

      assert {:error, {{:storage_reserve_path, :no_free_space_reading}, _}} =
               start_supervised(monitor(dir))
    end

    test "the size is a whole number of bytes from 1, defaulting to 64 MiB; 0 is refused" do
      env = fn vars -> &Map.get(vars, &1) end

      assert {:ok, %{bytes: 67_108_864, path: "/srv/cyfr/db"}} =
               Cyfr.RuntimeConfig.resolve_storage_reserve(env.(%{}), "/srv/cyfr/db/cyfr.db")

      assert {:ok, %{bytes: 1, path: "/srv/reserve"}} =
               Cyfr.RuntimeConfig.resolve_storage_reserve(
                 env.(%{
                   "CYFR_STORAGE_RESERVE_BYTES" => "1",
                   "CYFR_STORAGE_RESERVE_PATH" => "/srv/reserve"
                 }),
                 "/srv/cyfr.db"
               )

      for refused <- ["0", "-1", "64MiB", "1.5", "1099511627777"] do
        assert {:error, message} =
                 Cyfr.RuntimeConfig.resolve_storage_reserve(
                   env.(%{"CYFR_STORAGE_RESERVE_BYTES" => refused}),
                   "/srv/cyfr.db"
                 )

        assert message =~ "CYFR_STORAGE_RESERVE_BYTES"
      end

      assert {:error, message} =
               Cyfr.RuntimeConfig.resolve_storage_reserve(
                 env.(%{"CYFR_STORAGE_RESERVE_PATH" => " "}),
                 "/srv/cyfr.db"
               )

      assert message =~ "CYFR_STORAGE_RESERVE_PATH"
    end
  end

  describe "the filesystem" do
    test "reads a real free space and allocates a real file", %{tmp_dir: dir} do
      assert {:ok, free} = Cyfr.StorageReserve.Disk.free_bytes(dir)
      assert is_integer(free) and free > 0

      file = Path.join(dir, "reserve")
      assert :ok = Cyfr.StorageReserve.Disk.allocate(file, 3 * 4096 + 5)
      assert {:ok, %File.Stat{size: 12_293}} = File.stat(file)
      # Allocated again in place, and shortened to the size asked.
      assert :ok = Cyfr.StorageReserve.Disk.allocate(file, 4096)
      assert {:ok, %File.Stat{size: 4096}} = File.stat(file)

      assert {:error, _unread} = Cyfr.StorageReserve.Disk.free_bytes(Path.join(dir, "missing"))
    end

    test "a monitor reads its filesystems through the machine's readings", %{tmp_dir: dir} do
      start_supervised!(
        {Cyfr.StorageReserve,
         instance: instance(),
         name: __MODULE__.Monitor,
         bytes: @bytes,
         directory: dir,
         roots: [],
         interval: :infinity}
      )

      {:ok, device} = Cyfr.StorageReserve.Disk.device(dir)
      kept = :ets.tab2list(Cyfr.StorageReserve.Readings)
      assert Enum.any?(kept, &match?({{_interval, ^device}, {:ok, _free}}, &1))
    end
  end

  describe "while depleted" do
    setup %{tmp_dir: dir} do
      # The deployment's directory, whose account pages a passkey's proof
      # comes from.
      Sanctum.Test.Newcomers.directory!()
      seated = seated!()
      authenticator = Sanctum.TestContext.passkey!(seated.user.id)
      device = pair!(seated.session_ctx)

      Disk.set_free(10 * @bytes)
      {pid, _spec} = start!(dir)
      Map.merge(seated, %{authenticator: authenticator, device: device, monitor: pid})
    end

    test "a device removal completes, read by its request, while a note write is refused",
         %{session_ctx: ctx, authenticator: authenticator, device: device, monitor: pid} do
      Disk.set_free(@bytes - 1)
      assert Cyfr.StorageReserve.poll(pid) == :depleted

      # The note: refused at the gate, and by Arca's write gate below it.
      assert reserve_refusal?(
               call(ctx, "notes", "keep", %{"name" => "reserve", "content" => "a note"})
             )

      assert {:error, {:unavailable, :storage_reserve}} =
               Arca.put(Context.actor(ctx), ["notes", "reserve.md"], "a note")

      # The removal opens its confirmation…
      assert {:error, {:confirmation_required, %{id: id}}} =
               call(ctx, "pairing", "remove", %{"client_id" => device.client_id})

      ref = Prima.Confirmation.ref(id)

      # …which the list shows, and its request reads alone.
      assert {:ok, %{confirmations: [%{ref: ^ref}]}} =
               call(ctx, "confirmation", "pending", %{})

      assert {:ok, %{confirmations: [entry]}} =
               call(ctx, "confirmation", "pending", %{"request" => ref})

      assert entry.ref == ref
      assert entry.operation == "pairing.remove"

      # The proof, then the removal repeated naming it.
      assert {:ok, %{state: "confirmed"}} =
               call(ctx, "confirmation", "confirm", proof(ctx, ref, authenticator))

      assert {:ok, %{client_id: client_id, standing: standing}} =
               call(%{ctx | confirmation_id: id}, "pairing", "remove", %{
                 "client_id" => device.client_id
               })

      assert client_id == device.client_id
      assert standing == "removed"

      # Committed: read back from the store, listed as removed.
      assert {:ok, %{clients: clients}} = call(ctx, "pairing", "list", %{})
      assert [%{standing: "removed"}] = Enum.filter(clients, &(&1.client_id == device.client_id))
    end

    test "an ordinary confirmation beside it is neither read, proven, cancelled nor spent",
         %{session_ctx: ctx, authenticator: authenticator, device: device, monitor: pid} do
      assert {:error, {:confirmation_required, %{id: ordinary_id}}} =
               call(ctx, "vault", "create", entry())

      ordinary = Prima.Confirmation.ref(ordinary_id)

      {:ok, %{confirmations: [_listed]}} =
        call(ctx, "confirmation", "pending", %{"request" => ordinary})

      answered = proof(ctx, ordinary, authenticator)

      Disk.set_free(@bytes - 1)
      assert Cyfr.StorageReserve.poll(pid) == :depleted

      assert {:error, {:confirmation_required, %{id: flagged_id}}} =
               call(ctx, "pairing", "remove", %{"client_id" => device.client_id})

      flagged = Prima.Confirmation.ref(flagged_id)

      # The list answers the flagged request's record alone; the ordinary
      # one is never in it, nor read by its ref.
      assert {:ok, %{confirmations: [%{ref: ^flagged}]}} =
               call(ctx, "confirmation", "pending", %{})

      assert reserve_refusal?(call(ctx, "confirmation", "pending", %{"request" => ordinary}))

      assert reserve_refusal?(call(ctx, "confirmation", "confirm", answered))

      assert reserve_refusal?(call(ctx, "confirmation", "request", %{"ref" => ordinary}))

      assert reserve_refusal?(call(ctx, "confirmation", "cancel", %{"ref" => ordinary}))

      assert reserve_refusal?(
               call(%{ctx | confirmation_id: ordinary_id}, "vault", "create", entry())
             )

      # A ref that names no record is refused alike.
      assert reserve_refusal?(call(ctx, "confirmation", "pending", %{"request" => "cnr_none"}))

      # The flagged request's record alone answers, and the ordinary one
      # still waits, untouched.
      assert {:ok, %{confirmations: [%{ref: ^flagged}]}} =
               call(ctx, "confirmation", "pending", %{"request" => flagged})

      assert {:ok, %{state: "pending"}} =
               Arca.PendingConfirmations.get(Context.actor(ctx), ordinary)

      # Cancelled by its ref, as the flagged request's own closure.
      assert {:ok, %{ref: ^flagged}} = call(ctx, "confirmation", "cancel", %{"ref" => flagged})
    end

    test "a read is admitted and spends no reserve; the decision log and Arca's writes refuse",
         %{session_ctx: ctx, monitor: pid} do
      actor = Context.actor(ctx)
      :ok = Arca.put(actor, ["data", "kept"], "kept")

      Disk.set_free(@bytes - 1)
      assert Cyfr.StorageReserve.poll(pid) == :depleted

      request_id = Prima.UUID7.request_id()
      ctx = %{ctx | request_id: request_id}

      assert {:ok, %{clients: clients}} = call(ctx, "pairing", "list", %{})
      assert [_device] = Enum.reject(clients, &(&1.holder_kind == "platform"))
      assert {:ok, _whoami} = call(ctx, "session", "whoami", %{})

      # Neither admission was written: the log refuses rather than spend.
      assert Arca.Repo.all(
               from(d in Arca.Schemas.DecisionLog, where: d.request_id == ^request_id)
             ) == []

      decision = %Prima.Decision{
        call_id: Sanctum.Decisions.call_id!(nil),
        request_id: request_id,
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        plane: :external,
        tool: "pairing",
        action: "list",
        inserted_at: DateTime.utc_now(),
        admission: :admitted
      }

      assert {:error, %Arca.DecisionLog.AuditFailure{kind: :storage_reserve, stage: :append}} =
               Arca.DecisionLog.append(Context.actor(ctx), decision)

      # An object of the athanor is refused; a delete still reclaims space.
      assert {:error, {:unavailable, :storage_reserve}} = Arca.put(actor, ["data", "x"], "x")
      assert {:error, {:unavailable, :storage_reserve}} = Arca.append(actor, ["data", "y"], "y")
      assert :ok = Arca.delete(actor, ["data", "kept"])
      assert {:error, :not_found} = Arca.get(actor, ["data", "kept"])
    end

    test "Arca's refusal reaching a surface renders as unavailable, in the table's sentence",
         %{session_ctx: ctx, monitor: pid} do
      Disk.set_free(@bytes - 1)
      assert Cyfr.StorageReserve.poll(pid) == :depleted

      assert {:error, reason} = Arca.put(Context.actor(ctx), ["data", "x"], "x")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %Prima.Refusal{class: :unavailable, reason: ^reason, message: message} =
                   Sanctum.Refusals.classify(reason)

          assert message =~ "nearly out of storage"
          assert Sanctum.Refusals.render(reason) == message
        end)

      refute log =~ "unexpected"

      # The gate's own refusal is the same row.
      assert {:error, %Prima.Refusal{message: gate_message}} =
               call(ctx, "notes", "keep", %{"name" => "reserve", "content" => "a note"})

      assert gate_message == Sanctum.Refusals.render(reason)
    end

    test "the cell's own claims are written while depleted", %{monitor: pid} do
      Disk.set_free(@bytes - 1)
      assert Cyfr.StorageReserve.poll(pid) == :depleted

      key = "storage-reserve-#{System.unique_integer([:positive])}"

      assert {:ok, _claim} =
               Arca.JobClaims.claim(
                 Arca.Test.SuiteBoot.instance(),
                 "retention",
                 key,
                 "storage-reserve",
                 60_000
               )
    end
  end

  # ---------------------------------------------------------------------------
  # A person, their session and a paired device
  # ---------------------------------------------------------------------------

  defp call(ctx, tool, action, args),
    do: Sanctum.Gate.call_external(tool, ctx, Map.put(args, "action", action))

  defp seated! do
    instance = Arca.Test.SuiteBoot.instance()
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|storage-reserve-#{n}",
        provider: "github",
        email: "storage-reserve#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)

    built =
      Context.build(
        instance: instance,
        user_id: user.id,
        email: user.email,
        provider: "github",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} =
      Sanctum.TestContext.create_session(built, Sanctum.private_address(instance))

    {:ok, session_ctx} =
      Sanctum.Caller.establish(instance, session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    %{user: user, athanor: athanor, session_ctx: session_ctx}
  end

  # A device of the person's account paired here, as a hello pairs one.
  defp pair!(session_ctx),
    do: Sanctum.Test.Devices.paired!(session_ctx.user_id, "198.51.100.45")

  # An ordinary change: a vault entry, which a fresh confirmation guards
  # and no depleted reserve admits.
  defp entry,
    do: %{
      "name" => "reserve-key",
      "kind" => "api_key",
      "fields" => %{"KEY" => "sk-reserve"},
      "destination" => %{"hosts" => ["api.example.com"]}
    }

  # The record `ref` names proven by the person's passkey: this CYFR's
  # `confirm` request for it, under the session in `ctx`, and the answer
  # the account pages return for it, as `confirmation.confirm` takes them.
  defp proof(ctx, ref, authenticator) do
    {:ok, %{request: encoded}} = call(ctx, "confirmation", "request", %{"ref" => ref})
    {:ok, request} = Prima.SignIn.decode(encoded)
    %{identifier: identifier} = Sanctum.TestContext.account!(ctx.user_id)

    answer =
      authenticator
      |> Sanctum.TestContext.Authenticator.answer(request, identifier)
      |> Prima.SignIn.fragment()

    %{"ref" => ref, "answer" => answer}
  end
end

defmodule Cyfr.StorageReserveTwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), holding the
  same local ids, each opening's monitor reads its own CYFR's
  filesystems and latches that CYFR alone: A's full filesystem refuses
  A's writes and none of B's. The reserve file is the host's, one for
  the reserve directory's filesystem: A's root filling elsewhere leaves
  it, and that filesystem's own shortage has it deleted once and made
  again by one monitor, after which both come back. Through the
  machine's readings (`Cyfr.StorageReserve.Readings`) a filesystem is read
  once an interval however many monitors read it, each CYFR's gate still
  closing and opening on its own; and every monitor polls on the
  interval's boundary.
  """

  # Each opening's latch is read by every write of it: one test at a time.
  use ExUnit.Case, async: false

  alias Cyfr.StorageReserveTest.Disk
  alias Cyfr.Test.Instances

  @bytes 64 * 1024

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} do
    a = Instances.a()
    _owners = Instances.checkout!()

    # Restores registered before anything changes them.
    on_exit(fn ->
      Arca.StorageReserve.put(a, :ok)
      Arca.StorageReserve.put(b, :ok)
    end)

    start_supervised!(%{id: Disk, start: {Disk, :start_link, []}})

    # The reserve directory, under the runner's per-partition temp dir,
    # its removal registered before it is made.
    dir = Path.join(System.tmp_dir!(), "storage_reserve_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(dir)
    {:ok, a: a, b: b, dir: dir}
  end

  # `instance`'s monitor over its own root alone, and the reserve
  # directory when given, polling only when asked.
  defp monitor!(instance, root, directory \\ nil) do
    start_supervised!(
      Supervisor.child_spec(
        {Cyfr.StorageReserve,
         instance: instance,
         name: {:global, {__MODULE__, instance.id}},
         bytes: @bytes,
         directory: directory,
         roots: [root],
         disk: Disk,
         interval: :infinity},
        id: {Cyfr.StorageReserve, instance.id}
      )
    )
  end

  test "A's root on a full filesystem latches A, and B's gate still admits writes",
       %{a: a, b: b} do
    Disk.set_free(%{"/fs/a" => @bytes - 1, "/fs/b" => 10 * @bytes})
    by_a = monitor!(a, "/fs/a")
    by_b = monitor!(b, "/fs/b")

    assert {Cyfr.StorageReserve.poll(by_a), Cyfr.StorageReserve.poll(by_b)} == {:depleted, :ok}

    assert {Arca.StorageReserve.state(a), Arca.StorageReserve.state(b)} == {:depleted, :ok}

    # The same athanor and path in each: A's write is refused, B's lands.
    path = ["notes", "reserve.md"]

    assert Arca.put(Arca.Test.Actor.local(instance: a), path, "a note") ==
             {:error, {:unavailable, :storage_reserve}}

    assert Arca.put(Arca.Test.Actor.local(instance: b), path, "b note") == :ok
    assert Arca.get(Arca.Test.Actor.local(instance: b), path) == {:ok, "b note"}

    # B's filesystem fills too: B is latched, from its own reading.
    Disk.set_free(%{"/fs/a" => 10 * @bytes, "/fs/b" => @bytes - 1})
    assert {Cyfr.StorageReserve.poll(by_a), Cyfr.StorageReserve.poll(by_b)} == {:ok, :depleted}
    assert {Arca.StorageReserve.state(a), Arca.StorageReserve.state(b)} == {:ok, :depleted}
  end

  # Both monitors polled at once.
  defp poll_both(by_a, by_b) do
    [a, b] = Enum.map([by_a, by_b], &Task.async(fn -> Cyfr.StorageReserve.poll(&1) end))
    {Task.await(a), Task.await(b)}
  end

  test "A's root on a full filesystem latches A and leaves the reserve file, and B writes",
       %{a: a, b: b, dir: dir} do
    Disk.set_free(%{dir => 10 * @bytes, "/fs/a" => 10 * @bytes, "/fs/b" => 10 * @bytes})
    by_a = monitor!(a, "/fs/a", dir)
    by_b = monitor!(b, "/fs/b", dir)
    file = Cyfr.StorageReserve.file(dir)

    Disk.set_free(%{dir => 10 * @bytes, "/fs/a" => @bytes - 1, "/fs/b" => 10 * @bytes})

    assert {Cyfr.StorageReserve.poll(by_a), Cyfr.StorageReserve.poll(by_b), File.stat!(file).size} ==
             {:depleted, :ok, @bytes}

    path = ["notes", "reserve.md"]
    assert Arca.put(Arca.Test.Actor.local(instance: b), path, "b note") == :ok
  end

  test "the reserve directory's filesystem low frees the file once; with room one monitor makes it",
       %{a: a, b: b, dir: dir} do
    roomy = %{dir => 10 * @bytes, "/fs/a" => 10 * @bytes, "/fs/b" => 10 * @bytes}
    Disk.set_free(roomy)
    by_a = monitor!(a, "/fs/a", dir)
    by_b = monitor!(b, "/fs/b", dir)
    file = Cyfr.StorageReserve.file(dir)

    Disk.set_free(%{roomy | dir => @bytes - 1})

    assert {poll_both(by_a, by_b), File.exists?(file), Process.alive?(by_a), Process.alive?(by_b)} ==
             {{:depleted, :depleted}, false, true, true}

    # Room again: one of them makes the file; the other finds it made, or
    # finds the maker's lock and stays depleted until its next poll.
    Disk.set_free(roomy)
    _first = poll_both(by_a, by_b)

    # Every allocation, the boots' included, was a maker's, beside the path.
    assert {poll_both(by_a, by_b), File.stat!(file).size, Disk.made()} ==
             {{:ok, :ok}, @bytes, [file <> ".part", file <> ".part"]}
  end

  test "one filesystem: both latched, and when one makes the file both read ok",
       %{a: a, b: b, dir: dir} do
    Disk.set_free(10 * @bytes)
    by_a = monitor!(a, "/fs", dir)
    by_b = monitor!(b, "/fs", dir)
    file = Cyfr.StorageReserve.file(dir)

    Disk.set_free(@bytes - 1)
    assert poll_both(by_a, by_b) == {:depleted, :depleted}
    refute File.exists?(file)

    # Room again above the mark plus the reserve: A makes the file, which
    # takes the reserve's bytes and leaves the filesystem between the mark
    # and the mark plus the reserve. B finds the file and comes back too.
    Disk.set_free(2 * @bytes + div(@bytes, 2))
    assert Cyfr.StorageReserve.poll(by_a) == :ok

    readings =
      for _poll <- 1..3, do: {Cyfr.StorageReserve.poll(by_a), Cyfr.StorageReserve.poll(by_b)}

    assert {readings, Disk.free_bytes(dir), File.stat!(file).size} ==
             {List.duplicate({:ok, :ok}, 3), {:ok, @bytes + div(@bytes, 2)}, @bytes}
  end

  # A root on a filesystem other than the reserve directory's, with the
  # reserve file there.
  defp elsewhere!(a, dir) do
    Disk.set_free(%{dir => 10 * @bytes, "/other" => 10 * @bytes})
    by_a = monitor!(a, "/other", dir)
    assert File.stat!(Cyfr.StorageReserve.file(dir)).size == @bytes
    by_a
  end

  test "a root elsewhere hovering at its mark stays depleted and does not flap",
       %{a: a, dir: dir} do
    by_a = elsewhere!(a, dir)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        readings =
          for free <- [@bytes - 1, @bytes, @bytes - 1, @bytes, @bytes - 1, @bytes] do
            Disk.set_free(%{dir => 9 * @bytes, "/other" => free})
            Cyfr.StorageReserve.poll(by_a)
          end

        send(self(), {:readings, readings})
      end)

    assert_received {:readings, readings}
    lines = String.split(log, "\n")

    assert {readings, Enum.count(lines, &(&1 =~ "below the storage reserve's mark")),
            Enum.count(lines, &(&1 =~ "held again"))} ==
             {List.duplicate(:depleted, 6), 1, 0}
  end

  test "a root elsewhere comes back above the mark plus the reserve", %{a: a, dir: dir} do
    by_a = elsewhere!(a, dir)

    readings =
      for free <- [@bytes - 1, 2 * @bytes, 2 * @bytes + 1] do
        Disk.set_free(%{dir => 9 * @bytes, "/other" => free})
        Cyfr.StorageReserve.poll(by_a)
      end

    assert readings == [:depleted, :depleted, :ok]
  end

  defmodule FilledDisk do
    @moduledoc false
    # One filesystem holding the reserve directory and every root: its free
    # space is its capacity less the bytes of the directory's files, so a
    # make, a removal and a leftover file each count as on a real one. When
    # held, an allocation of a `.part` tells the test and waits for `:go`.
    def start_link(dir, capacity),
      do: Agent.start_link(fn -> %{dir: dir, capacity: capacity, hold: nil} end, name: __MODULE__)

    def set_capacity(capacity), do: Agent.update(__MODULE__, &%{&1 | capacity: capacity})
    def hold(test_pid), do: Agent.update(__MODULE__, &%{&1 | hold: test_pid})

    def free_bytes(_path) do
      %{dir: dir, capacity: capacity} = Agent.get(__MODULE__, & &1)

      used =
        Enum.sum(
          for name <- File.ls!(dir),
              %File.Stat{type: :regular, size: size} <- [File.stat!(Path.join(dir, name))],
              do: size
        )

      {:ok, capacity - used}
    end

    def device(_path), do: {:ok, :one}

    def allocate(file, bytes) do
      :ok = Cyfr.StorageReserve.Disk.allocate(file, bytes)

      with pid when is_pid(pid) <- Agent.get(__MODULE__, & &1.hold),
           true <- String.ends_with?(file, ".part") do
        send(pid, {:making, self()})
        receive do: (:go -> :ok)
      end

      :ok
    end
  end

  defp filled!(instance, dir, bytes, tag) do
    start_supervised!(
      Supervisor.child_spec(
        {Cyfr.StorageReserve,
         instance: instance,
         name: {:global, {__MODULE__, instance.id, tag}},
         bytes: bytes,
         directory: dir,
         roots: ["/fs"],
         disk: FilledDisk,
         interval: :infinity},
        id: {Cyfr.StorageReserve, instance.id, tag}
      )
    )
  end

  defp polls(monitors, n),
    do: for(_poll <- 1..n, do: List.to_tuple(Enum.map(monitors, &Cyfr.StorageReserve.poll/1)))

  # A's monitor stopped as its owner stops it at A's close, inside a make:
  # its `.part` stays, and A opens again beside B with room for the reserve
  # above the mark once the leftover is gone.
  test "a maker stopped at its close leaves a .part, which the next openings clear",
       %{a: a, b: b, dir: dir} do
    start_supervised!(%{id: FilledDisk, start: {FilledDisk, :start_link, [dir, @bytes - 1]}})
    first = filled!(a, dir, @bytes, :first)
    part = Cyfr.StorageReserve.file(dir) <> ".part"

    FilledDisk.set_capacity(2 * @bytes + div(@bytes, 2))
    FilledDisk.hold(self())
    send(first, :poll)
    assert_receive {:making, _maker}, 30_000
    :ok = stop_supervised({Cyfr.StorageReserve, a.id, :first})
    FilledDisk.hold(nil)
    assert {File.stat!(part).size, File.exists?(Cyfr.StorageReserve.file(dir))} == {@bytes, false}

    again = filled!(a, dir, @bytes, :again)
    by_b = filled!(b, dir, @bytes, :b)

    assert {polls([again, by_b], 2), File.exists?(part)} == {[{:ok, :ok}, {:ok, :ok}], false}
  end

  test "a file made under an earlier reserve size is cleared and the reserve made at today's",
       %{a: a, b: b, dir: dir} do
    start_supervised!(%{id: FilledDisk, start: {FilledDisk, :start_link, [dir, 5 * @bytes]}})
    earlier = filled!(a, dir, 2 * @bytes, :earlier)
    assert Cyfr.StorageReserve.poll(earlier) == :ok
    :ok = stop_supervised({Cyfr.StorageReserve, a.id, :earlier})

    # 1.5 reserves free beside the earlier file, 3.5 without it.
    FilledDisk.set_capacity(3 * @bytes + div(@bytes, 2))
    again = filled!(a, dir, @bytes, :again)
    by_b = filled!(b, dir, @bytes, :b)

    assert {polls([again, by_b], 2), File.stat!(Cyfr.StorageReserve.file(dir)).size} ==
             {[{:ok, :ok}, {:ok, :ok}], @bytes}
  end

  # The clearing never takes a live maker's `.part`: B's poll during A's
  # make finds the maker's lock held, clears nothing and stays depleted;
  # A's make then lands, and B finds the file.
  test "a live maker's .part is not cleared by another opening's poll", %{a: a, b: b, dir: dir} do
    start_supervised!(%{id: FilledDisk, start: {FilledDisk, :start_link, [dir, @bytes - 1]}})
    by_a = filled!(a, dir, @bytes, :a)
    by_b = filled!(b, dir, @bytes, :b)
    part = Cyfr.StorageReserve.file(dir) <> ".part"

    FilledDisk.set_capacity(2 * @bytes + div(@bytes, 2))
    FilledDisk.hold(self())
    making = Task.async(fn -> Cyfr.StorageReserve.poll(by_a) end)
    assert_receive {:making, maker}, 30_000
    FilledDisk.hold(nil)

    assert {Cyfr.StorageReserve.poll(by_b), File.stat!(part).size} == {:depleted, @bytes}

    send(maker, :go)

    assert {Task.await(making, 30_000), Cyfr.StorageReserve.poll(by_b),
            File.stat!(Cyfr.StorageReserve.file(dir)).size, File.exists?(part)} ==
             {:ok, :ok, @bytes, false}
  end

  defmodule CountedDisk do
    @moduledoc false
    # The test's Disk, counting every free-space reading made of it, whose
    # filesystems the test may make unknown, and whose next readings of a
    # path the test may make fail, raise or take their time.
    def start_link,
      do: Agent.start_link(fn -> %{reads: 0, known: true, faults: %{}} end, name: __MODULE__)

    def reads, do: Agent.get(__MODULE__, & &1.reads)
    def unknown!, do: Agent.update(__MODULE__, &%{&1 | known: false})

    def fault(path, faults),
      do: Agent.update(__MODULE__, &%{&1 | faults: Map.put(&1.faults, path, faults)})

    def free_bytes(path) do
      fault =
        Agent.get_and_update(__MODULE__, fn state ->
          {fault, rest} =
            case Map.get(state.faults, path, []) do
              [fault | rest] -> {fault, rest}
              [] -> {nil, []}
            end

          {fault, %{state | reads: state.reads + 1, faults: Map.put(state.faults, path, rest)}}
        end)

      case fault do
        nil ->
          Disk.free_bytes(path)

        :fail ->
          {:error, :unread}

        :raise ->
          raise "a reading that raises"

        {:slow, ms} ->
          # sleep-ok: a reading that takes its time, as on a hung filesystem, is what the test is about
          Process.sleep(ms)
          Disk.free_bytes(path)

        {:hang, ms} ->
          # sleep-ok: a hung filesystem's reading, failed at its bound, is what the test is about
          Process.sleep(ms)
          {:error, :unread}
      end
    end

    def device(path) do
      if Agent.get(__MODULE__, & &1.known), do: Disk.device(path), else: {:error, :unread}
    end

    defdelegate allocate(file, bytes), to: Disk
  end

  defmodule SharedDisk do
    @moduledoc false
    # The monitors' filesystem through the readings' table the test starts,
    # in the interval the test's clock names.
    def table, do: Cyfr.StorageReserveTwoCyfrsTest.Readings

    def free_bytes(path) do
      Cyfr.StorageReserve.Readings.free_bytes(path,
        table: table(),
        disk: CountedDisk,
        interval: fn -> Agent.get(Cyfr.StorageReserveTwoCyfrsTest.Clock, & &1) end
      )
    end

    defdelegate device(path), to: CountedDisk
    defdelegate allocate(file, bytes), to: CountedDisk
  end

  defmodule GatedDisk do
    @moduledoc false
    # The counted Disk, each reader held at the filesystem's identity until
    # the test sets its gate (an atomics flag in the reader's dictionary),
    # spinning so that readers on every scheduler leave it at once.
    def device(_path) do
      gate = Process.get(:gate)
      send(Cyfr.StorageReserveTwoCyfrsTest.Gate, {:at_gate, self()})
      held(gate)
    end

    defp held(gate), do: if(:atomics.get(gate, 1) == 1, do: {:ok, :gated}, else: held(gate))

    defdelegate free_bytes(path), to: CountedDisk
    defdelegate allocate(file, bytes), to: CountedDisk
  end

  describe "the machine's readings" do
    # The readings over the counted Disk, in an interval the test moves.
    setup do
      start_supervised!(%{id: CountedDisk, start: {CountedDisk, :start_link, []}})

      start_supervised!(%{
        id: :interval,
        start: {Agent, :start_link, [fn -> 0 end, [name: __MODULE__.Clock]]}
      })

      start_supervised!({Cyfr.StorageReserve.Readings, name: SharedDisk.table()})
      :ok
    end

    # `instance`'s monitor over its own root, through the readings' table,
    # with the reserve directory when given; `n` tells two of one CYFR apart.
    defp shared!(instance, root, directory \\ nil, n \\ 0),
      do: start_supervised!(shared(instance, root, directory, n))

    defp shared(instance, root, directory, n, restart \\ :permanent) do
      Supervisor.child_spec(
        {Cyfr.StorageReserve,
         instance: instance,
         name: {:global, {__MODULE__, :shared, instance.id, n}},
         bytes: @bytes,
         directory: directory,
         roots: [root],
         disk: SharedDisk,
         interval: :infinity},
        id: {:shared, instance.id, n},
        restart: restart
      )
    end

    defp since(began), do: System.monotonic_time(:millisecond) - began

    defp next!, do: Agent.update(__MODULE__.Clock, &(&1 + 1))

    defp held?(dir),
      do: match?({:ok, %File.Stat{size: @bytes}}, File.stat(Cyfr.StorageReserve.file(dir)))

    # `reads` readings made: a claimant's reading is counted as it begins.
    defp reading!(reads),
      do: Prima.Test.Wait.wait_until(fn -> CountedDisk.reads() == reads end, 5_000)

    test "a filesystem under both CYFRs is read once an interval", %{a: a, b: b} do
      Disk.set_free(10 * @bytes)
      by_a = shared!(a, "/fs/a")
      by_b = shared!(b, "/fs/b")

      # Both boots and both polls in one interval: one reading.
      assert {poll_both(by_a, by_b), CountedDisk.reads()} == {{:ok, :ok}, 1}

      next!()

      assert {poll_both(by_a, by_b), poll_both(by_a, by_b), CountedDisk.reads()} ==
               {{:ok, :ok}, {:ok, :ok}, 2}
    end

    test "two filesystems are each read once an interval", %{a: a, b: b} do
      Disk.set_free(%{"/fs/a" => 10 * @bytes, "/fs/b" => 10 * @bytes})
      by_a = shared!(a, "/fs/a")
      by_b = shared!(b, "/fs/b")
      assert {poll_both(by_a, by_b), CountedDisk.reads()} == {{:ok, :ok}, 2}

      next!()
      assert {poll_both(by_a, by_b), CountedDisk.reads()} == {{:ok, :ok}, 4}
    end

    # The first monitor's reading of the reserve directory fails: its own
    # gate closes, the file stays, and the other reads for itself.
    test "a failed reading is its reader's alone: the other CYFR reads for itself and the file stays",
         %{a: a, b: b, dir: dir} do
      Disk.set_free(10 * @bytes)
      by_a = shared!(a, "/fs/a", dir)
      by_b = shared!(b, "/fs/b", dir)
      assert held?(dir)

      next!()
      CountedDisk.fault(dir, [:fail])
      polled = {Cyfr.StorageReserve.poll(by_a), Cyfr.StorageReserve.poll(by_b), held?(dir)}
      assert polled == {:depleted, :ok, true}

      # The next interval's readings are shared again.
      next!()
      reads = CountedDisk.reads()

      assert {poll_both(by_a, by_b), CountedDisk.reads() - reads, held?(dir)} ==
               {{:ok, :ok}, 1, true}
    end

    # B arrives while A's claim of the reserve directory's filesystem is
    # being read, and that reading fails: B reads for itself, not A's failure.
    test "a waiter whose claimant's reading fails reads for itself, and the file stays",
         %{a: a, b: b, dir: dir} do
      Disk.set_free(10 * @bytes)
      claimant = shared!(a, "/fs/a", dir)
      waiter = shared!(b, "/fs/b", dir)
      assert held?(dir)

      next!()
      reads = CountedDisk.reads()
      CountedDisk.fault(dir, [{:hang, 500}])
      send(claimant, :poll)
      reading!(reads + 1)
      assert [{_key, :reading}] = :ets.tab2list(SharedDisk.table())

      waited = Cyfr.StorageReserve.poll(waiter)
      assert {:sys.get_state(claimant).latch, waited, held?(dir)} == {:depleted, :ok, true}
    end

    # Every monitor of a machine polls at the same boundary. In each of
    # twenty intervals the readers are held at the filesystem's identity and
    # let go together, so they reach the claim at once: one claims, and the
    # others wait for its reading, whichever order they come in.
    test "readers at once on one filesystem make one reading an interval, and every one answers it" do
      Disk.set_free(10 * @bytes)
      Process.register(self(), __MODULE__.Gate)

      for interval <- 1..20 do
        reads = CountedDisk.reads()
        CountedDisk.fault("/fs/gated", [{:slow, 50}])
        gate = :atomics.new(1, [])

        readers =
          for _reader <- 1..16 do
            Task.async(fn ->
              Process.put(:gate, gate)

              Cyfr.StorageReserve.Readings.free_bytes("/fs/gated",
                table: SharedDisk.table(),
                disk: GatedDisk,
                interval: fn -> interval end
              )
            end)
          end

        for _reader <- readers, do: assert_receive({:at_gate, _reader}, 5_000)
        :atomics.put(gate, 1, 1)
        answers = Enum.map(readers, &Task.await(&1, 5_000))

        assert {interval, Enum.uniq(answers), CountedDisk.reads() - reads} ==
                 {interval, [{:ok, 10 * @bytes}], 1}
      end
    end

    # The table's owner ends while A's claimed reading is under way: A keeps
    # nothing, and answers its own reading.
    test "a claimant whose table ends before it keeps its reading answers that reading",
         %{a: a} do
      Disk.set_free(10 * @bytes)
      claimant = shared!(a, "/fs/a")

      next!()
      reads = CountedDisk.reads()
      CountedDisk.fault("/fs/a", [{:slow, 300}])
      claimed = Task.async(fn -> Cyfr.StorageReserve.poll(claimant) end)
      reading!(reads + 1)
      stop_supervised!(Cyfr.StorageReserve.Readings)

      assert Task.await(claimed, 5_000) == :ok
    end

    test "a reading that raises is its reader's alone: that monitor lives, the other reads for itself",
         %{a: a, b: b} do
      Disk.set_free(10 * @bytes)
      by_a = shared!(a, "/fs/a")
      by_b = shared!(b, "/fs/b")
      table = Process.whereis(SharedDisk.table())

      next!()
      CountedDisk.fault("/fs/a", [:raise])
      assert Cyfr.StorageReserve.poll(by_a) == :depleted

      # B does not wait for a reading A's raise left claimed.
      began = System.monotonic_time(:millisecond)
      assert Cyfr.StorageReserve.poll(by_b) == :ok
      assert since(began) < 1_000
      assert {Process.alive?(by_a), Process.whereis(SharedDisk.table())} == {true, table}
    end

    test "without the table each monitor reads for itself", %{a: a, b: b} do
      Disk.set_free(10 * @bytes)
      by_a = shared!(a, "/fs/a")
      by_b = shared!(b, "/fs/b")
      stop_supervised!(Cyfr.StorageReserve.Readings)

      next!()
      reads = CountedDisk.reads()
      assert {poll_both(by_a, by_b), CountedDisk.reads() - reads} == {{:ok, :ok}, 2}
    end

    # A's two monitors on a filesystem whose first reading takes longer
    # than a reading's bound, B's on another.
    test "a slow filesystem delays only the monitors on it, each for at most a reading's bound",
         %{a: a, b: b} do
      Disk.set_free(%{"/fs/slow" => 10 * @bytes, "/fs/other" => 10 * @bytes})
      claimant = shared!(a, "/fs/slow", nil, 1)
      waiter = shared!(a, "/fs/slow", nil, 2)
      by_b = shared!(b, "/fs/other")

      next!()
      reads = CountedDisk.reads()
      CountedDisk.fault("/fs/slow", [{:slow, 3_000}])
      claimed = Task.async(fn -> Cyfr.StorageReserve.poll(claimant) end)
      reading!(reads + 1)
      waited = Task.async(fn -> Cyfr.StorageReserve.poll(waiter) end)

      began = System.monotonic_time(:millisecond)
      assert Cyfr.StorageReserve.poll(by_b) == :ok
      assert System.monotonic_time(:millisecond) - began < 1_000

      # The waiter gives up on the claimant at the bound and reads for itself.
      assert Task.await(waited, 5_000) == :ok
      assert System.monotonic_time(:millisecond) - began < 3_000
      assert Task.await(claimed, 5_000) == :ok
      assert CountedDisk.reads() - reads == 3
    end

    # A's monitor holds the claim of the reserve directory's filesystem,
    # which hangs: B's boot on another filesystem goes on, and a boot whose
    # reserve directory is on the hung one is refused as alone.
    test "a boot is not held behind a hung filesystem, and one whose reserve directory hangs is refused",
         %{a: a, b: b, dir: dir} do
      Disk.set_free(%{dir => 10 * @bytes, "/fs/other" => 10 * @bytes})
      claimant = shared!(a, dir, nil, 1)

      next!()
      reads = CountedDisk.reads()
      CountedDisk.fault(dir, [{:hang, 2_500}, {:hang, 2_500}])
      claimed = Task.async(fn -> Cyfr.StorageReserve.poll(claimant) end)
      reading!(reads + 1)

      began = System.monotonic_time(:millisecond)
      shared!(b, "/fs/other", nil, 1)
      assert since(began) < 1_000

      assert {:error, {{:storage_reserve_path, :no_free_space_reading}, _}} =
               start_supervised(shared(b, "/fs/other", dir, 2))

      assert Task.await(claimed, 5_000) == :depleted
    end

    # The claimant is killed mid-reading: B waits for its claim once, for the
    # bound, and every reading after it in the interval is B's own at once.
    test "a claim left by a monitor that dies mid-reading holds the others once, for the bound",
         %{a: a, b: b} do
      Disk.set_free(10 * @bytes)
      claimant = start_supervised!(shared(a, "/fs/a", nil, 1, :temporary))
      by_b = shared!(b, "/fs/b")

      next!()
      reads = CountedDisk.reads()
      CountedDisk.fault("/fs/a", [{:slow, 10_000}])
      send(claimant, :poll)
      reading!(reads + 1)
      Process.exit(claimant, :kill)

      began = System.monotonic_time(:millisecond)
      assert Cyfr.StorageReserve.poll(by_b) == :ok
      assert since(began) in 2_000..2_999

      began = System.monotonic_time(:millisecond)
      assert Cyfr.StorageReserve.poll(by_b) == :ok
      assert since(began) < 1_000
      assert CountedDisk.reads() - reads == 3
    end

    test "a path whose filesystem cannot be told is read on its own", %{a: a, b: b} do
      Disk.set_free(10 * @bytes)
      CountedDisk.unknown!()
      by_a = shared!(a, "/fs/a")
      by_b = shared!(b, "/fs/b")
      reads = CountedDisk.reads()

      assert {poll_both(by_a, by_b), CountedDisk.reads() - reads} == {{:ok, :ok}, 2}
    end

    test "only the interval's readings are kept", %{a: a, b: b} do
      Disk.set_free(%{"/fs/a" => 10 * @bytes, "/fs/b" => 10 * @bytes})
      by_a = shared!(a, "/fs/a")
      by_b = shared!(b, "/fs/b")

      for _interval <- 1..3 do
        next!()
        poll_both(by_a, by_b)
      end

      kept = :ets.tab2list(SharedDisk.table())
      assert Enum.map(kept, fn {{interval, _filesystem}, _reading} -> interval end) == [3, 3]
    end

    test "below the reserve each CYFR's gate closes, and above it opens again",
         %{a: a, b: b} do
      Disk.set_free(10 * @bytes)
      by_a = shared!(a, "/fs/a")
      by_b = shared!(b, "/fs/b")
      path = ["notes", "reserve.md"]

      Disk.set_free(@bytes - 1)
      next!()
      assert poll_both(by_a, by_b) == {:depleted, :depleted}

      for instance <- [a, b] do
        assert Arca.put(Arca.Test.Actor.local(instance: instance), path, "a note") ==
                 {:error, {:unavailable, :storage_reserve}}
      end

      Disk.set_free(2 * @bytes + 1)
      next!()
      assert poll_both(by_a, by_b) == {:ok, :ok}

      for instance <- [a, b] do
        assert Arca.put(Arca.Test.Actor.local(instance: instance), path, "a note") == :ok
      end
    end

    test "A's full filesystem closes A's gate alone", %{a: a, b: b} do
      Disk.set_free(%{"/fs/a" => 10 * @bytes, "/fs/b" => 10 * @bytes})
      by_a = shared!(a, "/fs/a")
      by_b = shared!(b, "/fs/b")

      Disk.set_free(%{"/fs/a" => @bytes - 1, "/fs/b" => 10 * @bytes})
      next!()
      assert poll_both(by_a, by_b) == {:depleted, :ok}
      assert {Arca.StorageReserve.state(a), Arca.StorageReserve.state(b)} == {:depleted, :ok}
    end
  end

  # The machine's table of readings starts after the openings: its end
  # and restart leave every CYFR open.
  test "the readings' table ending leaves every opening open", %{b: b} do
    table = Process.whereis(Cyfr.StorageReserve.Readings)
    {:ok, owner, _value} = Cyfr.Instances.Registry.lookup({:owner, b.id})

    Process.exit(table, :kill)

    Prima.Test.Wait.wait_until(
      fn -> Process.whereis(Cyfr.StorageReserve.Readings) not in [nil, table] end,
      5_000
    )

    assert {:ok, ^owner, _value} = Cyfr.Instances.Registry.lookup({:owner, b.id})
    assert Cyfr.Instances.Gate.state(b) == :open
  end

  defmodule TimedDisk do
    @moduledoc false
    # One roomy filesystem whose every reading tells the test when it was made.
    def free_bytes(_path) do
      send(Cyfr.StorageReserveTwoCyfrsTest.Timed, {:read, System.monotonic_time(:millisecond)})
      {:ok, 1_099_511_627_776}
    end

    def device(_path), do: {:ok, :one}
    def allocate(_file, _bytes), do: {:error, :enotsup}
  end

  # Every monitor polls on the interval's boundary on the monotonic clock,
  # so the monitors of one machine read in the same interval.
  test "a monitor started mid-interval polls next on the interval's boundary", %{a: a} do
    Process.register(self(), __MODULE__.Timed)
    interval = 1_000

    # sleep-ok: the monitor is started about 450 ms into an interval, so a poll a whole interval after its start is told from one on the boundary.
    Process.sleep(Integer.mod(450 - System.monotonic_time(:millisecond), interval))

    start_supervised!(
      {Cyfr.StorageReserve,
       instance: a,
       name: {:global, {__MODULE__, :timed}},
       bytes: @bytes,
       directory: nil,
       roots: ["/fs"],
       disk: TimedDisk,
       interval: interval}
    )

    assert_receive {:read, _boot}, 1_000
    assert_receive {:read, polled}, 2 * interval
    assert Integer.mod(polled, interval) < 300
  end
end
