// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The share proof, run in the official Playwright image by run.sh
// against `cyfr` releases behind the harness's HTTPS front (README.md):
// home.test and the directory dir.test, whose account pages hold the
// administrator's passkey (../browser/account.mjs). The platform
// administrator, in Chromium, makes their account there and sets home.test
// up by signing in with it, then makes two keys on the Vault page
// and shares each with everyone through the system layer's sharing sheet;
// Ana, a member who signs in after, is offered them in her vault, and the
// credential line her run of the model reagent raises offers her the model
// key's share on a card; Bea signs in once and is denied. Each step is one
// row of the record; the proof fails when a row does not hold, and stops at
// the first row a later one rests on.
//
//   share_key        the administrator's account made at dir.test's pages
//                    sets home.test up; Company AI (openai.com, a person
//                    cap of 3) and Company
//                    Mail are made on the Vault page, each key typed in its
//                    form alone and its credential_entry confirmation proven
//                    with the administrator's passkey; each is shared with
//                    everyone through the sharing sheet, which opens with
//                    its caps empty and says what they mean, its
//                    credential_sharing confirmation proven with the
//                    passkey; Shared by you reads both
//   first_sign_in    Ana's first sign-in provisions her athanor and offers
//                    her both shares; the root of the openai reagent is
//                    admitted with no run started, its need the manifest's;
//                    her run asks its credential line, a card on her page
//                    offers Company AI's share alone, she answers "Always",
//                    a claim through the share is admitted and counted, and
//                    her vault's Shared with you offers both, by the
//                    administrator's name, and shows no material
//   claim_cap        two more claims through the share are admitted and the
//                    next is refused with its reset at the database's next
//                    UTC midnight; her vault's Shared with you, compared
//                    whole, shows the owner and her use today, 3, and no
//                    cap, which is the owner's
//   narrow_audience  the administrator narrows Company AI's share to a thread
//                    holding Bea on Shared by you, which sends the audience
//                    the row showed as expected: Ana's claim is refused, her
//                    vault drops it, and her next run's line is
//                    asked again on a card offering no entry, which she
//                    does not allow
//   revoke           Company Mail's share, claimed by Ana just before, is
//                    revoked on Shared by you: her next claim is refused,
//                    and her vault offers nothing
//   deny_person      Bea, in Traders, is offered Company AI's share and a
//                    claim through it is admitted and counted; denied at the
//                    door on Settings' People page, she is offered nothing, the
//                    same claim is refused and counts nothing, and nothing of
//                    a share changes
//   admin_focus      no link on the administrator's page leads into Ana's
//                    athanor, a direct visit is refused, and Sanctum's focus
//                    decision refuses it
//
// The home's part of a step — signing a person in, a line asked, a claim, a
// read of what is committed — is run.sh's, asked for through OUT_DIR (`ask-N.json`,
// answered `answer-N.json`) and done by fixture.exs, which returns bounded
// facts and never material.
//
// Usage: node proof.mjs HOMES_FILE OUT_DIR VIEWPORT

import { createHash, randomBytes } from "node:crypto";
import { mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { confirmInTab, createAccount, passkeys, POPUPS_BLOCKED, sessionCookie, setUp } from "../browser/account.mjs";
import { ask as askRunSh, homeOf, launchBrowser, readHomes, routedNamed, startProxy } from "../browser/lib.mjs";

const [homesFile, outDir, viewportName] = process.argv.slice(2);
if (!homesFile || !outDir || !viewportName) {
  console.error("usage: node proof.mjs HOMES_FILE OUT_DIR VIEWPORT");
  process.exit(64);
}

// VAULT_PROOF_VIEWPORT, as run.sh validated it.
const VIEWPORTS = { desktop: { width: 1280, height: 900 }, "720x720": { width: 720, height: 720 } };
const viewport = VIEWPORTS[viewportName];
if (!viewport) {
  console.error(`the viewport is desktop or 720x720, not ${viewportName}`);
  process.exit(64);
}
mkdirSync(outDir, { recursive: true });

const STEPS = ["share_key", "first_sign_in", "claim_cap", "narrow_audience", "revoke", "deny_person", "admin_focus"];
const { homes, routed } = readHomes(homesFile);
const HOME = homeOf(homes, "home.test");
const DIR = routedNamed(routed, "dir");
const base = HOME.origin;
// The administrator's passkeys, held by the proof as their platform keeps
// them, and their recovery code, which no record holds.
const adminKeys = passkeys();
const codes = [];
let adminSegment = null;
const layer = "#system-layer-dialog";
// The shared thread the narrowing names: a word no line of a card holds.
const TRADERS = `Traders-${"a".repeat(82)}`;
const rows = [];
const record = { viewport: { name: viewportName, ...viewport } };

// The keys are this run's own, typed in the Vault page's form and nowhere
// else; no page, answer or record may hold either.
const AI = {
  name: "Company AI",
  provider: "openai.com",
  hosts: "api.openai.com",
  methods: "POST GET",
  paths: "/v1/responses /v1/models",
  person_daily: "3",
  key: `sk-company-ai-${randomBytes(12).toString("hex")}`,
  url: "https://api.openai.com/v1/responses",
  method: "POST",
};
const MAIL = {
  name: "Company Mail",
  provider: "mail.example",
  hosts: "api.mail.example",
  methods: "POST",
  paths: "/v1/send",
  person_daily: "",
  key: `mail-key-${randomBytes(12).toString("hex")}`,
  url: "https://api.mail.example/v1/send",
  method: "POST",
};
const KEYS = [AI.key, MAIL.key];
const sha256 = (text) => createHash("sha256").update(text).digest("hex");
// The digest of the payload document an entry's form typed, as its owner
// encodes one (`Sanctum.Vault.Payload`: version 3, the one field, no
// token bundle) in its canonical text; the fixture compares the stored
// payload with it. Neither it nor a digest of a key may reach a page, an
// answer or the record.
const typedDigest = (spec) => sha256(JSON.stringify(canonical({ v: 3, fields: { [FIELD]: spec.key } })));
// The field the key is typed under in the Vault page's form.
const FIELD = "API_KEY";
// The one credential need of the shipped model reagent r:local.openai, as
// its manifest declares it (seed/entries/local/r/openai/*/cyfr-manifest.json)
// and an edge carries it (`Prima.Authority.Blob.Edge`), and the line a
// request through it raises (`Prima.Question.Line`).
const BEARER = { in: "header", name: "Authorization", template: "Bearer {value}" };
const OPENAI_NEED = { provider: "openai.com", fields: ["OPENAI_API_KEY"], scopes: [], attach: BEARER, disclose: false };
const NEED = "api_key";
const HOST = "api.openai.com";
const LINE = `credential ${NEED} ${HOST}`;
// The need a claim of Company Mail's share is held to: no shipped
// reagent's need calls its destination, so the proof states one, its
// provider and its one field.
const MAIL_NEED = { provider: "mail.example", fields: [FIELD], scopes: [], attach: BEARER };

// The line card the system layer draws on every screen of its recipient,
// one selector each, so a name its markup changes is one edit here.
const CARD = {
  layer: "#system-layer",
  card: 'section[data-test="question"]',
  headline: '[data-test="question-headline"]',
  caller: 'em[data-test="question-caller"]',
  reagent: 'strong[data-test="question-reagent-name"]',
  need: '[data-test="question-need"]',
  host: '[data-test="question-host"]',
  entries: '[data-test="question-entries"][role="radiogroup"]',
  entry: 'button[data-test="question-entry"][role="radio"]',
  noEntries: '[data-test="question-no-entries"]',
  choices: '[data-test="question-choices"]',
  choice: 'button[data-test="question-choice"]',
  always: 'button[data-test="question-choice"][data-choice="allow_always_this_caller"]',
  callerRow: '[data-test="question-caller-row"]',
  dismiss: 'button[data-test="prompt-dismiss"]',
};
// The name the administrator's account holds, chosen at the account
// pages, and as others read it once the administrator has finished it on
// the Settings page.
const ADMIN_NAME = "share-admin";
const OWNER = `@${ADMIN_NAME}`;
// What the sharing sheet says of its caps, and to the platform administrator
// of a share to everyone once it is chosen: with no cap, and with one.
const CAPS_MEANING = "An empty cap is no limit. 0 admits no use. A number is the most requests that day; " +
  "a day ends at midnight UTC.";
const NEWCOMERS = "You administer this CYFR, so a key you share with everyone is also what each new person's " +
  "Aqua uses when it fits";
const UNCAPPED = "Shared with everyone and no cap, anyone on this CYFR may use it without limit. " + NEWCOMERS +
  ", with no limit unless you set one.";
const CAPPED = NEWCOMERS + ".";

// ---------------------------------------------------------------------------
// Whole objects
// ---------------------------------------------------------------------------
//
// A claim about something the home committed compares the whole committed
// object with the whole object the proof expects, as one equality, after
// the same canonical ordering on both sides: object members by name, and
// the items of every list by their own canonical text, so a list is read
// as the set the grammar makes it.

function canonical(value) {
  if (Array.isArray(value)) {
    return value.map(canonical).map((item) => [JSON.stringify(item), item])
      .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)).map(([, item]) => item);
  }
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.keys(value).sort().map((key) => [key, canonical(value[key])]));
  }
  return value;
}

