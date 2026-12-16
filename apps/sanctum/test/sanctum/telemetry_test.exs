# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.TelemetryTest do
  use ExUnit.Case, async: false

  alias Arca.Test.SuiteBoot
  alias Sanctum.Telemetry

  setup do
    # Detach any existing handlers
    :telemetry.detach("test-auth-handler")

    on_exit(fn ->
      :telemetry.detach("test-auth-handler")
    end)

    :ok
  end

  describe "auth_event/3" do
    test "emits telemetry event with correct event name" do
      test_pid = self()
      ref = make_ref()

      :telemetry.attach(
        "test-auth-handler",
        [:cyfr, :sanctum, :auth],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry_event, ref, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.auth_event(:github, :success)

      assert_receive {:telemetry_event, ^ref, [:cyfr, :sanctum, :auth], measurements, metadata}
      assert measurements == %{count: 1}
      assert metadata.provider == :github
      assert metadata.outcome == :success
    end

    test "includes failure outcome" do
      test_pid = self()
      ref = make_ref()

      :telemetry.attach(
        "test-auth-handler",
        [:cyfr, :sanctum, :auth],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:event, ref, metadata})
        end,
        nil
      )

      Telemetry.auth_event(:github, :failure)

      assert_receive {:event, ^ref, metadata}
      assert metadata.provider == :github
      assert metadata.outcome == :failure
    end

    test "includes additional metadata" do
      test_pid = self()
      ref = make_ref()

      :telemetry.attach(
        "test-auth-handler",
        [:cyfr, :sanctum, :auth],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:event, ref, metadata})
        end,
        nil
      )

      Telemetry.auth_event(:api_key, :failure, %{reason: :invalid_key, key_type: :secret})

      assert_receive {:event, ^ref, metadata}
      assert metadata.provider == :api_key
      assert metadata.outcome == :failure
      assert metadata.reason == :invalid_key
      assert metadata.key_type == :secret
    end

    test "works with various providers" do
      test_pid = self()
      ref = make_ref()

      :telemetry.attach(
        "test-auth-handler",
        [:cyfr, :sanctum, :auth],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:event, ref, metadata.provider})
        end,
        nil
      )

      providers = [:github, :google, :passkey, :session, :api_key]

      for provider <- providers do
        Telemetry.auth_event(provider, :success)
        assert_receive {:event, ^ref, ^provider}
      end
    end
  end

  describe "integration with auth providers" do
    test "telemetry auth_event can be called directly" do
      test_pid = self()
      ref = make_ref()

      :telemetry.attach(
        "test-auth-handler",
        [:cyfr, :sanctum, :auth],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:event, ref, metadata})
        end,
        nil
      )

      # Call telemetry directly (auth providers emit this on authenticate)
      Telemetry.auth_event(:github, :success)

      assert_receive {:event, ^ref, metadata}
      assert metadata.provider == :github
      assert metadata.outcome == :success
    end
  end

  # The identity domain announces its standing changes as telemetry and
  # never broadcasts: what it hands the host's bridge is data, and naming
  # no topic is the point.
  describe "the standing announcements" do
    defp capture(events) do
      test = self()
      handler = "sanctum-announce-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler,
        events,
        fn event, measurements, metadata, _config ->
          send(test, {:announced, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "a tray entry names its athanor, kind and payload, and the platform's names none" do
      capture([[:cyfr, :sanctum, :notify]])
      instance = SuiteBoot.instance()

      :ok = Sanctum.Notify.broadcast(instance, "ath_1", :athanor_changed, %{name: "x"})

      assert_receive {:announced, [:cyfr, :sanctum, :notify], %{count: 1},
                      %{athanor_id: "ath_1", kind: :athanor_changed, payload: %{name: "x"}}}

      :ok = Sanctum.Notify.allowlist_changed(instance)

      assert_receive {:announced, [:cyfr, :sanctum, :notify], _,
                      %{athanor_id: nil, kind: :allowlist_changed, payload: %{}}}
    end

    test "the tray's vocabulary is closed and is the kind type's" do
      assert Sanctum.Notify.kinds() == [
               :athanor_changed,
               :allowlist_request,
               :allowlist_changed,
               :execution_finished,
               :execution_failed,
               :schedule_failed,
               :passkey_registered,
               :passkey_recovered,
               :passkey_waiting
             ]
    end

    test "a session minted names its CYFR and its person, and a revocation the person" do
      capture([[:cyfr, :sanctum, :session, :created], [:cyfr, :sanctum, :sessions, :revoked]])
      instance = SuiteBoot.instance()

      :ok = Telemetry.session_created(instance, "user_1")
      assert_receive {:announced, [:cyfr, :sanctum, :session, :created], %{count: 1}, meta}
      assert meta == %{instance: instance, user_id: "user_1"}

      :ok = Telemetry.sessions_revoked(instance, "user_1", :device_removed, ["key_1"])

      assert_receive {:announced, [:cyfr, :sanctum, :sessions, :revoked], %{count: 1},
                      %{user_id: "user_1", reason: :device_removed, session_keys: ["key_1"]}}
    end

    test "a dropped caller memo names the session row key, never a token" do
      capture([[:cyfr, :sanctum, :caller, :invalidated]])
      key = :crypto.hash(:sha256, "a-session-token")
      instance = SuiteBoot.instance()

      :ok = Telemetry.caller_invalidated(instance, key)

      assert_receive {:announced, [:cyfr, :sanctum, :caller, :invalidated], %{count: 1}, meta}

      assert meta == %{hash: key, instance: instance}
    end

    test "nothing in the identity domain names a PubSub server" do
      lib = Path.expand("../../lib", __DIR__)

      found =
        for path <- Path.wildcard(Path.join(lib, "**/*.ex")),
            {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            line =~ ~r/\bPhoenix\.PubSub\b|\bCyfr\.PubSub\b|\bEmissary\.PubSub\b/,
            do: "#{Path.relative_to(path, lib)}:#{n}"

      assert found == []
    end
  end
end
