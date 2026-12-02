# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.VaultOAuthRefreshTest do
  use ExUnit.Case, async: false

  # What a dispense is made for, as an attempt names it. These resources
  # carry no binding key, so no binding lifetime is read for them.
  @dispense %{root_execution_id: "exec_reader_test", profile_id: nil, consent_id: nil}

  alias Sanctum.CipherAAD
  alias Sanctum.OAuth.RefreshLock
  alias Sanctum.Vault.Payload
  alias Sanctum.VaultReader

  @scopes ["gmail.readonly"]

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  @expired %{
    "access_token" => "tok-expired",
    "refresh_token" => "rt-1",
    "expires_at" => "2020-01-01T00:00:00Z"
  }

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  defp mint_oauth_entry(ctx, oauth, over \\ %{}) do
    id = Prima.UUID7.generate_id("vlt")
    hint = Map.get(over, :hint, "google")
    aad = CipherAAD.vault_entry(ctx.athanor_id, id, hint)

    {:ok, json} = Payload.encode_material(%{}, oauth)
    {:ok, sealed} = Sanctum.Cipher.encrypt(ctx.instance, json, aad)

    {:ok, entry} =
      Arca.VaultStorage.put(actor(ctx), %{
        id: id,
        name: "oauth-#{id}",
        provider_hint: hint,
        kind: "oauth",
        oauth_endpoints: Map.get(over, :endpoints, ~s({"token_url":"https://127.0.0.1:1/tok"})),
        oauth_scopes: Jason.encode!(@scopes),
        # Its token is dispensed to the cases here, so the entry is disclosed.
        destination: ~s({"hosts":["gmail.googleapis.com"],"scheme":"https"}),
        attach_only: false,
        sealed_payload: sealed
      })

    {:ok, digest} = VaultReader.binding_digest(entry)

    # The edge a consent writes for an OAuth need: its projection is the
    # scopes the entry was authorized for.
    projection = %{fields: %{}, scopes: @scopes}
    {entry, %{entry_id: entry.id, binding_digest: digest, projection: projection}}
  end

  defp reseal_valid(ctx, entry, token) do
    aad = CipherAAD.vault_entry(ctx.athanor_id, entry.id, "google")

    {:ok, json} = Payload.encode_material(%{}, %{"access_token" => token})

    {:ok, sealed} = Sanctum.Cipher.encrypt(ctx.instance, json, aad)
    {:ok, fresh} = Arca.VaultStorage.get(actor(ctx), entry.id)
    :ok = Arca.VaultStorage.rotate_payload(actor(ctx), entry.id, fresh.payload_rev, sealed)
  end

  defp attach_attempt_counter do
    counter = :counters.new(1, [:atomics])
    handler_id = "vault-oauth-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:cyfr, :sanctum, :vault, :oauth_refresh],
      fn _event, _measure, %{status: status}, _cfg ->
        if status == :attempt, do: :counters.add(counter, 1, 1)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    counter
  end

  # The refresh lock runs each call in an unlinked task of its own, which a
  # failed test would leave running past the sandbox. Registered as soon as
  # `caller` exists, before anything waits on it: the caller is stopped
  # first, so it starts nothing more, then every refresh task begun on its
  # behalf, however far it got. `register` is ExUnit's `on_exit/1` for a
  # test; a case run in a process of its own hands its cleanup back with it.
  defp stop_on_exit(caller, register \\ &on_exit/1),
    do: register.(fn -> stop_refresh_work(caller) end)

  defp stop_refresh_work(caller, supervisor \\ Sanctum.OAuth.RefreshTaskSupervisor) do
    kill_and_await(caller)

    Prima.Test.Wait.wait_until(
      fn -> stop_refresh_tasks(caller, supervisor) == [] end,
      2_000,
      "every refresh task to show whether #{inspect(caller)} started it"
    )
  end

  # Stops the refresh tasks `caller` started and answers those that show no
  # owner yet. A task names its callers once it has read its start message.
  # Before that its owner shows in one of three places, read in one snapshot:
  # the monitor it puts on the owner as its first act, the owner's `:DOWN`
  # once the owner is gone (which the task's signal handling queues even
  # while it is not scheduled), or the owner's start message waiting to be
  # read. A task showing none has not run yet, and is looked at again
  # rather than left to start after the test. A task whose owner is another
  # process is never touched.
  defp stop_refresh_tasks(caller, supervisor) do
    for {_, task, _, _} <- Supervisor.which_children(supervisor),
        is_pid(task),
        owner <- [refresh_task_owner(task, caller)],
        owner != :other,
        reduce: [] do
      unresolved ->
        if owner == :caller do
          kill_and_await(task)
          unresolved
        else
          [task | unresolved]
        end
    end
  end

  defp refresh_task_owner(task, caller) do
    case Process.info(task, [:dictionary, :monitors, :messages]) do
      [dictionary: dictionary, monitors: monitors, messages: messages] ->
        case List.keyfind(dictionary, :"$callers", 0) do
          {_, callers} -> if caller in callers, do: :caller, else: :other
          nil -> owner_before_start(caller, monitors, messages)
        end

      # Gone already: nothing of it can run after the test.
      nil ->
        :other
    end
  end

  defp owner_before_start(caller, monitors, messages) do
    monitored = for {:process, pid} <- monitors, is_pid(pid), do: pid
    gone = for {:DOWN, _ref, :process, pid, _reason} <- messages, is_pid(pid), do: pid
    starting = for {pid, _ref, _reply_to, _callers, _mfa} <- messages, is_pid(pid), do: pid
    owners = monitored ++ gone ++ starting

    cond do
      caller in owners -> :caller
      owners != [] -> :other
      true -> :unknown
    end
  end

  # What a case run in a process of its own registered as its cleanup.
  defp registered_cleanups do
    receive do
      {:cleanup, cleanup} -> [cleanup | registered_cleanups()]
    after
      0 -> []
    end
  end

  defp refresh_tasks_of(caller) do
    for {_, task, _, _} <- Supervisor.which_children(Sanctum.OAuth.RefreshTaskSupervisor),
        is_pid(task),
        refresh_task_owner(task, caller) == :caller,
        do: task
  end

  # Suspended by the test process, so every one is resumed in its `after`.
  defp freeze(frozen, pid) do
    true = :erlang.suspend_process(pid)
    :ets.insert(frozen, {pid})
  end

  defp kill_and_await(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      2_000 -> flunk("#{inspect(pid)} was killed and had not exited after 2000ms")
    end
  end

  # A caller that lost the entry's Registry race monitors the leader's
  # task from a task of the refresh lock's own; `leader` is the caller
  # awaiting that task, which monitors it too.
  defp follower?(owner, leader) do
    case Process.info(owner, :monitored_by) do
      {:monitored_by, watchers} ->
        Enum.any?(watchers, &(is_pid(&1) and &1 != leader and refresh_lock_task?(&1)))

      nil ->
        false
    end
  end

  defp refresh_lock_task?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} -> Enum.any?(frames, &(elem(&1, 0) == RefreshLock))
      nil -> false
    end
  end

  describe "entry-keyed single flight" do
    test "an expired caller joins an in-flight refresh on the entry key and returns its result",
         %{ctx: ctx} do
      {entry, resource} = mint_oauth_entry(ctx, @expired)
      counter = attach_attempt_counter()
      lock_key = {:vault_oauth_refresh, ctx.athanor_id, entry.id}
      # The lock's Registry holds the key under its CYFR's id.
      registry_key = {ctx.instance.id, lock_key}

      # A "leader" already refreshing this entry: holds the entry lock until
      # the test lets it go, writes the refreshed bundle back, returns its
      # token.
      leader =
        Task.async(fn ->
          RefreshLock.run(
            ctx.instance,
            lock_key,
            fn ->
              receive do
                :go -> :ok
              after
                5_000 -> :ok
              end

              # sleep-ok: the leader's refresh takes 200 ms after :go, as a provider's round trip
              # would, while the follower waits on it
              Process.sleep(200)
              reseal_valid(ctx, entry, "tok-refreshed")
              {:ok, "tok-refreshed"}
            end,
            fn -> :stale end
          )
        end)

      stop_on_exit(leader.pid)

      # The leader wins the Registry race before the reader asks.
      Prima.Test.Wait.wait_until(
        fn -> Registry.lookup(Sanctum.OAuth.RefreshRegistry, registry_key) != [] end,
        2_000,
        "the leader's registration in the refresh lock's Registry"
      )

      # The leader's lock is held by the refresh lock's own unlinked task.
      [{owner, _}] = Registry.lookup(Sanctum.OAuth.RefreshRegistry, registry_key)

      # The reader sees the expired bundle and follows on the same key while
      # the leader still holds it; only then does the leader go on.
      reader = Task.async(fn -> VaultReader.oauth_token(ctx, resource, "google", @dispense) end)
      stop_on_exit(reader.pid)

      Prima.Test.Wait.wait_until(
        fn -> follower?(owner, leader.pid) end,
        2_000,
        "the reader following the leader on the entry key"
      )

      send(owner, :go)

      # It rechecks the row the leader wrote: no provider POST happens.
      assert {:ok, "tok-refreshed"} = Task.await(reader, 5_000)
      assert {:ok, "tok-refreshed"} = Task.await(leader, 5_000)
      assert :counters.get(counter, 1) == 0
    end

    test "the leader re-reads inside the lock — a refresh that already landed is returned, not repeated",
         %{ctx: ctx} do
      {entry, _resource} = mint_oauth_entry(ctx, @expired)
      counter = attach_attempt_counter()

      # The row was refreshed after our caller unsealed its stale copy.
      reseal_valid(ctx, entry, "tok-already-fresh")

      assert {:ok, "tok-already-fresh"} =
               Sanctum.Vault.OAuth.dispense(actor(ctx), entry, @expired, "google", @scopes)

      assert :counters.get(counter, 1) == 0
    end
  end

  describe "the refresh lock's tasks after a failed case" do
    test "a case that dies at a failed bounded wait leaves no refresh task once its cleanup has run",
         %{ctx: ctx} do
      lock_key = {:vault_oauth_refresh, ctx.athanor_id, Prima.UUID7.generate_id("vlt")}
      test = self()

      # The test's own cleanup, registered before the case runs: the case is
      # stopped first, then the refresh work of every leader it started. A
      # leader records itself before it starts any.
      {:ok, leaders} = Agent.start(fn -> [] end)

      on_exit(fn ->
        for leader <- Agent.get(leaders, & &1), do: stop_refresh_work(leader)
        Agent.stop(leaders)
      end)

      {case_pid, ref} =
        spawn_monitor(fn ->
          # The leader holds the entry lock in the refresh lock's own
          # unlinked task until it is told to go, which never happens here.
          leader =
            Task.async(fn ->
              me = self()
              Agent.update(leaders, &[me | &1])

              RefreshLock.run(
                ctx.instance,
                lock_key,
                fn ->
                  receive do
                    :go -> {:ok, "never"}
                  after
                    5_000 -> {:ok, "never"}
                  end
                end,
                fn -> :stale end
              )
            end)

          stop_on_exit(leader.pid, &send(test, {:cleanup, &1}))
          send(test, {:leader, leader.pid})

          Prima.Test.Wait.wait_until(
            fn -> Registry.lookup(Sanctum.OAuth.RefreshRegistry, {:never, lock_key}) != [] end,
            100,
            "a registration nobody makes"
          )
        end)

      on_exit(fn -> kill_and_await(case_pid) end)
      assert_receive {:leader, leader}, 2_000

      assert_receive {:DOWN, ^ref, :process, ^case_pid, {%ExUnit.AssertionError{}, _stack}},
                     5_000

      # As ExUnit runs a dead case's cleanup: everything it registered.
      for cleanup <- registered_cleanups(), do: cleanup.()

      assert refresh_tasks_of(leader) == []
    end

    @tag timeout: 20_000
    test "a task frozen before its callers and its owner monitor is stopped as its caller's, and another process's is left alone" do
      # A supervisor of this test's own, and high priority with one online
      # scheduler, so a normal-priority newborn task cannot run before it is
      # suspended: its start message is queued and it has neither put its
      # callers nor monitored its owner.
      supervisor =
        start_supervised!(
          Supervisor.child_spec({Task.Supervisor, [spawn_opt: [priority: :high]]},
            id: :frozen_task_supervisor
          )
        )

      for module <- [
            Task,
            Task.Supervisor,
            Task.Supervised,
            DynamicSupervisor,
            GenServer,
            Process
          ],
          do: Code.ensure_loaded!(module)

      test = self()

      # Restored by on_exit as well as by the `after` below, and registered
      # before the change: ExUnit kills a test that times out, and its
      # `after` never runs.
      previous_online = :erlang.system_info(:schedulers_online)
      on_exit(fn -> :erlang.system_flag(:schedulers_online, previous_online) end)
      :erlang.system_flag(:schedulers_online, 1)
      frozen = :ets.new(:frozen_tasks, [:public])

      try do
        previous_priority = Process.flag(:priority, :high)

        {caller, task, foreign} =
          try do
            caller =
              :erlang.spawn_opt(
                fn ->
                  task = Task.Supervisor.async_nolink(supervisor, fn -> :ran end)
                  send(test, {:started, task.pid})

                  receive do
                    :never -> :ok
                  end
                end,
                priority: :high
              )

            # Unlinked, so it outlives a failed case unless it is killed.
            on_exit(fn -> Process.exit(caller, :kill) end)

            task =
              receive do
                {:started, pid} -> pid
              after
                2_000 -> nil
              end

            if task, do: freeze(frozen, task)

            foreign = Task.Supervisor.async_nolink(supervisor, fn -> :foreign_ran end)
            freeze(frozen, foreign.pid)
            {caller, task, foreign}
          after
            Process.flag(:priority, previous_priority)
          end

        assert is_pid(task), "the caller's task was never started"

        # Refuses a snapshot taken after the task monitored its owner: the
        # start message must be all there is.
        for pid <- [task, foreign.pid] do
          assert [dictionary: dictionary, monitors: monitors, messages: messages] =
                   Process.info(pid, [:dictionary, :monitors, :messages])

          refute List.keymember?(dictionary, :"$callers", 0),
                 "staging failed: #{inspect(pid)} already put its callers"

          assert monitors == [], "staging failed: #{inspect(pid)} already monitors its owner"
          assert messages != [], "staging failed: #{inspect(pid)} has no start message"
        end

        stop_refresh_work(caller, supervisor)

        refute Process.alive?(caller)
        refute Process.alive?(task), "the caller's frozen task outlived its cleanup"
        assert Process.alive?(foreign.pid), "cleanup stopped a task another process started"

        :erlang.resume_process(foreign.pid)
        :ets.delete(frozen, foreign.pid)
        assert Task.await(foreign, 2_000) == :foreign_ran
      after
        for {pid} <- :ets.tab2list(frozen), Process.alive?(pid), do: :erlang.resume_process(pid)
        :ets.delete(frozen)
        :erlang.system_flag(:schedulers_online, previous_online)
      end
    end
  end

  describe "refresh preconditions (fail closed, no provider contact)" do
    test "no refresh_token is an authorization_required error", %{ctx: ctx} do
      no_rt = %{"access_token" => "t", "expires_at" => "2020-01-01T00:00:00Z"}
      {_entry, resource} = mint_oauth_entry(ctx, no_rt)
      counter = attach_attempt_counter()

      # A typed reason, not a string with its type spelled into a prefix, so
      # a consumer can branch on it.
      assert {:error, {:authorization_required, detail} = reason} =
               VaultReader.oauth_token(ctx, resource, "google", @dispense)

      assert is_binary(detail)
      assert Sanctum.Unauthorized.reason?(reason)
      assert Sanctum.Unauthorized.class(reason) == :setup_required
      assert Sanctum.Unauthorized.code_override(reason) == :auth_required

      assert :counters.get(counter, 1) == 0
    end

    test "a plaintext token_url is refused", %{ctx: ctx} do
      {_entry, resource} =
        mint_oauth_entry(ctx, @expired, %{endpoints: ~s({"token_url":"http://127.0.0.1:1/t"})})

      assert {:error, "token_url must use https://"} =
               VaultReader.oauth_token(ctx, resource, "google", @dispense)
    end

    test "an unreachable provider surfaces as a refresh failure after one attempt",
         %{ctx: ctx} do
      {_entry, resource} = mint_oauth_entry(ctx, @expired)
      counter = attach_attempt_counter()

      entering =
        Sanctum.TestContext.confirmed(ctx, :credential_entry, %{
          operation: "oauth.set_client",
          arguments: %{provider: "google", client_id: "cid", client_secret: "csec"},
          resource: "google"
        })

      :ok = Sanctum.ProviderCredentials.put(entering, "google", "cid", "csec")

      assert {:error, {:authorization_required, detail}} =
               VaultReader.oauth_token(ctx, resource, "google", @dispense)

      assert detail =~ "refresh failed"

      assert :counters.get(counter, 1) >= 1
    end
  end

  describe "Arca.VaultStorage.rotate_payload/4 — the bare CAS" do
    test "the loser of a revision race gets payload_conflict", %{ctx: ctx} do
      {entry, _resource} = mint_oauth_entry(ctx, @expired)

      assert :ok = Arca.VaultStorage.rotate_payload(actor(ctx), entry.id, 0, "sealed-a")

      assert {:error, :payload_conflict} =
               Arca.VaultStorage.rotate_payload(actor(ctx), entry.id, 0, "sealed-b")

      {:ok, row} = Arca.VaultStorage.get(actor(ctx), entry.id)
      assert row.payload_rev == 1
      assert row.sealed_payload == "sealed-a"
    end
  end

  describe "compute_expires_at/1" do
    # RFC 6749 says expires_in is a number; providers send it as a JSON
    # string often enough that reading one as "no expiry" would strand an
    # entry: token_valid?/1 answers true for a nil expiry forever, so it
    # would never be refreshed and would answer 401s that nothing retries.
    test "a numeric string is an expiry, not an absence" do
      assert expiry = Sanctum.Vault.OAuth.compute_expires_at("3600")
      assert {:ok, dt, _} = DateTime.from_iso8601(expiry)
      assert DateTime.diff(dt, DateTime.utc_now()) > 3_000
    end

    test "surrounding whitespace is still a number" do
      assert Sanctum.Vault.OAuth.compute_expires_at(" 3600 ")
    end

    test "an integer is unchanged, and an absence stays an absence" do
      assert Sanctum.Vault.OAuth.compute_expires_at(3600)
      assert Sanctum.Vault.OAuth.compute_expires_at(nil) == nil
    end

    test "a present-but-unusable expiry reads as already expired, never as absence" do
      # nil would mean "never refresh" — the entry works until the provider
      # expires it, then 401s forever with no refresh ever attempted.
      for bad <- ["soon", "3600 seconds", "-5", "0", %{"weird" => true}] do
        assert expiry = Sanctum.Vault.OAuth.compute_expires_at(bad)
        assert {:ok, dt, _} = DateTime.from_iso8601(expiry)
        assert DateTime.diff(dt, DateTime.utc_now()) <= 0
      end
    end

    test "a float truncates, an over-year expiry clamps rather than vanishing" do
      assert Sanctum.Vault.OAuth.compute_expires_at(3600.5)

      assert clamped = Sanctum.Vault.OAuth.compute_expires_at(86_400 * 365 * 10)
      assert {:ok, dt, _} = DateTime.from_iso8601(clamped)
      assert DateTime.diff(dt, DateTime.utc_now()) <= 86_400 * 365 + 5
    end
  end

  # A provider no shipped preset is, standing in for its token endpoint
  # (`:sanctum, :scripted_oauth_provider`): the one answer a case scripts
  # runs its `before` first, so a write lands on the entry while the
  # refresh is at the provider, and tells the case each request it was sent.
  defmodule MidRefreshProvider do
    @moduledoc false

    @hint "mid-refresh-idp"
    @endpoints %{
      "authorize_url" => "https://idp.mid-refresh.test/authorize",
      "token_url" => "https://idp.mid-refresh.test/token"
    }

    def hint, do: @hint
    def endpoints, do: @endpoints

    def preset(@hint), do: %{endpoints: @endpoints}
    def preset(_hint), do: nil

    def post(_url, _headers, body) do
      {test, before, answer} = Agent.get(__MODULE__, & &1)
      send(test, {:token_request, URI.decode_query(body)})
      before.()
      answer
    end
  end

  describe "a refresh whose write meets a write landing mid-refresh" do
    setup %{ctx: ctx} do
      # Restored by on_exit, registered before the change.
      prior = Application.fetch_env(:sanctum, :scripted_oauth_provider)

      on_exit(fn ->
        case prior do
          {:ok, value} -> Application.put_env(:sanctum, :scripted_oauth_provider, value)
          :error -> Application.delete_env(:sanctum, :scripted_oauth_provider)
        end
      end)

      Application.put_env(:sanctum, :scripted_oauth_provider, MidRefreshProvider)

      :ok =
        Sanctum.TestContext.put_provider_credentials(
          ctx,
          MidRefreshProvider.hint(),
          "cid",
          "csec"
        )

      :ok
    end

    defp mid_refresh_entry!(ctx) do
      mint_oauth_entry(ctx, @expired, %{
        hint: MidRefreshProvider.hint(),
        endpoints: Jason.encode!(MidRefreshProvider.endpoints())
      })
    end

    # The provider's answer, given once `before` has run.
    defp answer_after!(before, answer) do
      script = {self(), before, answer}

      start_supervised!(%{
        id: MidRefreshProvider,
        start: {Agent, :start_link, [fn -> script end, [name: MidRefreshProvider]]}
      })

      :ok
    end

    defp rotate_behind!(ctx, entry, fields, oauth) do
      aad = CipherAAD.vault_entry(ctx.athanor_id, entry.id, entry.provider_hint)
      {:ok, json} = Payload.encode_material(fields, oauth)
      {:ok, sealed} = Sanctum.Cipher.encrypt(ctx.instance, json, aad)
      {:ok, fresh} = Arca.VaultStorage.get(actor(ctx), entry.id)
      :ok = Arca.VaultStorage.rotate_payload(actor(ctx), entry.id, fresh.payload_rev, sealed)
    end

    defp unseal!(ctx, entry) do
      {:ok, row} = Arca.VaultStorage.get(actor(ctx), entry.id)
      aad = CipherAAD.vault_entry(ctx.athanor_id, entry.id, entry.provider_hint)
      {:ok, plaintext} = Sanctum.Cipher.decrypt(ctx.instance, row.sealed_payload, aad)
      {:ok, payload} = Payload.decode(plaintext)
      payload
    end

    test "a fields-only rotate keeps its fields and the refreshed bundle, the rotated refresh token included",
         %{ctx: ctx} do
      {entry, resource} = mid_refresh_entry!(ctx)

      # The concurrent vault.rotate: new fields, the same oauth bundle.
      answer_after!(
        fn -> rotate_behind!(ctx, entry, %{"api_key" => "rotated-field"}, @expired) end,
        {:ok, %{"access_token" => "tok-new", "refresh_token" => "rt-2", "expires_in" => 3600}}
      )

      # The provider has already rotated rt-1 to rt-2; losing its answer
      # would strand the entry in re-consent.
      assert {:ok, "tok-new"} =
               VaultReader.oauth_token(ctx, resource, MidRefreshProvider.hint(), @dispense)

      assert_received {:token_request, %{"refresh_token" => "rt-1"}}
      stored = unseal!(ctx, entry)
      assert stored["fields"] == %{"api_key" => "rotated-field"}
      assert stored["oauth"]["access_token"] == "tok-new"
      assert stored["oauth"]["refresh_token"] == "rt-2"
    end

    test "a rotate that brought its own bundle (a fresh grant) wins outright", %{ctx: ctx} do
      {entry, resource} = mid_refresh_entry!(ctx)
      fresh_grant = %{"access_token" => "tok-rotate", "refresh_token" => "rt-9"}

      answer_after!(
        fn -> rotate_behind!(ctx, entry, %{}, fresh_grant) end,
        {:ok, %{"access_token" => "tok-new", "refresh_token" => "rt-2", "expires_in" => 3600}}
      )

      # The refresh descends from a token family the re-auth abandoned; the
      # rotate's material stands and its token is what the caller gets.
      assert {:ok, "tok-rotate"} =
               VaultReader.oauth_token(ctx, resource, MidRefreshProvider.hint(), @dispense)

      stored = unseal!(ctx, entry)
      assert stored["oauth"]["access_token"] == "tok-rotate"
      assert stored["oauth"]["refresh_token"] == "rt-9"
    end

    test "an older refresh that finishes later cannot replace a newer binding", %{ctx: ctx} do
      # Two members refreshed this entry, and the one that read the row
      # first finishes last. The cell's `oauth_refresh` claim serializes the
      # provider call; this compare-and-set is what decides the write, and
      # it names the revision rather than the lock.
      {entry, resource} = mid_refresh_entry!(ctx)

      newer = %{
        "access_token" => "tok-newer",
        "refresh_token" => "rt-newer",
        "expires_at" => DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()
      }

      older = %{
        "access_token" => "tok-older",
        "refresh_token" => "rt-older",
        "expires_in" => 3600
      }

      # The newer refresh lands while the older one is still at the provider.
      answer_after!(fn -> rotate_behind!(ctx, entry, %{}, newer) end, {:ok, older})

      # The older refresh's write is at the revision it read, so it loses and
      # is answered the binding that stands.
      assert {:ok, "tok-newer"} =
               VaultReader.oauth_token(ctx, resource, MidRefreshProvider.hint(), @dispense)

      stored = unseal!(ctx, entry)
      assert stored["oauth"]["access_token"] == "tok-newer"
      assert stored["oauth"]["refresh_token"] == "rt-newer"
    end
  end
end