const same = (stored, expected) => JSON.stringify(canonical(stored)) === JSON.stringify(canonical(expected));

// Both sides of a whole-object comparison, for the record of a row.
const compared = (stored, expected) => ({ stored: canonical(stored), expected: canonical(expected) });

// The destination an entry's form requested: every field it typed, as
// the destination grammar names them (`hosts`, `scheme`, `port`,
// `methods`, `paths`). A port left blank is no port.
function requestedDestination(spec) {
  const words = (text) => text.split(/\s+/).filter(Boolean);
  return { hosts: words(spec.hosts), scheme: "https", methods: words(spec.methods), paths: words(spec.paths) };
}

// ---------------------------------------------------------------------------
// Every field, classified
// ---------------------------------------------------------------------------
//
// No field of the named state is left out of the comparison. Each is in one
// of three classes, declared in the one table below, which the README
// mirrors:
//
//   exact    compared exactly with the model;
//   derived  compared with a value derived independently of the row, which
//            the model holds: what a form's request implies the owner stores
//            (`requested_digest`), or what the proof computes itself (a
//            standing answer's declaration digest, from its line);
//   bound    a clock or server-minted value, held to the bound the table
//            states.
//
// Before the one comparison every field goes through its class: an exact
// or derived field stays as stored, and a bound field becomes what the
// model holds when the bound holds. A field the table does not name
// becomes `{unclassified: true}` and a named field a row lacks
// `{missing: true}`; the model never holds either, so either fails the
// step, and the step's record names the field. A new column cannot slip in
// unchecked.

// What a bound field becomes when its bound holds.
const IN_WINDOW = "inside the run's window";
const TODAY = "the database's today";

// Microseconds since the epoch of a UTC time as the home writes it
// (`2026-10-05T10:00:00.123456Z`), or null for anything else.
function micros(text) {
  const m = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,6}))?Z$/.exec(String(text));
  if (!m) return null;
  const seconds = Date.parse(`${m[1]}Z`);
  return Number.isNaN(seconds) ? null : BigInt(seconds) * 1000n + BigInt((m[2] || "").padEnd(6, "0"));
}

// Whether `value` lies in the run's window: from the database's time at the
// run's start to its time at the end of the read that returned it.
function inWindow(value, read) {
  const [at, from, to] = [micros(value), micros(read.start), micros(read.now)];
  return at !== null && from !== null && to !== null && from <= at && at <= to;
}

const exact = { class: "exact" };
const derived = (from) => ({ class: "derived", from });
// A server-minted id: the model holds the id its source showed, so it
// stays as stored and the comparison holds it to that one.
const minted = (source) => ({ class: "bound", bound: `equal to the id ${source}`, check: (value) => value });
// A time the clock sets: none where the model holds none, else inside the
// run's window.
const clock = {
  class: "bound",
  bound: "none where the model holds none; otherwise inside the run's window, from the database's time at " +
    "the run's start to its time at the end of the read",
  check: (value, read) => (value === null ? null : inWindow(value, read) ? IN_WINDOW : { outside_window: value }),
};
const day = {
  class: "bound",
  bound: "the database's today, read in the same call",
  check: (value, read) => (value === read.today ? TODAY : { not_today: value }),
};
// The sealed payload, compared inside the fixture: the proof passes the
// digest of the payload document its form typed, the fixture unseals the
// stored payload as its owner does and answers only the outcome, so neither
// the material nor anything derived from it reaches the proof. Each outcome
// but a match is its own sentence.
const TYPED = "the value its form typed";
const PAYLOAD_OUTCOMES = {
  matches: TYPED,
  differs: "the stored payload unseals to another value than its form typed",
  does_not_unseal: "the stored payload does not unseal",
  absent: "no payload is stored where its form typed one",
};
const typedPayload = {
  class: "derived",
  from: "the digest of the payload document its form typed, compared inside the fixture",
  check: (value) => PAYLOAD_OUTCOMES[value] || { unexpected_payload_answer: typeof value },
};
// A time as microseconds since the epoch, in text, so two spellings of one
// instant compare equal.
const usTime = (text) => {
  const at = micros(text);
  return at === null ? { unreadable_time: text } : at.toString();
};
// What a root the fixture admitted for an ask names (`ask`): its
// execution and attempt, the reagent's reference and release digest, and
// the request's digest; the model holds the values the ask answered.
const ofRoot = {
  class: "bound",
  bound: "equal to what the root the fixture admitted for the ask names",
  check: (value) => value,
};
// A question's deadline: the root's, as the ask answered it.
const rootDeadline = {
  class: "bound",
  bound: "the deadline of the root the fixture admitted for the ask",
  check: usTime,
};
// A standing answer's id, which no page shows: one its store mints
// (`qan_` and a UUID).
const STANDING_ID = "a standing answer's id as its store mints it";
const standingId = {
  class: "bound",
  bound: "a standing answer's id as its store mints it, qan_ and a UUID",
  check: (value) => (/^qan_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(value))
    ? STANDING_ID : { not_a_standing_id: value }),
};

const ROW = "its row on the Vault page shows";
const SHARED_ROW = "its row under Shared by you on the Vault page shows";
const ASKED = "the ask that opened it answered";
const SIGN_IN = "the person's sign-in named";
const ADMIN = "the administrator's sign-in named";
const REQUESTED = "requested_digest, from the destination its form requested";
const LINE_DIGEST = "SHA-256 of the line's text, as the proof computes it";

const FIELDS = {
  vault_entries: {
    id: minted(ROW),
    athanor_id: minted(ADMIN),
    name: exact,
    provider_hint: exact,
    kind: exact,
    field_names: exact,
    binding_digest: derived(REQUESTED),
    oauth_endpoints: exact,
    oauth_scopes: exact,
    destination: derived(REQUESTED),
    attach_only: exact,
    status: exact,
    payload_rev: exact,
    sealed_payload: typedPayload,
    last_used_at: clock,
    inserted_at: clock,
    updated_at: clock,
  },
  shares: {
    id: minted(SHARED_ROW),
    athanor_id: minted(ADMIN),
    vault_entry_id: minted(ROW),
    publisher: exact,
    name: exact,
    audience: exact,
    thread_id: exact,
    person_daily: exact,
    total_daily: exact,
    status: exact,
    created_by: minted(ADMIN),
    inserted_at: clock,
    updated_at: clock,
  },
  share_usage: {
    athanor_id: minted(ADMIN),
    share_id: minted(SHARED_ROW),
    user_id: minted(`${SIGN_IN}, or the empty id of the share's own total`),
    day,
    count: exact,
    updated_at: clock,
  },
  questions: {
    ref: minted(ASKED),
    athanor_id: minted(SIGN_IN),
    user_id: minted(SIGN_IN),
    execution_id: ofRoot,
    attempt_id: ofRoot,
    root_execution_id: ofRoot,
    ask_no: exact,
    turn_id: exact,
    step_id: exact,
    vault_entry_id: exact,
    share_id: minted(SHARED_ROW),
    visitor_id: exact,
    request_digest: ofRoot,
    reagent_ref: ofRoot,
    release_digest: ofRoot,
    line: exact,
    title: exact,
    summary: exact,
    operation: exact,
    masked: exact,
    caller: exact,
    opened_at: clock,
    deadline: rootDeadline,
    state: exact,
    none_reason: exact,
    decided_by: minted(SIGN_IN),
    standing_answer_id: exact,
    decided_at: clock,
  },
  question_answers: {
    id: standingId,
    athanor_id: minted(SIGN_IN),
    user_id: minted(SIGN_IN),
    publisher: exact,
    kind: exact,
    name: exact,
    line: exact,
    declaration_digest: derived(LINE_DIGEST),
    caller: exact,
    effect: exact,
    vault_entry_id: exact,
    share_id: minted(SHARED_ROW),
    until: exact,
    answered_at: clock,
    question_ref: minted(ASKED),
  },
  users: {
    id: minted(SIGN_IN),
    email: exact,
    email_verified: exact,
    admission: exact,
    display_name: exact,
    namespace: exact,
    status: exact,
    prefs: exact,
    first_seen_at: clock,
    last_seen_at: clock,
    denied_at: clock,
    platform_admin_at: clock,
    security_generation: exact,
    created_at: clock,
    updated_at: clock,
  },
};

