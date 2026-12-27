# The share proof

`run.sh` proves, on the browser harness (`tests/browser/`), that a key
the platform administrator makes on the Vault page and shares with
everyone through the system layer's sharing sheet is offered, capped,
narrowed and revoked as they set it there; that a newcomer's first
sign-in offers her the administrator's shares, and the credential line
her run of the shipped model reagent raises offers her the fitting share
on a card, whose "Always" lets her next run use it, each use counted
under its caps, while a share narrowed away from her does not count for
her answer, so her next run's line asks again; that a person's denial
writes nothing to a share; and that the administrator enters no athanor
but their own.
The home is a `cyfr` release on a SQLite cell, `home.test`, behind the
harness's HTTPS front (`browser_home`), beside the account service
`dir.test`, the cyfr.run stand-in (`tests/registry-stand-in/`), which
serves this tree's account pages; `home.test` reads accounts there
through the identity proof's front (`tests/identity-proof/front.sh`
`identity_standin`, and `cells.sh`). The platform administrator makes
their account at the account service's pages, the
passkey Chromium's virtual authenticator makes (`tests/browser/account.mjs`),
and sets `home.test` up by signing in with it through its setup link,
and Settings names them from that sign-in on, with the name
`home.test` asks by their identifier at the registry it names, `dir.test`;
`run.sh` then reads the session their browser holds from its cookie
(`browser_session` in `tests/browser/harness.sh`), so the fixture acts
under it. Ana and Bea are signed in by the release fixture
(`tests/release-boot/fixture.exs` `person`) when the proof asks for them,
once the administrator has opened the door to newcomers on the Settings
page (`door.switch` on): each account is published at `dir.test` and
its name claimed there, as an account's birth claims one, and each person
comes in by their device's hello, so `home.test` reads them at the
shipped freshness bound as it reads any account. `proof.mjs` drives the
administrator and Ana in Chromium's full build, each of the
administrator's confirmations proven with their passkey at the account
pages, in the tab the system layer opens. It asks `run.sh` for the home's
part of a step through its output directory (`ask-N.json`, answered
`answer-N.json`): the setup token, the administrator's session, a
sign-in, and the reads and claims of `fixture.exs`, which calls the real
paths and answers bounded facts. The material a share unseals is
discarded inside the fixture and never serialized, and the proof fails if
either key, or a digest of one, reaches a page, an answer or the record.

The fixture seeds one thing (`thread`): a shared thread of the
administrator's, Traders, holding Bea, which the narrowing names. The keys
and their shares are made in the browser, on the Vault page, each under
the confirmation the administrator's passkey proves.

The harness runs no execution engine and no model, so `run.sh` never starts
a run. An admission is the root a run of `r:local.openai` stands on,
built without running it and naming no connection
(`Opus.Admission.root/3`), once the person's athanor is filled, as a turn
is admitted only then (`Sanctum.Provisioning.ready/1`). A run's
credential line, `credential api_key api.openai.com`, is asked as the host
asks it (`Sanctum.Questions.ask/4`, caller `person`, origin interactive)
for a root execution the fixture admits with no runner
(`Arca.Execution.admit/3`); that execution stands in for a running root
and is outside the comparison. A claim is the host's path for an attached
request's chosen share (`Sanctum.Attach.check/4`, then `attach/5`) under
the member's established context, for the need `api_key` her root carries;
for Company Mail, whose destination no shipped reagent's need calls, it is
the share's own decision, which that path calls
(`Sanctum.Shares.attach_value/5`), for a need the proof states: provider
`mail.example`, its one field and a bearer `Authorization` header. A claim
is never a request sent to a provider: claims count attach uses, not
dispatched HTTP requests.

`VAULT_PROOF_VIEWPORT` is `desktop` (1280×900, the default) or `720x720`;
every step runs at either, and the record names the one it ran at.

The release is built by hand, as `tests/release-boot/release.sh`'s
`release_build` builds it but without fetching dependencies
(`MIX_ENV=prod MIX_BUILD_PATH=_build/prod_release_boot
mix compile --warnings-as-errors && mix assets.deploy
&& mix release cyfr --overwrite`), and the proof runs with
`RELEASE_BOOT_SKIP_BUILD=1`. It writes `share-proof.json` and
`share-proof.md` into `PROOF_OUT`.

