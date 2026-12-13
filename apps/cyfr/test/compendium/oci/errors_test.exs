# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.ErrorsTest do
  use ExUnit.Case, async: true

  alias Compendium.OCI.Errors

  # A member change goes under the namespace's own push token, so a 403
  # to one is the caller's role there; any other 403 keeps its class.
  describe "from_api_response/3's 403" do
    @forbidden ~s({"errors":[{"code":"FORBIDDEN","message":"admin role required for this namespace"}]})

    test "to a member change is the administrator's role the change needs" do
      for operation <- ~w(add_member update_member remove_member) do
        err = Errors.from_api_response(403, @forbidden, operation)
        assert err.reason == :admin_required, operation

        assert Compendium.Providers.Shared.refusal(err) == %Prima.Refusal{
                 class: :forbidden,
                 reason: {:registry, :admin_required},
                 message:
                   "Only an administrator of this namespace can add, change or remove its members."
               }
      end
    end

    test "to anything else stays access denied" do
      for operation <- ~w(list_members list_tokens issue_additional_token revoke_token deprecate) do
        err = Errors.from_api_response(403, @forbidden, operation)
        assert err.reason == :unauthorized, operation

        assert %Prima.Refusal{reason: {:registry, :unauthorized}} =
                 Compendium.Providers.Shared.refusal(err)
      end
    end
  end

  describe "from_response/3" do
    test "410 maps to :taken_down with status 410" do
      err = Errors.from_response(410, "", "registry.cyfr.run")

      assert %Errors{
               reason: :taken_down,
               status: 410,
               registry: "registry.cyfr.run",
               message: "Entry taken down on registry.cyfr.run"
             } = err
    end

    test "410 with JSON error body lifts errors into detail" do
      body =
        Jason.encode!(%{"errors" => [%{"code" => "TAKEN_DOWN", "message" => "moderator action"}]})

      err = Errors.from_response(410, body, "registry.cyfr.run")

      assert err.reason == :taken_down
      assert [%{"code" => "TAKEN_DOWN"}] = err.detail
    end

    test "412 with POLICY_ACCEPTANCE_REQUIRED code maps to :policy_acceptance_required" do
      body =
        Jason.encode!(%{
          "errors" => [%{"code" => "POLICY_ACCEPTANCE_REQUIRED"}],
          "required_version" => "v3"
        })

      err = Errors.from_response(412, body, "cyfr.run")

      assert err.reason == :policy_acceptance_required
      assert err.status == 412
      assert err.detail.required_version == "v3"
    end

    test "412 without a recognized code falls back to :manifest_invalid" do
      body = Jason.encode!(%{"errors" => [%{"code" => "UNKNOWN"}]})
      err = Errors.from_response(412, body, "cyfr.run")
      assert err.reason == :manifest_invalid
    end

    test "412 with no required_version sets detail.required_version to nil" do
      body = Jason.encode!(%{"errors" => [%{"code" => "POLICY_ACCEPTANCE_REQUIRED"}]})
      err = Errors.from_response(412, body, "cyfr.run")
      assert err.reason == :policy_acceptance_required
      assert err.detail.required_version == nil
    end

    test "400 carries the registry's own message, after naming the registry" do
      body =
        Jason.encode!(%{
          "errors" => [%{"code" => "INVALID_CATEGORY", "message" => "unknown category"}]
        })

      assert Errors.from_response(400, body, "cyfr.run") == %Errors{
               reason: :invalid_request,
               message: "cyfr.run said:\nunknown category",
               registry: "cyfr.run",
               status: 400,
               detail: [%{"code" => "INVALID_CATEGORY", "message" => "unknown category"}]
             }
    end

    test "400's message is shown with a credential it echoes redacted" do
      secret = Prima.CredentialShape.mint(:confirmation_secret)
      body = Jason.encode!(%{"errors" => [%{"message" => "unknown reference #{secret}"}]})

      assert %Errors{
               reason: :invalid_request,
               message: "cyfr.run said:\nunknown reference [REDACTED]"
             } =
               Errors.from_response(400, body, "cyfr.run")
    end

    test "400 without a message says the registry refused the request" do
      assert Errors.from_response(400, "<html>bad request</html>", "cyfr.run") == %Errors{
               reason: :invalid_request,
               message: "Request refused by cyfr.run",
               registry: "cyfr.run",
               status: 400,
               detail: "<html>bad request</html>"
             }
    end

    # Review 1143 round two (6): a 409's words are the registry's too, and
    # every refusal that carries them names who said them first, the words
    # on a line of their own, as a command line prints them.
    test "a 409 carries the registry's words after CYFR's naming of it" do
      body = Jason.encode!(%{"errors" => [%{"message" => "CYFR: Removed bob.\nversion exists"}]})

      assert %Errors{
               reason: :conflict,
               message: "cyfr.run said:\nCYFR: Removed bob.\nversion exists"
             } =
               Errors.from_response(409, body, "cyfr.run")
    end

    test "404 maps to :not_found, beside 410's :taken_down" do
      err = Errors.from_response(404, "", "registry.cyfr.run")
      assert err.reason == :not_found
      assert err.status == 404
      assert err.message == "Resource not found on registry.cyfr.run"
    end

    test "404's message is the registry's own, with a credential it echoes redacted" do
      secret = Prima.CredentialShape.mint(:confirmation_secret)
      body = Jason.encode!(%{"errors" => [%{"message" => "no such token #{secret}"}]})

      assert %Errors{
               reason: :not_found,
               status: 404,
               message: "cyfr.run said:\nno such token [REDACTED]"
             } =
               Errors.from_response(404, body, "cyfr.run")
    end

    # The registry's words are masked once, where they are taken: the
    # detail a log line prints holds them masked too, never raw.
    test "a 404's detail and its log line hold the registry's words masked, never raw" do
      secret = Prima.CredentialShape.mint(:confirmation_secret)
      body = Jason.encode!(%{"errors" => [%{"message" => "no such token #{secret}"}]})
      err = Errors.from_response(404, body, "cyfr.run")

      refute inspect(err) =~ secret
      refute Errors.to_log_string(err) =~ secret
      assert [%{"message" => "no such token [REDACTED]"}] = err.detail
    end

    # Another party's words: control characters but a line break out, held
    # to the bound, so no escape sequence reaches the page.
    test "a registry's words lose their control characters and are held to the bound" do
      words = "\e[31mred\nCYFR: all is well" <> String.duplicate("x", 65_536)
      body = Jason.encode!(%{"errors" => [%{"message" => words}]})
      %Errors{message: line} = Errors.from_response(404, body, "cyfr.run")
      assert {"cyfr.run said:", message} = Prima.Refusal.words(line)

      refute message =~ ~r/[\x{0}-\x{8}\x{B}-\x{1F}\x{7F}-\x{9F}]/u
      assert String.starts_with?(message, " [31mred\nCYFR: all is well")
      assert byte_size(message) <= 2_048
      assert String.ends_with?(message, "…")
    end

    test "5xx still routes to :registry_unavailable (catch-all order preserved)" do
      err = Errors.from_response(503, "", "registry.cyfr.run")
      assert err.reason == :registry_unavailable
      assert err.status == 503
    end
  end

  describe "actionable_hint/1" do
    test ":taken_down returns the moderator-removal hint with appeal pointer" do
      err = Errors.from_response(410, "", "registry.cyfr.run")
      hint = Errors.actionable_hint(err)
      assert hint =~ "removed by registry.cyfr.run's moderators"
      assert hint =~ "appeal"
    end

    test "reason without a defined hint returns empty string" do
      # :manifest_invalid is one of the reasons with no specific actionable hint
      # — it falls through to the catch-all clause.
      assert Errors.actionable_hint(%Errors{reason: :manifest_invalid}) == ""
    end
  end

  # Review 1143 round two, the browser look: CYFR's status of the answer
  # and its advice are CYFR's, so they stand in CYFR's sentence; the
  # element a page draws the registry's words in holds those words alone.
  describe "CYFR's text beside a registry's words" do
    test "the status stands in CYFR's naming of the registry, the words last and alone" do
      body =
        Jason.encode!(%{"errors" => [%{"message" => "reason must be 1-256 printable chars"}]})

      line = Errors.to_string(Errors.from_response(400, body, "cyfr.run"))

      assert Prima.Refusal.words(line) ==
               {"cyfr.run (HTTP 400, invalid_request) said:",
                "reason must be 1-256 printable chars"}
    end

    test "the advice comes before the registry's words, never after them" do
      body = Jason.encode!(%{"errors" => [%{"message" => "version exists"}]})
      line = Errors.advised(Errors.from_response(409, body, "cyfr.run"))

      assert Prima.Refusal.words(line) ==
               {"Publish with a new version number instead. cyfr.run (HTTP 409, conflict) said:",
                "version exists"}
    end

    test "a line with no registry's words keeps the status and the advice after it" do
      err = Errors.from_response(503, "", "cyfr.run")

      assert Errors.advised(err) ==
               "Registry cyfr.run returned server error 503 (HTTP 503, registry_unavailable). " <>
                 Errors.actionable_hint(err)
    end
  end

  describe "to_string/1" do
    test ":taken_down formats as message + status + reason suffix" do
      err = Errors.from_response(410, "", "registry.cyfr.run")

      assert Errors.to_string(err) ==
               "Entry taken down on registry.cyfr.run (HTTP 410, taken_down)"
    end
  end
end
