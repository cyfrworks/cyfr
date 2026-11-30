# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.RemediationTest do
  # Typed consent errors produce remediation; string errors return :not_setup_error.
  use ExUnit.Case, async: true

  alias Prima.Remediation

  describe "setup_required" do
    test "names the unbound need and points at the consent walk" do
      payload = %{
        profile_id: "prof-x",
        node_ref: "catalyst:local.gmail",
        need: "@ingress",
        reason: :unbound_need
      }

      assert {:setup_required, remediation} = Remediation.analyze({:setup_required, payload})

      assert remediation["component_ref"] == "catalyst:local.gmail"
      assert remediation["profile_id"] == "prof-x"
      assert remediation["message"] =~ "@ingress"

      assert [%{"type" => "unbound_need", "fix" => fix} | _] = remediation["issues"]
      assert fix["tool"] == "profile"
      assert fix["action"] == "plan"
    end

    test "an activation-level miss carries no need but still remediates" do
      payload = %{
        profile_id: "prof-y",
        node_ref: "formula:local.report",
        need: "",
        reason: :unresolvable_target
      }

      assert {:setup_required, remediation} = Remediation.analyze({:setup_required, payload})

      assert remediation["message"] == "formula:local.report needs setup before it can run"
      refute Enum.any?(remediation["issues"], &(&1["type"] == "unbound_need"))
    end
  end

  describe "consent_required" do
    test "renders a grant to make for the component, saying why" do
      ref = "reagent:local.weather"

      for {cause, message} <- [
            {:no_grant, "reagent:local.weather has not been granted yet; grant it to continue"},
            {:revoked, "reagent:local.weather's grant was revoked; grant it again to continue"},
            {:shape_moved,
             "reagent:local.weather asks for more than its grant holds; review and grant it again to continue"}
          ] do
        assert Remediation.analyze({:consent_required, %{cause: cause, ref: ref}}) ==
                 {:setup_required,
                  %{
                    "component_ref" => ref,
                    "profile_id" => nil,
                    "message" => message,
                    "issues" => [
                      %{
                        "type" => "consent_required",
                        "message" => message,
                        "fix" => %{
                          "tool" => "profile",
                          "action" => "plan",
                          "args" => %{"ref" => ref}
                        }
                      }
                    ]
                  }}
      end
    end
  end

  describe "a payload that names no reference" do
    # Each sentence still has its subject and its fix.
    test "every message reads whole" do
      for {payload, message} <- [
            {%{need: "api_key"}, ~s(This component needs a vault entry for "api_key")},
            {%{need: ""}, "This component needs setup before it can run"}
          ] do
        assert {:setup_required, %{"message" => ^message}} =
                 Remediation.analyze({:setup_required, payload})
      end

      for {cause, message} <- [
            {:no_grant, "This component has not been granted yet; grant it to continue"},
            {:revoked, "This component's grant was revoked; grant it again to continue"},
            {:shape_moved,
             "This component asks for more than its grant holds; review and grant it again " <>
               "to continue"}
          ] do
        assert {:setup_required, %{"message" => ^message, "issues" => [%{"message" => ^message}]}} =
                 Remediation.analyze({:consent_required, %{cause: cause}})
      end
    end
  end

  describe "the envelope is unchanged" do
    test "non-setup terms still report as such" do
      assert :not_setup_error = Remediation.analyze("some unrelated failure")
      assert :not_setup_error = Remediation.analyze({:something_else, %{}})
      assert :not_setup_error = Remediation.analyze(nil)
    end

    test "every typed remediation carries exactly the keys the surfaces read" do
      for term <- [
            {:setup_required, %{profile_id: "p", node_ref: "r", need: "n", reason: :x}},
            {:consent_required,
             %{
               cause: :shape_moved,
               ref: "r",
               profile_id: "p",
               current_revision: 1,
               shape_diff: []
             }}
          ] do
        assert {:setup_required, remediation} = Remediation.analyze(term)

        assert Enum.sort(Map.keys(remediation)) ==
                 ["component_ref", "issues", "message", "profile_id"]

        assert is_list(remediation["issues"])
      end
    end
  end
end