## Steps

Each step is one row; the proof fails when a row does not hold, and stops at
the first row a later one rests on.

After every step the proof compares the whole of what this README names,
as the home holds it, with its own model of it, as one equality after the
same canonical ordering on both sides (members by name, the items of a list
by their own canonical text). The home's side is one read (`fixture.exs`
`state`), which picks no row out of a set:

- every row of the vault entries (tombstoned ones too), read from the table
  whole;
- every row of the shares and of their use, read from the tables whole;
- once Ana has signed in, every question and every standing answer of
  her athanor, read from the tables whole, and the shares offered to her;
- once Bea has signed in, her row and the shares offered to her under the
  context her request holds (`fixture.exs` `held_claim`), or the refusal.

The model changes at each step only by what that step did: an entry made
or used; a share made, narrowed or revoked; a sign-in; a line asked or
answered; a claim counted; a deny.
So a change
made behind the browser to any of these, at any time, fails the next
step, whichever step that is. A step about one object says so in its row,
and passes only if the whole state matches as well. Nothing this README
names is left out of that comparison, and no field of it is dropped: each is
in one of the three classes below.

The model takes only these values from the home, each the decision or
identity it names, never a read of what it is compared with:

- each entry's id, as its row on the Vault page shows it;
- each share's id, as its row under Shared by you on the Vault page shows
  it;
- the shared thread the narrowing names, as the fixture that made it
  answers (`thread`);
- each person's id, athanor and segment, the administrator's included, from
  their sign-in;
- the root the fixture admits for each of Ana's asks and what the ask
  answered (`fixture.exs` `ask`): the root's execution and attempt, the
  reagent's reference and release digest, the request's digest, the
  root's deadline, and the ref of the question it opened;
- what the request implies an entry stores (`requested_digest`);
- the database's time as the run starts (`clock`), and its time and UTC date
  at the end of each `state` read: the window a stored time is held to, and
  the today a use row's day is;
- the database's next UTC midnight, computed from its clock with each claim,
  which a cap's reset is compared with.

**Every field, classified.** Each field of the named state is in one of
three classes, declared in one table in `proof.mjs` (`FIELDS`), which this
section mirrors:

- **exact:** compared exactly with the model;
- **derived:** compared with a value derived independently of the row,
  which the model holds;
- **bound:** a clock or server-minted value, held to its stated bound.

A field the table does not name fails the step as unclassified, and a named
field a row lacks fails it as missing, so a new column cannot slip in
unchecked.

| Table | Exact | Derived | Bound |
|---|---|---|---|
| `vault_entries` | `name`, `provider_hint`, `kind`, `field_names`, `oauth_endpoints`, `oauth_scopes`, `attach_only`, `status`, `payload_rev` | `destination`, `binding_digest`: what the form's request implies (`requested_digest`); `sealed_payload`: the payload its form typed, compared inside the fixture | `id`: its row's; `athanor_id`: the administrator's sign-in's; `last_used_at`, `inserted_at`, `updated_at`: times |
| `shares` | `publisher`, `name`, `audience`, `thread_id`, `person_daily`, `total_daily`, `status` | | `id`: its row's under Shared by you; `vault_entry_id`: its entry's row's; `athanor_id`, `created_by`: the administrator's sign-in's; `inserted_at`, `updated_at`: times |
| `share_usage` | `count` | | `athanor_id`: the administrator's sign-in's; `share_id`: its row's under Shared by you; `user_id`: the sign-in's, or the empty id of the share's own total; `day`: today; `updated_at`: a time |
| `questions` | `ask_no`, `turn_id`, `step_id`, `vault_entry_id`, `visitor_id`, `line`, `title`, `summary`, `operation`, `masked`, `caller`, `state`, `none_reason`, `standing_answer_id` | | `ref`: the one its ask answered; `athanor_id`, `user_id`, `decided_by`: the sign-in's; `execution_id`, `attempt_id`, `root_execution_id`, `reagent_ref`, `release_digest`, `request_digest`: the root the fixture admitted for the ask; `share_id`: its row's under Shared by you; `deadline`: the root's; `opened_at`, `decided_at`: times |
| `question_answers` | `publisher`, `kind`, `name`, `line`, `caller`, `effect`, `vault_entry_id`, `until` | `declaration_digest`: SHA-256 of the line's text | `id`: one its store mints; `athanor_id`, `user_id`: the sign-in's; `share_id`: its row's under Shared by you; `question_ref`: the ref its question's ask answered; `answered_at`: a time |
| `users` | `email`, `email_verified`, `admission`, `display_name`, `namespace`, `status`, `prefs`, `security_generation` | | `id`: the sign-in's; `first_seen_at`, `last_seen_at`, `denied_at`, `platform_admin_at`, `created_at`, `updated_at`: times (`platform_admin_at` none for anyone but the installation's first person) |