// One stored row of `table`, each field through its class; `problems`
// collects each unclassified or missing field.
function classified(table, row, read, problems) {
  if (!row || typeof row !== "object") return row;
  const fields = FIELDS[table];
  const out = {};
  for (const [name, value] of Object.entries(row)) {
    const spec = fields[name];
    if (!spec) problems.push(`${table}.${name}: unclassified`);
    out[name] = !spec ? { unclassified: true } : spec.check ? spec.check(value, read) : value;
  }
  for (const name of Object.keys(fields)) {
    if (!(name in row)) {
      problems.push(`${table}.${name}: missing`);
      out[name] = { missing: true };
    }
  }
  return out;
}

// Everything the README names, as the home holds it (`fixture.exs`
// `state`), every field through its class, shaped for the one comparison:
// every vault entry, every share and share use row, Ana's questions,
// standing answers and the shares offered to her, and Bea's row and the
// shares offered to her, or the refusal.
function storedState(state, read, problems) {
  const each = (table, rows) => (rows || []).map((r) => classified(table, r, read, problems));
  return {
    vault_entries: each("vault_entries", state && state.vault_entries),
    shares: each("shares", state && state.shares),
    share_usage: each("share_usage", state && state.share_usage),
    ana: (state && state.ana) ? {
      questions: each("questions", state.ana.questions),
      answers: each("question_answers", state.ana.answers),
      shared: state.ana.shared || [],
    } : null,
    bea: (state && state.bea) ? {
      user: classified("users", state.bea.user, read, problems),
      shared: state.bea.shared === undefined ? { missing: true } : state.bea.shared,
    } : null,
  };
}

// The whole entry a form's request asks the store to hold: its id as its
// row shows it, the administrator's athanor, the form's fields, the key's
// one field, what the request implies the owner stores
// (`requested_digest`: the destination's canonical text and the binding
// digest over it), attach-only as the form leaves it, the state a new
// entry starts in, the payload its form typed and its clock's times; `over`
// is what a later step changed.
function requestedEntry(spec, id, implied, athanorId, over = {}) {
  return {
    id,
    athanor_id: athanorId,
    name: spec.name,
    provider_hint: spec.provider,
    kind: "api_key",
    field_names: JSON.stringify([FIELD]),
    binding_digest: implied.binding_digest,
    oauth_endpoints: null,
    oauth_scopes: null,
    destination: implied.destination,
    attach_only: true,
    status: "active",
    payload_rev: 0,
    sealed_payload: TYPED,
    last_used_at: null,
    inserted_at: IN_WINDOW,
    updated_at: IN_WINDOW,
    ...over,
  };
}

// The whole share the sheet's request asks the store to hold: its id as
// its row shows it, the entry it names, everyone, the caps typed (an empty
// one none), active, made by the administrator; `over` is what a later
// step changed.
function requestedShare(spec, id, entryId, operator, over = {}) {
  return {
    id,
    athanor_id: operator.athanor_id,
    vault_entry_id: entryId,
    publisher: null,
    name: null,
    audience: "everyone",
    thread_id: null,
    person_daily: spec.person_daily === "" ? null : Number(spec.person_daily),
    total_daily: null,
    status: "active",
    created_by: operator.user_id,
    inserted_at: IN_WINDOW,
    updated_at: IN_WINDOW,
    ...over,
  };
}

function row(step, held, what, detail) {
  rows.push({ step, held: !!held, what, detail });
  console.log(`${held ? "held  " : "FAILED"} ${step}: ${what} — ${JSON.stringify(detail).slice(0, 2000)}`);
  return !!held;
}

const answers = [];
const ask = (request, options) => askRunSh(request, { outDir, timeoutMs: 240_000, answers, ...options });

const MATERIAL = () => [...KEYS, ...KEYS.map(sha256), typedDigest(AI), typedDigest(MAIL)];
const holdsKey = (text) => MATERIAL().some((secret) => String(text).includes(secret));
const pagePath = (segment, suffix) => `${base}/a/${encodeURIComponent(segment)}${suffix}`;
const words = (text) => String(text || "").replace(/\s+/g, " ").trim();

// A context signed in with the session cookie `cookie`, at the run's
// viewport.
// A page asks its yes or no on the system layer's card, never in the
// browser's own box: any box a page opens is kept here, and refused.
const nativeBoxes = [];
const refuseBoxes = (context) => context.on("page", (page) => page.on("dialog", (dialog) => {
  nativeBoxes.push(dialog.message());
  return dialog.dismiss();
}));

// The page's yes on the system layer's card it asked on.
async function answerAsk(page) {
  await page.locator(`${layer} [data-kind="ask"] [data-test="ask-act"]`).click({ timeout: 30_000 });
}

async function signedIn(browser, cookie) {
  const context = await browser.newContext({ viewport });
  refuseBoxes(context);
  await context.addCookies([{
    name: "_cyfr_key", value: cookie, url: base, httpOnly: true, secure: true, sameSite: "Lax",
  }]);
  return context;
}

async function open(page, url) {
  await page.goto(url);
  await page.waitForSelector(".phx-connected", { timeout: 30_000 });
}

// A flash the page shows, by its words.
const told = (page, text, timeout = 30_000) =>
  page.getByText(text, { exact: false }).first().waitFor({ timeout }).then(() => true).catch(() => false);

// What a page shows when a step does not hold: a screenshot beside the
// record, and the text of what it says in alerts and flashes. Neither key
// is on a page (each row checks), so neither is in what this keeps.
async function diagnose(page, name) {
  await page.screenshot({ path: join(outDir, `${name}.png`), fullPage: true }).catch(() => null);
  return page.evaluate(() =>
    [...document.querySelectorAll('[role="alert"], #flash-group, [id^="flash"]')]
      .map((el) => el.textContent.replace(/\s+/g, " ").trim()).filter(Boolean).slice(0, 10))
    .catch(() => []);
}

// The rows of a person's "Shared with you", by share id, each whole: all
// it says, and its parts by name, the destination, whose it is and the
// person's own use. The page draws the part only when it holds something,
// once it has read: the read waits for what the page says after that, a
// row, that it could not read, or that it has read (`data-vault`) and
// draws none.
async function sharedWithYou(page) {
  await page.waitForSelector(
    '[data-test="shared-with-you-row"], [data-test="shared-with-you-unread"], [data-vault="read"]',
    { timeout: 30_000 });
  return page.$$eval('[data-test="shared-with-you-row"]', (els) => els.map((el) => {
    const text = (sel) => ((el.querySelector(sel) || { textContent: "" }).textContent || "").replace(/\s+/g, " ").trim();
    return {
      id: el.getAttribute("data-id"),
      text: el.textContent.replace(/\s+/g, " ").trim(),
      kind: text('[data-test="shared-kind"]'),
      destination: text('[data-test="shared-destination"]'),
      by: text('[data-test="shared-by"]'),
      use: text('[data-test="shared-use"]'),
    };
  }));
}

// One "Shared with you" row as the person reads it, whole: the source's
// provider and its kind in the page's words, where it goes (its canonical destination as the
// request implied it, in one line), the owner, and the person's own use.
// A share's caps are its owner's, and the row says nothing of them.
function withYouRow(spec, shareId, implied, use) {
  const to = JSON.parse(implied.destination);
  const destination = `${to.scheme}://${to.hosts.join(", ")}` + (to.port ? `:${to.port}` : "") +
    (to.methods ? ` · ${to.methods.join(" ")}` : "") + (to.paths ? ` · ${to.paths.join(" ")}` : "");
  const by = `Shared by ${OWNER}`;
  const useText = `Your use: ${use}`;
  const kind = "· API key";
  return {
    id: shareId, text: `${spec.provider} ${kind} ${destination} ${by} ${useText}`, kind, destination, by,
    use: useText,
  };
}

// The rows of the administrator's "Shared by you", by share id, with each
// row's status and its one line. The page draws the part only when it
// holds something, once it has read: the read waits for what the page says
// after that, a row, that it could not read, or that it has read
// (`data-vault`) and draws none.
async function sharedByYou(page) {
  await page.waitForSelector(
    '[data-test="shared-by-you-row"], [data-test="shared-by-you-unread"], [data-vault="read"]',
    { timeout: 30_000 });
  return page.$$eval('[data-test="shared-by-you-row"]', (els) => els.map((el) => ({
    id: el.getAttribute("data-id"),
    status: el.getAttribute("data-status"),
    line: ((el.querySelector('[data-test="share-line"]') || { textContent: "" }).textContent || "")
      .replace(/\s+/g, " ").trim(),
  })));
}

const byYouRow = (id) => `[data-test="shared-by-you-row"][data-id="${id}"]`;

