# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.DeclaredOperationsTest do
  @moduledoc """
  The identity and device operations: each is on the operation table
  with the annotations it is admitted under.
  """

  use ExUnit.Case, async: false

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  @seed String.duplicate("A", 43)

  # Every action that can ask the person for a fresh confirmation, as its
  # call sites open one (`Sanctum.Consent.Authz.confirm/3` and `check/3`):
  # the sites decide it, not the declarations, so they are named here.
  @confirmed ~w(
    vault.create vault.rotate vault.rebind vault.authorize oauth.set_client
    key.create key.rotate key.reenable webhook.create webhook.rotate webhook.reenable
    registry.tokens_issue share.create share.set_audience
    pairing.remove pairing.approve pairing.allow_again
    programs.create programs.update programs.delete programs.remove_disk
    door.mark_admin door.clear_admin question.answer question.set
  )

  # The acts a tincture may request that declare no words yet: their card
  # shows their values open under one plain line. Each slice that writes
  # an owner's words strikes its own rows; the list only shrinks, and a
  # new requestable act declares words before it is requested.
  @requestable_unworded ~w(
    aqua.create aqua.skill_create aqua.skill_file aqua.skill_update aqua.update
    browser.turn_off confirmation.cancel confirmation.confirm
    entry.deprecate entry.push entry.yank feed.bind layout.arrange layout.edit
    notes.keep notes.pin pairing.renew pairing.resolve
    registry.members_add registry.members_update schedule.update session.end session.name
    share.set_caps shared_thread.pair thread.attach thread.discard thread.send thread.stop
    thread.tags thread.today vault.rename vault.set_default workspace.open
  )

  defp operation(tool, action) do
    {_provider, meta} = Map.fetch!(Sanctum.Catalog.operations(), tool)

    Enum.find(meta.operations, &(&1.action == action)) ||
      flunk("#{tool}.#{action} is not declared")
  end

  describe "the declared operations" do
    test "each a person is asked about on CYFR's card declares what they read of it" do
      operations =
        for {tool, {_provider, %{operations: operations}}} <- Sanctum.Catalog.operations(),
            op <- operations,
            into: %{},
            do: {"#{tool}.#{op.action}", op}

      for name <- @confirmed do
        assert %Prima.Operation{words: %{}} = operations[name], name
      end

      # A tincture's request whose owner describes it, and an act the
      # command line asks about before it destroys, are drawn in their
      # words: the declaration refuses either without them.
      described =
        for {name, %Prima.Operation{} = op} <- operations,
            op.describe != nil or op.destroys != nil,
            do: {name, op}

      assert Enum.any?(described, fn {name, _op} -> name == "file.accept" end)

      for {name, op} <- described do
        assert %{title: _, sentence: _} = op.words, name
      end
    end

    # The questions the user approved, word for word: a declaration that
    # changes one, or loses its sentence, fails here. `nil` is a title that
    # says it all, or an owner that says the sentence of each call.
    @questions %{
      "aqua.delete" => {"Delete the crew member", "It cannot be brought back."},
      "aqua.skill_delete" => {"Delete the scroll", "It cannot be brought back."},
      "aqua.reset" => {"Restore what ships", "Your changes are lost."},
      "connections.delete" => {"Remove the connection", nil},
      "door.deny" =>
        {"Block",
         "They are signed out, leave their chats, and cannot come back until you unblock them."},
      "door.switch" =>
        {"Anyone with this CYFR's link can join", "People you removed can come back too."},
      "entry.reset" => {"Reset", "Your changes to it are lost."},
      "feed.remove" => {"Remove the feed", nil},
      "invitation.revoke" => {"Cancel the invitation", nil},
      "key.revoke" => {"Revoke the API key", "Whatever uses it stops working, for good."},
      "key.rotate" => {"Replace the secret of the API key", "The old secret stops working now."},
      "notes.forget" => {"Forget the note", nil},
      "oauth.delete_client" =>
        {"Remove the {name} sign-in app",
         "Accounts connected through it soon stop working, until you set another."},
      "pairing.remove" =>
        {"End its access here",
         {"kind",
          %{
            "device" => "It stays out until you allow it again.",
            "CYFR app" => "It stays out until you allow it again.",
            "passkey" => "It can sign in again at once."
          }}},
      "programs.create" => {"Add the program", nil},
      "programs.update" => {"Change the program", nil},
      "programs.delete" => {"Remove the program", nil},
      "programs.remove_disk" =>
        {"Remove the disk of", "Their files and their programs' sign-ins are gone for good."},
      "programs.reset_home" =>
        {"Reset {name}'s folder",
         "The program installed there, its sign-in and everything it kept are removed."},
      "registry.members_remove" =>
        {"Remove the member", "The push tokens they made stop working."},
      "registry.tokens_revoke" =>
        {"Revoke the push token", "Whatever publishes with it stops working."},
      "schedule.delete" => {"Delete the schedule", nil},
      "share.revoke" => {"Stop sharing", nil},
      "share.set_audience" => {"Change who may use", "A tincture runs as you when they use it."},
      "shared_thread.remove" => {"Remove {name} from this chat", nil},
      "thread.aloud" =>
        {"Paste aloud into the chat",
         "Everyone in it can read them, and they cannot be taken back."},
      "thread.archive" => {"Archive the thread", nil},
      "thread.delete" => {"Delete the thread", "It cannot be brought back."},
      "vault.authorize" =>
        {"Connect an account as the credential", "Only what you allow can use it."},
      "vault.create" => {"Add the credential", "Only what you allow can use it."},
      "vault.delete" => {"Delete the credential", nil},
      "vault.rebind" => {"Widen the reach of the credential", nil},
      "vault.revoke" => {"Revoke the credential", nil},
      "vault.rotate" =>
        {"Replace the value of the credential", "The old value is gone for good."},
      "webhook.revoke" => {"Revoke the webhook", "Its address stops working, for good."}
    }

    test "each question a person approved is declared word for word" do
      for {name, {title, sentence}} <- @questions do
        assert %{title: ^title, sentence: ^sentence} = Sanctum.Catalog.words(name), name
      end
    end

    test "a tincture may request an act that declares no words only from the list that shrinks" do
      unworded =
        for {tool, {_provider, %{operations: operations}}} <- Sanctum.Catalog.operations(),
            %Prima.Operation{words: nil} = op <- operations,
            name = "#{tool}.#{op.action}",
            Compendium.Tincture.Rules.request_operation(name) == :ok,
            do: name

      assert Enum.sort(unworded) == Enum.sort(@requestable_unworded)
      assert length(@requestable_unworded) == 34
    end

    test "no mcp_servers operation is on the table: a program's are the programs tool's" do
      refute Map.has_key?(Sanctum.Catalog.operations(), "mcp_servers")
    end

    test "are on the table as they are admitted: interactive, external, never replayed" do
      for tool <- ~w(pairing confirmation) do
        {_provider, meta} = Map.fetch!(Sanctum.Catalog.operations(), tool)

        for op <- meta.operations do
          assert op.planes == [:external], "#{tool}.#{op.action}"
          assert op.recovery == nil, "#{tool}.#{op.action}"
          assert op.consent == :interactive, "#{tool}.#{op.action}"
          assert op.auth == :required, "#{tool}.#{op.action}"
        end
      end

      for action <- ~w(list end) do
        op = operation("session", action)
        assert op.planes == [:external], "session.#{action}"
        assert op.recovery == nil, "session.#{action}"
        assert op.consent == :interactive, "session.#{action}"
        assert op.auth == :required, "session.#{action}"
      end

      for {tool, action} <- [
            {"pairing", "list"},
            {"session", "list"},
            {"confirmation", "pending"}
          ] do
        assert operation(tool, action).kind == :read, "#{tool}.#{action}"
      end

      refute Map.has_key?(Sanctum.Catalog.operations(), "person")
      refute Map.has_key?(Sanctum.Catalog.operations(), "passkey")

      assert operation("pairing", "remove").kind == :destructive
      assert operation("session", "end").kind == :destructive
    end

    test "a recovery secret and a recovery code are fields the redaction vocabulary keeps out of every log" do
      assert Prima.Sanitizer.sensitive_key?("recovery_secret")
      assert Prima.Sanitizer.sensitive_key?("recovery_code")
      assert Prima.Sanitizer.sensitive_key?("invitation_secret")

      code =
        Prima.RecoveryCode.encode("per_" <> String.duplicate("c", 64), :binary.copy(<<7>>, 32))

      # A recovery secret, a typed code and an answer's `code`, wherever
      # they appear.
      sanitized =
        Prima.Sanitizer.sanitize(%{
          "recovery_secret" => @seed,
          "recovery_code" => code,
          "holder" => %{"recovery_secret" => @seed},
          "answer" => %{"code" => code},
          "setup" => %{"recovery" => %{"code" => code}}
        })

      refute inspect(sanitized) =~ @seed
      refute inspect(sanitized) =~ code
    end
  end
end