The bounds:

- **An id** equals the one its source showed: the entry's row on the Vault
  page, the share's row under Shared by you, the person's sign-in, the
  root the fixture admitted for an ask, or the ask that opened a
  question. So do a question's reagent reference, release digest and
  request digest, each as its root named it.
- **A standing answer's id**, which no page shows, is one its store mints:
  `qan_` and a UUID.
- **A question's deadline** is its root's, as the ask answered it,
  compared as the instant it names.
- **A time** is none where the model holds none (an entry never used, a
  person not denied). Otherwise it lies inside the run's window: from the
  database's time as the run starts to its time at the end of the read that
  returned it.
- **A use row's day** equals the database's today, read in the same call.
  A row on any other day, earlier or later, fails.

**The sealed payload** is derived. The proof passes the fixture the digest
of the payload document each form typed (`Sanctum.Vault.Payload`'s version
3, its one field, no token bundle, in canonical text). The fixture unseals
the stored payload as its owner does (the vault entry's AAD,
`Sanctum.Cipher.decrypt/3` and `Sanctum.Vault.Payload.decode/1`), hashes the
decoded document's canonical text, and answers only the outcome. So a
payload replaced by another validly sealed value fails as one that unseals
to another value than its form typed. A payload that does not unseal fails
with its own sentence, and so does no payload where the form typed one. Neither the material nor anything derived
from it leaves the fixture. `run.sh` removes each question once it is
answered, so the digests the proof passes never outlive the read. The proof
fails if a key, a digest of a key or a typed payload's digest reaches an
answer, the record or a question left behind.

The shares offered to Ana are their owners' decisions
(`Sanctum.Shares.offered_with_use/1`), compared exactly as the set of ids
the model holds.

**Stored text, byte for byte.** A stored JSON text (an entry's destination
and field names) is compared as the text it is, and never parsed first: its
owner reads it with the first of two duplicate members, and a parse here
would keep the last. **An entry's destination** is compared with the
canonical text of the destination its form requested
(`Prima.Destination.canonical/1`), and its binding digest with the digest
over that text.

**Decisions.** Each answer is compared whole with the decision the step
expects, every field in one of the same three classes:

- **The admission:** whether it admitted, its source and the need
  `api_key` its authority carries, exact: the need the shipped manifest
  declares, provider `openai.com`, field `OPENAI_API_KEY`, no scopes, a
  bearer `Authorization` header, not disclosed.
- **An ask:** what `Sanctum.Questions.ask/4` answered, a question opened,
  by the ref the model takes, and the opened row's line, state and caller,
  exact.
- **A decision read back** (`Sanctum.Questions.wait/4`): exact, the share
  an allow names the one its row under Shared by you shows.
- **A claim:** its results, exact, a cap's reset compared with the
  database's next UTC midnight; that midnight is the value the model takes.
- **The focus decision:** whether the session is a platform administrator
  and each refusal, exact; the athanor the session is in, the
  administrator's own, as their sign-in named it.

The pages are read for what each person sees, each whole: what the
sharing sheet offers and says before anything is chosen (the audiences,
the caps empty, what an empty cap, 0 and a number mean, and nothing of
a share to everyone), what it says once everyone is chosen (to the
platform administrator, that a share with no cap has no limit and is what
each new person's Aqua uses) and once a cap is typed (the Aqua sentence
alone, without the no-limit clause); the
administrator's Shared by you, each row's id, status and line; Ana's
Shared with you, each row's id, owner and use; and each line card on
Ana's page (the system layer's, `proof.mjs` `CARD`): its line and state,
no caller named for her own run, the reagent named, the need and the
host, every entry it offers by `data-entry` with which is checked,
allowed or suggested, whether it says no entry fits, the choices it
offers and the group they are in ("For you"), its "Don't allow", and no
material on the page.

