# The share proof

`run.sh` proves, on the browser harness (`tests/browser/`), that a key
the platform administrator makes on the Vault page and shares with
everyone through the system layer's sharing sheet is offered, capped,
narrowed and revoked as they set it there, that a newcomer's first
sign-in binds the administrator's share to everyone, that a person's
denial writes nothing to a share, and that the administrator enters no
athanor but their own.
The home is a `cyfr` release on a SQLite cell, `home.test`, behind the
harness's HTTPS front (`browser_home`), beside the account service
`dir.test`, the cyfr.run stand-in (`tests/registry-stand-in/`), which
serves this tree's account pages; `home.test` reads accounts there
through the identity proof's front (`tests/identity-proof/front.sh`
`identity_standin`, and `cells.sh`). The platform administrator makes
their account at the account service's pages, the
passkey Chromium's virtual authenticator makes (`tests/browser/account.mjs`),
and sets `home.test` up by signing in with it through its setup link,
and their Settings page names them from that sign-in on, with the name
`home.test` asks by their identifier at the registry it names, `dir.test`;
`run.sh` then reads the session their browser holds from its cookie
(`browser_session` in `tests/browser/harness.sh`), so the fixture acts
under it. Ana and Bea are signed in by the release fixture
(`tests/release-boot/fixture.exs` `person`) when the proof asks for them,
once the administrator has opened the door to newcomers on the Settings
page (`door.allow` of `*`): each account is published at `dir.test` and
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
administrator's, Traders, holding Bea, which the narrowing names. The keys and their shares
are made in the browser, on the Vault page, each under the confirmation
the administrator's passkey proves.

The harness runs no execution engine and no model, so `run.sh` never starts
a run: an admission is the loader's answer (`Opus.authority_for/3`'s
path), asked once the person's athanor is filled, as a turn is admitted
only then (`Sanctum.Provisioning.ready/1`), since a sign-in answers before
the fill that mints its consent bootstrap; and a claim is
`Sanctum.Shares.resolve/5`'s under the member's established context, held,
through the share her head binds, to the digest and the field the head
binds it at, or, through a share no head of hers binds, to the digest its
source's request implies and its one field, as a grant of it would bind
it, never a request sent to a provider. Claims count resolver uses, not
dispatched HTTP requests.

`VAULT_PROOF_VIEWPORT` is `desktop` (1280×900, the default) or `720x720`;
every step runs at either, and the record names the one it ran at.

