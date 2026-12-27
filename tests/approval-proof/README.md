# The approval proof

`run.sh` proves, on the browser harness (`tests/browser/`), that a
credential line a run raises shows the person a card in Prism that lets
her choose among two entries of one provider, the athanor's default
suggested and neither checked until she checks one, and that the home's
decisions on her answers hold: "This time only" admits the one call its
number binds and the run's next call asks again, "Always" lets the same
caller's next run through with its entry and another caller is asked
again, "Don't allow" refuses the call, a run naming one of her entries is
asked for that entry and a run naming none of her entries is refused at
admission (`connection_not_granted`), and a revoked entry's next use is
refused and its line asks again; and that an entry made with no label,
under a field name of her own, is offered alone to a shipped reagent's
need by its destination and used under the map from the need's field to
hers. The home is a `cyfr` release on a SQLite cell, `home.test`,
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
release's own path (`fixture.exs` `publish`). It declares no need of its
own and the two shipped reagents as dependencies, `r:local.openai` and
`r:local.openrouter`, and is the caller of the OpenAI reagent's runs: a
tincture's run names it by its publisher and name,
`tincture:local.approval-probe` (`Prima.Question.Caller`, as `Opus.Record`
records it). Nothing of it is compiled.

The harness runs no execution engine and no model, so `run.sh` starts no
runner and sends no request:

- **A run** is a root the fixture admits as the host admits one
  (`Sanctum.ExecutionStanding.capture/1`, `Arca.Execution.admit/3`), of a
  shipped reagent at its installed release, its caller the tincture or the
  person, origin interactive, so its questions are watched. The proof names
  each root by its execution id; a second call under the same root uses its
  execution and attempt. Its lease and deadline run an hour, past the
  proof's end.
- **An admission** is the root a run of the reagent stands on, built from
  its manifest with the entry the run names (`Opus.Admission.root/3`).
- **A line** is asked as the host's `Opus.Host.Question.decide/3` asks it,
  through `Sanctum.Questions.ask/4`: the request
  `Opus.Host.Question.credential/5` builds for the call's number, its
  summary and operation the line's text, its digest SHA-256 of the call's
  root, number and line, its `connection` the entry the run names. Its
  decision is read back as the run reads it (`Sanctum.Questions.wait/4`).
- **A use** is what a guarded call's attach decides for a request of a
  method to a URL: the entry the answer chose held to this use
  (`Sanctum.Attach.check/4`), then its value decided
  (`Sanctum.Attach.attach/5`), for the need the root's authority carries.
  The value is dropped inside the fixture. A use is not a dispatched
  request, and the record never calls it one.