| Step | What holds |
|---|---|
| `share_key` | the administrator's account, made at `dir.test`'s pages as `@share-admin`, sets `home.test` up through its setup link, and the Settings page then reads `@share-admin` with nothing typed (the registry `home.test` names, `dir.test`, answers their identifier with the name at their sign-in); the administrator makes Company AI (provider `openai.com`, the provider of the shipped model reagent `r:local.openai`; destination `https` `api.openai.com`, `POST` and `GET`, `/v1/responses` and `/v1/models`, the paths the reagent calls, no port) and Company Mail (provider `mail.example`, whose destination no shipped reagent's need calls; destination `https` `api.mail.example`, `POST`, `/v1/send`) on the Vault page, attach-only, each key typed in its form alone and each `credential_entry` confirmation proven with the administrator's passkey at the sign page, which names the change ("Add the credential Company AI"); each is shared with everyone through the system layer's sharing sheet, which offers everyone alone, opens with both caps empty and says what they mean and nothing of a share to everyone until everyone is chosen, then that a share with no cap has no limit and is what each new person's Aqua uses, Company AI with a person cap of 3, after which the sheet says the Aqua sentence alone without the no-limit clause, and Company Mail with none, each `credential_sharing` confirmation proven with the passkey at the sign page, which names it ("Share Company AI"), and each confirmation's tab closes itself; Shared by you reads "Company AI, shared with everyone, 0 today, at most 3 a person a day" and "Company Mail, shared with everyone, 0 today, no cap"; the store holds those two entries and two shares alone, each whole stored row the one its form requested, and no page shows a key |
| `first_sign_in` | the administrator turns on "Anyone with this CYFR's link can join" on Settings' People page (`door.switch`); Ana's first sign-in provisions her athanor and offers her exactly both shares (`Sanctum.Shares.offered_with_use/1`); her root of `r:local.openai`, built once her athanor is filled and naming no connection, carries the need `api_key` the manifest declares, whole; her run (root A) asks its credential line `credential api_key api.openai.com`, which no answer covers, so the ask opens a question for her, open, for her own run; a line card opens on her Vault page, naming no caller, the need `api_key` and the host `api.openai.com`, offering exactly one entry, Company AI's share (`share_id:<id>`), checked, neither allowed nor suggested (Company Mail's does not fit the need), and "This time only", "For the next … minutes" and "Always" in the group "For you", and "Don't allow"; she presses "Always" and the card goes; the ask's decision is allowed with Company AI's share; the whole state holds her question allowed by her, naming the share, and one standing answer given on it: `r:local.openai`'s line for the caller `person`, allow, always, naming the share; one claim through the share by the host's path is admitted, and the whole state holds its use as two rows, Ana's 1 and the day's 1, on the database's today, and Company AI's last use; her vault's Shared with you offers exactly both shares, each "Shared by @share-admin", Company AI's with her use "1 request today", and shows no material |
| `claim_cap` | two more claims through Company AI's share by the host's path under Ana's context are admitted, each whole answer an admission; the next claim's whole answer is the refusal `connection_cap` with a reset at the database's next UTC midnight; her vault's Shared with you, each row compared whole, shows each share's provider, kind and destination, "Shared by @share-admin" and her own use, Company AI's "Your use: 3 requests today", and nothing of a cap, which is the owner's (`share.offered` carries none, so no notice of a reached limit is shown); the whole state read after the step holds the share's use as two rows, Ana's 3 and the day's 3, each on the database's today, and no other use row |
| `narrow_audience` | Bea signs in once, her row named `share-proof-bea`, the name her account claimed at `dir.test`, which `home.test` asks by her identifier at her sign-in, and is seated with the administrator in Traders (`thread`), whose title is one word of 90 letters; the sheet that shares Company AI, opened at 390 pixels, names it whole and neither the card nor the page is wider than it shows; the administrator narrows Company AI's share from everyone to Traders on its Shared by you row, whose save sends the audience the row showed (`expected_audience`) and needs no prompt, and the row then reads "Company AI, shared with Traders, with @share-proof-bea, made ‹the day›, 3 today, at most 3 a person a day", Traders named by its title, its other people and the day it was made; the whole stored share is the one requested, to Traders; the whole answer of Ana's next claim of it is `not_offered`, and her vault offers Company Mail's share alone; her next run (root B) asks its line, which her standing answer does not cover, since the share it names is not offered to her: a line card opens on her page saying no entry fits, offering no entry and no allow, with "Don't allow"; she presses it and the card goes; the ask's decision is denied, and the whole state holds that question denied by her, naming no entry, and her standing answer unchanged |
| `revoke` | Ana's claim of Company Mail's share, held to the need the proof states (provider `mail.example`, its one field), is admitted; the administrator revokes it on its Shared by you row, which then reads "Company Mail, shared with everyone, revoked"; Ana's next claim's whole answer is `not_offered`; the whole stored share is the one requested, revoked, its entry used once; her vault reads "No one shares a key with you." |
| `deny_person` | first the control: Bea, in Traders, is offered Company AI's share, and a claim through it by the host's path under the context her request holds, for the need her root of `r:local.openai` carries, is admitted and counted, the whole state then holding Bea's 1 beside Ana's 3 and the day's 4; the administrator then blocks Bea from her menu among the people here on Settings' People page (`door.deny` of her user id): Bea's whole stored row is the active one read just before the deny with the three columns a deny commits together (`Sanctum.Tenancy.Users`): denied, a denial time set, and her security generation one above; what she is offered is the refusal `denied`; the same claim under the same held context is refused `denied` and counts nothing, the use rows standing as they were; no share changes, since an audience is read at use; Shared by you reads Company AI's use as 4 today, Traders named without her, since the denial ended her seat |
| `admin_focus` | the administrator's page, its strip waited for until drawn, links to no athanor of Ana's (no path under her segment, no page naming her athanor as its `a`); a direct visit to Ana's vault lands elsewhere with "There is no athanor at <her segment>.", what a missing athanor's address says; Sanctum's focus of the administrator's session onto Ana's athanor (`Sanctum.Context.focus/2`) refuses `not_found` |

