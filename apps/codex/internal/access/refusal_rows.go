// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

// refusalRows are the engine's and `cyfr up`'s refusals, each code's class and
// sentence templates, written here and in contracts/vectors/access.json's
// refusals section alike: TestRefusalRowsAreTheVectorSection holds the two to
// each other.
var refusalRows = map[string]refusalRow{
	"access_busy": {
		Class: "conflict",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"holder", "pid", "until"}, Template: "Another cyfr command holds CYFR's lock (`{holder}`), or a docker command it started is still running (watchdog pid `{pid}`, which ends by `{until}` at the latest). Nothing was changed. Wait until it has finished, then run this command again; if the holder was interrupted, run `cyfr access --resume` after that time."},
			{Fixed: map[string]string{}, Slots: []string{"holder", "pid"}, Template: "Another cyfr command holds CYFR's lock (`{holder}`, pid `{pid}`). Nothing was changed. Wait until it has finished, then run this command again."},
			{Fixed: map[string]string{}, Slots: []string{"holder"}, Template: "Another cyfr command holds CYFR's lock (`{holder}`). Nothing was changed. Wait until it has finished, then run this command again."},
			{Fixed: map[string]string{}, Slots: []string{"join_id", "until"}, Template: "A tailnet join (`{join_id}`) is still waiting for this machine's approval, until `{until}` at the latest. Nothing was changed. Approve the machine with the link that join printed, or wait until then, and run this command again."},
		},
	},
	"access_stale": {
		Class: "conflict",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"words"}, Template: "How CYFR is reached changed after the change was shown to you (it is now: {words}). Nothing was changed. Run the command again to review the change."},
		},
	},
	"access_unchanged": {
		Class: "invalid_argument",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"address"}, Template: "CYFR is already reached that way, at {address}. Nothing was changed."},
		},
	},
	"access_link_missing": {
		Class: "setup_required",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{}, Template: "CYFR_LINK_PUBLIC is not set in .env, so this CYFR has no private address. Nothing started. `cyfr up` writes it with the tunnel key it mints when it sets a new CYFR up; a CYFR installed by an earlier build is not carried across."},
		},
	},
	"access_link_invalid": {
		Class: "invalid_argument",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{}, Template: "CYFR_LINK_PUBLIC in .env is not a tunnel public key: it is 64 lowercase hexadecimal digits, as `cyfr up` writes it. Nothing started."},
		},
	},
	"access_invalid": {
		Class: "invalid_argument",
		Variants: []refusalVariant{
			{Fixed: map[string]string{"kind": "domain"}, Slots: []string{"input", "rule"}, Template: "`{input}` is not a valid domain: {rule}. Nothing was changed. Correct it and run the command again."},
			{Fixed: map[string]string{"kind": "tailnet_name"}, Slots: []string{"input", "rule"}, Template: "`{input}` is not a valid tailnet machine name: {rule}. Nothing was changed. Correct it and run the command again."},
			{Fixed: map[string]string{"kind": "email"}, Slots: []string{"input", "rule"}, Template: "`{input}` is not a valid email address: {rule}. Nothing was changed. Correct it and run the command again."},
			{Fixed: map[string]string{"kind": "proxy_hops"}, Slots: []string{"input", "rule"}, Template: "`{input}` is not a valid number of proxies: {rule}. Nothing was changed. Correct it and run the command again."},
			{Fixed: map[string]string{"kind": "proxy_cidrs"}, Slots: []string{"input", "rule"}, Template: "`{input}` is not a valid list of proxy addresses: {rule}. Nothing was changed. Correct it and run the command again."},
		},
	},
	"access_option_outside_browser": {
		Class: "invalid_argument",
		Variants: []refusalVariant{
			{Fixed: map[string]string{"browser": "none", "option": "--domain"}, Slots: []string{}, Template: "`--domain` is for a domain, through Caddy or your own proxy, and this command chooses `none`. Nothing was changed. Run it again without `--domain`, or run `cyfr access browser domain` with it."},
			{Fixed: map[string]string{"browser": "tailnet", "option": "--domain"}, Slots: []string{}, Template: "`--domain` is for a domain, through Caddy or your own proxy, and this command chooses `tailnet`. Nothing was changed. Run it again without `--domain`, or run `cyfr access browser domain` with it."},
			{Fixed: map[string]string{"browser": "none", "option": "--acme-email"}, Slots: []string{}, Template: "`--acme-email` is for a domain through Caddy, and this command chooses `none`. Nothing was changed. Run it again without `--acme-email`, or run `cyfr access browser domain` with it."},
			{Fixed: map[string]string{"browser": "tailnet", "option": "--acme-email"}, Slots: []string{}, Template: "`--acme-email` is for a domain through Caddy, and this command chooses `tailnet`. Nothing was changed. Run it again without `--acme-email`, or run `cyfr access browser domain` with it."},
			{Fixed: map[string]string{"browser": "proxy", "option": "--acme-email"}, Slots: []string{}, Template: "`--acme-email` is for a domain through Caddy, and this command chooses `proxy`. Nothing was changed. Run it again without `--acme-email`, or run `cyfr access browser domain` with it."},
			{Fixed: map[string]string{"browser": "none", "option": "--publish"}, Slots: []string{}, Template: "`--publish` is for your own proxy, and this command chooses `none`. Nothing was changed. Run it again without `--publish`, or run `cyfr access browser proxy` with it."},
			{Fixed: map[string]string{"browser": "tailnet", "option": "--publish"}, Slots: []string{}, Template: "`--publish` is for your own proxy, and this command chooses `tailnet`. Nothing was changed. Run it again without `--publish`, or run `cyfr access browser proxy` with it."},
			{Fixed: map[string]string{"browser": "domain", "option": "--publish"}, Slots: []string{}, Template: "`--publish` is for your own proxy, and this command chooses `domain`. Nothing was changed. Run it again without `--publish`, or run `cyfr access browser proxy` with it."},
			{Fixed: map[string]string{"browser": "none", "option": "--proxy-hops"}, Slots: []string{}, Template: "`--proxy-hops` is for your own proxy, and this command chooses `none`. Nothing was changed. Run it again without `--proxy-hops`, or run `cyfr access browser proxy` with it."},
			{Fixed: map[string]string{"browser": "tailnet", "option": "--proxy-hops"}, Slots: []string{}, Template: "`--proxy-hops` is for your own proxy, and this command chooses `tailnet`. Nothing was changed. Run it again without `--proxy-hops`, or run `cyfr access browser proxy` with it."},
			{Fixed: map[string]string{"browser": "domain", "option": "--proxy-hops"}, Slots: []string{}, Template: "`--proxy-hops` is for your own proxy, and this command chooses `domain`. Nothing was changed. Run it again without `--proxy-hops`, or run `cyfr access browser proxy` with it."},
			{Fixed: map[string]string{"browser": "none", "option": "--proxy-cidrs"}, Slots: []string{}, Template: "`--proxy-cidrs` is for your own proxy, and this command chooses `none`. Nothing was changed. Run it again without `--proxy-cidrs`, or run `cyfr access browser proxy` with it."},
			{Fixed: map[string]string{"browser": "tailnet", "option": "--proxy-cidrs"}, Slots: []string{}, Template: "`--proxy-cidrs` is for your own proxy, and this command chooses `tailnet`. Nothing was changed. Run it again without `--proxy-cidrs`, or run `cyfr access browser proxy` with it."},
			{Fixed: map[string]string{"browser": "domain", "option": "--proxy-cidrs"}, Slots: []string{}, Template: "`--proxy-cidrs` is for your own proxy, and this command chooses `domain`. Nothing was changed. Run it again without `--proxy-cidrs`, or run `cyfr access browser proxy` with it."},
		},
	},
	"tailnet_not_joined": {
		Class: "setup_required",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{}, Template: "This machine has not joined your tailnet. Nothing was changed. Run `cyfr access browser tailnet` and approve the machine with the link it prints."},
		},
	},
	"tailnet_https_off": {
		Class: "setup_required",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"name"}, Template: "This machine joined your tailnet as `{name}`, but your tailnet has HTTPS certificates turned off, and CYFR needs them. How CYFR is reached was not changed. Turn on HTTPS on the DNS page of the Tailscale admin console, then run `cyfr access browser tailnet` again, which uses this machine as it is. If you do not want it in your tailnet, remove `{name}` on the Machines page of the admin console."},
		},
	},
	"tailnet_active": {
		Class: "conflict",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"name"}, Template: "CYFR is already on your tailnet as `{name}`. Nothing was changed. To give it another name, run `cyfr access browser none`, then `cyfr access browser tailnet --new-node`, and remove `{name}` on the Machines page of the Tailscale admin console."},
		},
	},
	"tailnet_name_changed": {
		Class: "conflict",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"frozen", "now"}, Template: "The machine's tailnet name or identity changed from `{frozen}` to `{now}` after the change was shown. Nothing was changed. Run the command again to review it."},
		},
	},
	"tailnet_node_mismatch": {
		Class: "conflict",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"node", "env"}, Template: "This machine's tailnet identity is `{node}`, but .env says CYFR is `{env}`, so it is not being served on your tailnet: it answers on this machine only, and nothing else was changed. Run `cyfr access browser tailnet`, which offers to move CYFR to https://{node} after you confirm."},
		},
	},
	"tailnet_node_id_unsupported": {
		Class: "invalid_argument",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"value"}, Template: "Tailscale reported a machine identity CYFR cannot store (`{value}`). How CYFR is reached was not changed. Report this with your Tailscale version."},
		},
	},
	"tailnet_join_expired": {
		Class: "timeout",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{}, Template: "The approval link expired before the machine was approved. How CYFR is reached was not changed. Run `cyfr access browser tailnet` for a new link."},
		},
	},
	"tailnet_join_cancelled": {
		Class: "cancelled",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{}, Template: "Joining your tailnet was cancelled. How CYFR is reached was not changed."},
		},
	},
	"tailnet_join_ended": {
		Class: "unauthenticated",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{}, Template: "Tailscale did not accept the auth key this machine's join was given: it may be wrong, already used or expired. How CYFR is reached was not changed. Check the key, then run `cyfr access browser tailnet` again."},
		},
	},
	"tailnet_join_unapproved": {
		Class: "setup_required",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{}, Template: "The join ended before this machine was approved on your tailnet; no auth key was given, so only its approval link could have joined it. How CYFR is reached was not changed. Run `cyfr access browser tailnet` again and approve the machine with the link it prints."},
		},
	},
	"tailnet_join_not_current": {
		Class: "conflict",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{}, Template: "That join attempt is no longer the one in progress. Nothing was changed."},
		},
	},
	"docker_unavailable": {
		Class: "unavailable",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"reason"}, Template: "Docker did not answer ({reason}) before the change was accepted. Nothing was changed. Start Docker, then run the command again."},
		},
	},
	"access_rolled_back": {
		Class: "conflict",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"new", "old", "reason"}, Template: "CYFR could not start as {new} ({reason}). What it started was stopped and checked stopped, and CYFR was put back: it is reached as before, {old}, and running. Fix what the reason names, then run the command again."},
			{Fixed: map[string]string{"local": "tailnet_node_mismatch"}, Slots: []string{"new", "old", "reason"}, Template: "CYFR could not start as {new} ({reason}). What it started was stopped and checked stopped, and CYFR was put back as before, {old}, but it answers on this machine only, because this machine's tailnet identity is not the one .env names. Fix what the reason names, then run the command again; run `cyfr access browser tailnet`, which offers to move CYFR to the machine's tailnet name."},
			{Fixed: map[string]string{"local": "tailnet_not_joined"}, Slots: []string{"new", "old", "reason"}, Template: "CYFR could not start as {new} ({reason}). What it started was stopped and checked stopped, and CYFR was put back as before, {old}, but it answers on this machine only, because this machine has not joined your tailnet. Fix what the reason names, then run the command again; run `cyfr access browser tailnet` and approve the machine with the link it prints."},
			{Fixed: map[string]string{"local": "tailnet_https_off"}, Slots: []string{"new", "old", "reason"}, Template: "CYFR could not start as {new} ({reason}). What it started was stopped and checked stopped, and CYFR was put back as before, {old}, but it answers on this machine only, because your tailnet has HTTPS certificates turned off. Fix what the reason names, then run the command again; turn on HTTPS on the DNS page of the Tailscale admin console, then run `cyfr access browser tailnet`."},
		},
	},
	"access_failed": {
		Class: "unavailable",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"new", "env"}, Template: "CYFR could not start as {new}, nor as before; cyfr and the proxy services a browser address starts were stopped and checked stopped, and the rest of the stack was left as it was. .env says: {env}. Run `cyfr up` to start it as .env says, or `cyfr access browser <kind>` to choose again."},
		},
	},
	"access_env_edited": {
		Class: "conflict",
		Variants: []refusalVariant{
			{Fixed: map[string]string{"then": "started"}, Slots: []string{"env"}, Template: "A change of how CYFR is reached was interrupted, and .env was edited before the change finished. CYFR stopped the stack, checked it stopped, left .env as edited, and started CYFR as it says: {env}. If that is not how CYFR should be reached, run `cyfr access browser <kind>`."},
			{Fixed: map[string]string{"then": "not_running"}, Slots: []string{"env"}, Template: "A change of how CYFR is reached was interrupted, and .env was edited before the change finished. CYFR stopped the stack, checked it stopped, and left .env as edited, which says: {env}. The stack was not running, so nothing was started. Run `cyfr up` to start it as .env says, or `cyfr access browser <kind>` to choose again."},
			{Fixed: map[string]string{"then": "failed"}, Slots: []string{"env"}, Template: "A change of how CYFR is reached was interrupted, and .env was edited before the change finished. CYFR stopped the stack, checked it stopped, and left .env as edited, but CYFR did not start as it says ({env}), and everything is stopped. Fix .env, then run `cyfr up`, or run `cyfr access browser <kind>` to choose again."},
			{Fixed: map[string]string{"then": "incoherent"}, Slots: []string{}, Template: "A change of how CYFR is reached was interrupted, and .env was edited before the change finished. CYFR stopped the stack, checked it stopped, and left .env as edited; nothing was started, because .env no longer says one coherent way CYFR is reached. Run `cyfr up` to see what is wrong with it, or `cyfr access browser <kind>` to choose again."},
		},
	},
	"access_uncertain": {
		Class: "uncertain",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"observed"}, Template: "CYFR could not be brought to a known state: {observed} were still running after the stop. It may be partly reachable. Nothing more was done. On the machine, run `cyfr access --resume`, which stops what is running, checks, and starts CYFR as .env says; if it reports the same, run `cyfr down`, check `docker ps`, then `cyfr up`."},
		},
	},
	"access_outcome_unknown": {
		Class: "uncertain",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"reason"}, Template: "This command lost track of the change before it finished ({reason}), so it may have been applied. Do not ask for it again: run `cyfr access --resume`, which finishes it under the lock and reports what happened."},
		},
	},
	"compose_env_refused": {
		Class: "invalid_argument",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"key"}, Template: "`.env` sets `{key}`, which Docker Compose would read to choose this stack's files or services behind cyfr's back. Nothing started. Remove it; cyfr chooses them from CYFR_BROWSER."},
			{Fixed: map[string]string{"key": "COMPOSE_PROJECT_NAME", "why": "invalid"}, Slots: []string{}, Template: "`COMPOSE_PROJECT_NAME` in `.env` is not a valid Docker Compose project name (lowercase letters a to z, digits, `-` or `_`, starting with a letter or digit, written literally without `$`). Nothing started. Fix or remove that line, then run the command again."},
			{Fixed: map[string]string{}, Slots: []string{"line"}, Template: "Line {line} of `.env` does not read as Docker Compose reads it, so cyfr cannot read or change .env as compose would. Nothing was changed. Correct that line, then run the command again."},
		},
	},
	"access_trust_interpolated": {
		Class: "invalid_argument",
		Variants: []refusalVariant{
			{Fixed: map[string]string{"key": "CYFR_TRUSTED_PROXY_CIDRS"}, Slots: []string{}, Template: "`CYFR_TRUSTED_PROXY_CIDRS` in .env takes its value from another variable, and the proxy listener trusts only what .env itself says. Nothing was started or changed. Write the value itself in .env, with no `$` and not as a bare name."},
			{Fixed: map[string]string{"key": "CYFR_TRUSTED_PROXY_HOPS"}, Slots: []string{}, Template: "`CYFR_TRUSTED_PROXY_HOPS` in .env takes its value from another variable, and the proxy listener trusts only what .env itself says. Nothing was started or changed. Write the value itself in .env, with no `$` and not as a bare name."},
		},
	},
	"compose_override_refused": {
		Class: "invalid_argument",
		Variants: []refusalVariant{
			{Fixed: map[string]string{}, Slots: []string{"file", "service", "key"}, Template: "`{file}` sets `{key}` in the `{service}` service's environment, where it would override how .env says CYFR is reached. Nothing started. Remove `{key}` from `{file}`; .env alone holds it, and `cyfr access` writes it."},
			{Fixed: map[string]string{"why": "interpolated"}, Slots: []string{"file", "service", "key"}, Template: "`{file}` names `{key}` in the `{service}` service's environment, a name with `$` in it, which cyfr cannot check before Docker Compose reads it. Nothing started. Write the name in `{file}` without `$`."},
		},
	},
}