The actual requests and runs are the named suite cases under
[Shown elsewhere](#shown-elsewhere).

`VAULT_PROOF_VIEWPORT` is `desktop` (1280×900, the default) or `720x720`;
every step runs at either, and the record names the one it ran at.

The release is built by hand, as `tests/release-boot/release.sh`'s
`release_build` builds it but without fetching dependencies
(`MIX_ENV=prod MIX_BUILD_PATH=_build/prod_release_boot
mix compile --warnings-as-errors && mix assets.deploy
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

**The screenshot.** The proof types a key in one place alone: the Vault
page create form's fields (`#vault-create-fields`, `FIELD=<key>` in
plain text), for OpenAI Work, OpenAI Home and My OpenRouter key. It holds a
flag from the moment it fills a key in until it has read, on the page, that
no field's value and none of the page's text holds any key it typed; a step
that made an entry holds only once each key is read gone. A run that fails
while the flag is set writes no screenshot, and its record's `screenshot`
names the flag and says the screenshot was withheld, with that marker. A
run that fails at any other moment keeps its screenshot. The
`destination_match` step also keeps the card it read as
`approval-proof-destination-match.png`, taken only while the flag is clear
and the page is read to hold no key, and its record names the file, or none
when it was not taken.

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
- every question of her athanor and every standing answer
  (`question_answers`).

The model changes at each step only by what that step did: an entry made, a
line asked, an answer given, an entry used, an entry revoked. So a change
made behind the browser to any of these, at any time, fails the next step,
whichever step that is. A step about one object says so in its row, and
passes only if the whole state matches as well.

Two things are outside the comparison, each because it carries no
authority a person decides:

- **The executions** the fixture admits. They are its stand-in for a
  running root, which the host would admit; a question is held to its run
  by the questions' own columns, which the comparison checks.
- **The entry rows** of the tincture and the shipped reagents. They are
  the installed releases a root and a question read, never a row the
  comparison checks.

The model takes only these values from the home, each the decision or
identity it names, never a read of what it is compared with:

- her user id and athanor, from her sign-in;
- each entry's id, as the Vault page lists it under its name;
- what each entry's request implies the owner stores (`requested`): the
  canonical text of the destination she sent and the binding digest over
  the entry's binding fields;
- each root's attempt, the release of the reagent it runs and its deadline,
  as the fixture's admission names them, and each question's ref, as the
  ask's own read of its row names it (`fixture.exs` `ask`);
- the database's time as the run starts (`clock`), and its time at the end
  of each `state` read: the window a stored time is held to.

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
| `vault_entries` | `name`, `provider_hint`, `kind`, `field_names`, `oauth_endpoints`, `oauth_scopes`, `attach_only`, `status`, `payload_rev` | `binding_digest`, `destination`: what her request implies (`requested`); `sealed_payload`: the value she typed, compared inside the fixture | `id`: the Vault page's; `athanor_id`: the sign-in's; `last_used_at`, `inserted_at`, `updated_at`: times |
| `vault_defaults` | `provider_hint` | | `id`: a default's own id; `athanor_id`: the sign-in's; `vault_entry_id`: the Vault page's; `inserted_at`, `updated_at`: times |
| `questions` | `execution_id`, `root_execution_id`, `ask_no`, `turn_id`, `step_id`, `share_id`, `visitor_id`, `line`, `title`, `summary`, `operation`, `masked`, `caller`, `state`, `none_reason` | `request_digest`: SHA-256 of the call's root, number and line | `ref`: the ask's; `athanor_id`, `user_id`, `decided_by`: the sign-in's; `attempt_id`, `reagent_ref`, `release_digest`: the admission's; `deadline`: the admission's, as an instant; `vault_entry_id`: the Vault page's; `standing_answer_id`: a standing answer of the same read; `opened_at`, `decided_at`: times |
| `question_answers` | `publisher`, `kind`, `name`, `line`, `caller`, `effect`, `share_id`, `until` | `declaration_digest`: SHA-256 of the line's text | `id`: a standing answer's own id; `athanor_id`, `user_id`: the sign-in's; `vault_entry_id`: the Vault page's; `question_ref`: the ask's; `answered_at`: a time |

The bounds:

- **An id** equals the one its source showed: the Vault page, her sign-in,
  the fixture's admission of the root, or the ask's read of its question.
- **A default's own id** is of the `vdf_` form. It names nothing a person
  acts on: a default is found by its athanor and provider, both compared.
- **A standing answer's own id** is of the `qan_` form, and the model names
  it by its row's identity (its reagent, line, caller and entry). A
  question a standing answer decided names it by the same, so the two are
  held to one row of the same read.
- **A time** is none where the model holds none (an entry never used, a
  question not decided). Otherwise it lies inside the run's window: from
  the database's time as the run starts to its time at the end of the read
  that returned it.

**The sealed payload** is derived. The proof passes the fixture the digest
of the payload document she typed for each entry (`Sanctum.Vault.Payload`'s
version 3, its one field, in canonical text). The fixture unseals the stored
payload as its owner does (`Sanctum.VaultReader`'s private
`unseal_material/2`: the same AAD, `Sanctum.Cipher.decrypt/3` and
`Sanctum.Vault.Payload.decode/1`), hashes the decoded document's canonical
text, and answers only the outcome. A payload replaced by another validly
sealed value fails as one that unseals to another value than she typed. A
payload that does not unseal fails with its own sentence, and so does no
payload where she typed one. Neither the material nor anything derived from
it leaves the fixture. The proof fails if a key, a digest of a key or a
typed payload's digest reaches an answer, the record or a question left
behind.

**Stored text, byte for byte.** An entry's destination and field names are
JSON text, compared as the text they are and never parsed first: their
owner reads them with the first of two duplicate members, and a parse here
would keep the last. The destination is compared with the canonical text of
the destination she sent (`Prima.Destination.canonical/1`), and the binding
digest with the digest `Sanctum.VaultReader.binding_digest/1` gives over
her request.

**Decisions.** Each answer is compared whole with the decision the step
expects:

- **An admission:** admitted with every credential need its ingress edge
  carries, each as the authority holds it (provider, fields, scopes, attach
  rule, disclosed or not), against the needs the shipped manifest declares,
  which `proof.mjs` states; or the refusal.
- **An ask:** the root it was asked under, the decision or the question that
  opened (its ref the row's), the row as the store holds it (line, state,
  caller, entry and share, decided by a standing answer or not), and the
  reagent its release is of.
- **A decision:** allowed with the entry it names, or denied.
- **A use:** the request as the proof sent it (root, call, method and URL)
  beside admitted with the field map its entry was read by and the attach
  rule, or the refusal.

**What she sees** is the card her page's system layer draws, read whole:
the question's ref, line and state; its headline sentence and the caller,
reagent, need and host it names; each entry it offers, in its order, with
whether it is checked, already allowed or suggested; that it does not say
none fits; its choices in their order and the caller's group's name, which
a card with no entry checked does not show, since it offers no allow until
one is; and the footer's "Don't allow". Every selector the proof reads from
it stands in one block of `proof.mjs` (`CARD`).

| Step | What holds |
|---|---|
| `account_choices` | her account, made at `dir.test`'s pages, sets `home.test` up through its setup link and signs her in; on the Vault page she makes "OpenAI Work", then "OpenAI Home", kind "API key", label "openai.com", each confirmed with her passkey, its tab closing itself; a root of `r:local.openai` naming no entry is admitted on its manifest's need; the tincture's run (root A) asks `credential api_key api.openai.com`, and the card on her page says "approval-probe wants openai to use api_key at api.openai.com.", offering OpenAI Home, then OpenAI Work, the openai.com default (the first she made), suggested, neither checked, so it offers no allow, "Don't allow" alone; she checks OpenAI Home, and the card offers "This time only", "For the next … minutes" and "Always" for approval-probe; at 390×667, 360×640 and 1280×800, with Details closed and open, all four answers are whole in the card and take a press before any scroll; she presses "This time only"; the call is allowed with OpenAI Home, and its use admits a GET to `https://api.openai.com/v1/models`, OPENAI_API_KEY read from its own field, by the Bearer rule, and refuses one to another host (`destination_mismatch`); the whole state is the two entries, each the one her request implies and holding what she typed, OpenAI Home used, the first the openai.com default, and the question, answered with no standing answer |
| `answer_scope` | root A's next call asks again, its card as root A's first opened, neither entry checked and no allow; she checks OpenAI Work, the card offers every choice, and she presses "Always"; the call is allowed with OpenAI Work and one standing answer stands, for the tincture, OpenAI Work, always; the tincture's next run (root B) is allowed OpenAI Work at once, its question decided by that answer, and no card opens on her page within five seconds; her own run (root C) is asked, the card saying "You want openai …", neither entry checked and no allow; she presses "Don't allow": the call is denied, and no standing answer is added |
| `named_entry` | a root naming "Personal", none of her entries, is refused `connection_not_granted`, and one naming OpenAI Home is admitted on the same need; the tincture's run naming OpenAI Home (root D) is asked, though OpenAI Work is allowed for it: its question opens naming OpenAI Home, and the card offers OpenAI Work, allowed and suggested, then OpenAI Home, checked as the card opens, the entry the run named; she presses "This time only"; the call is allowed with OpenAI Home |
| `revocation` | she revokes OpenAI Work on the Vault page, asked on the system layer's card and in no browser box, which says what the revoke took, the one reagent whose standing answer it no longer serves named after "Will ask again:"; root B's next use of OpenAI Work is refused (`entry_unavailable`, revoked); the tincture's next run (root E) is asked, the standing answer allowing nothing, and its card offers OpenAI Home alone, checked as the one entry offered; she presses "Don't allow": the call is denied; the whole state holds OpenAI Work revoked and its standing answer kept |
| `destination_match` | on the Vault page she makes "My OpenRouter key", kind "API key", no label, the one field `API key=<key>`, destination `openrouter.ai`, confirmed with her passkey, its tab closing itself; the whole state adds it, with no default; her own run of `r:local.openrouter` (root F) asks `credential api_key openrouter.ai`, and the card offers My OpenRouter key alone, checked as the one entry offered, no OpenAI entry fitting that destination; she presses "This time only"; the call is allowed with it, and its use admits a GET to `https://openrouter.ai/api/v1/models`, OPENROUTER_API_KEY read from her field "API key" (`Sanctum.VaultReader.field_map/2`), by the Bearer rule; the whole state is the model |

## Not covered

- **A configuration a publisher provides** for a dependency: no manifest
  declares one; `provides` is not a manifest key, and the manifest
  validator refuses it.
- **A lifetime other than this time and always, and a narrowing of a
  reagent's methods:** an answer lasts for one call or always, and a run's
  reach is its manifest's, which no person narrows; a call outside it is
  refused with no card, which `apps/cyfr/test/opus/host_egress_test.exs`
  shows under [Shown elsewhere](#shown-elsewhere).
- **A grant asked in Aqua's panel:** the panel's pane asks none; the card
  is drawn by the system layer on every screen, and this harness runs none
  of Aqua's turns.

## Shown elsewhere

The actual requests and runs are shown by their owners' tests, which this
proof does not run. Each test named here is in the tree.

| Claim | Test file | Test | Owner |
|---|---|---|---|
| A run's own entry reaches only the pinned upstream, its destination and egress refused before any request | `apps/cyfr/test/integration/runtime/attached_fetch_test.exs` | "an own connection reaches the pinned upstream without entering the runner"; "destination and egress refusals contact no upstream" | `Opus.Host.AttachedFetch`, `Sanctum.Attach` |
| A revoked entry asks its line again in a real run | `apps/cyfr/test/integration/runtime/attached_fetch_test.exs` | "a revoked entry asks its line again, and a run nobody watches stops there before an upstream request" | `Sanctum.Attach`, `Sanctum.Questions` |
| A real run's allow and deny reach its reagent | `apps/cyfr/test/integration/runtime/question_test.exs` | "the person's allow and deny reach the reagent, each on its own card" | `Opus.Host.Question` |
| Always covers the same caller's next run, another caller asks; a host outside the manifest is refused with no question | `apps/cyfr/test/opus/host_egress_test.exs` | "always covers the next run of the same caller unasked, and another caller's run asks"; "a host the edge does not declare is refused with no question" | `Opus.Host.Egress`, `Sanctum.Questions` |
| A card's entries are ranked by the need's provider label, an unlabelled one listed by its kind and destination; a dismissed card is a no, once | `apps/cyfr/test/sanctum/questions_test.exs` | "a card ranks its entries by the need's provider label first, and lists an unlabelled one of the need's kind and destination, which an answer may allow"; "a dismissed card is don't allow, once" | `Sanctum.Questions` |
| A run's connection names one of the person's own entries, any other refused at admission | `apps/cyfr/test/opus/provider_test.exs` | "a connection names one of the person's own vault entries: any other name is refused at admission, whatever entry they hold, and nothing runs" | `Opus.Admission` |
| External definitions cannot redirect material | `apps/cyfr/test/opus/tool_servers/provider_test.exs` | "an external definition cannot send an entry outside its destination" | `Opus.ToolServers.Provider` |

## Declared coverage limit

The unchanged shipped model artifact → production
`Opus.Host.AttachedFetch` → local provider stand-in composition is
**uncovered**. The shipped artifacts hard-code provider HTTPS origins
(`BASE_URL` in `seed/entries/local/r/openai/2.0.3/src/src/openai.rs` and
`openrouter.rs` beside it); `Opus.Host.Egress.pin/2` resolves through
`:inet` in a release, and through a scripted resolver in a test build
alone. The
existing suites found in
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
Locus beside it, and a server of the run's own at `https://api.openai.com`
(`world-v2.mjs`), which says which key it was called with. `proof-v2.mjs` runs on
this machine and signs people in by their accounts' own keys. A person starts
the shipped reagent `r:local.openai` (`runs-v2.mjs`), Locus runs it, and what it
asks for raises the card. Nothing is asked in a run's place, and none of the
home's rows is read: what was allowed is told by what the world outside was sent.

A card names one credential, the one that would be used, and says which others
would fit. Its person answers it by `allow_once`, `allow_always` or `deny`, and
says which comes first with `vault.update`.

| Step | What holds |
|---|---|
| `credentials` | four keys are stored, three of which may be sent where the reagent sends one |
| `asked` | the run waits at a `line` card that names the reagent, the address, the first of the keys that fit and, under "Not used, and would fit", the other two; nothing was sent |
| `others` | another person here is refused the card as they are one that never was, and a verdict it does not offer is refused |
| `allow_once` | the key it named is sent once, no standing answer is left, and the card takes no second answer |
| `deny` | the next run asks anew, and sends nothing |
| `default` | the key made first with `vault.update` is the one the next card names, and the one that is sent |
| `allow_always` | the standing answer names the reagent, the key and the address; later runs ask nobody and send that key, though another comes first by then |
| `forget` | taken back, the next run asks again |
| `revoke` | a key that is ended takes its standing answers along; one that is ended while its card waits is not sent when the card is allowed, and no other is in its place |

The stand-in says each key back in its answer. No key is in any card, list or
run's output, and none is in a log of the home or its Locus.