## Shown elsewhere

The steps that need an execution engine, a model or a runner are shown by
their owners' tests, which this proof does not run. Each test named here is
in the tree.

| Claim | Test file | Test | Owner |
|---|---|---|---|
| Real own and shared attached requests reach only the admitted destination, and a redirect through a shared key is never followed | `apps/cyfr/test/integration/runtime/attached_fetch_test.exs` | "an own connection reaches the pinned upstream without entering the runner"; "destination and egress refusals contact no upstream"; "a request through a shared key its person allows carries its owner's key to the source's host, a redirect is answered and never followed, and a request off the destination or the manifest's egress is refused with nothing counted" | `Opus.Host.AttachedFetch`, `Sanctum.Attach`, `Sanctum.Shares` |
| Reflected material, runner memory/logs/events/output and positive control | `apps/cyfr/test/integration/runtime/attached_fetch_test.exs`; `tests/locus-runtime-image/canary.py`; `apps/cyfr/test/integration/runtime/secret_audit_test.exs` | "reflected credentials are masked across frames and execution exits"; scenario `credential_canary` (real runner, scripted control plane, with its mandatory positive-control record); "an attached value is audited by field and destination without material" | `Prima.SecretMasker`, `Opus.Host.AttachedFetch`, `canary.py` |
| Real streamed Aqua turn through the administrator's share, its cap and its revoke | `apps/cyfr/test/integration/runtime/model_contract_test.exs` | "the administrator's share drives a streamed model turn without exposing its value"; "a share's cap and its revoke refuse the next model request" | `Sanctum.Shares`, `Aqua.Loop` |
| A running run's line asked again once the share its answer allows is revoked | `apps/cyfr/test/integration/runtime/attached_fetch_test.exs` | "after a declared restore a share is revoked, and a run that used it asks its line again until the key is rotated, shared again and the new share allowed" | `Opus.Host.AttachedFetch`, `Sanctum.Questions` |
| A share's attach for a run's recipient, and who is offered a share | `apps/sanctum/test/sanctum/attach_test.exs`; `apps/sanctum/test/sanctum/shares_test.exs` | "attaches the one field the need reads from the owner's entry, masked, and counts the recipient's use in the owner's athanor"; "is read as the recipient's offer: a webhook's run uses its creator's, and the owner's own is never offered"; "a share to everyone is offered to every active person and never to its owner" | `Sanctum.Attach`, `Sanctum.Shares` |
| A credential line's cards and standing answers | `apps/cyfr/test/sanctum/questions_test.exs` | "a card ranks its entries by the need's provider label first, and lists an unlabelled one of the need's kind and destination, which an answer may allow"; "a credential line answered always for two entries holds two rows; forgetting one leaves the other allowed"; "a host line's always for one caller does not cover another caller's call, while a declared ask answered for any caller still covers it"; "a dismissed card is don't allow, once" | `Sanctum.Questions` |
| The administrator focuses and issues only in their own athanor | `apps/cyfr/test/sanctum/context_focus_test.exs`; `apps/sanctum/test/sanctum/issuance_test.exs` | "a platform administrator focuses no athanor but their own"; "a platform administrator issues only into their own athanor" | `Sanctum.Context`, `Sanctum.Issuance` |