The release is built by hand, as `tests/release-boot/release.sh`'s
`release_build` builds it but without fetching dependencies
(`MIX_ENV=prod MIX_BUILD_PATH=_build/prod_release_boot_sqlite
CYFR_DATABASE=sqlite mix compile --warnings-as-errors && mix assets.deploy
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
- once Ana has signed in, every profile of `r:local.openai` in her
  athanor, every consent of those profiles, every binding row of those
  consents, and the shares offered to her;
- once Bea has signed in, her row and the shares offered to her under the
  context her request holds (`fixture.exs` `held_claim`), or the refusal.

The model changes at each step only by what that step did: an entry made
or used; a share made, narrowed or revoked; a sign-in; a claim counted; a
deny.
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
- the profile and consent the loader roots Ana's run on (`fixture.exs`
  `admit`);
- what the request implies an entry stores (`requested_digest`);
- what the bootstrap derives for her head from Company AI's request and the
  share (`derived_head`);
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
| `shares` | `audience`, `thread_id`, `person_daily`, `total_daily`, `status` | | `id`: its row's under Shared by you; `vault_entry_id`: its entry's row's; `athanor_id`, `created_by`: the administrator's sign-in's; `inserted_at`, `updated_at`: times |
| `share_usage` | `count` | | `athanor_id`: the administrator's sign-in's; `share_id`: its row's under Shared by you; `user_id`: the sign-in's, or the empty id of the share's own total; `day`: today; `updated_at`: a time |
| `profiles` | `source_ref`, `kind`, `label`, `status` | | `id`, `head_consent_id`: the admission's; `athanor_id`: the sign-in's; `inserted_at`, `updated_at`: times |
| `consents` | `revision`, `scope`, `pinned_version`, `invoke_mode`, `granted_via` | `resolved_policy`, `blob_digest`, `activation`, `shape_digest`, `commit_digest`: what the bootstrap derives (`derived_head`) | `id`, `profile_id`: the admission's; `athanor_id`, `granted_by`: the sign-in's; `granted_at`: a time |
| `consent_vault_refs` | `binding_key`, `vault_entry_id`, `via_label`, `lifetime_kind`, `expires_at`, `consumed_by_root` | `binding_digest`: `requested_digest` | `consent_id`: the admission's; `athanor_id`: the sign-in's; `share_id`: its row's under Shared by you |
| `users` | `email`, `email_verified`, `admission`, `display_name`, `namespace`, `status`, `prefs`, `security_generation` | | `id`: the sign-in's; `first_seen_at`, `last_seen_at`, `denied_at`, `platform_admin_at`, `created_at`, `updated_at`: times (`platform_admin_at` none for anyone but the installation's first person) |

The bounds:

- **An id** equals the one its source showed: the entry's row on the Vault
  page, the share's row under Shared by you, the person's sign-in, or the
  loader's admission of Ana's root.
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
`Sanctum.Cipher.decrypt/2` and `Sanctum.Vault.Payload.decode/1`), hashes the
decoded document's canonical text, and answers only the outcome. So a
payload replaced by another validly sealed value fails as one that unseals
to another value than its form typed. A payload that does not unseal fails
with its own sentence, and so does no payload where the form typed one. Neither the material nor anything derived
from it leaves the fixture. `run.sh` removes each question once it is
answered, so the digests the proof passes never outlive the read. The proof
fails if a key, a digest of a key or a typed payload's digest reaches an
answer, the record or a question left behind.

The shares offered to Ana are their owners' decisions
(`Sanctum.Shares.offered/1`), compared exactly as the set of ids the model
holds.

**Stored text, byte for byte.** A stored JSON text (an entry's destination and
field names, a head's policy blob and activation) is compared as the text it
is, and never parsed first: its owner reads it with the first of two
duplicate members, and a parse here would keep the last.

- **An entry's destination** is compared with the canonical text of the
  destination its form requested (`Prima.Destination.canonical/1`), and its
  binding digest with the digest over that text.
- **The head's policy blob, its digest, its activation and its shape and
  commit digests** are compared with what the first sign-in's bootstrap
  derives from the request alone. They are built by the owner's own builders
  over the installed reagent and Company AI's share, never read back from
  the head. The loader checks the blob only against the digest in the same
  row, so a widened blob stored with its own digest would otherwise be
  admitted. The binding row's digest is the one Company AI's request
  implies (`requested_digest`).

**Decisions.** Each answer is compared whole with the decision the step
expects, every field in one of the same three classes:

- **The admission:** whether it admitted, exact; its profile and consent,
  the ids the model takes; the reagent's node and the activation digest it
  verified, derived: the reagent's node in the activation the bootstrap
  derives (`derived_head`).
- **A claim:** its results, exact, a cap's reset compared with the
  database's next UTC midnight; that midnight is the value the model takes.
- **The row binding:** exact.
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
administrator's Shared by you, each row's id, status and line; and Ana's
Shared with you, each row's id, owner and use.

| Step | What holds |
|---|---|
| `share_key` | the administrator's account, made at `dir.test`'s pages as `@share-admin`, sets `home.test` up through its setup link, and the Settings page then reads `@share-admin` with nothing typed (the registry `home.test` names, `dir.test`, answers their identifier with the name at their sign-in); the administrator makes Company AI (provider `openai.com`, the provider of the shipped model reagent `r:local.openai`; destination `https` `api.openai.com`, `POST` and `GET`, `/v1/responses` and `/v1/models`, the paths the reagent calls, no port) and Company Mail (provider `mail.example`, whose destination no shipped reagent's need calls; destination `https` `api.mail.example`, `POST`, `/v1/send`) on the Vault page, attach-only, each key typed in its form alone and each `credential_entry` confirmation proven with the administrator's passkey at the sign page, which says "Confirm a change at https://home.test"; each is shared with everyone through the system layer's sharing sheet, which offers everyone alone, opens with both caps empty and says what they mean and nothing of a share to everyone until everyone is chosen, then that a share with no cap has no limit and is what each new person's Aqua uses, Company AI with a person cap of 3, after which the sheet says the Aqua sentence alone without the no-limit clause, and Company Mail with none, each `credential_sharing` confirmation proven with the passkey, and each confirmation's tab closes itself; Shared by you reads "Company AI, shared with everyone, 0 today, at most 3 a person a day" and "Company Mail, shared with everyone, 0 today, no cap"; the store holds those two entries and two shares alone, each whole stored row the one its form requested, and no page shows a key |
| `first_sign_in` | the administrator opens the door to newcomers on the Settings page (`*`); Ana's first sign-in provisions her athanor, whose bootstrap commits her `r:local.openai` default profile: the whole stored profile is her active owner profile labelled `default`, sourced from the reagent, headed by the bootstrap's consent; the whole stored head is revision 1, versionless, `open_inert`, granted by Ana via `bootstrap`, superseding nothing; its stored binding rows are exactly one, whole: Company AI's share on the reagent's default slot, standing, at the digest Company AI's request implies; the real loader admits that root under her interactive context, on that head, with no run started; one `resolve/5` claim through the share under her context is admitted, and the whole state holds its use as two rows, Ana's 1 and the day's 1, on the database's today, and Company AI's last use; her consent's row binding of the share (`Sanctum.Consent.row_binding/3`) reads it offered, whole; her vault's Shared with you offers exactly both shares, each "Shared by @share-admin", Company AI's with her use "1 request today", and shows no material |
| `claim_cap` | two more claims through Company AI's share under Ana's context are admitted, each whole answer an admission; the next claim's whole answer is the refusal `connection_cap` with a reset at the database's next UTC midnight; her vault's Shared with you, each row compared whole, shows each share's provider, kind and destination, "Shared by @share-admin" and her own use, Company AI's "Your use: 3 requests today", and nothing of a cap, which is the owner's (`share.offered` carries none, so no notice of a reached limit is shown); the whole state read after the step holds the share's use as two rows, Ana's 3 and the day's 3, each on the database's today, and no other use row |
| `narrow_audience` | Bea signs in once, her row named `share-proof-bea`, the name her account claimed at `dir.test`, which `home.test` asks by her identifier at her sign-in, and is seated with the administrator in Traders (`thread`); the administrator narrows Company AI's share from everyone to Traders on its Shared by you row, whose save sends the audience the row showed (`expected_audience`) and needs no prompt, and the row then reads "Company AI, shared with Traders, 3 today, at most 3 a person a day"; the whole stored share is the one requested, to Traders; the whole answer of Ana's next claim of it is `not_offered`, her consent's row binding of it reads `not_offered`, and her vault no longer offers it |
| `revoke` | Ana's claim of Company Mail's share, held to the digest its request implies and its one field, is admitted; the administrator revokes it on its Shared by you row, which then reads "Company Mail, shared with everyone, revoked"; Ana's next claim's whole answer is `not_offered`; the whole stored share is the one requested, revoked, its entry used once; her vault reads "No one shares a key with you." |
| `deny_person` | first the control: Bea, in Traders, is offered Company AI's share, and a claim through it under the context her request holds, held to the digest its request implies and its one field, is admitted and counted, the whole state then holding Bea's 1 beside Ana's 3 and the day's 4; the administrator then denies Bea by her user id at the door on the Settings page (`door.deny`): Bea's whole stored row is the active one read just before the deny with the three columns a deny commits together (`Sanctum.Tenancy.Users`): denied, a denial time set, and her security generation one above; what she is offered is the refusal `denied`; the same claim under the same held context is refused `denied` and counts nothing, the use rows standing as they were; no share changes, since an audience is read at use; Shared by you reads Company AI's use as 4 today |
| `admin_focus` | the administrator's page, its topbar waited for until drawn, links to no athanor of Ana's (no path under her segment, no page naming her athanor as its `a`); a direct visit to Ana's vault lands elsewhere with "There is no athanor at <her segment>.", what a missing athanor's address says; Sanctum's focus and refocus of the administrator's session onto Ana's athanor (`Sanctum.Context.focus/2`, `refocus/2`) refuse `not_found` |

## Shown elsewhere

The steps that need an execution engine, a model or a runner are shown by
their owners' tests, which this proof does not run. Each test named here is
in the tree.

| Claim | Test file | Test | Owner |
|---|---|---|---|
| Real own/provided/shared attached requests reach only the admitted destination, and a redirect through a shared key is never followed | `apps/cyfr/test/integration/runtime/attached_fetch_test.exs` | "own and provided connections reach the pinned upstream without entering the runner"; "destination and egress refusals contact no upstream"; "a request through a grant of a shared key carries its owner's key to the source's host, a redirect is answered and never followed, and a request off the destination is refused with nothing counted" | `Opus.Host.AttachedFetch`, `Sanctum.Attach`, `Sanctum.Shares` |
| Reflected material, runner memory/logs/events/output and positive control | `apps/cyfr/test/integration/runtime/attached_fetch_test.exs`; `tests/locus-runtime-image/canary.py`; `apps/cyfr/test/integration/runtime/secret_audit_test.exs` | "reflected credentials are masked across frames and execution exits"; scenario `credential_canary` (real runner, scripted control plane, with its mandatory positive-control record); "an attached value is audited by field and destination without material" | `Prima.SecretMasker`, `Opus.Host.AttachedFetch`, `canary.py` |
| Real streamed Aqua turn through the administrator's share, its cap and its revoke | `apps/cyfr/test/integration/runtime/model_contract_test.exs` | "the administrator's share drives a streamed model turn without exposing its value"; "a share's cap and its revoke refuse the next model request" | `Sanctum.Shares`, `Aqua.Loop` |
| Bootstrap binding, the cap's reset and matching/lifetime decisions | `apps/cyfr/test/sanctum/consent/bootstrap_test.exs`; `apps/sanctum/test/sanctum/shares_test.exs`; `apps/cyfr/test/sanctum/consent/commit_test.exs` | "a newly provisioned athanor binds the administrator's share to everyone whose source fits, whatever its label, and never a member's share to everyone"; "two of the administrator's shares that fit bind the newest"; "a cap that is reached refuses with the next midnight, with nothing more counted or unsealed"; "matching and binding lifetimes are committed per edge without implicit disclosure" | `Sanctum.Consent.Bootstrap`, `Sanctum.Shares`, `Sanctum.Consent.Commit` |
| The administrator focuses and issues only in their own athanor | `apps/cyfr/test/sanctum/context_focus_test.exs`; `apps/sanctum/test/sanctum/issuance_test.exs` | "a platform administrator focuses no athanor but their own"; "a platform administrator issues only into their own athanor" | `Sanctum.Context`, `Sanctum.Issuance` |

## Declared coverage limit

The unchanged shipped model artifact → production
`Opus.Host.AttachedFetch` → local provider stand-in composition is
**uncovered**. The shipped artifacts hard-code provider HTTPS origins
(`BASE_URL` in `seed/entries/local/r/openai/2.0.0/src/src/openai.rs`
and in `openrouter.rs` beside it, the crate's other build);
`Opus.Host.Egress.pin/3` has a resolver option which no caller in the
host passes. The
existing suites found in `seed_model_catalysts_test.exs`,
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