// Each entry's id by its name, as the Vault page's rows show them, once
// `count` rows are drawn.
async function entryIds(page, vault, count) {
  await open(page, vault);
  await page.waitForFunction((n) => document.querySelectorAll('[data-test="entry-name"]').length >= n, count,
    { timeout: 30_000 }).catch(() => null);
  const shown = await page.$$eval('[data-test="entry-name"]', (els) => els.map((el) => [
    (el.querySelector('[data-test="entry-title"]') || { textContent: "" }).textContent.trim(),
    el.getAttribute("data-id"),
  ]));
  return Object.fromEntries(shown);
}

// The administrator: their account made at dir.test's pages, home.test
// set up with it through its setup link, and the session their browser
// then holds handed to run.sh (`admin_session`), which reads it from the
// cookie: their person, athanor and route segment. The setup page asks
// nothing: Settings names them from their first sign-in on,
// with the name home.test asked by their identifier at the registry it
// names (dir.test).
async function signUpAdmin(page) {
  const made = await createAccount(page, adminKeys, { directory: DIR, name: ADMIN_NAME, secrets: codes });
  const { token } = await ask({ op: "setup_token" }, { secret: true });
  const setup = made.section === "done" ? await setUp(page, adminKeys, HOME, token) : { landed: false };
  const cookie = setup.landed ? await sessionCookie(page, HOME) : null;
  const session = cookie ? await ask({ op: "admin_session", cookie }, { secret: true }) : {};
  adminSegment = session.segment || null;
  let named = null;
  if (adminSegment) {
    await open(page, pagePath(adminSegment, "/settings/account"));
    named = await page.locator('[data-test="identity-name"]').innerText({ timeout: 30_000 })
      .then((text) => text.trim()).catch(() => null);
  }
  return { made: made.section, setup, named, ok: setup.landed && !!adminSegment && named === OWNER };
}

// The page's own request waiting on its record, proven with the passkey at
// the account pages in the tab the system layer opens: the panel's words,
// what the sign page asked, and whether home.test's return page confirmed
// it.
async function proveOwn(page) {
  const panel = `${layer} [data-test="confirmation"][data-own="true"]`;
  const confirmation = await page.waitForSelector(panel, { timeout: 30_000 })
    .then((el) => el.innerText()).catch(() => "");
  const tab = await confirmInTab(page, adminKeys, HOME,
    () => page.locator(`${panel} ~ div [data-test="confirm-passkey"]`).click({ timeout: 30_000 }));
  return { panel: words(confirmation).slice(0, 300), what: tab.what, confirmed: tab.confirmed, by: tab.by, error: tab.error || null };
}

// Proven here, its tab closing itself as the system layer's confirmation
// promises, the sign page naming the change it signs (`named`), as the
// record it carries and checks against its digest names it.
const provenHere = (confirmation, named) =>
  confirmation.confirmed && confirmation.by === "closed" && confirmation.what === named;

// A key made on the Vault page: its name, kind, label and destination and
// its one field typed in the create form, which the browser keeps and
// sends again once its credential_entry record is proven with the passkey.
// The form's fields but the key's are recorded.
async function createKey(page, vault, spec) {
  await open(page, vault);
  await page.locator('button[phx-click="show_add"][phx-value-mode="fields"]').click();
  const form = "#vault-create-form";
  await page.waitForSelector(form, { timeout: 30_000 });
  await page.locator(`${form} input[name="name"]`).fill(spec.name);
  await page.locator(`${form} #vault-create-advanced > summary`).click();
  await page.locator(`${form} select[name="kind"]`).selectOption("api_key");
  await page.locator(`${form} input[name="provider_hint"]`).fill(spec.provider);
  await page.locator(`${form} #vault-create-fields`).fill(`${FIELD}=${spec.key}`);
  await page.locator(`${form} input[name="destination_hosts"]`).fill(spec.hosts);
  await page.locator(`${form} input[name="destination_methods"]`).fill(spec.methods);
  await page.locator(`${form} input[name="destination_paths"]`).fill(spec.paths);
  const formFields = await page.$$eval(`${form} input, ${form} select`, (els) =>
    els.filter((el) => el.type !== "checkbox" && el.type !== "hidden").map((el) => [el.name, el.value]));
  const disclosed = await page.locator(`${form} input[name="disclose"]`).isChecked();
  await page.locator(`${form} button[type="submit"]`).click();
  const confirmation = await proveOwn(page);
  const created = await page.locator("#vault-entries li.made").first().waitFor({ timeout: 30_000 })
    .then(() => true).catch(() => false);
  const diagnosed = created ? [] : await diagnose(page, `create-${spec.provider}`);
  return {
    form: formFields, disclosed, created, confirmation, diagnosed, key_on_page: holdsKey(await page.content()),
  };
}

// A key shared with everyone through the system layer's sharing sheet: what
// the sheet offers and says before anything is chosen, what it says of a
// share to everyone once everyone is chosen and again once `spec`'s caps are
// typed, its credential_sharing record proven with the passkey.
async function shareKey(page, vault, entryId, spec) {
  await open(page, vault);
  await page.locator(`[data-test="entry-manage"][phx-value-id="${entryId}"]`).click({ timeout: 30_000 });
  await page.locator(`[data-test="entry-share"][phx-value-id="${entryId}"]`).click({ timeout: 30_000 });
  const sheet = `${layer}[open] form#system-layer-share`;
  const asked = await page.waitForSelector(sheet, { timeout: 30_000 }).then(() => true).catch(() => false);
  if (!asked) return { asked, diagnosed: await diagnose(page, `share-${spec.provider}`) };
  const shown = await page.evaluate((selector) => {
    const form = document.querySelector(selector);
    const text = (sel) => [...form.querySelectorAll(sel)].map((el) => el.textContent.replace(/\s+/g, " ").trim());
    return {
      audiences: text('[data-test="share-audience"] label'),
      caps: [...form.querySelectorAll('input[type="number"]')].map((el) => [el.name, el.value]),
      warnings: text('[data-test="share-warning"] p'),
      meaning: text('[data-test="share-caps-meaning"]'),
      everyone: text('[data-test="share-everyone"]'),
      secret_inputs: form.querySelectorAll('input[type="password"], textarea').length,
    };
  }, sheet);
  // What the sheet says of a share to everyone, once it says `expected`
  // or after a bounded wait, as it then reads.
  const everyone = `${sheet} [data-test="share-everyone"]`;
  const says = async (expected) => {
    await page.waitForFunction(([selector, text]) =>
      [...document.querySelectorAll(selector)].map((el) => el.textContent.replace(/\s+/g, " ").trim())
        .join("\n") === text, [everyone, expected], { timeout: 30_000 }).catch(() => {});
    return page.$$eval(everyone, (els) => els.map((el) => el.textContent.replace(/\s+/g, " ").trim()));
  };
  await page.locator(`${sheet} input[name="audience"][value="everyone"]`).check();
  const chosen = await says(UNCAPPED);
  if (spec.person_daily !== "") await page.locator(`${sheet} input[name="person_daily"]`).fill(spec.person_daily);
  const capped = await says(spec.person_daily !== "" ? CAPPED : UNCAPPED);
  await page.locator(`${layer} [data-test="share-submit"]`).click();
  const confirmation = await proveOwn(page);
  // The share made is marked where it stands among the person's shares.
  const shared = await page.locator('[data-test="shared-by-you-row"].made').first()
    .waitFor({ timeout: 30_000 }).then(() => true).catch(() => false);
  return { asked, shown, chosen, capped, shared, confirmation, key_on_page: holdsKey(await page.content()) };
}

// The sheet that shares `entryId`, read at a phone's 390 pixels with the
// shared thread's name, longer than a line, among whom it can be shared
// with, and closed again: what each part is wide, and what it shows.
async function shareCardAt390(page, vault, entryId, threadId) {
  const wide = page.viewportSize();
  await open(page, vault);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.locator(`[data-test="entry-manage"][phx-value-id="${entryId}"]`).click({ timeout: 30_000 });
  await page.locator(`[data-test="entry-share"][phx-value-id="${entryId}"]`).click({ timeout: 30_000 });
  await page.waitForSelector(`${layer}[open] input[data-thread="${threadId}"]`, { timeout: 30_000 });
  const read = await page.evaluate(([layer, threadId]) => {
    const card = document.querySelector(`${layer} > div`);
    const named = document.querySelector(`${layer} input[data-thread="${threadId}"]`).closest("label");
    return {
      card: [card.scrollWidth, card.clientWidth], page: document.documentElement.scrollWidth,
      right: named.getBoundingClientRect().right, name: named.innerText.trim(),
    };
  }, [layer, threadId]);
  await page.locator(`${layer} [data-test="prompt-dismiss"]:not([aria-disabled])`).click();
  await page.waitForSelector(`${layer}:not([open])`, { state: "attached" });
  await page.setViewportSize(wide);
  return { ...read, held: read.card[0] <= read.card[1] && read.page <= 390 && read.right <= 390 };
}

