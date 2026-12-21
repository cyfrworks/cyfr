# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.RefusalTest do
  @moduledoc """
  The closed refusal table: every rostered reason classifies to its class,
  every class has a sentence, no sentence spells a term, and a reason the
  table does not know is `internal`.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Prima.Refusal

  # The access rows: each code with its class and the sentence it reads
  # as, word for word. The boot's own rows are held to the same words by
  # tests/fixtures/access.json, on both sides.
  @access_rows [
    {:access_missing, :setup_required,
     "CYFR_BROWSER is not set in .env, so CYFR's first run is not finished. Nothing started. Run `cyfr up` to finish it."},
    {{:access_missing, %{}}, :setup_required,
     "CYFR_BROWSER is not set in .env, so CYFR's first run is not finished. Nothing started. Run `cyfr up` to finish it."},
    {{:access_assertion_from_file, %{}}, :forbidden,
     "CYFR_LOCAL_INGRESS_ASSERTED is the compose file's assertion and cannot come from .env. Remove it from .env."},
    {{:access_unknown_browser, %{value: "lan"}}, :invalid_argument,
     "CYFR_BROWSER is `lan`; it must be `none`, `tailnet`, `domain` or `proxy`. Run `cyfr access browser <kind>` to set it with the address it implies."},
    {{:access_proxy_trust_missing, %{}}, :setup_required,
     "Your own proxy's forwarded headers are trusted only as you state, and .env states no trust: neither CYFR_TRUSTED_PROXY_HOPS nor CYFR_TRUSTED_PROXY_CIDRS is set. Nothing was started or changed. Run `cyfr access browser proxy --domain <your domain> --proxy-hops 1`, with the number of proxies in front of CYFR (1 for your proxy alone), or give `--proxy-cidrs` the addresses your proxy connects from."},
    {{:access_source_conflict, %{key: "CYFR_PORT", file_value: "4000", process_value: "4100"}},
     :conflict,
     "`CYFR_PORT` is `4000` in .env and `4100` in this process's environment; CYFR is reached one way. Remove one of them."},
    {{:access_bind_not_loopback, %{address: "0.0.0.0"}}, :forbidden,
     "CYFR_BIND_ADDRESS `0.0.0.0` is not a loopback address, so other machines could reach CYFR's loopback listener. Bind 127.0.0.1 or ::1; to reach CYFR from other devices, give it a browser address with `cyfr access browser`."},
    {{:access_key_outside_browser,
      %{key: "CADDY_ACME_EMAIL", browser: "tailnet", needs: "domain"}}, :invalid_argument,
     "`CADDY_ACME_EMAIL` is set, but only `domain` uses it (CYFR_BROWSER is `tailnet`). Remove it, or run `cyfr access browser domain`."},
    {{:access_setting_invalid, %{key: "CYFR_PORT", value: "+4000"}}, :invalid_argument,
     "`CYFR_PORT` is `+4000`, which is not a port from 1 to 65535. Nothing started. Correct it, or remove it to take the default."},
    {{:access_setting_invalid,
      %{
        key: "CYFR_PROXY_PORT",
        value: "4001",
        address: "0.0.0.0",
        bind: "127.0.0.1",
        port: "4001"
      }}, :invalid_argument,
     "`CYFR_PROXY_PORT` is `4001` on `0.0.0.0`, and the loopback listener takes CYFR_PORT `4001` on `127.0.0.1`: the proxy listener's port must differ from the loopback listener's on the same address. Nothing started. Set CYFR_PROXY_PORT to another port."},
    {{:access_setting_invalid, %{key: "CYFR_PROXY_PUBLISH", value: "0.0.0.0:4002"}},
     :invalid_argument,
     "`CYFR_PROXY_PUBLISH` is `0.0.0.0:4002`, which is not an IPv4 loopback address and a port, as 127.0.0.1:4001. Nothing started. Correct it, or remove it to take the default."},
    {{:access_setting_invalid,
      %{key: "CYFR_PROXY_PUBLISH", value: "127.0.0.1:4000", port: "4000"}}, :invalid_argument,
     "`CYFR_PROXY_PUBLISH` is `127.0.0.1:4000`, where the loopback listener is published already (127.0.0.1 on CYFR_PORT `4000`). Nothing started. Publish the proxy listener at another port."},
    {{:access_setting_invalid, %{key: "CADDY_ACME_EMAIL"}}, :invalid_argument,
     "`CADDY_ACME_EMAIL` is not valid UTF-8 text. Nothing started. Correct it, or remove it."},
    {{:access_option_outside_browser, %{option: "--domain", browser: "none"}}, :invalid_argument,
     "`--domain` is for a domain, through Caddy or your own proxy, and this command chooses `none`. Nothing was changed. Run it again without `--domain`, or run `cyfr access browser domain` with it."},
    {{:access_option_outside_browser, %{option: "--acme-email", browser: "proxy"}},
     :invalid_argument,
     "`--acme-email` is for a domain through Caddy, and this command chooses `proxy`. Nothing was changed. Run it again without `--acme-email`, or run `cyfr access browser domain` with it."},
    {{:access_option_outside_browser, %{option: "--publish", browser: "tailnet"}},
     :invalid_argument,
     "`--publish` is for your own proxy, and this command chooses `tailnet`. Nothing was changed. Run it again without `--publish`, or run `cyfr access browser proxy` with it."},
    {{:compose_env_refused, %{key: "COMPOSE_PROFILES"}}, :invalid_argument,
     "`.env` sets `COMPOSE_PROFILES`, which Docker Compose would read to choose this stack's files, project or services behind cyfr's back. Nothing started. Remove it; cyfr chooses them from CYFR_BROWSER."},
    {{:access_trust_interpolated, %{key: "CYFR_TRUSTED_PROXY_HOPS"}}, :invalid_argument,
     "`CYFR_TRUSTED_PROXY_HOPS` in .env takes its value from another variable, and the proxy listener trusts only what .env itself says. Nothing was started or changed. Write the value itself in .env, with no `$` and not as a bare name."},
    {{:compose_env_refused, %{line: "7"}}, :invalid_argument,
     "Line 7 of `.env` does not read as Docker Compose reads it, so cyfr cannot read or change .env as compose would. Nothing was changed. Correct that line, then run the command again."},
    {{:compose_override_refused,
      %{file: "docker-compose.override.yml", service: "cyfr", key: "CYFR_HOST"}},
     :invalid_argument,
     "`docker-compose.override.yml` sets `CYFR_HOST` in the `cyfr` service's environment, where it would override how .env says CYFR is reached. Nothing started. Remove `CYFR_HOST` from `docker-compose.override.yml`; .env alone holds it, and `cyfr access` writes it."},
    {{:compose_override_refused,
      %{
        file: "docker-compose.override.yml",
        service: "cyfr",
        key: "${HOSTKEY}",
        why: :interpolated
      }}, :invalid_argument,
     "`docker-compose.override.yml` names `${HOSTKEY}` in the `cyfr` service's environment, a name with `$` in it, which cyfr cannot check before Docker Compose reads it. Nothing started. Write the name in `docker-compose.override.yml` without `$`."},
    {{:compose_override_refused, %{file: "docker-compose.yml", service: "cyfr"}},
     :invalid_argument,
     "`docker-compose.yml` does not give the `cyfr` service .env through its env_file, so it would not read how CYFR is reached. Nothing started. Add `env_file: .env` to the `cyfr` service in `docker-compose.yml`, as the shipped docker-compose.yml has it."},
    {{:access_busy, %{holder: "cyfr update on host1, pid 4242", pid: "4250", until: "14:03:00"}},
     :conflict,
     "Another cyfr command holds CYFR's lock (`cyfr update on host1, pid 4242`), or a docker command it started is still running (watchdog pid `4250`, which ends by `14:03:00` at the latest). Nothing was changed. Wait until it has finished, then run this command again; if the holder was interrupted, run `cyfr access --resume` after that time."},
    {{:access_busy, %{holder: "cyfr access browser tailnet on host1"}}, :conflict,
     "Another cyfr command holds CYFR's lock (`cyfr access browser tailnet on host1`). Nothing was changed. Wait until it has finished, then run this command again."},
    {{:access_busy, %{holder: "cyfr access browser tailnet on host1", pid: "4242"}}, :conflict,
     "Another cyfr command holds CYFR's lock (`cyfr access browser tailnet on host1`, pid `4242`). Nothing was changed. Wait until it has finished, then run this command again."},
    {{:access_busy, %{join_id: "a1b2c3", until: "2026-10-19T14:03:00Z"}}, :conflict,
     "A tailnet join (`a1b2c3`) is still waiting for this machine's approval, until `2026-10-19T14:03:00Z` at the latest. Nothing was changed. Approve the machine with the link that join printed, or wait until then, and run this command again."},
    {{:access_env_edited,
      %{then: "started", env: "only this computer, at http://localhost:4000"}}, :conflict,
     "A change of how CYFR is reached was interrupted, and .env was edited before the change finished. CYFR stopped the stack, checked it stopped, left .env as edited, and started CYFR as it says: only this computer, at http://localhost:4000. If that is not how CYFR should be reached, run `cyfr access browser <kind>`."},
    {{:access_env_edited,
      %{then: "not_running", env: "only this computer, at http://localhost:4000"}}, :conflict,
     "A change of how CYFR is reached was interrupted, and .env was edited before the change finished. CYFR stopped the stack, checked it stopped, and left .env as edited, which says: only this computer, at http://localhost:4000. The stack was not running, so nothing was started. Run `cyfr up` to start it as .env says, or `cyfr access browser <kind>` to choose again."},
    {{:access_env_edited, %{then: "failed", env: "only this computer, at http://localhost:4000"}},
     :conflict,
     "A change of how CYFR is reached was interrupted, and .env was edited before the change finished. CYFR stopped the stack, checked it stopped, and left .env as edited, but CYFR did not start as it says (only this computer, at http://localhost:4000), and everything is stopped. Fix .env, then run `cyfr up`, or run `cyfr access browser <kind>` to choose again."},
    {{:access_env_edited, %{then: "incoherent"}}, :conflict,
     "A change of how CYFR is reached was interrupted, and .env was edited before the change finished. CYFR stopped the stack, checked it stopped, and left .env as edited; nothing was started, because .env no longer says one coherent way CYFR is reached. Run `cyfr up` to see what is wrong with it, or `cyfr access browser <kind>` to choose again."},
    {{:access_stale, %{words: "your devices on Tailscale, at https://cyfr.tail1a2b3c.ts.net"}},
     :conflict,
     "How CYFR is reached changed after the change was shown to you (it is now: your devices on Tailscale, at https://cyfr.tail1a2b3c.ts.net). Nothing was changed. Run the command again to review the change."},
    {{:access_unchanged, %{address: "http://localhost:4000"}}, :invalid_argument,
     "CYFR is already reached that way, at http://localhost:4000. Nothing was changed."},
    {{:access_invalid,
      %{input: "192.0.2.10", kind: "domain", rule: "an IP address is not a domain"}},
     :invalid_argument,
     "`192.0.2.10` is not a valid domain: an IP address is not a domain. Nothing was changed. Correct it and run the command again."},
    {:tailnet_not_joined, :setup_required,
     "This machine has not joined your tailnet. Nothing was changed. Run `cyfr access browser tailnet` and approve the machine with the link it prints."},
    {{:tailnet_https_off, %{name: "cyfr.tail1a2b3c.ts.net"}}, :setup_required,
     "This machine joined your tailnet as `cyfr.tail1a2b3c.ts.net`, but your tailnet has HTTPS certificates turned off, and CYFR needs them. How CYFR is reached was not changed. Turn on HTTPS on the DNS page of the Tailscale admin console, then run `cyfr access browser tailnet` again, which uses this machine as it is. If you do not want it in your tailnet, remove `cyfr.tail1a2b3c.ts.net` on the Machines page of the admin console."},
    {{:tailnet_active, %{name: "cyfr.tail1a2b3c.ts.net"}}, :conflict,
     "CYFR is already on your tailnet as `cyfr.tail1a2b3c.ts.net`. Nothing was changed. To give it another name, run `cyfr access browser none`, then `cyfr access browser tailnet --new-node`, and remove `cyfr.tail1a2b3c.ts.net` on the Machines page of the Tailscale admin console."},
    {{:tailnet_name_changed,
      %{frozen: "cyfr.tail1a2b3c.ts.net", now: "cyfr-2.tail1a2b3c.ts.net"}}, :conflict,
     "The machine's tailnet name or identity changed from `cyfr.tail1a2b3c.ts.net` to `cyfr-2.tail1a2b3c.ts.net` after the change was shown. Nothing was changed. Run the command again to review it."},
    {{:tailnet_node_mismatch, %{node: "b.tail1a2b3c.ts.net", env: "a.tail1a2b3c.ts.net"}},
     :conflict,
     "This machine's tailnet identity is `b.tail1a2b3c.ts.net`, but .env says CYFR is `a.tail1a2b3c.ts.net`, so it is not being served on your tailnet: it answers on this machine only, and nothing else was changed. Run `cyfr access browser tailnet`, which offers to move CYFR to https://b.tail1a2b3c.ts.net after you confirm."},
    {{:tailnet_node_id_unsupported, %{value: "n/bad"}}, :invalid_argument,
     "Tailscale reported a machine identity CYFR cannot store (`n/bad`). How CYFR is reached was not changed. Report this with your Tailscale version."},
    {:tailnet_join_expired, :timeout,
     "The approval link expired before the machine was approved. How CYFR is reached was not changed. Run `cyfr access browser tailnet` for a new link."},
    {:tailnet_join_cancelled, :cancelled,
     "Joining your tailnet was cancelled. How CYFR is reached was not changed."},
    {:tailnet_join_ended, :unauthenticated,
     "Tailscale did not accept the auth key this machine's join was given: it may be wrong, already used or expired. How CYFR is reached was not changed. Check the key, then run `cyfr access browser tailnet` again."},
    {:tailnet_join_unapproved, :setup_required,
     "The join ended before this machine was approved on your tailnet; no auth key was given, so only its approval link could have joined it. How CYFR is reached was not changed. Run `cyfr access browser tailnet` again and approve the machine with the link it prints."},
    {:tailnet_join_not_current, :conflict,
     "That join attempt is no longer the one in progress. Nothing was changed."},
    {{:docker_unavailable, %{reason: "the daemon socket refused the connection"}}, :unavailable,
     "Docker did not answer (the daemon socket refused the connection) before the change was accepted. Nothing was changed. Start Docker, then run the command again."},
    {{:access_rolled_back,
      %{
        new: "your devices on Tailscale",
        old: "only this computer",
        reason: "cyfr did not become healthy"
      }}, :conflict,
     "CYFR could not start as your devices on Tailscale (cyfr did not become healthy). What it started was stopped and checked stopped, and CYFR was put back: it is reached as before, only this computer, and running. Fix what the reason names, then run the command again."},
    {{:access_rolled_back,
      %{
        new: "anyone on the internet, who still has to sign in",
        old: "your devices on Tailscale",
        reason: "cyfr did not become healthy",
        local: "tailnet_node_mismatch"
      }}, :conflict,
     "CYFR could not start as anyone on the internet, who still has to sign in (cyfr did not become healthy). What it started was stopped and checked stopped, and CYFR was put back as before, your devices on Tailscale, but it answers on this machine only, because this machine's tailnet identity is not the one .env names. Fix what the reason names, then run the command again; run `cyfr access browser tailnet`, which offers to move CYFR to the machine's tailnet name."},
    {{:access_rolled_back,
      %{new: "x", old: "your devices on Tailscale", reason: "y", local: "tailnet_https_off"}},
     :conflict,
     "CYFR could not start as x (y). What it started was stopped and checked stopped, and CYFR was put back as before, your devices on Tailscale, but it answers on this machine only, because your tailnet has HTTPS certificates turned off. Fix what the reason names, then run the command again; turn on HTTPS on the DNS page of the Tailscale admin console, then run `cyfr access browser tailnet`."},
    {{:access_failed, %{new: "your devices on Tailscale", env: "only this computer"}},
     :unavailable,
     "CYFR could not start as your devices on Tailscale, nor as before; cyfr and the proxy services a browser address starts were stopped and checked stopped, and the rest of the stack was left as it was. .env says: only this computer. Run `cyfr up` to start it as .env says, or `cyfr access browser <kind>` to choose again."},
    {{:access_uncertain, %{observed: "cyfr and tailscale"}}, :uncertain,
     "CYFR could not be brought to a known state: cyfr and tailscale were still running after the stop. It may be partly reachable. Nothing more was done. On the machine, run `cyfr access --resume`, which stops what is running, checks, and starts CYFR as .env says; if it reports the same, run `cyfr down`, check `docker ps`, then `cyfr up`."},
    {{:access_outcome_unknown, %{reason: "the command was interrupted"}}, :uncertain,
     "This command lost track of the change before it finished (the command was interrupted), so it may have been applied. Do not ask for it again: run `cyfr access --resume`, which finishes it under the lock and reports what happened."}
  ]

  # One exemplar per rostered reason, with the class it classifies to.
  # The authorization vocabulary (`Sanctum.Unauthorized`) classifies its
  # own reasons and is not here.
  @rostered [
    {{:not_found, "entry", "r:local.x:1.0.0"}, :not_found},
    {{:invalid_argument, "name is required"}, :invalid_argument},
    {{:conflict, "the draft moved on"}, :conflict},
    {{:unavailable, "Storage"}, :unavailable},
    {{:not_found, {:entry, "r:local.x:1.0.0"}}, :not_found},
    {{:not_found, {:blob, "sha256:ab12"}}, :not_found},
    {{:invalid_reference, "Invalid reference format: x"}, :invalid_argument},
    {{:invalid_reference, :empty}, :invalid_argument},
    {{:invalid_manifest, [{:invalid_needs, {:unknown_keys, "claude", ["program"]}}]},
     :invalid_argument},
    {{:invalid_manifest, [{:invalid_embeds, "embeds must be a list"}]}, :invalid_argument},
    {{:invalid_manifest,
      [{:invalid_kind, "it declares both a tincture block and an agent block"}]},
     :invalid_argument},
    {{:invalid_manifest, "manifest.json is not valid JSON"}, :invalid_argument},
    {{:invalid_manifest,
      {:invalid_value, ["dependencies", "dynamic", "x"], :float_not_permitted}},
     :invalid_argument},
    {{:manifest_identity_mismatch, "the manifest declares an agent"}, :invalid_argument},
    {{:oauth_client_required, "google"}, :setup_required},
    {{:corrupt, {:digest, "The artifact"}}, :corrupt},
    {{:corrupt, {:manifest, "r:local.x:1.0.0"}}, :corrupt},
    {{:dependency_unreadable, "r:local.x:1.0.0", :malformed_manifest}, :corrupt},
    {:projection_unavailable, :unavailable},
    {{:corrupt, :person_identity}, :corrupt},
    {{:corrupt, {:entry_graph, "r:local.x:1.0.0"}}, :corrupt},
    {{:corrupt, {:artifact, "sha256:ab12"}}, :corrupt},
    {{:corrupt, {:execution, "exec_1"}}, :corrupt},
    {{:corrupt, {:settings, :retention}}, :corrupt},
    {{:corrupt, :registry_credential}, :corrupt},
    {:registry_unavailable, :unavailable},
    {:registry_token_missing, :unauthenticated},
    {:malformed_answer, :unavailable},
    {:handle_taken, :conflict},
    {:has_other_handle, :conflict},
    {:handle_invalid, :invalid_argument},
    {:handle_reserved, :invalid_argument},
    {:namespace_reserved, :forbidden},
    {:claim_not_pending, :conflict},
    {:dns_unverified, :conflict},
    {:dns_timeout, :unavailable},
    {{:policy_required, "2026-09"}, :conflict},
    {{:policy_required, nil}, :conflict},
    {:banned, :forbidden},
    {:not_appellant, :forbidden},
    {:action_not_found, :not_found},
    {:appeal_too_early, :forbidden},
    {:namespace_unowned, :forbidden},
    {:wrong_directory, :forbidden},
    {:unknown_identity, :not_found},
    {:directory_unavailable, :unavailable},
    {:name_taken, :conflict},
    {{:timeout, :parent_deadline}, :timeout},
    {{:rate_limited, 5}, :rate_limited},
    {{:attestation_failed, :signed_pulls_required}, :forbidden},
    {{:attestation_failed, :signer_mismatch}, :forbidden},
    {{:attestation_failed, :pinned_signer_unverified}, :forbidden},
    {{:attestation_failed, :unknown_source}, :forbidden},
    {{:core_module, "The binary is a core WebAssembly module, not a component."},
     :invalid_argument},
    {{:wit_mismatch, "api#fetch: params[0].type"}, :invalid_argument},
    {:wit_invalid, :invalid_argument},
    {{:wit_invalid, "wit: no `package` header was found"}, :invalid_argument},
    {{:reagent_unreadable, "sha256:" <> String.duplicate("a", 64)}, :invalid_argument},
    {{:invoke_denied, :depth_cap}, :forbidden},
    {{:invoke_denied, :invoke_budget_exhausted}, :forbidden},
    {{:invoke_denied, :edge_only}, :forbidden},
    {{:invoke_denied, {:need, :undeclared}}, :forbidden},
    {{:invoke_denied, :stale_attempt}, :forbidden},
    {{:invoke_denied, :reservation_released}, :forbidden},
    {{:invoke_denied, :foreign_reservation}, :forbidden},
    {{:invoke_invalid, {:malformed_target, :call, :task}}, :forbidden},
    {{:invalid_need, "a|b"}, :forbidden},
    {{:crashed, "Tool x crashed"}, :internal},
    {{:exit, "Tool x exited unexpectedly"}, :internal},
    {{:cancelled, "Tool x was cancelled"}, :cancelled},
    {{:timeout, "Tool x timed out after 1ms"}, :timeout},
    {:action_missing, :invalid_argument},
    {{:unknown_action, "thread.nope"}, :invalid_argument},
    {:control_plane_lost, :not_owner},
    {:not_provisioned, :unavailable},
    {:busy, :rate_limited},
    {:held_elsewhere, :conflict},
    {{:held_elsewhere, "turn_1"}, :conflict},
    {:not_member, :forbidden},
    {:archived, :forbidden},
    {:thread_retired, :forbidden},
    {:thread_in_use, :conflict},
    {:not_addressable, :forbidden},
    {:not_in_a_turn, :forbidden},
    {{:stale, 3}, :stale},
    {:aqua_line_by_person, :forbidden},
    {:schedule_by_reagent, :forbidden},
    {:schedule_turn_not_yours, :forbidden},
    {:schedule_by_page, :forbidden},
    {:schedule_turn_ended, :conflict},
    {:wait_not_a_turn, :forbidden},
    {:propose_not_a_turn, :forbidden},
    {:cards_not_a_turn, :forbidden},
    {:card_not_by_canvas, :forbidden},
    {{:entry, 2, {:conflict, "That card's question changed since it was read"}}, :conflict},
    {{:entry, 0, :busy}, :rate_limited},
    {:schedule_changed, :conflict},
    {:execution_unavailable, :unavailable},
    {:message_too_long, :invalid_argument},
    {:client_id_reused, :conflict},
    {:message_id_reused, :conflict},
    {{:uncertain, "the effect may have happened"}, :uncertain},
    {{:result_lost, "the result was not kept"}, :uncertain},
    {{:not_recorded, "the ending was not recorded"}, :uncertain},
    {:unit_busy, :conflict},
    {:stale_writer, :conflict},
    {:stale_revision, :conflict},
    {:missing_unit, :not_found},
    {:no_unit, :not_found},
    {{:reserved_path, ["aqua", ".staging"]}, :invalid_argument},
    {:invalid_objects, :corrupt},
    {:outcome_unknown, :uncertain},
    {:unavailable, :unavailable},
    {:lost, :uncertain},
    {:ended, :cancelled},
    {{:guest_error, "tool_denied", "Denied"}, :forbidden},
    {{:guest_error, "setup_required", "Set up", %{"need" => "k"}}, :setup_required},
    {{:failed, "the worker failed"}, :internal},
    {{:confirmation_required, %{id: "confirmation-7f3a", operation: "vault.create"}},
     :confirmation_required},
    {{:confirmation_required, %{"id" => "confirmation-7f3a"}}, :confirmation_required},
    {:rate_limited, :rate_limited},
    {:stream_limit, :rate_limited},
    {{:limit_reached, :athanors, 3}, :rate_limited},
    {{:limit_reached, :mint_per_hour, 10}, :rate_limited},
    {{:limit_reached, :max_athanors, 100}, :rate_limited},
    {{:limit_reached, :athanor_storage_bytes, 100}, :invalid_argument},
    {{:session_ended, :denied}, :unauthenticated},
    {{:session_ended, :device_removed}, :unauthenticated},
    {{:session_ended, :signed_out}, :unauthenticated},
    {{:session_ended, :ended}, :unauthenticated},
    {:invalid_api_key, :unauthenticated},
    {:api_key_revoked, :unauthenticated},
    {:api_key_suspended, :unauthenticated},
    {:invalid_credential, :unauthenticated},
    {:revoked, :unauthenticated},
    {:expired_token, :unauthenticated},
    {:expired_credential, :unauthenticated},
    {:no_athanor, :unauthenticated},
    {:denied, :forbidden},
    {:not_primary, :forbidden},
    {:ip_not_allowed, :forbidden},
    {:auth_provider_error, :unavailable},
    {:origin_rejected, :forbidden},
    {:frame_request, :forbidden},
    {:parse_error, :invalid_argument},
    {:invalid_request, :invalid_argument},
    {:header_mismatch, :invalid_argument},
    {:unsupported_protocol_version, :invalid_argument},
    {:method_not_found, :not_found},
    {{:unknown_tool, "nope"}, :not_found},
    {:not_external, :not_found},
    {:database_error, :unavailable},
    {:forbidden, :not_found},
    {:not_found, :not_found},
    {:missing_idempotency_key, :invalid_argument},
    {:unsupported_content_type, :invalid_argument},
    {:multipart_refused, :invalid_argument},
    {:socket_body_too_large, :invalid_argument},
    {:socket_body_length_required, :invalid_argument},
    {{:webhook_signature, :missing_signature, {"x-cyfr-signature", nil}}, :unauthenticated},
    {{:webhook_signature, :missing_signature, {"x-cyfr-signature", "x-cyfr-timestamp"}},
     :unauthenticated},
    {{:webhook_signature, :malformed_signature, {"x-cyfr-signature", nil}}, :unauthenticated},
    {{:webhook_signature, :missing_timestamp, "x-cyfr-timestamp"}, :unauthenticated},
    {{:webhook_signature, :malformed_timestamp, "x-cyfr-timestamp"}, :unauthenticated},
    {{:webhook_signature, :timestamp_skew, "x-cyfr-timestamp"}, :unauthenticated},
    {{:webhook_signature, :signature_mismatch, nil}, :unauthenticated},
    {{:webhook_signature, :signature_mismatch, "x-cyfr-timestamp"}, :unauthenticated},
    {:internal_error, :internal},
    {:invalid_params, :invalid_argument},
    {{:ambiguous, ["prof_a", "prof_b"]}, :conflict},
    {:service_unavailable, :unavailable},
    {:identity_stale, :unavailable},
    {:identity_gone, :forbidden},
    {{:door, :denied}, :forbidden},
    {{:door, :not_allowed}, :forbidden},
    {{:door, :unavailable}, :unavailable},
    {:answer_refused, :unauthenticated},
    {:not_pending, :conflict},
    {:stale_head, :conflict},
    {:setup_closed, :forbidden},
    {:removed_here, :forbidden},
    {:not_set_up, :setup_required},
    {:no_person, :not_found},
    {:invitation_invalid, :not_found},
    {:handle_not_found, :not_found},
    {:sign_ins_from_here, :rate_limited},
    {:asking_too_often, :rate_limited},
    {:execution_failed, :internal},
    {:invalid_session, :unauthenticated},
    {:missing_generation, :unauthenticated},
    {:stale_generation, :unauthenticated},
    {:not_standing, :forbidden},
    {:missing_grant, :internal},
    {:not_owner, :not_owner},
    {:attempt_not_owner, :conflict},
    {:slot_not_held, :not_owner},
    {:conflict, :conflict},
    {:hold_expired, :conflict},
    {:step_superseded, :conflict},
    {:parent_ended, :conflict},
    {:occurrence_not_claimed, :conflict},
    {{:payload_not_retained, :expired}, :unavailable},
    {:not_cancellable, :conflict},
    {:not_running, :conflict},
    {:no_worker_for_target, :unavailable},
    {{:slot_refused, "The execution slots are full"}, :conflict},
    {:replayed, :conflict},
    {:capacity, :rate_limited},
    {:key_cap, :rate_limited},
    {:key_unreaped, :rate_limited},
    {:timeout, :timeout},
    {:cancelled, :cancelled},
    {:superseded, :conflict},
    {:not_open, :conflict},
    {:not_suspended, :conflict},
    {:recovery_exhausted, :conflict},
    {:held, :conflict},
    {:not_accepted, :conflict},
    {:not_paused, :conflict},
    {:already_finished, :conflict},
    {:steer_pending, :conflict},
    {:turn_over, :conflict},
    {:turn_exists, :conflict},
    {:stale, :conflict},
    {:brain_pinned, :conflict},
    {:not_proposed, :conflict},
    {:not_dispatched, :conflict},
    {:agent_moved, :conflict},
    {:no_pin, :conflict},
    {{:no_claim, "thr_1"}, :conflict},
    {:fence_required, :internal},
    {:seq_conflict, :internal},
    {:illegal_transition, :internal},
    {{:execution_not_in, "running"}, :internal},
    {:thread_not_found, :not_found},
    {:turn_not_found, :not_found},
    {:brain_not_found, :not_found},
    {:step_not_found, :not_found},
    {:empty, :invalid_argument},
    {:storage_full, :rate_limited},
    {:storage_unverifiable, :unavailable},
    {{:cap_unverifiable, :max_athanors}, :unavailable},
    {:context_too_long, :invalid_argument},
    {:too_many_attachments, :invalid_argument},
    {:attachment_too_large, :invalid_argument},
    {:storage_error, :internal},
    {:destination_mismatch, :forbidden},
    {:scope_not_attenuable, :forbidden},
    {:disclosure_refused, :forbidden},
    {:credential_holder, :forbidden},
    {:not_offered, :forbidden},
    {:owner_not_standing, :forbidden},
    {:provider_mismatch, :invalid_argument},
    {{:provider_mismatch, "openai.com"}, :invalid_argument},
    {:credential_header_refused, :invalid_argument},
    {:endpoints_immutable, :invalid_argument},
    {:connection_not_granted, :setup_required},
    {{:invoke_denied, :connection_not_granted}, :forbidden},
    {:connection_cap, :rate_limited},
    {{:connection_cap, ~U[2026-10-05 00:00:00Z]}, :rate_limited},
    {"No provider found for scheme ftp", :internal}
  ]

  # How a turn's work on a program ends, each sentence as a person reads it.
  @program_rows [
    {:packs_unready, :unavailable, "Your packs could not be made ready for this program."},
    {:packs_moved, :conflict,
     "Your packs changed while this program was starting; start it again."},
    {:program_updating, :conflict, "The program is being updated. Try again once that is over."},
    {:program_in_use, :conflict,
     "The program is in use: close its terminal or its sign-in, or let its work end, then update it."},
    {:old_driver, :unavailable,
     "The program's driver speaks an older brain wire than this CYFR. Run `cyfr update` on " <>
       "the machine CYFR runs on, which brings the part that runs programs to this CYFR's " <>
       "release."},
    {:new_driver, :unavailable,
     "The program's driver speaks a newer brain wire than this CYFR, so this CYFR is the " <>
       "older. Run `cyfr update` on the machine CYFR runs on, which brings CYFR and the part " <>
       "that runs programs to the newest release."},
    {{:crew_unready, "Aqua", :signed_out}, :setup_required,
     "Aqua's program is signed out. Sign it in, or choose another, on the Aqua page."},
    {{:program_full, "Aqua", nil, %{}}, :rate_limited,
     "Aqua could not start: no more programs, or no more of this program's sessions, " <>
       "may run on this CYFR at once. Stop one on the Programs page, or wait."},
    {{:program_full, "Aqua",
      %{
        need: 384 * 1_048_576,
        free: 0,
        mine: [
          %{kind: "program", subject: "mcp_mine", bytes: 700 * 1_048_576},
          %{kind: "terminal", subject: "mcp_mine", bytes: 100 * 1_048_576},
          %{kind: "program", subject: "mcp_gone", bytes: 300 * 1_048_576}
        ],
        others_bytes: 1_073_741_824
      }, %{"mcp_mine" => "claude-code"}}, :rate_limited,
     "Aqua could not start: not enough memory is free for it. Of yours, claude-code " <>
       "uses 800.0 MB and a program uses 300.0 MB. Others use 1.0 GB. Stop one on the " <>
       "Programs page, or wait."},
    {{:memory, "Aqua", :cap}, :unavailable,
     "Aqua stopped: it needed more memory than one piece of work may use on this machine."},
    {{:memory, "Aqua", :machine}, :unavailable,
     "Aqua stopped: the memory it shares with other work ran out."},
    {{:memory, "Aqua", :either}, :unavailable,
     "Aqua stopped: it ran out of memory, and CYFR could not tell whether its own cap or a " <>
       "limit above it did it."},
    {{:harness, "Aqua", :not_admitted}, :forbidden, "Aqua may not start for this work any more."},
    {{:harness, "Aqua", {:not_admitted, :working}}, :forbidden,
     "Aqua may not go on with this work any more."},
    {{:harness, "Aqua", :unreached}, :unavailable,
     "Aqua could not be reached: its program did not open."},
    {{:harness, "Aqua", :start_failed}, :unavailable, "Aqua could not start."},
    {{:harness, "Aqua", {:start_failed, :died}}, :unavailable, "Aqua stopped before it started."},
    {{:harness, "Aqua", {:start_failed, :session}}, :unavailable,
     "Aqua could not start: this thread's session could not be read."},
    {{:harness, "Aqua", {:start_failed, :over}}, :unavailable, "Aqua could not start over."},
    {{:harness, "Aqua", {:start_failed, :restart}}, :unavailable,
     "Aqua could not go on after a restart."},
    {{:harness, "Aqua", {:start_failed, :unstarted}}, :unavailable, "Aqua did not start."},
    {{:harness, "Aqua", {:start_unfit, ["effort", "model"]}}, :invalid_argument,
     "Aqua could not start with what this work gives it: one of its options (effort, model), " <>
       "its instructions or its tools is not one it takes."},
    {{:harness, "Aqua", :work_refused}, :conflict, "Aqua could not be given this work."},
    {{:harness, "Aqua", {:work_refused, "No harness runs."}}, :conflict,
     "Aqua could not be given this work: No harness runs."},
    {{:harness, "Aqua", {:post_refused, "Send it again."}}, :conflict,
     "Aqua refused the message: Send it again."},
    {{:harness, "Aqua", {:post_refused, :gone}}, :conflict,
     "Aqua could not be given this message: a thread it came from has since been deleted."},
    {{:harness, "Aqua", :foreign_ask}, :forbidden,
     "Aqua asked for a tool for other work than this, so it was stopped."},
    {{:harness, "Aqua", :uncertain}, :uncertain,
     "Aqua was interrupted after it was handed your last message, and it is not handed that " <>
       "message again. Send a message to go on."},
    {{:harness, "Aqua", :ended}, :unavailable, "Aqua stopped before it finished."},
    {{:harness, "Aqua", {:ended, "limit"}}, :unavailable,
     "Aqua stopped before it finished (limit)."},
    {{:harness, "Aqua", {:silent, 30}}, :timeout,
     "Aqua said nothing for 30 minutes, so its work here ended."},
    {{:harness, "Aqua", :forgotten}, :conflict,
     "Aqua stopped: its record of this thread was removed while it worked. Send a message to " <>
       "start over."},
    {{:harness, "Aqua", {:provider, "provider_error", "Ask again later."}}, :unavailable,
     "Aqua could not answer: Ask again later."},
    # A limit, as a program's driver or a model reagent names it.
    {{:harness, "Aqua", {:provider, "rate_limited", "Ask again later."}}, :unavailable,
     "Aqua reached a usage or rate limit. It answers again once the limit lifts. Another model " <>
       "may meet the same limit; to try one, press Edit on the crew member's row on the Aqua " <>
       "page. Aqua could not answer: Ask again later."},
    {{:harness, "Ada", {:provider, "rate-limited", "Slow down."}}, :unavailable,
     "Ada reached a usage or rate limit. It answers again once the limit lifts. Another model " <>
       "may meet the same limit; to try one, press Edit on the crew member's row on the Aqua " <>
       "page. Ada could not answer: Slow down."},
    # A plan used up is not the limit that lifts by waiting a moment.
    {{:harness, "Aqua", {:provider, "usage_limited", "It resets on Monday."}}, :unavailable,
     "Aqua used up what its plan or key allows. It answers again once that resets or is raised; " <>
       "to use another program or key, press Edit on the crew member's row on the Aqua page. " <>
       "Aqua could not answer: It resets on Monday."},
    {{:harness, "Aqua", {:provider, "timed_out", "The provider did not answer."}}, :unavailable,
     "Aqua could not answer: The provider did not answer."},
    {{:harness, "Aqua", {:ended, "cancelled"}}, :unavailable,
     "Aqua stopped before it finished (cancelled)."},
    # A failed start, by what its driver, the start clock or the service
    # said, each with what starts the member again where it is read.
    {{:harness, "Aqua", {:start_failed, :unanswered, :message}}, :unavailable,
     "Aqua could not start: its program did not answer in time. Send a message to try again."},
    {{:harness, "Scout", {:start_failed, :unanswered, :ask}}, :unavailable,
     "Scout could not start: its program did not answer in time. Ask Scout for it again."},
    {{:harness, "Aqua", {:start_failed, :unanswered, :none}}, :unavailable,
     "Aqua could not start: its program did not answer in time."},
    {{:harness, "Aqua", {:start_failed, :uncertain, :message}}, :unavailable,
     "Aqua could not go on: its program did not say whether it still has this thread's session, " <>
       "so nothing was sent to it. Start afresh, or send a message to try again."},
    {{:harness, "Scout", {:start_failed, :uncertain, :ask}}, :unavailable,
     "Scout could not go on: its program did not say whether it still has this thread's " <>
       "session, so nothing was sent to it. Start it afresh in its thread, or ask Scout for it " <>
       "again."},
    {{:harness, "Aqua", {:start_failed, :uncertain, :none}}, :unavailable,
     "Aqua could not go on: its program did not say whether it still has this thread's session, " <>
       "so nothing was sent to it. Start it afresh in its thread."},
    {{:harness, "Aqua", {:start_failed, :servers_unlisted, :message}}, :unavailable,
     "Aqua could not start: its program did not list its MCP servers. Open its terminal on " <>
       "the Programs page to check them."},
    {{:harness, "Aqua", {:start_failed, :refused, :ask}}, :unavailable,
     "Aqua could not start: its program refused to start a session. Open its terminal on the " <>
       "Programs page to see why."},
    {{:harness, "Aqua", {:start_failed, :outdated, :message}}, :unavailable,
     "Aqua could not start: its program needs an update. Update it on the " <>
       "Programs page."},
    {{:harness, "Aqua", {:start_failed, :unsupported, :none}}, :unavailable,
     "Aqua could not start: this version of its program is not one CYFR can drive. Check its " <>
       "command on the Programs page."},
    {{:harness, "Aqua", {:start_failed, :ended, :message}}, :unavailable,
     "Aqua could not start: its program ended while starting. Send a message to try again."},
    {{:harness, "Aqua", {:start_failed, :unrunnable, :message}}, :unavailable,
     "Aqua could not start: its program could not be run. Check its command on the Programs " <>
       "page."},
    {{:harness, "Aqua", {:start_failed, :unreadable, :message}}, :unavailable,
     "Aqua could not start: its program answered in a way CYFR could not read."},
    {{:harness, "Scout", {:start_failed, :unfit, :ask}}, :unavailable,
     "Scout could not start: its program does not take the model, effort or access chosen " <>
       "for it. Check them on Scout's card on the Aqua page."},
    {{:harness, "Scout", {:start_failed, :too_many_tools, :ask}}, :unavailable,
     "Scout could not start: its program takes fewer tools than Aqua offers its crew. Turn " <>
       "some off on the Aqua page."},
    {{:harness, "Aqua", {:start_failed, :broken, :message}}, :unavailable,
     "Aqua could not start: CYFR and its program's driver did not understand each other."},
    {{:harness, "Aqua", {:start_failed, :old_driver, :message}}, :unavailable,
     "Aqua could not start: its program's driver speaks an older brain wire than this CYFR. " <>
       "Run `cyfr update` on the machine CYFR runs on, which brings the part that runs " <>
       "programs to this CYFR's release."},
    {{:harness, "Aqua", {:start_failed, :new_driver, :message}}, :unavailable,
     "Aqua could not start: its program's driver speaks a newer brain wire than this CYFR, " <>
       "so this CYFR is the older. Run `cyfr update` on the machine CYFR runs on, which " <>
       "brings CYFR and the part that runs programs to the newest release."},
    {{:harness, "Aqua", {:start_failed, :restarted, :message}}, :unavailable,
     "Aqua could not start because CYFR restarted the part that runs programs. Send a " <>
       "message to try again."},
    {{:harness, "Aqua", {:start_failed, {:within, 5}, :message}}, :unavailable,
     "Aqua did not start within 5 minutes. Send a message to try again."},
    {{:harness, "Aqua", {:start_failed, {:within, 1}, :none}}, :unavailable,
     "Aqua did not start within a minute."}
  ]

  # The access, setup and program rows are rostered with their classes
  # too.
  @rostered @rostered ++
              for(
                {reason, class, _sentence} <- @access_rows ++ @program_rows,
                do: {reason, class}
              )

  # What a guest error's type reads as.
  @guest_types %{
    "invalid_request" => :invalid_argument,
    "tool_denied" => :forbidden,
    "action_denied" => :forbidden,
    "storage_path_denied" => :forbidden,
    "resource_limit" => :rate_limited,
    "storage_quota_exceeded" => :rate_limited,
    "storage_unavailable" => :unavailable,
    "not_found" => :not_found,
    "setup_required" => :setup_required,
    "timeout" => :timeout,
    "storage_error" => :internal,
    "encoding_error" => :internal,
    "dispatch_error" => :internal,
    "destination_mismatch" => :forbidden,
    "scope_not_attenuable" => :forbidden,
    "disclosure_refused" => :forbidden,
    "credential_holder" => :forbidden,
    "not_offered" => :forbidden,
    "owner_not_standing" => :forbidden,
    "provider_mismatch" => :invalid_argument,
    "credential_header_refused" => :invalid_argument,
    "endpoints_immutable" => :invalid_argument,
    "connection_not_granted" => :setup_required,
    "connection_cap" => :rate_limited,
    "method_blocked" => :forbidden,
    "scheme_blocked" => :forbidden,
    "domain_blocked" => :forbidden,
    "private_ip_blocked" => :forbidden,
    "dns_error" => :unavailable,
    "rate_limited" => :rate_limited,
    "request_too_large" => :invalid_argument
  }

  describe "the table" do
    test "every rostered reason classifies to its class, with its reason kept" do
      for {reason, class} <- @rostered do
        refusal = Refusal.classify(reason)

        assert %Refusal{class: ^class, reason: ^reason, message: message} = refusal,
               "#{inspect(reason)} classifies #{inspect(refusal.class)}, not #{inspect(class)}"

        assert is_binary(message) and message != "", "#{inspect(reason)} has no sentence"
        assert Refusal.reason?(reason) or is_binary(reason)
      end
    end

    test "a list's entry is refused in its reason's class and sentence, after the place it " <>
           "holds, and an entry of an unknown reason is unknown" do
      assert %Refusal{
               class: :rate_limited,
               message:
                 "The list's entry 3, counted from 0: The turn queue is full — send again " <>
                   "after the current turn"
             } = Refusal.classify({:entry, 3, :busy})

      assert capture_log(fn ->
               assert %Refusal{class: :internal} = Refusal.classify({:entry, 0, :novel})
             end) =~ "Prima.Refusal"

      refute Refusal.reason?({:entry, -1, :busy})
    end

    test "an unreadable dependency is damage, and an index behind its files is unavailable" do
      assert %Refusal{
               class: :corrupt,
               message:
                 "A dependency's stored manifest is damaged, so its dependencies cannot be read."
             } =
               Refusal.classify({:dependency_unreadable, "r:local.x:1.0.0", :malformed_manifest})

      assert %Refusal{
               class: :unavailable,
               message: "The entry index is catching up with its files — retry shortly"
             } = Refusal.classify(:projection_unavailable)
    end

    test "every class has a sentence, and the table reaches all sixteen" do
      assert length(Refusal.classes()) == 16

      reached = @rostered |> Enum.map(&elem(&1, 1)) |> MapSet.new()
      assert reached == MapSet.new(Refusal.classes())

      for class <- Refusal.classes() do
        {reason, ^class} = Enum.find(@rostered, &(elem(&1, 1) == class))
        assert Refusal.classify(reason).message =~ ~r/\w/
      end
    end

    test "a change on an older revision is refused stale, keeping the revision that stands" do
      assert %Refusal{class: :stale, reason: {:stale, 3}, message: message} =
               Refusal.classify({:stale, 3})

      assert message =~ "read it again"
      assert Refusal.http_status(:stale) == 409

      # The words name the revision that stands, the base a retry starts from.
      for revision <- [17, 41] do
        assert Refusal.message({:stale, revision}) =~ "revision #{revision}"
      end

      # A turn's own `:stale` stays a conflict: its state moved on.
      assert %Refusal{class: :conflict} = Refusal.classify(:stale)
    end

    test "only a person's own Aqua, in a turn of its own, reads or writes their shared threads" do
      assert %Refusal{
               class: :forbidden,
               message: "Only your Aqua does this, in a turn of its own"
             } =
               Refusal.classify(:not_in_a_turn)
    end

    test "only a turn's own call offers a pack or a share, in words that name only those" do
      assert %Refusal{
               class: :forbidden,
               message:
                 "Only Aqua or one of its members offers you a pack or a share, in a turn of " <>
                   "its own; a reagent or a page cannot"
             } = Refusal.classify(:propose_not_a_turn)
    end

    test "every access and setup row reads as its class and its words" do
      for {reason, class, sentence} <- @access_rows do
        assert %Refusal{class: ^class, message: ^sentence} = Refusal.classify(reason),
               "#{inspect(reason)} reads as #{inspect(Refusal.classify(reason))}"
      end
    end

    test "every end of a turn's work on a program reads as its class and its words" do
      for {reason, class, sentence} <- @program_rows do
        assert %Refusal{class: ^class, message: ^sentence} = Refusal.classify(reason),
               "#{inspect(reason)} reads as #{inspect(Refusal.classify(reason))}"
      end
    end

    test "a member's program's or provider's words are masked of a credential CYFR issues" do
      key = Prima.CredentialShape.mint(:api_key)
      line = Refusal.message({:harness, "Explorer", {:provider, "error", "failed " <> key}})
      assert line == "Explorer could not answer: failed " <> Prima.Sanitizer.placeholder()
    end

    test "a webhook delivery whose target no worker serves reads as unavailable, in its words" do
      assert %Refusal{
               class: :unavailable,
               message: "No worker serves this webhook's target; try again when one does."
             } = Refusal.classify(:no_worker_for_target)
    end

    test "an access row whose payload lacks a part is no sentence of its own" do
      for reason <- [
            {:access_unknown_browser, %{}},
            {:access_proxy_trust_missing, %{reason: "x"}},
            {:access_source_conflict, %{key: "CYFR_PORT", file_value: "4000"}},
            {:access_bind_not_loopback, %{address: {0, 0, 0, 0}}},
            {:access_key_outside_browser, %{key: "CYFR_PORT", browser: "none", needs: "domain"}},
            {:access_public_url_mismatch, %{browser: "none", expected: "https://x.example"}},
            {:access_setting_invalid, %{key: "CYFR_HOST", value: "x"}},
            {:compose_env_refused, %{key: "CYFR_PORT"}},
            {:access_trust_interpolated, %{key: "CYFR_PORT"}},
            {:access_trust_interpolated, %{key: "CYFR_TRUSTED_PROXY_HOPS", extra: "x"}},
            {:compose_env_refused, %{line: 7}},
            {:access_busy, %{until: "x"}},
            {:access_busy, %{pid: "1"}},
            {:access_busy, %{join_id: "x"}},
            {:access_busy, %{holder: "x", until: "y"}},
            {:compose_override_refused, %{file: "x"}},
            {:compose_override_refused, %{service: "cyfr", key: "CYFR_HOST"}},
            {:compose_override_refused, %{file: "x", service: "cyfr", key: "$X", why: :other}},
            {:compose_override_refused, %{file: "x", service: "cyfr", key: "X", extra: "y"}},
            {:access_env_edited, %{then: "started"}},
            {:access_env_edited, %{then: "incoherent", env: "x"}},
            {:access_env_edited, %{then: "other", env: "x"}},
            {:tailnet_join_ended, %{reason: "x"}},
            {:tailnet_join_unapproved, %{reason: "x"}},
            {:access_rolled_back, %{new: "x", old: "y", reason: "z", local: "other"}},
            {:access_rolled_back, %{new: "x", old: "y", reason: "z", extra: "w"}},
            {:access_invalid, %{input: "x", kind: "port", rule: "y"}},
            {:access_option_outside_browser, %{option: "--domain", browser: "domain"}},
            {:access_option_outside_browser, %{option: "--domain", browser: "proxy"}},
            {:access_option_outside_browser, %{option: "--publish", browser: "proxy"}},
            {:access_option_outside_browser, %{option: "--domain", browser: "public"}},
            {:access_setting_invalid, %{key: "CYFR_HOST", value: "x", extra: "y"}},
            {:access_setting_invalid, %{key: "CYFR_PROXY_PORT", value: "4001", extra: "y"}},
            {:access_setting_invalid,
             %{key: "CYFR_PORT", value: "4001", address: "a", bind: "b", port: "4001"}},
            {:tailnet_join_expired, %{reason: "x"}}
          ] do
        assert capture_log(fn ->
                 assert %Refusal{class: :internal, message: message} = Refusal.classify(reason)
                 assert message == Refusal.unconfirmed()
               end) =~ "Prima.Refusal"
      end
    end

    test "no sentence spells a term" do
      for {reason, _class} <- @rostered do
        message = Refusal.classify(reason).message

        for syntax <- ["%{", "%", "{:", "[:", "#Reference", "#PID", "__struct__", "=>"] do
          refute message =~ syntax, "#{inspect(reason)} renders #{inspect(message)}"
        end

        refute message =~ ~r/(^|\s):[a-z_]+/, "#{inspect(reason)} spells an atom: #{message}"
        refute message =~ "athanor_id", "#{inspect(reason)} names an internal field"
      end
    end

    test "a guest error reads as its type's class" do
      for {type, class} <- @guest_types do
        assert %Refusal{class: ^class, message: "said"} =
                 Refusal.classify({:guest_error, type, "said"})
      end

      assert %Refusal{class: :internal} = Refusal.classify({:guest_error, "novel", "said"})

      # A call that may have acted ends in the WIT's own uncertain case,
      # never as a guest error, so no guest error's type reads uncertain.
      assert %Refusal{class: :internal} = Refusal.classify({:guest_error, "uncertain", "said"})

      # Attaching is built: no reason or guest type stands in for it.
      refute Refusal.reason?(:attach_unavailable)

      assert %Refusal{class: :internal} =
               Refusal.classify({:guest_error, "attach_unavailable", "said"})
    end

    test "the credential refusals are reasons under the closed classes, in fixed words" do
      assert Refusal.credential_reasons() ==
               Enum.sort(~w(destination_mismatch provider_mismatch connection_not_granted
                            credential_header_refused connection_cap scope_not_attenuable
                            endpoints_immutable disclosure_refused not_offered
                            owner_not_standing)a)

      assert length(Refusal.classes()) == 16

      for reason <- Refusal.credential_reasons() do
        refusal = Refusal.classify(reason)
        assert refusal.class in Refusal.classes(), inspect(reason)

        # The guest error of the same name reads as the same refusal.
        assert Refusal.classify({:guest_error, Atom.to_string(reason), refusal.message}) ==
                 %Refusal{
                   class: refusal.class,
                   reason: {:guest_error, Atom.to_string(reason), refusal.message},
                   message: refusal.message
                 }
      end

      # A shared key is offered and capped through its share, and the
      # sentences name the key, never the share or its owner; a share's
      # owner who does not stand lends nothing, and the sentence says
      # nothing of their account.
      assert Refusal.message(:not_offered) == "This key is not offered to you."
      assert Refusal.message(:connection_cap) == "This share's request cap for today is reached."

      assert %Refusal{class: :forbidden, message: lent} = Refusal.classify(:owner_not_standing)
      assert lent == "This key is not available."

      # A detail beside the reason stays out of the sentence.
      assert Refusal.message({:provider_mismatch, "openai.com"}) ==
               Refusal.message(:provider_mismatch)

      refute Refusal.message({:provider_mismatch, "openai.com"}) =~ "openai"

      assert Refusal.message({:connection_cap, ~U[2026-10-05 00:00:00Z]}) ==
               Refusal.message(:connection_cap)

      assert Refusal.message({:connection_cap, "anything"}) == Refusal.message(:connection_cap)
    end

    test "the corrupt registry credential says what to do" do
      assert Refusal.classify({:corrupt, :registry_credential}).message ==
               "The stored registry credential is damaged; get a push token on the Registry " <>
                 "page to replace it."
    end

    test "a policy refusal says the account has no acceptance on record, naming the version" do
      assert Refusal.message({:policy_required, "2026-09"}) ==
               "The account service has no record that your account accepted its terms " <>
                 "(version 2026-09), so it refused this."

      assert Refusal.message({:policy_required, nil}) ==
               "The account service has no record that your account accepted its terms, so it refused this."
    end

    test "a refusal about an account says account, never cyfr.run or directory" do
      assert Refusal.message(:directory_unavailable) ==
               "The registry could not read your account just now. Try again shortly."

      assert Refusal.message(:wrong_directory) ==
               "This account was made with another registry, so this one does not accept it."

      assert Refusal.message(:name_taken) == "Someone holds that name. Choose another."

      for reason <- [:not_enrolled, :name_reserved, :directory_refused, :no_attempt],
          do: refute(Refusal.reason?(reason), "#{reason} has a row")
    end

    test "an account the registry does not know, a closed one among them, is named as an account" do
      assert Refusal.message(:unknown_identity) == "This account is not registered."
    end

    test "a push with no usable token names the sync that mints one" do
      assert Refusal.message(:registry_token_missing) =~ "get a push token on the Registry page"
    end

    test "every registry refusal CYFR passes on is a reason of the table" do
      passed_on = ~w(handle_taken has_other_handle handle_invalid handle_reserved
                     namespace_reserved claim_not_pending dns_unverified dns_timeout banned
                     not_appellant action_not_found appeal_too_early namespace_unowned
                     wrong_directory unknown_identity directory_unavailable rate_limited)a

      names = Enum.map(Prima.RegistryRequest.refusals(), &elem(&1, 0))

      for reason <- passed_on do
        assert reason in names, "#{reason} is no refusal of the registry protocol"
        assert Refusal.reason?(reason), "#{reason} has no row"
      end

      assert :policy_required in names
      assert Refusal.reason?({:policy_required, "v"})
    end

    test "each damaged store reads as what it is, not as a digest mismatch" do
      assert Refusal.message({:corrupt, {:digest, "Payload x/input"}}) ==
               "Payload x/input does not match its recorded digest and was not served"

      assert Refusal.message({:corrupt, {:manifest, "r:local.x:1.0.0"}}) ==
               "The stored manifest is damaged."

      assert Refusal.message({:corrupt, :person_identity}) ==
               "This person's identity record is missing, so it cannot be used."

      assert Refusal.message({:corrupt, {:execution, "exec_secret"}}) ==
               "The stored execution record is damaged."

      assert Refusal.message({:corrupt, {:settings, :retention}}) ==
               "The stored retention settings are damaged."
    end

    test "a run's damaged entry graph is damage, named without its ref" do
      assert %Refusal{class: :corrupt, message: message} =
               Refusal.classify({:corrupt, {:entry_graph, "r:local.secret-name:1.0.0"}})

      assert message ==
               "The graph of reagents this run needs is stored damaged and cannot be used."

      assert Refusal.reason?({:corrupt, {:entry_graph, "r:local.x:1.0.0"}})
    end

    test "admission's refusals read as their rows" do
      assert Refusal.message({:rate_limited, 7}) == "Too many requests; retry in 7 s."

      for cause <- [:signer_mismatch, :pinned_signer_unverified] do
        assert Refusal.message({:attestation_failed, cause}) ==
                 "The entry's signer is not the one this run pins."
      end

      assert Refusal.message({:attestation_failed, :signed_pulls_required}) ==
               "The entry's signature could not be verified; signed pulls are required."

      assert Refusal.message({:attestation_failed, :unknown_source}) ==
               "The entry's signature could not be verified; signed pulls are required."

      assert Refusal.message({:wit_invalid, "wit: no `package` header at wit/a.wit:1:1"}) ==
               "The reagent's WIT could not be read: wit: no `package` header at wit/a.wit:1:1."

      assert Refusal.message({:wit_mismatch, "api#fetch: params[0].type"}) ==
               "The reagent's WIT folder does not describe its component: api#fetch: params[0].type."

      # The digest rides in the reason, not the sentence.
      assert Refusal.message({:corrupt, {:artifact, "sha256:ab12"}}) ==
               "The entry's bytes do not match their recorded digest; register it again."

      assert Refusal.message({:not_found, {:entry, "r:local.x:1.0.0"}}) ==
               "Entry not found: r:local.x:1.0.0"

      assert Refusal.message({:invalid_reference, "Invalid reference format: x"}) =~
               "Invalid reference format: x"
    end

    test "a chain-authority refusal reads as the authority vocabulary's own sentence" do
      for reason <- [
            {:invoke_denied, :depth_cap},
            {:invoke_denied, :edge_only},
            {:invoke_denied, :stale_attempt},
            {:invoke_denied, {:need, :required}}
          ] do
        {:invoke_denied, deny} = reason

        assert Refusal.message(reason) ==
                 "Denied by chain authority: " <> Prima.Authority.Transition.deny_message(deny)
      end

      assert Refusal.message({:invoke_invalid, {:malformed_target, :call, :task}}) ==
               "The chain named a target that does not exist."

      assert Refusal.message({:invalid_need, "a|b"}) ==
               "The chain asked for a need its authority does not grant."

      capture_log(fn ->
        assert %Refusal{class: :internal} = Refusal.classify({:invoke_denied, :novel})
        assert %Refusal{class: :internal} = Refusal.classify({:invoke_invalid, :malformed})
      end)
    end

    test "the split atoms read apart" do
      refute Refusal.message(:busy) == Refusal.message(:held_elsewhere)
      refute Refusal.message(:thread_in_use) == Refusal.message(:busy)
      refute Refusal.message(:unavailable) == Refusal.message(:outcome_unknown)
      assert Refusal.message(:outcome_unknown) =~ "check before asking again"
      refute Refusal.message({:held_elsewhere, "turn_secret_id"}) =~ "turn_secret_id"
    end

    test "a closed setup token and an unlinked sign-in method say what to do instead" do
      assert %Refusal{class: :forbidden, message: closed} = Refusal.classify(:setup_closed)
      assert closed =~ "setup link no longer works"

      assert %Refusal{class: :setup_required, message: unset} = Refusal.classify(:not_set_up)
      assert unset =~ "setup link"

      assert %Refusal{class: :not_found, message: no_person} = Refusal.classify(:no_person)

      assert no_person ==
               "No one here signs in with this account. Sign in another way, then link it in Settings."

      for reason <- [:setup_closed, :not_set_up, :no_person], do: assert(Refusal.reason?(reason))
    end

    # A person's line in a room is always Aqua's turn, which says why when
    # Aqua cannot answer: no refusal says an athanor has no assistant.
    test "no row refuses a send for want of an assistant" do
      refute Refusal.reason?(:no_agent)
    end

    # The one reason a person's send into a member's thread, a client's, a
    # member's reply elsewhere and a call from no turn of Aqua's all meet.
    test "a sender that cannot reach a thread or member is told who reaches whom" do
      assert %Refusal{class: :forbidden, message: message} = Refusal.classify(:not_addressable)

      assert message ==
               "That thread or crew member cannot be reached from here: a person writes to " <>
                 "Aqua in a daily or workspace thread, only Aqua hands a job to a crew " <>
                 "member, and a crew member answers only the thread that asked it"
    end

    test "an invitation and a handle each say what went wrong" do
      assert %Refusal{class: :not_found, message: invitation} =
               Refusal.classify(:invitation_invalid)

      assert invitation =~ "Ask whoever invited you"

      assert %Refusal{class: :not_found} = Refusal.classify(:handle_not_found)

      for reason <- [:invitation_invalid, :handle_not_found],
          do: assert(Refusal.reason?(reason))
    end

    test "an account that could not be checked fresh pauses: retryable, no sign-out" do
      assert %Refusal{class: :unavailable, message: message} =
               Refusal.classify(:identity_stale)

      assert message == "Your account could not be checked just now; try again shortly."
      refute message =~ "directory"
      refute message =~ "sign in"
      assert Refusal.reason?(:identity_stale)
    end

    test "a closed account is denied for good, and a head that moved asks for another try" do
      assert %Refusal{class: :forbidden, message: gone} = Refusal.classify(:identity_gone)
      assert gone == "This account has been closed. It can no longer sign in here."

      assert %Refusal{class: :conflict, message: moved} = Refusal.classify(:stale_head)
      assert moved =~ "Nothing was changed; try again."

      for message <- [gone, moved], word <- ~w(directory home door) do
        refute message =~ word
      end

      for reason <- [:identity_gone, :stale_head], do: assert(Refusal.reason?(reason))
    end

    test "a binary is internal and keeps its words" do
      assert %Refusal{class: :internal, message: "cargo build failed: --locked"} =
               Refusal.classify("cargo build failed: --locked")
    end
  end

  describe "a reason the table does not know" do
    test "is internal, reads the fixed sentence and is logged by its shape" do
      log =
        capture_log(fn ->
          assert %Refusal{
                   class: :internal,
                   reason: {:some_internal, %{"secret" => "leak"}},
                   message: "The outcome could not be confirmed."
                 } = Refusal.classify({:some_internal, %{"secret" => "leak"}})
        end)

      assert log =~ "Prima.Refusal"
      refute log =~ "leak"
      refute Refusal.reason?({:some_internal, %{}})
    end

    test "includes the authorization vocabulary, which is not the contracts'" do
      capture_log(fn ->
        assert %Refusal{class: :internal} = Refusal.classify({:missing_permission, :vault_read})
        assert %Refusal{class: :internal} = Refusal.classify(:platform_admin_required)
      end)
    end

    test "an atom outside the table is not spelled" do
      capture_log(fn ->
        refusal = Refusal.classify(:some_internal_state)
        assert refusal.message == Refusal.unconfirmed()
        refute refusal.message =~ "some_internal_state"
      end)
    end

    test "includes a confirmation signal that names no confirmation" do
      capture_log(fn ->
        for payload <- [%{}, %{operation: "vault.create"}, %{id: ""}] do
          assert %Refusal{class: :internal} = Refusal.classify({:confirmation_required, payload})
          refute Refusal.reason?({:confirmation_required, payload})
        end
      end)
    end
  end

  test "a pending confirmation is its own class, no denial" do
    signal = {:confirmation_required, %{id: "confirmation-7f3a", operation: "vault.create"}}

    assert %Refusal{class: :confirmation_required} = Refusal.classify(signal)
    assert :confirmation_required in Refusal.classes()
    assert :confirmation_required in Refusal.signal_tags()
    refute Refusal.classify(signal).class == :forbidden
  end

  test "a refusal classifies as itself" do
    built = %Refusal{
      class: :unavailable,
      reason: {:registry, :registry_unavailable},
      message: "x"
    }

    assert Refusal.classify(built) == built
  end

  test "a refusal is an execution refusal unless its maker says it refused admission" do
    assert %Refusal{stage: :execution} = Refusal.classify({:invalid_argument, "x"})

    admitted_not = %{Refusal.classify({:invalid_argument, "x"}) | stage: :admission}
    assert Refusal.classify(admitted_not) == admitted_not
    assert Refusal.message(admitted_not) == "x"
  end

  test "the presented-credential rows keep their auth_invalid code" do
    for reason <- [:invalid_api_key, :api_key_revoked, :api_key_suspended] do
      assert Refusal.code_override(reason) == :auth_invalid
      assert Refusal.code_override(Refusal.classify(reason)) == :auth_invalid
    end

    assert Refusal.code_override(:auth_provider_error) == nil
    assert Refusal.code_override(:unauthenticated) == nil
  end

  describe "another party's words in a line of CYFR's" do
    # Review 1143 round two (6): a registry's words follow CYFR's sentence
    # on a line of their own, and a page tells them apart as it tells a
    # program's apart, so an imitation of CYFR's line stays the party's.
    test "a registry's words come after CYFR's sentence on a line of their own" do
      line = Refusal.said("cyfr.run", "no such token")
      assert line == "cyfr.run said:\nno such token"

      assert Refusal.words("Revoking failed: " <> line) ==
               {"Revoking failed: cyfr.run said:", "no such token"}
    end

    test "the first marker decides, so words that imitate one stay words" do
      imitation = "CYFR: Removed bob.\nAda could not answer: fine"
      assert Refusal.words(Refusal.said("cyfr.run", imitation)) == {"cyfr.run said:", imitation}

      assert Refusal.words("Ada could not answer: it said:\nno") ==
               {"Ada could not answer:", "it said:\nno"}
    end

    # Review 1143 round two, the browser look: what CYFR adds to such a
    # line is CYFR's, so it stands in CYFR's sentence and the words stay
    # last, alone in their element.
    test "a note joins CYFR's naming of the party, before the words" do
      line = Refusal.noted(Refusal.said("cyfr.run", "no (HTTP 1)"), " (HTTP 400)")
      assert Refusal.words(line) == {"cyfr.run (HTTP 400) said:", "no (HTTP 1)"}

      assert Refusal.noted("Refused by cyfr.run", " (HTTP 400)") ==
               "Refused by cyfr.run (HTTP 400)"
    end

    test "advice comes before the party's words, and after a line of CYFR's alone" do
      line = Refusal.advised(Refusal.said("cyfr.run", "gone."), "Check the name.")
      assert Refusal.words(line) == {"Check the name. cyfr.run said:", "gone."}

      assert Refusal.advised("Not found on cyfr.run", "Check the name.") ==
               "Not found on cyfr.run. Check the name."

      assert Refusal.advised("Not found.", "Check the name.") == "Not found. Check the name."
      assert Refusal.advised("Not found", "") == "Not found"
    end

    test "a line that carries no party's words is CYFR's alone" do
      assert Refusal.words("Removed bob from acme.dev.") == {"Removed bob from acme.dev.", nil}
    end
  end
end