## Declared coverage limit

The unchanged shipped model artifact → production
`Opus.Host.AttachedFetch` → local provider stand-in composition is
**uncovered**. The shipped artifacts hard-code provider HTTPS origins
(`BASE_URL` in `seed/entries/local/r/openai/2.0.3/src/src/openai.rs`
and in `openrouter.rs` beside it, the crate's other build);
`Opus.Host.Egress.pin/2` resolves through `:inet` in a release whatever
its configuration says, and through a scripted resolver in a test build
alone. The existing suites found in
`model_contract_test.exs`, `TwoServices`, `tests/locus-runtime-image/` and
`Sanctum.Test.Resolver` do not provide an end-to-end local
replacement for that production path. `tests/locus-runtime-image/runners.py`'s
scenario `shipped_model_attached_request` exercises the shipped artifact
with a scripted host; `attached_fetch_test.exs` and `model_contract_test.exs`
exercise production attachment with controlled fixture guests. Neither is
reported as the full composition, and this proof starts no runner and
sends no request to a provider. No live provider account or credentials,
TLS bypass, endpoint parameter or new resolver/transport override is used.
This is an explicit test-coverage limitation, not a claim that the
composition passed.

## On V2

With `RELEASE_BOOT_STACK=v2`, `run.sh` is `run-v2.sh`: a home of `cyfrd` with a
Locus beside it, and the world outside and the runs of the approval proof
(`tests/approval-proof/`, "On V2"). A use is a run that sent the key, told by
what the world outside was sent and by what `share.list` counts. None of the
home's rows is read. A cap is of one UTC day, so a run that would cross midnight
waits for the next one first.

A home has no link that lets anyone in: Ana comes by an invitation, and Bea
because the administrator allows her account.

| Step | What holds |
|---|---|
| `people` | each is let in by that, and Bea by nothing before |
| `stored` | a key with no bound on its paths, and one that code may be shown, are refused as shares |
| `shared` | sharing is signed for; with everyone, at two uses a day each and three in all, both are offered it and told whose it is, have nothing of it in their own vault, and can neither end it nor see its use |
| `used` | each is asked whether their own run uses it; Ana's use is counted as hers, and Bea's no sends and counts nothing |
| `capped` | Ana's third use and the fourth of all are sent nowhere and counted nowhere, however often they are tried, and each run is told that the key was used as often as its owner allows in a day |
| `own_first` | a key of Bea's own is named before the one she is offered |
| `audience` | shared with a thread, a key is offered to who sits in it; moved to one person by `share.audience`, which is signed for, it is out of Ana's reach though she always allowed it |
| `seat` | leaving the thread ends her use |
| `revoked` | ended by its owner while a card that names it waits, it is not sent when the card is allowed |
| `denied` | Bea, denied at the door, is signed out at once, is let in no more, and her waiting run sends nothing |