// The door's form on Settings' People page, its value typed, then `action`
// (allow or deny) clicked once the button carries it.
// The switch "Anyone with this CYFR's link can join" turned on, asked
// first on the system layer's card and done only on its own press; the
// door's own answer, which the page shows as it is given.
async function switchOn(page, settings) {
  await open(page, settings);
  const toggle = page.locator('[data-test="door-switch-toggle"]');
  await toggle.waitFor({ timeout: 30_000 });
  await toggle.click();
  await answerAsk(page);
  return told(page, "Anyone with this CYFR's link can join now.");
}

// The person `userId` blocked from their menu among the people here,
// asked first naming them, and the door's answer.
async function block(page, settings, userId) {
  await open(page, settings);
  const row = page.locator(`[data-test="person"][data-id="${userId}"]`);
  await row.locator('[data-test="person-menu"]').click({ timeout: 30_000 });
  await row.locator('[data-test="person-block"]').click({ timeout: 30_000 });
  await answerAsk(page);
  return told(page, " is blocked.");
}

// The line card of the question `ref` on `page`, once it is drawn open,
// read whole: its line and state, the caller it names (none for the
// person's own run), the reagent, the need and the host, every entry it
// offers with whether it is checked, allowed or suggested, whether it says
// no entry fits, the choices it offers and the group they are in, its
// "Don't allow", and whether the page holds any material.
async function lineCard(page, ref) {
  const root = `${CARD.layer} ${CARD.card}[data-ref="${ref}"]`;
  const drawn = await page.waitForSelector(`${root}[data-state="open"]`, { timeout: 30_000 })
    .then(() => true).catch(() => false);
  if (!drawn) return { drawn, diagnosed: await diagnose(page, "line-card") };
  const shown = await page.evaluate(([sel, rootSel]) => {
    const layer = document.querySelector(sel.layer);
    const card = document.querySelector(rootSel);
    const text = (el) => (el ? el.textContent.replace(/\s+/g, " ").trim() : null);
    const headline = layer.querySelector(sel.headline);
    const said = (part) => text(headline && headline.querySelector(part));
    const group = layer.querySelector(sel.callerRow);
    return {
      line: card.getAttribute("data-line"),
      state: card.getAttribute("data-state"),
      caller: said(sel.caller),
      reagent: said(sel.reagent),
      need: said(sel.need),
      host: said(sel.host),
      entries: [...layer.querySelectorAll(`${sel.entries} ${sel.entry}`)].map((el) => ({
        entry: el.getAttribute("data-entry"),
        checked: el.getAttribute("aria-checked"),
        allowed: el.hasAttribute("data-allowed"),
        suggested: el.hasAttribute("data-suggested"),
      })),
      no_entries: layer.querySelector(sel.noEntries) !== null,
      choices: [...layer.querySelectorAll(`${sel.choices} ${sel.choice}`)].map((el) => el.getAttribute("data-choice")),
      caller_row: group ? (group.getAttribute("aria-label") || text(group.querySelector("legend"))) : null,
      dont_allow: text(layer.querySelector(sel.dismiss)),
    };
  }, [CARD, root]);
  return { drawn, ...shown, material: holdsKey(await page.content()) };
}

// A card read whole as `expected`, its reagent named: the reagent's name
// is the card's to word, so it is held to being there.
const cardHolds = (card, expected) => {
  const { reagent, ...rest } = card;
  return !!reagent && same(rest, expected);
};

// The question `ref`'s card answered by its `button` on `page`, and gone
// from the page once the answer is taken.
async function answerCard(page, ref, button) {
  await page.locator(`${CARD.layer} ${button}`).click({ timeout: 30_000 });
  return page.waitForSelector(`${CARD.layer} ${CARD.card}[data-ref="${ref}"]`, { state: "detached", timeout: 30_000 })
    .then(() => true).catch(() => false);
}

