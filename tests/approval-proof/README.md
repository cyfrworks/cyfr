# The approval proof

`run.sh` proves, on the browser harness (`tests/browser/`), that approving a
tincture in Prism shows a dependency's provided configuration with no key
question, lets the person choose an entry per edge among two of one
provider, commits each binding with its own lifetime, and that the home's
decisions on those bindings hold: a `once` binding admits one root, an
`until` binding stops at its instant, a GET-only grant holds GET alone, a
grant opened for a named account binds it, and a revoked entry's next use
is refused; and that an entry made with no label, under a field name of the
person's own, is offered alone to a shipped reagent's need by its
destination and bound under the map from the need's field to hers. The home is a `cyfr` release on a SQLite cell, `home.test`,
behind the harness's HTTPS front (`browser_home`), beside the account
service `dir.test`, the cyfr.run stand-in (`tests/registry-stand-in/`),
which serves this tree's account pages; `home.test` reads accounts there
through the identity proof's front (`tests/identity-proof/front.sh`
`identity_standin`, and `cells.sh`). One person makes her account at the
account service's pages, the passkey Chromium's virtual
authenticator makes (`tests/browser/account.mjs`), and sets `home.test` up
by signing in with it through its setup link; `run.sh` then reads the
session her browser holds from its cookie (`browser_session` in
`tests/browser/harness.sh`), so the fixture acts under it. `proof.mjs`
drives her in Chromium's full build, every entry she makes confirmed with
her passkey at the account pages, in the tab the system layer opens, as
`tests/share-proof/` confirms its administrator's. It asks
`run.sh` for the home's part of a step through its output directory
(`ask-N.json`, answered `answer-N.json`), and `fixture.exs` answers it by
calling the real paths and returning bounded facts. A question longer than
its arguments is read by the fixture from its own file, by path, so none of
it rides a command line.

The tincture is `approval-probe`, which `proof.mjs` describes and
`run.sh` writes into the run's scratch directory and installs through the
release's own path (`fixture.exs` `publish`, as `tests/grant-proof/`
installs its tincture). It declares one need of its own, `openai`
(`api_key:openai.com`, attached as `Authorization: Bearer {value}` for
`api.openai.com`, a host its own network ask names, GET and POST, as the
registry requires), and two shipped reagents as dependencies:
`r:local.openai` (the same provider, its network ask GET and POST) and
`r:local.openrouter`, whose need the tincture's `provides` block fills
(`openrouter.ai`, GET and POST, `/api/v1/`, one public value). Nothing of it
is compiled.

The harness runs no execution engine and no model, so `run.sh` never starts
a run, sends no request and runs no turn:

- **An admission** is the loader's answer for a run of the tincture under her
  context (`Opus.authority_for/3`'s path).
- **A use** is the decision of the path an attached request takes
  (`Sanctum.Attach.resolve/5`), for a request of a method to a URL, under a
  root execution id the proof names and for which no execution exists. The
  material it resolves is dropped inside the fixture. A use is not a
  dispatched request, and the record never calls it one.
- **The named-account prompt** is the one Aqua's panel's thread pane opens when
  a launch names an account its tincture does not bind. Only a turn ends that
  way, so the fixture stands in for the loop. It first reads the real
  resolution of the account (`Sanctum.Consent.Accounts.resolve/4`), which
  must answer `connection_not_granted`, the answer a turn ends on. On a
  thread of hers (made by the `thread` operation's `create`), it writes her
  line, the row a send of hers leaves (her id as author, sent by the person,
  the text), through `Aqua.Tape.append/3`, which shows it in the pane as a
  send's row is shown; a send writes that row through `Aqua.Tape.accept/3`
  with the turn it opens, and the fixture writes the row alone. It then
  announces on the thread exactly what `Aqua.Loop.end_for_account/2`
  announces: `:consent_required` with the tincture, her id, the account and
  its need (none, since the tincture declares one), and the id of that line
  as the message of the turn that asked (`Aqua.Tape.announce/4`). No turn exists,
  before or after, and the state shows none.

The actual requests, turns and scheduled or webhook execution are the
named suite cases under [Shown elsewhere](#shown-elsewhere).

`VAULT_PROOF_VIEWPORT` is `desktop` (1280×900, the default) or `720x720`;
every step runs at either, and the record names the one it ran at.

The release is built by hand, as `tests/release-boot/release.sh`'s
`release_build` builds it but without fetching dependencies
(`MIX_ENV=prod MIX_BUILD_PATH=_build/prod_release_boot_sqlite
CYFR_DATABASE=sqlite mix compile --warnings-as-errors && mix assets.deploy
&& mix release cyfr --overwrite`), and the proof runs with
`RELEASE_BOOT_SKIP_BUILD=1`. It writes `approval-proof.json` and
`approval-proof.md` into `PROOF_OUT`. A failed run also leaves
`approval-proof-frames.json`, the page's last socket frames, and
`approval-proof.png`, the page, unless the page could then show a key she
typed. Frames, records, progress lines and error output pass through the
harness's one redaction (`redact` in `tests/browser/lib.mjs`), which
replaces every known secret with its fixed marker, `[secret]`: the
session cookie, each typed key, its SHA-256 value, each typed-payload digest,
and any page tokens already collected. Text is redacted before truncation.
Comparisons and material detection use the original values in memory, so
redacting failure evidence does not change the failed decision or exit.
Confirmation text stays complete through detection; a raw length bound
could split a known secret into an unrecognizable fragment.
`run.sh` removes every question and answer
on every exit, a kept or outside `PROOF_OUT` included, since a `state`
question carries digests of the keys she typed.

**The screenshot.** The proof types a key in two places alone: the
credential prompt's value field that "Paste your <provider> API key"
opens (`#system-layer-secret`, a password field), for OpenAI Work; and the
Vault page create form's fields (`textarea[name="fields"]`, `FIELD=<key>` in
plain text), for OpenAI Home and My OpenRouter key. It holds a flag from
the moment it fills a key in until it has read, on the page, that no field's
value and none of the page's text holds any key it typed; a step that made an entry
holds only once each key is read gone. A run that fails while the flag is
set writes no screenshot, and its record's `screenshot` names the flag and
says the screenshot was withheld, with that marker. A run that fails
at any other moment keeps its screenshot. The `destination_match` step also
keeps the grant sheet it read as `approval-proof-destination-match.png`,
taken only while the flag is clear and the page is read to hold no key, and
its record names the file, or none when it was not taken.

## Steps

Each step is one row; the proof fails when a row does not hold, and stops at
the first row a later one rests on.

After every step the proof compares the whole of what this README names, as
the home holds it, with its own model of it. This is one equality after the
same canonical ordering on both sides: members by name. A list keeps its
order on both sides, so an item in another place fails, except where its
owner defines it as a set; those lists are named in one list in `proof.mjs`
(`SETS`) with the reason, and their items are ordered by their own canonical
text on both sides. They are the state's tables: `state` reads each with no
order, and SQL answers a table's rows in none. The home's side is one read
(`fixture.exs` `state`), which picks no row out of a set:

- every row of her athanor's vault entries (tombstoned ones too) and of its
  per-provider defaults;
- every profile of `t:local.approval-probe` in her athanor, every
  consent of those profiles and every binding row of those consents;
- every turn and every execution of her athanor, of which there are none at
  any step.

The model changes at each step only by what that step did: an entry made, a
grant committed, a use decided, an entry revoked. So a change made behind
the browser to any of these, at any time, fails the next step, whichever
step that is. A step about one object says so in its row, and passes only if
the whole state matches as well.

Two things are outside the comparison, each because it carries no
authority:

- **The thread** the announcement goes to. It holds her one line, which
  opens no turn, and no turn of it exists, which the state's turns and
  executions show.
- **The entry rows** of the tincture and the shipped reagents. They are
  the installed request the derivations read, never a row the comparison
  checks.

The OpenRouter reagent's own profile is not of the tincture, so it is
outside the comparison too. The `destination_match` step reads it from the same `state`
read, which answers beside the state each profile of a source the question
names (`heads`) with its head: the head's revision and how it was granted,
its binding rows' binding fields, and the vault its source node's ingress
edge carries as the owner's parser reads the head's blob. The step compares
that whole with what it expects before and after her grant.

The model takes only these values from the home, each the decision or
identity it names, never a read of what it is compared with:

- her user id and athanor, from her sign-in;
- each entry's id, as the Vault page lists it under its name;
- the profile and consent the loader roots the tincture on after each commit
  (`fixture.exs` `admit`);
- what each entry's request implies the owner stores (`requested`): the
  canonical text of the destination she sent, its map as a binding carries
  it, and the binding digest over the entry's binding fields;
- what a commit of her decisions writes on the consent row (`derived`): the
  policy blob, its digest, the activation and the shape and commit digests,
  and the source node's edges and activation digest, built by the owner's
  own builders over the installed entries from her decisions alone;
- the database's time as the run starts (`clock`), and its time at the end
  of each `state` read: the window a stored time is held to;
- the until the preview row showed her when she chose five minutes.

**Every field, classified.** Each field of the named state is in one of
three classes, declared in one table in `proof.mjs` (`FIELDS`), which this
section mirrors:

- **exact:** compared exactly with the model;
- **derived:** compared with a value derived independently of the row,
  which the model holds;
- **bound:** a clock or server-minted value, held to its stated bound.

A field the table does not name fails the step as unclassified, and a named
field a row lacks fails it as missing, so a new column cannot slip in
unchecked. Turns and executions are none at every step, so any row of
either fails whole, and their columns need no class.

| Table | Exact | Derived | Bound |
|---|---|---|---|
| `vault_entries` | `name`, `provider_hint`, `kind`, `field_names`, `oauth_endpoints`, `oauth_scopes`, `attach_only`, `status`, `payload_rev` | `binding_digest`, `destination`: what her request implies (`requested`); `sealed_payload`: the value she typed, compared inside the fixture | `id`: the Vault page's; `athanor_id`: the sign-in's; `last_used_at`, `inserted_at`, `updated_at`: times |
| `vault_defaults` | `provider_hint` | | `id`: a default's own id; `athanor_id`: the sign-in's; `vault_entry_id`: the Vault page's; `inserted_at`, `updated_at`: times |
| `profiles` | `source_ref`, `kind`, `label`, `status` | | `id`, `head_consent_id`: the admission's; `athanor_id`: the sign-in's; `inserted_at`, `updated_at`: times |
| `consents` | `revision`, `scope`, `pinned_version`, `invoke_mode`, `granted_via` | `shape_digest`, `commit_digest`, `blob_digest`, `resolved_policy`, `activation`: what a commit of her decisions writes (`derived`) | `id`, `profile_id`: the admission's; `athanor_id`, `granted_by`: the sign-in's; `granted_at`: a time |
| `consent_vault_refs` | `binding_key`, `share_id`, `via_label`, `lifetime_kind`, `consumed_by_root` | `binding_digest`: `requested`; `expires_at`: the until the preview showed her | `consent_id`: the admission's; `athanor_id`: the sign-in's; `vault_entry_id`: the Vault page's |

The bounds:

- **An id** equals the one its source showed: the Vault page, her sign-in,
  or the loader's admission after the commit that wrote it.
- **A default's own id** is of the `vdf_` form. It names nothing a person
  acts on: a default is found by its athanor and provider, both compared.
- **A time** is none where the model holds none (an entry never used).
  Otherwise it lies inside the run's window: from the database's time as the
  run starts to its time at the end of the read that returned it.

**The until.** A five-minute binding's `expires_at` is compared, as an
instant, with the until the preview row showed her, never with the stored
row. That until is in turn held to the moment she chose it: less five
minutes, it lies between the database's time just before her click, cut to
its second as the sheet cuts it, and its time just after.

**The sealed payload** is derived. The proof passes the fixture the digest
of the payload document she typed for each entry (`Sanctum.Vault.Payload`'s
version 3, its one field, in canonical text). The fixture unseals the stored
payload as its owner does (`Sanctum.VaultReader`'s private
`unseal_material/2`: the same AAD, `Sanctum.Cipher.decrypt/2` and
`Sanctum.Vault.Payload.decode/1`), hashes the decoded document's canonical
text, and answers only the outcome. A payload replaced by another validly
sealed value fails as one that unseals to another value than she typed. A
payload that does not unseal fails with its own sentence, and so does no
payload where she typed one. Neither the material nor anything derived from
it leaves the fixture. The proof fails if a key, a digest of a key or a
typed payload's digest reaches an answer, the record or a question left
behind.

**Stored text, byte for byte.** A stored JSON text (an entry's destination
and field names, a consent's policy blob and activation) is compared as the
text it is, and never parsed first: its owner reads it with the first of two
duplicate members, and a parse here would keep the last.

- **An entry's destination** is compared with the canonical text of the
  destination she sent (`Prima.Destination.canonical/1`), and its binding
  digest with the digest `Sanctum.VaultReader.binding_digest/1` gives over
  her request.
- **A consent's policy blob, its digest, its activation and its shape and
  commit digests** are compared with what a commit of her decisions writes,
  built by the owner's own public builders as `Sanctum.Consent.Commit`
  builds them, never read back from a consent:
  `Sanctum.Consent.BlobBuilder.build/5` over the installed closure, each
  binding through `vault_resource/1` from the entry's id, her request for it,
  the automatic map of the need over the field she typed
  (`Sanctum.Consent.Plan.field_map/2`, since her decisions name no map),
  the need's scopes and its attach rule, the provided edge through
  `provided/3`, her narrowing, then `encode/1`; `Prima.JCS` for the blob's
  digest and the activation's text; `Sanctum.Consent.ShapeDerivation` and
  `Sanctum.Consent.ShapeDigest`; and `Sanctum.Consent.CommitDigest` over her
  decisions, lifetimes included, with nothing removed, as the sheet showed.
  The loader checks the blob only against the digest in the same row, so a
  widened blob stored with its own digest would otherwise be admitted.

**Decisions.** Each answer is compared whole with the decision the step
expects:

- **The admission:** whether it admitted, exact; its profile and consent,
  the ids the model takes; the source node, its activation digest and every
  edge the loaded authority holds for it, derived: the blob a commit of her
  decisions writes, read by the owner's parser (`Prima.Authority.Blob`).
- **The uses:** as many answers as uses asked, in the order asked, each
  naming the request it decides as the proof sent it (the edge, need or
  account, root, method and URL) beside its decision, exact. An answer
  moved to another request, or two answers exchanged, fails.
- **The announcement:** the resolution and that it was announced, exact.
- **The offer after the grant:** the pane's bar says "The account is
  granted — send that message again, as a new turn?" with the controls
  "Re-send" and "Dismiss", in that order, exact; the flash says "Granted —
  re-send to continue."; the ended-turn sentence, "Granted. The turn that
  asked has ended — send your message again to run it.", which the pane
  shows when the turn left no line to offer, is not shown. The offer is
  left as it is, so no turn starts.
- **The account:** the entry the account resolves to and its stored name,
  exact.

**What she sees** is read from the pages as whole objects: each need's
offered entries, in the order the vault lists them (by name), and which is
pressed; the controls it offers; each previewed credential row's binding,
entry and lifetime, the lifetimes compared by each row's own binding key
over every row shown, never by their place; the OpenAI reagent's network
row; and what the grant removes, which is nothing at
every commit.

| Step | What holds |
|---|---|
| `provided_preview` | her account, made at `dir.test`'s pages, sets `home.test` up through its setup link and signs her in; her first grant of the tincture, opened from its Compendium row, shows the OpenRouter reagent's need as the publisher's configuration, "Provided by local", naming its destination (`https://openrouter.ai`, GET and POST, `/api/v1/`), with no entry offered, no "Change", no "Paste your … API key", no account to add and no credential prompt; she grants it with nothing else bound; the loader admits the root, whole, its OpenRouter edge carrying exactly the provided configuration (the destination over https, the value, OpenRouter's attach rule); the use path admits the provided value for a request inside that destination and refuses one outside it (`destination_mismatch`), sending nothing; the whole state is her profile and its revision 1, with no binding row and no entry |
| `account_choices` | in a grant she makes "OpenAI Work" through "Paste your openai.com API key" on the tincture's own need, the key typed in the credential prompt and confirmed with her passkey; on the Vault page she makes "OpenAI Home" through the form, kind "API key" and label "openai.com", confirmed the same way; each confirmation's tab closes itself; reopened, the grant presses OpenAI Work, the openai.com default, on both OpenAI needs with "Change" beside each; she changes the OpenAI dependency's edge to OpenAI Home; the preview names OpenAI Work for the tincture's own calls and OpenAI Home for the OpenAI edge, beside the OpenRouter edge's provided row, each until revoked, and removes nothing; the whole state is the two entries, each the one her request implies and holding what she typed, the first the openai.com default, and revision 2 with its two binding rows |
| `commit_bindings` | the re-grant opens on the head's bindings, each until revoked; she makes the OpenAI edge "Once (one run)" and the tincture's own calls "5 minutes", whose until the preview shows five minutes from her click, and presses "GET only" on the OpenAI reagent's network row, which then gives GET and not POST; revision 3 holds the two bindings, until that instant and once, its blob the narrowed grant |
| `lifetime_decisions` | the use path admits the tincture's own calls, the five-minute binding, for root A, admits the once binding for root A and again for root A, and refuses it for root B (`grant_expired`); the once row is then consumed by root A and each entry used; after a real wait, bounded at 330 s, until the database's time is past the until, the five-minute binding is refused for root A (`grant_expired`) and the once binding, which no clock ends, still admitted for root A; the loaded OpenAI edge grants GET alone; nothing is sent |
| `named_prompt` | on a thread of hers, opened in Aqua's panel on the desktop, her line "Draft the weekly summary from my Personal account." stands in the pane as a send of hers leaves it, and the fixture announces the setup a launch naming the account "Personal" ends on, for the turn of that line; the grant prompt opens on the tincture's own calls with a "Personal" row of that fixed name, both OpenAI entries offered and none pressed; the default binding, whose until passed, opens with no lifetime pressed, the used once binding stays once with "Grant once again" not pressed, and the OpenAI reagent's network row opens on the head's narrowing, GET given and POST not, "GET only" pressed; she binds OpenAI Home as "Personal" and grants the default OpenAI Work until revoked, and narrows nothing herself; the pane then offers her line again as a new turn: "The account is granted — send that message again, as a new turn?" with "Re-send" and "Dismiss", the flash "Granted — re-send to continue.", and not "Granted. The turn that asked has ended — send your message again to run it."; revision 4 holds the default until revoked, the account beside it and the once binding still consumed by root A, its blob still GET only on the OpenAI edge; "Personal" now resolves to OpenAI Home; no turn and no execution exists |
| `revocation` | she revokes OpenAI Work on the Vault page, which says one profile loses access at its next run; the loader still admits the root, whole; the next use of the tincture's own calls is refused (`entry_unavailable`, revoked) and the "Personal" account beside it is still admitted; the whole state holds OpenAI Work revoked |
| `destination_match` | on the Vault page she makes "My OpenRouter key", kind "API key", no label, the one field `API key=<key>`, destination `openrouter.ai`, confirmed with her passkey, its tab closing itself; the whole state adds it, with no default; the seeded OpenRouter reagent's one profile is the owner's default, its head the bootstrap's revision 1 (`granted_via` `bootstrap`) binding nothing; its grant, opened from its Compendium row, is titled "Review this reagent's grant" on the grant sheet, offers My OpenRouter key alone, pressed, with no "Change", reads "You already have an entry for openrouter.ai: My OpenRouter key" and "OPENROUTER_API_KEY comes from API key", asks no map question, and previews one credential row binding it until revoked with "Fields: OPENROUTER_API_KEY from API key", removing nothing; she grants it; the profile's head is then revision 2, granted interactively, its one binding row the entry, standing, at the digest her request implies, and its ingress vault the entry over that destination, by OpenRouter's attach rule, with the projection `{"fields": {"OPENROUTER_API_KEY": "API key"}, "scopes": []}`; the whole state is the model |

## Shown elsewhere

The actual requests, turns and scheduled or webhook execution are shown by
their owners' tests, which this proof does not run. Each test named here is
in the tree.

| Claim | Test file | Test | Owner |
|---|---|---|---|
| Real own/provided attached requests reach only the admitted destination | `apps/cyfr/test/integration/runtime/attached_fetch_test.exs` | "own and provided connections reach the pinned upstream without entering the runner"; "destination and egress refusals contact no upstream" | `Opus.Host.AttachedFetch`, `Sanctum.Attach` |
| Named account reaches an actually executed child | `apps/cyfr/test/integration/runtime/formula_handler_test.exs` | "a real reagent runs two named-account children with distinct upstream credentials" | `Sanctum.Attach` |
| With no line of the turn that asked to offer, the pane says the turn ended | `apps/cyfr/test/prism_web/live/thread_pane_live_test.exs` | "with no message of the turn that asked to offer, the pane cuts nothing and says so" | `PrismWeb.ThreadPaneLive` |
| A new grant cannot widen the live turn | `apps/cyfr/test/aqua/loop/loop_test.exs` | "a named-account grant leaves the running turn pinned and only a new turn uses it" | `Aqua.Loop` |
| Once, expiry, scheduled/webhook fire and revocation at use | `apps/cyfr/test/integration/runtime/attached_fetch_test.exs`; `apps/cyfr/test/opus/schedules/scheduler_test.exs`; `apps/cyfr/test/integration/webhook_flow_test.exs` | "once expiry and revocation refuse subsequent roots before an upstream request"; "a scheduled attached request succeeds before expiry and is refused after it"; "a webhook attached request succeeds before expiry and is refused after it" | `Sanctum.Attach` |
| External definitions cannot redirect material; disclosed stdio is explicit | `apps/cyfr/test/emissary/external/provider_test.exs`; `apps/cyfr/test/emissary/external/backends_test.exs` | "an external definition cannot send an entry outside its destination"; "stdio refuses an attach-only entry before starting a backend" | `Emissary.External.Provider`, `Emissary.External.Backends` |

The attached-request cases show the POST a GET-only grant refuses; this proof shows the committed
grant and the loaded edge alone.

## Declared coverage limit

The unchanged shipped model artifact → production
`Opus.Host.AttachedFetch` → local provider stand-in composition is
**uncovered**. The shipped artifacts hard-code provider HTTPS origins
(`BASE_URL` in `seed/entries/local/r/openai/2.0.0/src/src/openai.rs` and
`openrouter.rs` beside it); `Opus.Host.Egress.pin/3` has a resolver option
which no caller in the host passes. The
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