async function main() {
  const proxy = await startProxy(readHomes(homesFile));
  const browser = await launchBrowser("chromium", proxy, POPUPS_BLOCKED);
  record.browser = browser.version();
  const adminContext = await browser.newContext({ viewport });
  refuseBoxes(adminContext);
  const admin = await adminContext.newPage();
  const frames = [];
  admin.on("websocket", (ws) => {
    ws.on("framesent", (f) => frames.push(String(f.payload).slice(0, 2000)));
  });
  let settings;
  let vault;
  let ai;
  let mail;
  let ana;
  let bea;
  let anaPage;

  try {
    // The proof's own model of everything the README names, changed at each
    // step only by what that step did: the administrator's vault entries,
    // the shares and their use, Ana's questions, standing answers and the
    // shares offered to her once she has signed in, and Bea's row once she
    // has. After every step the whole of it is compared with the whole
    // of what the home holds, in one read, every field through its class: a
    // change behind the browser to any of it fails the next step, whichever
    // step that is.
    const model = {
      vault_entries: [], shares: [], share_usage: [], ana: null, bea: null,
    };
    // The database's time as the run starts: the window every stored time
    // is held to opens here, before anything the proof names is made.
    const run = { start: (await ask({ op: "clock" })).now };
    record.run_start = run.start;
    let aiOver = {};
    let mailOver = {};
    let aiShareOver = {};
    let mailShareOver = {};
    let aiImplied;
    let mailImplied;
    let operator;
    const setModel = () => {
      model.vault_entries = [
        requestedEntry(AI, ai.id, aiImplied, operator.athanor_id, aiOver),
        requestedEntry(MAIL, mail.id, mailImplied, operator.athanor_id, mailOver),
      ];
      model.shares = [
        requestedShare(AI, ai.share, ai.id, operator, aiShareOver),
        requestedShare(MAIL, mail.share, mail.id, operator, mailShareOver),
      ];
    };
    const stateHolds = async () => {
      const state = await ask({
        op: "state", ana: ana ? ana.user_id : "", bea: bea ? bea.user_id : "",
        payloads: { [ai.id]: typedDigest(AI), [mail.id]: typedDigest(MAIL) },
      });
      const read = { start: run.start, now: state && state.now, today: state && state.today };
      const problems = [];
      const stored = storedState(state, read, problems);
      return {
        held: problems.length === 0 && same(stored, model),
        compared: { read, fields: problems, ...compared(stored, model) },
      };
    };
    // A use row of a share, in the administrator's athanor, as the model
    // holds it: the person's count, or the share's own total under the
    // empty id, on the database's today.
    const shareUse = (shareId, userId, count) => ({
      athanor_id: operator.athanor_id, share_id: shareId, user_id: userId, day: TODAY, count, updated_at: IN_WINDOW,
    });
    // `count` claims under Ana's context: through the host's path for an
    // attached request's chosen share, for the need the model reagent's
    // root carries, or, given `need`, through the share's own decision for
    // a need the proof states. `count` claims through the host's path under
    // the context Bea's request established and still holds: what a deny
    // must refuse though the request is already in flight.
    const heldClaimOf = (shareId, spec, count) =>
      ask({ op: "held_claim", user_id: bea.user_id, id: shareId, count, url: spec.url, method: spec.method });
    const claimOf = (shareId, spec, count, need = null) =>
      ask({ op: "claim", user_id: ana.user_id, id: shareId, count, url: spec.url, method: spec.method, need });
    // A run of the model reagent asking its credential line under number 1
    // (`ask`): the root the fixture admitted for it and what the ask
    // answered; and what that ask answers later (`decision`).
    const askLine = () => ask({ op: "ask", user_id: ana.user_id, ask_no: 1 });
    const decisionOf = (root) =>
      ask({ op: "decision", user_id: ana.user_id, attempt_id: root.attempt_id, ask_no: 1 });
    // An ask that opened a question: its ref, and the row the store holds
    // for it, open for her own run on the line.
    const opened = (root) => typeof (root.asked && root.asked.ref) === "string" &&
      same(root.asked, { pending: true, ref: root.asked.ref }) &&
      same(root.row, { ref: root.asked.ref, line: LINE, state: "open", caller: "person" });
    // Ana's question asked by `root` under number 1, as the model holds it:
    // the line for her own run, opened on the database's clock, with the
    // root's ids, reference, release, request digest and deadline; `over`
    // is what an answer changed.
    const questionRow = (root, over) => ({
      ref: root.asked && root.asked.ref,
      athanor_id: ana.athanor_id,
      user_id: ana.user_id,
      execution_id: root.execution_id,
      attempt_id: root.attempt_id,
      root_execution_id: root.execution_id,
      ask_no: 1,
      turn_id: null,
      step_id: null,
      vault_entry_id: null,
      share_id: null,
      visitor_id: null,
      request_digest: root.request_digest,
      reagent_ref: root.reagent_ref,
      release_digest: root.release_digest,
      line: LINE,
      title: "credential",
      summary: LINE,
      operation: LINE,
      masked: false,
      caller: "person",
      opened_at: IN_WINDOW,
      deadline: usTime(root.deadline),
      state: "open",
      none_reason: null,
      decided_by: null,
      standing_answer_id: null,
      decided_at: null,
      ...over,
    });
    // A claim's whole answer: its results, and the database's next UTC
    // midnight, the value a cap's reset is compared with.
    const claimAnswer = (answer, results) =>
      same(answer, { results, next_utc_midnight: answer && answer.next_utc_midnight });
    const ids = (shown) => shown.map((o) => o.id);
    // What Shared by you reads, by id, as the model's shares and today's
    // use make it.
    const byYouLines = (lines) => lines.map(([id, status, line]) => ({ id, status, line }));

    // -----------------------------------------------------------------------
    // share_key
    // -----------------------------------------------------------------------
    const passkey = await signUpAdmin(admin);
    record.share_key = { passkey };
    settings = pagePath(adminSegment, "/settings/people");
    vault = pagePath(adminSegment, "/vault");
    const madeAi = await createKey(admin, vault, AI);
    record.share_key.ai = madeAi;
    const madeMail = await createKey(admin, vault, MAIL);
    record.share_key.mail = madeMail;
    operator = await ask({ op: "admin" });
    // What each request implies the owner stores, from the destination it
    // typed: the destination's canonical text and the digest over it.
    const impliedBy = (spec) => ask({
      op: "requested_digest", provider: spec.provider, field: FIELD, destination: requestedDestination(spec),
    });
    aiImplied = await impliedBy(AI);
    mailImplied = await impliedBy(MAIL);
    const shownIds = await entryIds(admin, vault, 2);
    ai = { id: shownIds[AI.name] };
    mail = { id: shownIds[MAIL.name] };
    const sharedAi = await shareKey(admin, vault, ai.id, AI);
    const sharedMail = await shareKey(admin, vault, mail.id, MAIL);
    await open(admin, vault);
    const madeShares = await sharedByYou(admin);
    const shareOf = (name) => (madeShares.find((s) => s.line.startsWith(`${name},`)) || {}).id;
    ai.share = shareOf(AI.name);
    mail.share = shareOf(MAIL.name);
    setModel();
    const sheetOpened = (made, spec) => made.asked && same(made.shown, {
      audiences: ["Everyone on this CYFR"],
      caps: [["person_daily", ""], ["total_daily", ""]],
      warnings: [
        "You are responsible for following the provider's terms when sharing this entry.",
        "What recipients send reaches the provider as you.",
        "Recipients use your provider limits up to the caps you set and never see the credential. You can revoke the share at any time."
      ],
      meaning: [CAPS_MEANING],
      everyone: [],
      secret_inputs: 0,
    }) && same(made.chosen, [UNCAPPED]) && same(made.capped, [spec.person_daily !== "" ? CAPPED : UNCAPPED]);
    const linesMade = byYouLines([
      [ai.share, "active", "Company AI, shared with everyone, 0 today, at most 3 a person a day"],
      [mail.share, "active", "Company Mail, shared with everyone, 0 today, no cap"],
    ]);
    const made = await stateHolds();
    record.share_key = {
      passkey, ai: madeAi, mail: madeMail, entries: shownIds, sheets: [sharedAi, sharedMail], shared_by_you: madeShares,
      state: made.compared,
    };
    if (!row("share_key",
      passkey.ok && provenHere(madeAi.confirmation, "Add the credential Company AI") &&
        provenHere(madeMail.confirmation, "Add the credential Company Mail") &&
        provenHere(sharedAi.confirmation, "Share Company AI") && provenHere(sharedMail.confirmation, "Share Company Mail") &&
        madeAi.created && madeMail.created && !madeAi.disclosed && !madeMail.disclosed &&
        !madeAi.key_on_page && !madeMail.key_on_page && Object.keys(shownIds).length === 2 &&
        sheetOpened(sharedAi, AI) && sheetOpened(sharedMail, MAIL) && sharedAi.shared && sharedMail.shared &&
        !sharedAi.key_on_page && !sharedMail.key_on_page && same(madeShares, linesMade) && made.held,
      "Company AI and Company Mail made on the Vault page, each key typed in its form and proven with the passkey at " +
        "the sign page that names it (\"Add the credential Company AI\"), " +
        "each shared with everyone through the sheet, which warns about the provider's terms, requests as you, " +
        "your provider limits and secrets before a choice, opens with its caps empty and says what they mean, " +
        "says nothing of a share to everyone until everyone is chosen, then that it has no limit and is what each " +
        "new person's Aqua uses, and once Company AI's cap is typed only the Aqua sentence, without the no-limit " +
        "clause, proven with the passkey at the sign page that names it (\"Share Company AI\"), each " +
        "confirmation's tab closing itself; Shared by you reads both; the " +
        "whole state is the two entries and two shares their forms requested",
      { passkey, entries: shownIds, sheets: [sharedAi, sharedMail].map(({ shown, chosen, capped }) => ({ shown, chosen, capped })), shared_by_you: madeShares,
        state: made.compared,
        confirmations: [madeAi.confirmation, madeMail.confirmation, sharedAi.confirmation, sharedMail.confirmation] })) {
      return;
    }

    // -----------------------------------------------------------------------
    // first_sign_in
    // -----------------------------------------------------------------------
    // The administrator opens the door to newcomers, which admits Ana and
    // Bea when they are made; Ana's first sign-in offers her both shares.
    const allowed = [await switchOn(admin, settings)];
    ana = await ask({ op: "sign_in", name: "ana" });
    // Her root of the openai reagent, built once her athanor is filled,
    // names no connection, and its authority carries the need the
    // reagent's manifest declares.
    const admitted = await ask({ op: "admit", user_id: ana.user_id });
    const admission = { admitted: true, source_ref: "r:local.openai", need: OPENAI_NEED };
    anaPage = await (await signedIn(browser, ana.cookie)).newPage();
    await open(anaPage, pagePath(ana.segment, "/vault"));
    // Her run (root A) asks its credential line: no answer covers it, so a
    // card opens on her page, offering the one entry that fits the need,
    // Company AI's share (Company Mail's goes elsewhere), checked; she
    // answers "Always", and the ask's decision is that share, allowed.
    const rootA = await askLine();
    const cardA = await lineCard(anaPage, rootA.asked && rootA.asked.ref);
    const cardAShown = {
      drawn: true, line: "credential", state: "open", caller: null, need: NEED, host: HOST,
      entries: [{ entry: `share_id:${ai.share}`, checked: "true", allowed: false, suggested: false }],
      no_entries: false, choices: ["allow_once", "allow_minutes_this_caller", "allow_always_this_caller"], caller_row: "For you",
      dont_allow: "Don't allow", material: false,
    };
    const always = cardA.drawn ? await answerCard(anaPage, rootA.asked.ref, CARD.always) : false;
    const decidedA = await decisionOf(rootA);
    // One claim through the share her answer chose is admitted and counted.
    const shareClaim = await claimOf(ai.share, AI, 1);
    await open(anaPage, pagePath(ana.segment, "/vault"));
    const shown = await sharedWithYou(anaPage);
    const anaHtml = await anaPage.content();
    // Her question is allowed by her, naming Company AI's share, and one
    // standing answer, given on it, allows that share on the line for her
    // own runs, always; the share is used once by Ana, which its entry's
    // last use says; her vault offers both shares, each by the
    // administrator's name.
    model.ana = {
      questions: [questionRow(rootA, {
        state: "allowed", share_id: ai.share, decided_by: ana.user_id, decided_at: IN_WINDOW,
      })],
      answers: [{
        id: STANDING_ID,
        athanor_id: ana.athanor_id,
        user_id: ana.user_id,
        publisher: "local",
        kind: "r",
        name: "openai",
        line: LINE,
        declaration_digest: sha256(LINE),
        caller: "person",
        effect: "allow",
        vault_entry_id: null,
        share_id: ai.share,
        until: null,
        answered_at: IN_WINDOW,
        question_ref: rootA.asked && rootA.asked.ref,
      }],
      shared: [ai.share, mail.share],
    };
    aiOver = { ...aiOver, last_used_at: IN_WINDOW };
    setModel();
    model.share_usage = [shareUse(ai.share, ana.user_id, 1), shareUse(ai.share, "", 1)];
    const shownFirst = [
      withYouRow(AI, ai.share, aiImplied, "1 request today"),
      withYouRow(MAIL, mail.share, mailImplied, "none today"),
    ];
    const signed = await stateHolds();
    record.first_sign_in = {
      allowed, ana: { user_id: ana.user_id, segment: ana.segment }, admitted, root_a: rootA, card_a: cardA, always,
      decided_a: decidedA, share_claim: shareClaim, shown, state: signed.compared,
    };
    if (!row("first_sign_in",
      allowed.every(Boolean) && same(admitted, admission) && opened(rootA) && cardHolds(cardA, cardAShown) &&
        always && same(decidedA, { answer: "allowed", share_id: ai.share }) &&
        claimAnswer(shareClaim, [{ admitted: true }]) && same(shown, shownFirst) && !holdsKey(anaHtml) && signed.held,
      "Ana's first sign-in offers her both shares; her root of the openai reagent is admitted with the manifest's " +
        "need; her run's credential line opens a card offering Company AI's share alone, checked; her \"Always\" " +
        "allows it and stands for her runs; a claim through the share is admitted; her vault's Shared with you " +
        "offers both by the administrator's name, no material; the whole state is the model",
      { admitted, root_a: rootA, card_a: cardA, always, decided_a: decidedA, share_claim: shareClaim, shown,
        state: signed.compared })) return;

    // -----------------------------------------------------------------------
    // claim_cap
    // -----------------------------------------------------------------------
    const two = await claimOf(ai.share, AI, 2);
    await open(anaPage, pagePath(ana.segment, "/vault"));
    const cappedShown = await sharedWithYou(anaPage);
    const fourth = await claimOf(ai.share, AI, 1);
    // Each claim's whole answer, the fourth's reset the database's next UTC
    // midnight; the share's use is Ana's three and the day's three on the
    // database's today, no one else's and no other day. Her Shared with you
    // is compared whole: the owner and her own use, 3, and nothing of the
    // cap, which is the owner's (`share.offered` carries no cap).
    const twoAdmitted = [{ admitted: true }, { admitted: true }];
    const fourthRefused = [{ admitted: false, refusal: "connection_cap", reset_at: fourth.next_utc_midnight }];
    model.share_usage = [shareUse(ai.share, ana.user_id, 3), shareUse(ai.share, "", 3)];
    const shownCapped = [
      withYouRow(AI, ai.share, aiImplied, "3 requests today"),
      withYouRow(MAIL, mail.share, mailImplied, "none today"),
    ];
    const claimed = await stateHolds();
    record.claim_cap = { two, fourth, shown: cappedShown, state: claimed.compared };
    if (!row("claim_cap",
      claimAnswer(two, twoAdmitted) && claimAnswer(fourth, fourthRefused) && same(cappedShown, shownCapped) &&
        claimed.held,
      "two more claims admitted, the next refused with its reset at the next UTC midnight; her Shared with you, " +
        "compared whole, shows the owner and her use today, 3, and no cap; the whole state is the model",
      { two, fourth, shown: cappedShown, state: claimed.compared })) return;

    // -----------------------------------------------------------------------
    // narrow_audience
    // -----------------------------------------------------------------------
    // Bea signs in once and is seated with the administrator in a shared
    // thread, Traders, which the narrowing names.
    bea = await ask({ op: "sign_in", name: "bea" });
    const traders = await ask({ op: "thread", member: bea.user_id, name: TRADERS });
    // Traders as the administrator's sheet and Shared by you name it: its
    // title, its other people and the day it was made.
    const tradersName = `${TRADERS}, with @share-proof-bea, made ${traders.made}`;
    await open(admin, vault);
    const audience = admin.locator(`${byYouRow(ai.share)} form[data-test="share-audience-form"]`);
    const offeredTraders = await audience.locator(`option[value="shared_thread:${traders.thread_id}"]`)
      .waitFor({ state: "attached", timeout: 30_000 }).then(() => true).catch(() => false);
    await audience.locator('select[name="audience"]').selectOption(`shared_thread:${traders.thread_id}`);
    const mark = frames.length;
    await audience.locator('[data-test="share-audience-save"]').click();
    const saved = await told(admin, "The change: narrower");
    const sent = frames.slice(mark).filter((f) => f.includes("share_audience"));
    const sentExpected = sent.some((f) => f.includes("expected_audience=everyone"));
    const narrowedLines = await sharedByYou(admin);
    const claim = await claimOf(ai.share, AI, 1);
    await open(anaPage, pagePath(ana.segment, "/vault"));
    const afterNarrow = await sharedWithYou(anaPage);
    const card = await shareCardAt390(admin, vault, ai.id, traders.thread_id);
    // Her next run (root B) asks its line: her standing answer names a share
    // not offered to her, so it covers nothing, and the card that
    // opens offers no entry that fits and no allow; she answers "Don't
    // allow", and the ask's decision is a deny.
    const rootB = await askLine();
    const cardB = await lineCard(anaPage, rootB.asked && rootB.asked.ref);
    const cardBShown = {
      drawn: true, line: "credential", state: "open", caller: null, need: NEED, host: HOST,
      entries: [], no_entries: true, choices: [], caller_row: null, dont_allow: "Don't allow", material: false,
    };
    const dismissed = cardB.drawn ? await answerCard(anaPage, rootB.asked.ref, CARD.dismiss) : false;
    const decidedB = await decisionOf(rootB);
    // Bea's first sign-in leaves her row as her device's hello admits her
    // (an open admission, no email and no display name), named as her
    // account's name is at dir.test, the registry home.test names, which
    // the sign-in asks by her identifier, active, at security generation 1,
    // her personal
    // athanor the one her sign-in names, no platform administrator's mark,
    // which only the installation's first person carries, and one preference,
    // that the fixture's person has left the walkthrough. Company
    // AI's share is to Traders alone, which Ana is not in: her claim of it
    // is refused as not offered, her vault offers Company Mail's share
    // alone, and her second question is denied by her, naming no entry,
    // her standing answer unchanged.
    model.bea = {
      user: {
        id: bea.user_id,
        email: null,
        email_verified: null,
        admission: "open",
        display_name: null,
        namespace: "share-proof-bea",
        status: "active",
        security_generation: 1,
        prefs: JSON.stringify({ walkthrough: "done" }),
        first_seen_at: IN_WINDOW,
        last_seen_at: IN_WINDOW,
        denied_at: null,
        platform_admin_at: null,
        created_at: IN_WINDOW,
        updated_at: IN_WINDOW,
      },
      // Seated in Traders, she is offered Company AI's share, and Company
      // Mail's, which is to everyone.
      shared: [ai.share, mail.share],
    };
    aiShareOver = { ...aiShareOver, audience: "thread", thread_id: traders.thread_id };
    setModel();
    model.ana.shared = [mail.share];
    model.ana.questions = [
      ...model.ana.questions,
      questionRow(rootB, { state: "denied", decided_by: ana.user_id, decided_at: IN_WINDOW }),
    ];
    const notOffered = [{ admitted: false, refusal: "not_offered" }];
    const linesNarrowed = byYouLines([
      [ai.share, "active", `Company AI, shared with ${tradersName}, 3 today, at most 3 a person a day`],
      [mail.share, "active", "Company Mail, shared with everyone, 0 today, no cap"],
    ]);
    const narrowedState = await stateHolds();
    record.narrow_audience = {
      card, traders, offered_traders: offeredTraders, saved, sent, shared_by_you: narrowedLines, claim,
      shown: afterNarrow, root_b: rootB, card_b: cardB, dismissed, decided_b: decidedB, state: narrowedState.compared,
    };
    if (!row("narrow_audience",
      offeredTraders && saved && sentExpected && same(narrowedLines, linesNarrowed) && claimAnswer(claim, notOffered) &&
        same(ids(afterNarrow), model.ana.shared) && opened(rootB) && cardHolds(cardB, cardBShown) && dismissed &&
        same(decidedB, { answer: "denied" }) && narrowedState.held && card.held && card.name === tradersName,
      "the sheet that shares an entry names a thread of 90 unbroken letters within a phone's 390 pixels; Company AI's share narrowed to Traders on Shared by you, sent with the audience the row showed: Ana's claim " +
        "refused, her vault drops it, and her next run's line is asked again on a card with no entry and no allow, " +
        "which she does not allow; the whole state is the model",
      { card, sent_expected: sentExpected, shared_by_you: narrowedLines, claim, shown: ids(afterNarrow), root_b: rootB,
        card_b: cardB, dismissed, decided_b: decidedB, state: narrowedState.compared })) return;

    // -----------------------------------------------------------------------
    // revoke
    // -----------------------------------------------------------------------
    const before = await claimOf(mail.share, MAIL, 1, MAIL_NEED);
    await open(admin, vault);
    const revoke = admin.locator(`${byYouRow(mail.share)} [data-test="share-revoke"]`);
    await revoke.scrollIntoViewIfNeeded();
    const revokeMark = frames.length;
    await revoke.click();
    await answerAsk(admin);
    const revoked = await told(admin, "Done. Shared:") && nativeBoxes.length === 0;
    const revokeShown = revoked ? [] :
      [...await diagnose(admin, "revoke"), { sent: frames.slice(revokeMark).filter((f) => f.includes("share_revoke")) }];
    const revokedLines = await sharedByYou(admin);
    const after = await claimOf(mail.share, MAIL, 1, MAIL_NEED);
    await open(anaPage, pagePath(ana.segment, "/vault"));
    const afterRevoke = await sharedWithYou(anaPage);
    // With nothing shared with her the page, once read, draws no such part.
    const nothing = afterRevoke.length === 0 &&
      await anaPage.locator('[data-vault="read"]').first().waitFor({ timeout: 10_000 })
        .then(() => anaPage.locator("#vault-shared-with-you").count()).then((n) => n === 0).catch(() => false);
    // The claim before is admitted and the one after refused as not
    // offered; Company Mail is used once by Ana, its share revoked, and her
    // vault offers nothing.
    const admittedOnce = [{ admitted: true }];
    mailOver = { ...mailOver, last_used_at: IN_WINDOW };
    mailShareOver = { ...mailShareOver, status: "revoked" };
    setModel();
    model.share_usage = [...model.share_usage, shareUse(mail.share, ana.user_id, 1), shareUse(mail.share, "", 1)];
    model.ana.shared = [];
    model.bea.shared = [ai.share];
    const linesRevoked = byYouLines([
      [ai.share, "active", `Company AI, shared with ${tradersName}, 3 today, at most 3 a person a day`],
      [mail.share, "revoked", "Company Mail, shared with everyone, revoked"],
    ]);
    const revokedState = await stateHolds();
    record.revoke = {
      before, revoked, revoke_page: revokeShown, shared_by_you: revokedLines, after, shown: afterRevoke, nothing,
      state: revokedState.compared,
    };
    if (!row("revoke",
      claimAnswer(before, admittedOnce) && revoked && same(revokedLines, linesRevoked) &&
        claimAnswer(after, notOffered) && same(ids(afterRevoke), model.ana.shared) && nothing && revokedState.held,
      "Company Mail's share, claimed just before, is revoked on Shared by you, which reads it revoked: Ana's next " +
        "claim is refused and her vault offers nothing; the whole state is the model",
      { before, after, shared_by_you: revokedLines, shown: ids(afterRevoke), state: revokedState.compared })) return;

    // -----------------------------------------------------------------------
    // deny_person
    // -----------------------------------------------------------------------
    // The control first: Bea, in Traders, is offered Company AI's share, and
    // a claim through it under the context her request holds is admitted
    // and counted, Bea's 1 beside Ana's 3, the day's 4.
    const beaBefore = await heldClaimOf(ai.share, AI, 1);
    model.share_usage = [
      shareUse(ai.share, ana.user_id, 3), shareUse(ai.share, bea.user_id, 1), shareUse(ai.share, "", 4),
      shareUse(mail.share, ana.user_id, 1), shareUse(mail.share, "", 1),
    ];
    const offeredState = await stateHolds();
    // A deny names the person, by her user id.
    const denied = await block(admin, settings, bea.user_id);
    // The same claim under the same held context is refused as hers, a
    // person who does not stand, and counts nothing.
    const beaAfter = await heldClaimOf(ai.share, AI, 1);
    await open(admin, vault);
    const deniedLines = await sharedByYou(admin);
    // A deny commits three columns of her row together
    // (`Sanctum.Tenancy.Users`): denied, a denial time, and her security
    // generation one above the model's. A share's audience is read at use,
    // so nothing of a share is written; what she is offered is the
    // refusal of a person who does not stand, and the use rows stand as
    // they were. Shared by you reads Company AI's use with hers.
    model.bea.user = {
      ...model.bea.user,
      status: "denied",
      denied_at: IN_WINDOW,
      security_generation: model.bea.user.security_generation + 1,
    };
    model.bea.shared = { refused: "denied" };
    // A denial ends her seat in Traders, so its name no longer counts her.
    const linesDenied = byYouLines([
      [ai.share, "active", `Company AI, shared with ${TRADERS}, made ${traders.made}, 4 today, at most 3 a person a day`],
      [mail.share, "revoked", "Company Mail, shared with everyone, revoked"],
    ]);
    const deniedState = await stateHolds();
    record.deny_person = {
      bea_before: beaBefore, offered_state: offeredState.compared, denied, bea_after: beaAfter,
      shared_by_you: deniedLines, state: deniedState.compared,
    };
    if (!row("deny_person",
      claimAnswer(beaBefore, [{ admitted: true }]) && offeredState.held && denied &&
        claimAnswer(beaAfter, [{ admitted: false, refusal: "denied" }]) && same(deniedLines, linesDenied) &&
        deniedState.held,
      "Bea, in Traders, is offered Company AI's share and her claim through it is admitted and counted; denied at " +
        "the door on Settings' People page, she is offered nothing, the same claim is refused as denied and counts " +
        "nothing, and no share changes; the whole state is the model before and after",
      { bea_before: beaBefore, bea_after: beaAfter, shared_by_you: deniedLines, offered_state: offeredState.compared,
        state: deniedState.compared })) return;

    // -----------------------------------------------------------------------
    // admin_focus
    // -----------------------------------------------------------------------
    await open(admin, settings);
    // The strip, drawn: its Settings link is waited for, so the page's
    // links are read only once the strip shows its own.
    const drawn = await admin.locator("#open-settings")
      .waitFor({ timeout: 30_000 }).then(() => true).catch(() => false);
    const links = await admin.$$eval("a[href]", (els) => els.map((el) => el.getAttribute("href")));
    // A link into Ana's athanor: a path under her segment, spelled either
    // way, or a page that names her athanor as its `a`; never a segment
    // that only begins with hers.
    const anaRoutes = [`/a/${ana.segment}`, `/a/${encodeURIComponent(ana.segment)}`];
    const intoAna = (href) => {
      const url = new URL(href, base);
      return url.searchParams.get("a") === ana.segment ||
        anaRoutes.some((route) => url.pathname === route || url.pathname.startsWith(`${route}/`));
    };
    const listsAna = links.some(intoAna);
    // The visit lands where the refusal sends it, which says what it says
    // of an athanor that does not exist.
    await admin.goto(pagePath(ana.segment, "/vault"));
    const refusedVisit = await told(admin, `You have no athanor at ${ana.segment}.`, 15_000);
    const landed = admin.url();
    const decision = await ask({ op: "focus", athanor_id: ana.athanor_id });
    const adminHtml = await admin.content();
    // Nothing the administrator did here changes anything the model holds.
    const focusedState = await stateHolds();
    record.admin_focus = {
      drawn, links: links.filter((h) => h.startsWith("/a/")), lists_ana: listsAna,
      landed, refusedVisit, decision, state: focusedState.compared,
    };
    row("admin_focus",
      drawn && !listsAna && !intoAna(landed) && refusedVisit &&
        same(decision, { platform_admin: true, in_focus: operator.athanor_id, focus: "not_found" }) &&
        !holdsKey(adminHtml) && focusedState.held,
      "no link on the administrator's page leads into Ana's athanor, a direct visit is refused, and the focus decision " +
        "refuses it; the whole state is the model",
      { lists_ana: listsAna, landed, refused_visit: refusedVisit, decision, state: focusedState.compared });
  } catch (error) {
    row(STEPS[rows.length] || "error", false, "the step ran to its end", String(error && error.stack || error));
  } finally {
    await browser.close();
    await proxy.close();
    const recorded = JSON.stringify({ rows, record }, null, 2);
    // No key, nor a digest of a key or of a typed payload, reached an
    // answer, the record or a question left in the output directory.
    const asks = readdirSync(outDir).filter((f) => f.startsWith("ask-"))
      .map((f) => readFileSync(join(outDir, f), "utf8"));
    const leaked = holdsKey(recorded) || answers.some(holdsKey) || asks.some(holdsKey);
    if (leaked) rows.push({ step: "material", held: false, what: "a key reached an answer or the record", detail: {} });
    writeFileSync(join(outDir, "share-proof.json"),
      JSON.stringify({ viewport: record.viewport, browser: record.browser, rows, record, material_in_answers: leaked }, null, 2));
    const table = [`Viewport: ${viewportName} (${viewport.width}×${viewport.height}), Chromium ${record.browser || "?"}`, "",
      "| Step | Held | What |", "|---|---|---|",
      ...rows.map((r) => `| \`${r.step}\` | ${r.held ? "held" : "FAILED"} | ${r.what} |`)].join("\n");
    writeFileSync(join(outDir, "share-proof.md"), table + "\n");
    console.log(table);
  }
}

main()
  .then(() => process.exit(rows.length === STEPS.length && rows.every((r) => r.held) ? 0 : 1))
  .catch((error) => {
    console.error(error);
    process.exit(1);
  });
