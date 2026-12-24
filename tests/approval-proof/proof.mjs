// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The approval proof, run in the official Playwright image by run.sh
// against `cyfr` releases behind the harness's HTTPS front (README.md):
// home.test and the directory dir.test, whose account pages hold the
// person's passkey (../browser/account.mjs). The person makes her account
// there, sets home.test up by signing in with it, makes her entries on the
// Vault page, and answers, on the line cards her page's system layer
// draws, the credential lines the fixture's runs raise. Each step is one
// row of the record; the proof fails when a row does not hold, and stops
// at the first row a later one rests on.
//
//   account_choices    two OpenAI entries made on the Vault page; a root of
//                      the shipped OpenAI reagent admitted on its
//                      manifest's need; the tincture's run asks its
//                      credential line, the card offers both entries with
//                      the default suggested and none checked, and no
//                      allow until she checks one, then every answer in
//                      view on a phone and at a desk; "This time only" with
//                      OpenAI Home, which she checks, lets that call use
//                      it, inside its destination alone
//   answer_scope       the same run's next call asks again, its card again
//                      checking none; "Always" with OpenAI Work, which she
//                      checks, lets the same caller's next run through with
//                      no card, and her own run is asked, where "Don't
//                      allow" refuses the call and keeps nothing
//   named_entry        a run naming none of her entries is refused at
//                      admission; a run naming OpenAI Home is asked for it,
//                      though an answer allows OpenAI Work, its card
//                      checking OpenAI Home as it opens
//   revocation         OpenAI Work revoked on the Vault page: its next use
//                      is refused, and the next run's card offers OpenAI
//                      Home alone, checked as its one entry
//   destination_match  an entry made with no label, for openrouter.ai,
//                      under a field name of her own, is offered alone to
//                      the shipped OpenRouter reagent's need by its
//                      destination and used under the map from the need's
//                      field to hers
//
// The home's part of a step (installing the tincture, a read of the state,
// an admission, a line asked, a decision read back, a use) is run.sh's,
// asked for through OUT_DIR (`ask-N.json`, answered `answer-N.json`) and
// done by fixture.exs, which returns bounded facts and never material. No
// runner starts and no request is sent anywhere.
//
// Usage: node proof.mjs HOMES_FILE OUT_DIR VIEWPORT

import { createHash, randomBytes, randomUUID } from "node:crypto";
import { mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { confirmInTab, createAccount, passkeys, POPUPS_BLOCKED, sessionCookie, setUp } from "../browser/account.mjs";
import {
  ask as askRunSh, homeOf, launchBrowser, MARKER, pageTokens, readHomes, recordText, redact, redactFrames,
  routedNamed, startProxy, waitFor,
} from "../browser/lib.mjs";

const [homesFile, outDir, viewportName] = process.argv.slice(2);
if (!homesFile || !outDir || !viewportName) {
  console.error("usage: node proof.mjs HOMES_FILE OUT_DIR VIEWPORT");
  process.exit(64);
}

// VAULT_PROOF_VIEWPORT, as run.sh validated it.
const VIEWPORTS = { desktop: { width: 1280, height: 900 }, "720x720": { width: 720, height: 720 } };
const viewport = VIEWPORTS[viewportName];
if (!viewport) {
  console.error("the viewport is desktop or 720x720");
  process.exit(64);
}
mkdirSync(outDir, { recursive: true });

const STEPS = ["account_choices", "answer_scope", "named_entry", "revocation", "destination_match"];
const { homes, routed } = readHomes(homesFile);
const CELL_HOME = homeOf(homes, "home.test");
const DIR = routedNamed(routed, "dir");
const base = CELL_HOME.origin;
// The person's passkeys, held by the proof as their platform keeps them;
// the session cookie and route segment their sign-in leaves; and the
// recovery code and setup token, which no output holds.
const keys = passkeys();
let cookie = null;
let segment = null;
const codes = [];
// The page's system layer: its confirmations, its asks and its line cards.
const LAYER = "#system-layer-dialog";
const rows = [];
const record = { viewport: { name: viewportName, ...viewport } };

// ---------------------------------------------------------------------------
// The line card
// ---------------------------------------------------------------------------
//
// Every selector the proof reads from a question's card, in one place. The
// card is drawn in the dialog of the page's listening layer
// (`#system-layer`): the question's section, the headline above it, its
// entries, its choices and the footer's "Don't allow".
const CARD = {
  dialog: LAYER,
  question: 'section[data-test="question"]',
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
  callerRow: '[data-test="question-caller-row"]',
  callerRowName: "legend",
  dismiss: 'button[data-test="prompt-dismiss"]',
  scroller: '[data-kind="question"]',
  details: 'details[data-test="question-details"]',
  once: "allow_once",
  minutes: "allow_minutes_this_caller",
  always: "allow_always_this_caller",
};
const DONT = "Don't allow";

// ---------------------------------------------------------------------------
// The tincture, the reagents and the person's entries
// ---------------------------------------------------------------------------

const NAME = "approval-probe";
const TINCTURE = `t:local.${NAME}`;
const OPENAI = "r:local.openai";
const OPENROUTER = "r:local.openrouter";
const BEARER = { in: "header", name: "Authorization", template: "Bearer {value}" };

// The tincture run.sh installs: the caller of the OpenAI reagent's runs.
// It declares no need of its own and the two shipped reagents as
// dependencies.
const MANIFEST = {
  name: NAME,
  version: "1.0.0",
  publisher: "local",
  description: "The approval proof's tincture: the caller of two shipped reagents' runs.",
  dependencies: {
    static: [
      { ref: OPENAI, reason: "the probe's chat model" },
      { ref: OPENROUTER, reason: "the probe's second model" },
    ],
  },
  tincture: { entry: "index.html" },
};
const INDEX = "<!doctype html>\n<html><head><title>approval-probe</title></head><body>approval-probe</body></html>\n";

// A run's caller in `Prima.Question.Caller`'s text: her own, or the
// tincture's, by its publisher and name alone, as a tincture's run records
// it (`Opus.Record`).
const PERSON = "person";
const TINCTURE_CALLER = `tincture:local.${NAME}`;

// Each shipped reagent the fixture runs, by the kind the fixture's `ask`
// names it by: its reference, its name, and the host its one need, api_key,
// is asked for (`credential api_key <host>`).
const REAGENTS = {
  openai: { ref: OPENAI, name: "openai", host: "api.openai.com" },
  openrouter: { ref: OPENROUTER, name: "openrouter", host: "openrouter.ai" },
};
const lineOf = (kind) => `credential api_key ${REAGENTS[kind].host}`;

// The needs the shipped OpenAI reagent's manifest declares
// (seed/entries/local/r/openai/2.0.3/cyfr-manifest.json), as a root's
// ingress edge carries them, unbound.
const OPENAI_NEEDS = {
  api_key: { provider: "openai.com", fields: ["OPENAI_API_KEY"], scopes: [], attach: BEARER, disclose: false },
};

// The person's entries. Each key is this run's own, typed in the browser
// and nowhere else; no page, answer or record may hold one.
const hex = () => randomBytes(12).toString("hex");
const WORK = {
  name: "OpenAI Work", provider: "openai.com", field: "OPENAI_API_KEY", host: "api.openai.com", key: `sk-work-${hex()}`,
};
const HOME = {
  name: "OpenAI Home", provider: "openai.com", field: "OPENAI_API_KEY", host: "api.openai.com", key: `sk-home-${hex()}`,
};
const ENTRIES = [WORK, HOME];
// The entry made for the shipped OpenRouter reagent: no label, and one
// field whose name is hers, not the need's.
const ROUTER = {
  name: "My OpenRouter key", provider: "", field: "API key", host: "openrouter.ai", key: `sk-or-${hex()}`,
  // A first line typed with no name in front, which the form refuses.
  refused_first: "no name in front",
};
// Every entry she types a key for.
const TYPED_ENTRIES = [...ENTRIES, ROUTER];
const KEYS = TYPED_ENTRIES.map((e) => e.key);
// A name a run gives that is none of her entries.
const ACCOUNT = "Personal";
// Each entry's id by its name, as the Vault page lists it.
const ids = {};

// The roots the fixture admits, by the execution ids the proof names: A
// and B the tincture's, C her own, D and E the tincture's, and F her own run
// of the OpenRouter reagent.
const ROOT = Object.fromEntries(["a", "b", "c", "d", "e", "f"].map((k) => [k, `exec_${randomUUID()}`]));

const sha256 = (text) => createHash("sha256").update(text).digest("hex");
// The digest of the payload document an entry holds for what the person
// typed, as its owner encodes one (`Sanctum.Vault.Payload`: version 3, the
// one field), in its canonical text; the fixture compares the stored
// payload with it. Neither it nor a digest of a key may reach a page, an
// answer or the record.
const typedDigest = (spec) => sha256(JSON.stringify(canonical({ v: 3, fields: { [spec.field]: spec.key } })));

// ---------------------------------------------------------------------------
// Whole objects
// ---------------------------------------------------------------------------
//
// A claim about something the home holds compares the whole held object
// with the whole object the proof expects, as one equality, after the same
// canonical ordering on both sides: object members by name. A list keeps
// its order on both sides, so an item in another place fails, except where
// its owner defines it as a set: those lists, and only those, are named in
// SETS with the reason, and their items are ordered by their own canonical
// text on both sides.

// The lists compared as sets, by their path from the compared object's
// root, each with the owner that makes it one.
const SETS = {
  "state.entries": "a table's rows: `fixture.exs` `state` reads `vault_entries` with no order, and SQL answers a " +
    "table's rows in none",
  "state.defaults": "a table's rows: `vault_defaults`, read with no order",
  "state.questions": "a table's rows: `questions`, read with no order",
  "state.answers": "a table's rows: `question_answers`, read with no order",
};

function canonical(value, path = "") {
  if (Array.isArray(value)) {
    const items = value.map((item) => canonical(item, `${path}[]`));
    if (!Object.hasOwn(SETS, path)) return items;
    return items.map((item) => [JSON.stringify(item), item])
      .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)).map(([, item]) => item);
  }
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.keys(value).sort()
      .map((key) => [key, canonical(value[key], path === "" ? key : `${path}.${key}`)]));
  }
  return value;
}

// `root` names what is compared, for SETS: "state" for the named state.
const same = (stored, expected, root = "") =>
  JSON.stringify(canonical(stored, root)) === JSON.stringify(canonical(expected, root));
const compared = (stored, expected, root = "") =>
  ({ stored: canonical(stored, root), expected: canonical(expected, root) });

// The destination the person sent for an entry: the host the form held
// when it was sent, over https, nothing else typed.
const sentDestination = (hosts) => ({ hosts: hosts.split(/[\s,]+/).filter(Boolean).map((h) => h.toLowerCase()), scheme: "https" });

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
//            the model holds: what an entry's request implies the owner
//            stores (`requested`), the payload she typed, or a digest the
//            proof computes over what it asked;
//   bound    a clock or server-minted value, held to the bound the table
//            states.
//
// Before the one comparison every field goes through its class: an exact
// or derived field stays as stored, unless its class reads it (the
// payload), and a bound field becomes what the model holds when the bound
// holds. A field the table does not name becomes `{unclassified: true}` and
// a named field a row lacks `{missing: true}`; the model never holds
// either, so either fails the step, and the step's record names the field.

const IN_WINDOW = "inside the run's window";

// Microseconds since the epoch of a UTC time as the home writes it
// (`2026-10-06T10:00:00.123456Z`, the fraction optional), or null.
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

// An instant as one comparable text, whatever fraction it is spelled with.
const instant = (text) => {
  const at = micros(text);
  return at === null ? { unreadable_instant: text } : `instant ${at}`;
};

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
// A default's own id names nothing a person acts on: the default is found
// by its athanor and provider.
const DEFAULT_ID = "a default's own id";
const defaultId = {
  class: "bound",
  bound: "a server-minted id of the `vdf_` form; it names nothing a person acts on, since a default is found by " +
    "its athanor and provider",
  check: (value) => (/^vdf_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(String(value))
    ? DEFAULT_ID : { not_a_default_id: value }),
};
// A standing answer's own id is server-minted. The model names it by the
// answer's identity (its reagent, line, caller and entry), and a question
// a standing answer decided names it by the same, so both are held to one
// row of the same read.
const ANSWER_ID = /^qan_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const answerName = (a) => `the standing answer of ${a.kind}:${a.publisher}.${a.name} on "${a.line}" for ` +
  `${a.caller}, entry ${a.vault_entry_id ?? "none"}, share ${a.share_id ?? "none"}`;
const answerId = {
  class: "bound",
  bound: "a server-minted id of the `qan_` form, named by the identity of its own row",
  check: (value, read) => (ANSWER_ID.test(String(value)) && read.answers[value]) || { not_an_answer_id: value },
};
const standingId = {
  class: "bound",
  bound: "none where the model holds none; otherwise the id of a standing answer of the same read, named by " +
    "that answer's identity",
  check: (value, read) => (value === null ? null : read.answers[value] || { names_no_answer_of_the_read: value }),
};
// A root's deadline, which the fixture's admission set and answered.
const rootDeadline = {
  class: "bound",
  bound: "the deadline the fixture's admission gave the root, as an instant",
  check: (value) => (value === null ? null : instant(value)),
};
// The sealed payload, compared inside the fixture: the proof passes the
// digest of the payload document the person typed, the fixture unseals the
// stored payload as its owner does and answers only the outcome, so neither
// the material nor anything derived from it reaches the proof. Each outcome
// but a match is its own sentence.
const TYPED = "the value she typed";
const PAYLOAD_OUTCOMES = {
  matches: TYPED,
  differs: "the stored payload unseals to another value than she typed",
  does_not_unseal: "the stored payload does not unseal",
  absent: "no payload is stored where she typed one",
};
const typedPayload = {
  class: "derived",
  from: "the digest of the payload document she typed, compared inside the fixture",
  check: (value) => PAYLOAD_OUTCOMES[value] || { unexpected_payload_answer: typeof value },
};

const VAULT_PAGE = "the Vault page lists for it";
const SIGN_IN = "her sign-in named";
const ASKED = "the ask's own read of the question's row named";
const ADMITTED = "the fixture's admission of the root named";
const REQUESTED = "requested, from what she sent for the entry";
const CALL = "SHA-256 of the call's root, number and line, as the fixture asked it";
const LINE_DIGEST = "SHA-256 of the line's text, the digest a host line's answer is given under";

const FIELDS = {
  vault_entries: {
    id: minted(VAULT_PAGE),
    athanor_id: minted(SIGN_IN),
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
  vault_defaults: {
    id: defaultId,
    athanor_id: minted(SIGN_IN),
    provider_hint: exact,
    vault_entry_id: minted(VAULT_PAGE),
    inserted_at: clock,
    updated_at: clock,
  },
  questions: {
    ref: minted(ASKED),
    athanor_id: minted(SIGN_IN),
    user_id: minted(SIGN_IN),
    execution_id: exact,
    attempt_id: minted(ADMITTED),
    root_execution_id: exact,
    ask_no: exact,
    turn_id: exact,
    step_id: exact,
    vault_entry_id: minted(VAULT_PAGE),
    share_id: exact,
    visitor_id: exact,
    request_digest: derived(CALL),
    reagent_ref: minted(ADMITTED),
    release_digest: minted(ADMITTED),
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
    standing_answer_id: standingId,
    decided_at: clock,
  },
  question_answers: {
    id: answerId,
    athanor_id: minted(SIGN_IN),
    user_id: minted(SIGN_IN),
    publisher: exact,
    kind: exact,
    name: exact,
    line: exact,
    declaration_digest: derived(LINE_DIGEST),
    caller: exact,
    effect: exact,
    vault_entry_id: minted(VAULT_PAGE),
    share_id: exact,
    until: exact,
    answered_at: clock,
    question_ref: minted(ASKED),
  },
};

// One stored row of `table`, each field through its class; `problems`
// collects each unclassified or missing field.
function classified(table, row, read, problems) {
  if (!row || typeof row !== "object") return row;
  const fields = FIELDS[table];
  const out = {};
  for (const [name, value] of Object.entries(row)) {
    const spec = Object.hasOwn(fields, name) ? fields[name] : null;
    if (!spec) problems.push(`${table}.${name}: unclassified`);
    out[name] = !spec ? { unclassified: true } : spec.check ? spec.check(value, read) : value;
  }
  for (const name of Object.keys(fields)) {
    if (!Object.hasOwn(row, name)) {
      problems.push(`${table}.${name}: missing`);
      out[name] = { missing: true };
    }
  }
  return out;
}

// Everything the README names, as the home holds it (`fixture.exs`
// `state`), every field through its class, shaped for the one comparison.
function storedState(state, read, problems) {
  const each = (table, list, shape = (r) => r) =>
    (Array.isArray(list) ? list.map((r) => classified(table, shape(r), read, problems)) : list);
  const s = state || {};
  return {
    entries: each("vault_entries", s.entries),
    defaults: each("vault_defaults", s.defaults),
    questions: each("questions", s.questions),
    answers: each("question_answers", s.answers),
  };
}

// ---------------------------------------------------------------------------
// Asking the home
// ---------------------------------------------------------------------------

function row(step, held, what, detail) {
  rows.push({ step, held: !!held, what, detail });
  console.log(outputText(`${held ? "held  " : "FAILED"} ${step}: ${what} — ${JSON.stringify(detail)}`).slice(0, 2000));
  return !!held;
}

const answers = [];
const ask = (request, options) => askRunSh(request, { outDir, timeoutMs: 240_000, answers, ...options });

const MATERIAL = () => [...KEYS, ...KEYS.map(sha256), ...TYPED_ENTRIES.map(typedDigest)];
const holdsKey = (text) => MATERIAL().some((secret) => String(text).includes(secret));
// Every textual writer uses the same known values. Comparisons and material
// detection keep the original values in memory; redaction only changes output.
const knownPageTokens = new Set();
const outputSecrets = () => [cookie, ...codes, ...MATERIAL(), ...knownPageTokens];
const outputText = (text) => redact(text, outputSecrets());
const pagePath = (suffix) => `${base}/a/${encodeURIComponent(segment)}${suffix}`;

// ---------------------------------------------------------------------------
// The browser
// ---------------------------------------------------------------------------

// A page asks its yes or no on the system layer's card, never in the
// browser's own box: any box a page opens is kept here, and refused.
const nativeBoxes = [];

async function browserContext(browser) {
  const context = await browser.newContext({ viewport });
  context.on("page", (page) => page.on("dialog", (dialog) => {
    nativeBoxes.push(dialog.message());
    return dialog.dismiss();
  }));
  return context;
}

// The page's yes on the system layer's card it asked on.
async function answerAsk(page) {
  await page.locator(`${LAYER} [data-kind="ask"] [data-test="ask-act"]`).click({ timeout: 30_000 });
}

async function open(page, url) {
  await page.goto(url);
  await page.waitForSelector(".phx-connected", { timeout: 30_000 });
}

// Words the page shows, a flash among them.
const told = (page, words, timeout = 30_000) =>
  page.getByText(words, { exact: false }).first().waitFor({ timeout }).then(() => true).catch(() => false);

// The person: her account made at dir.test's pages, home.test set up with
// it through its setup link, and the session her browser then holds handed
// to run.sh (`signed_in`), which reads it from the cookie and acts under
// it from then on. Every entry she makes after is a sensitive change she
// confirms with the passkey (`proveHere`).
async function signUp(page) {
  const made = await createAccount(page, keys, { directory: DIR, name: "approval-a", secrets: codes });
  const { token } = await ask({ op: "setup_token" }, { secret: true });
  codes.push(token);
  const setup = made.section === "done" ? await setUp(page, keys, CELL_HOME, token) : { landed: false };
  cookie = setup.landed ? await sessionCookie(page, CELL_HOME) : null;
  const session = cookie ? await ask({ op: "signed_in", cookie }, { secret: true }) : {};
  segment = session.segment || null;
  return { made: made.section, setup, ok: setup.landed && !!segment };
}

// The page's own request, waiting on its record, proven with the passkey at
// the account pages in the tab the system layer opens: what the sign page
// asked and whether home.test's return page confirmed it. The passkey is the
// card's right button, in the footer after the record's panel.
async function proveHere(page, panel) {
  const tab = await confirmInTab(page, keys, CELL_HOME,
    () => page.locator(`${panel} ~ div [data-test="confirm-passkey"]`).click({ timeout: 30_000 }));
  return { what: tab.what, confirmed: tab.confirmed, by: tab.by, error: tab.error || null };
}

// A confirmation the return page took and whose tab then closed itself, as
// the system layer's confirmation promises.
const closedItself = (proven) => proven.confirmed && proven.by === "closed";

// Whether the page may show secret material the proof typed into it. The
// proof types a key in one place alone: the Vault page create form's
// fields (`#vault-create-fields`, `FIELD=value`). It is set before each
// key is filled in, and cleared only once the page is read to hold the key
// nowhere: in no field's value and in none of its text.
let secretOnPage = false;

// Whether the page holds any typed key anywhere it could show it: a field's value or
// the page's text. A page that cannot be read is taken to hold it.
const pageHolds = (page) => page.evaluate((keys) => keys.some((k) =>
  [...document.querySelectorAll("input, textarea")].some((el) => String(el.value || "").includes(k)) ||
    document.body.innerText.includes(k)), KEYS).catch(() => true);

// The key read gone from the page, bounded; the flag is cleared only then.
async function typedAway(page) {
  const gone = await waitFor(async () => !(await pageHolds(page)),
    { timeoutMs: 30_000, stepMs: 200, what: "every typed key gone from the page" }).then(() => true).catch(() => false);
  if (gone) secretOnPage = false;
  return gone;
}

// Each entry's id by its name, as the Vault page lists them: a row of its
// keys shows the name and carries the id.
async function vaultIds(page) {
  await open(page, pagePath("/vault"));
  await page.waitForSelector('#vault-entries [data-test="entry-name"]', { timeout: 30_000 });
  const listed = await page.$$eval('#vault-entries [data-test="entry-name"]', (rows) => rows.map((row) => [
    (row.querySelector('[data-test="entry-title"]') || { textContent: "" }).textContent.trim(),
    row.getAttribute("data-id") || "",
  ]).filter(([name, id]) => name && /^vlt_/.test(id)));
  return Object.fromEntries(listed);
}

// An entry made on the Vault page's form: its name and its host, and under
// the form's Advanced the kind "API key", its provider as the label (left
// empty where it has none) and its one field as FIELD=value, the save
// confirmed with the passkey. The key just added is marked in the list. The
// labels the form suggests, the installed entries' providers, are
// recorded beside it. Keep complete confirmation text for material
// detection: a raw length bound can cut a known value into an
// unrecognizable fragment before redaction.
async function createOnVault(page, spec) {
  await open(page, pagePath("/vault"));
  await page.locator('button[phx-click="show_add"][phx-value-mode="fields"]').click({ timeout: 30_000 });
  const form = page.locator("#vault-create-form");
  await form.waitFor({ timeout: 30_000 });
  const suggested = await page.locator("datalist#vault-create-labels option")
    .evaluateAll((options) => options.map((o) => o.value)).catch(() => []);
  await form.locator("#vault-create-advanced > summary").click();
  await form.locator('select[name="kind"]').selectOption({ label: "API key" });
  await form.locator('input[name="provider_hint"]').fill(spec.provider);
  await form.locator('input[name="name"]').fill(spec.name);
  await form.locator('input[name="destination_hosts"]').fill(spec.host);
  // A line with no name in front is refused under its box, in the fold the
  // refusal draws open, with nothing under the whole form and everything
  // she typed still in its box; the refusal goes as she mends the line.
  let refused = null;
  if (spec.refused_first) {
    await form.locator('#vault-create-fields').fill(spec.refused_first);
    await form.locator('button[type="submit"]').click();
    const under = page.locator('[id^="vault-create-advanced-open-"][open] #vault-create-fields-refusal');
    const shown = await under.waitFor({ timeout: 30_000 }).then(() => true).catch(() => false);
    refused = {
      shown,
      kept: {
        name: await form.locator('input[name="name"]').inputValue(),
        hosts: await form.locator('input[name="destination_hosts"]').inputValue(),
        fields: await form.locator('#vault-create-fields').inputValue(),
      },
      under_form: await page.locator("#vault-create-refusal").count(),
    };
    await form.locator('#vault-create-fields').fill("");
    refused.gone = await under.waitFor({ state: "detached", timeout: 30_000 }).then(() => true).catch(() => false);
    refused.still_open = await page.locator('[id^="vault-create-advanced-open-"][open]').count();
  }
  secretOnPage = true;
  await form.locator('#vault-create-fields').fill(`${spec.field}=${spec.key}`);
  const sent = { hosts: await form.locator('input[name="destination_hosts"]').inputValue() };
  await form.locator('button[type="submit"]').click();
  const panel = `${LAYER} [data-test="confirmation"][data-own="true"]`;
  const confirmation = await page.waitForSelector(panel, { timeout: 30_000 })
    .then((el) => el.innerText()).catch(() => "");
  // What the card says the change it asks about is, open and not under
  // its Details: the key by its name, who asked, the provider she named
  // for it, when she named one, where it may be sent, the field it is
  // stored as and whether reagents may read it, each by its label. The place it is in is the card's own line, read by the
  // steps that own it.
  const said = await page.locator(`${panel} [data-test="confirmation-facts"]`).first().evaluate((facts) =>
    Object.fromEntries([...facts.querySelectorAll("dt")].map((dt) => [
      dt.textContent.replace(/\s+/g, " ").trim(),
      ((dt.nextElementSibling || { textContent: "" }).textContent || "").replace(/\s+/g, " ").trim(),
    ]).filter(([label]) => label !== "In"))).catch(() => ({}));
  const proven = await proveHere(page, panel);
  const created = await page.locator("#vault-entries li.made").first().waitFor({ timeout: 30_000 })
    .then(() => true).catch(() => false);
  const cleared = await typedAway(page);
  return {
    suggested, label: spec.provider, sent, created, cleared, proven, confirmation: confirmation.replace(/\s+/g, " "),
    said, refused,
    said_whole: same(said, {
      Concerning: spec.name, "Asked by": "a browser signed in with a passkey",
      ...(spec.provider ? { Provider: spec.provider } : {}),
      "May be sent to": spec.host, "Stored as": spec.field, "Reagents may read it": "no",
    }),
  };
}

// The line card open on her page, every part the proof reads: the
// question's ref, line and state; the headline and its names; each entry
// offered, in its order, by its identity, with whether it is checked,
// already allowed or suggested; whether the card says none fits; the
// choices offered, in their order; the caller's group's name; and the
// footer's "Don't allow".
function readCard(page) {
  return page.evaluate((c) => {
    const dialog = document.querySelector(c.dialog);
    const question = dialog && dialog.open ? dialog.querySelector(c.question) : null;
    if (!question) return { open: false };
    const text = (el) => (el ? el.textContent.replace(/\s+/g, " ").trim() : null);
    const headline = dialog.querySelector(c.headline);
    const part = (selector) => text(headline && headline.querySelector(selector));
    const group = dialog.querySelector(c.callerRow);
    return {
      open: true,
      ref: question.dataset.ref || null,
      line: question.dataset.line || null,
      state: question.dataset.state || null,
      headline: text(headline),
      caller: part(c.caller),
      reagent: part(c.reagent),
      need: part(c.need),
      host: part(c.host),
      entries: [...dialog.querySelectorAll(`${c.entries} ${c.entry}`)].map((b) => ({
        entry: b.dataset.entry || null,
        checked: b.getAttribute("aria-checked") === "true",
        allowed: b.hasAttribute("data-allowed"),
        suggested: b.hasAttribute("data-suggested"),
      })),
      no_entries: !!dialog.querySelector(c.noEntries),
      choices: [...dialog.querySelectorAll(`${c.choices} ${c.choice}`)].map((b) => b.dataset.choice || null),
      group: text(group && group.querySelector(c.callerRowName)),
      dismiss: text(dialog.querySelector(c.dismiss)),
    };
  }, CARD).catch(() => ({ open: false, unreadable: true }));
}

// An entry's name by the identity a card's entry carries.
const entryName = (value) => {
  const id = String(value).replace(/^vault_entry_id:/, "");
  return Object.keys(ids).find((name) => ids[name] === id) || value;
};
// The card as the proof compares it: each entry by its name.
const shownCard = (card) => (card && card.open
  ? { ...card, entries: card.entries.map(({ entry, ...rest }) => ({ name: entryName(entry), ...rest })) }
  : card);

// The card of the question `ref` once it is open on her page, or what the
// page shows when it does not open.
const cardOf = (page, ref, what) => waitFor(async () => {
  const card = await readCard(page);
  return card.open && card.ref === ref ? card : null;
}, { timeoutMs: 30_000, stepMs: 100, what }).catch(() => readCard(page)).then(shownCard);

// That no card opens on her page within a bounded wait.
const noCard = (page, timeoutMs = 5_000) => waitFor(async () => (await readCard(page)).open,
  { timeoutMs, stepMs: 100, what: "a card" }).then(() => false).catch(() => true);

// A press on the card once its buttons take one: the layer holds them
// while the card changes.
const press = (page, selector) =>
  page.locator(`${selector}:not([aria-disabled="true"])`).click({ timeout: 30_000 });

// The entry `spec` checked on the open card.
async function checkEntry(page, spec) {
  const button = `${CARD.dialog} ${CARD.entry}[data-entry="vault_entry_id:${ids[spec.name]}"]`;
  await press(page, button);
  return page.waitForSelector(`${button}[aria-checked="true"]`, { timeout: 30_000 }).then(() => true)
    .catch(() => false);
}

// The card of `ref` answered by a choice, or by "Don't allow" (`DONT`),
// and then gone from her page.
async function answerCard(page, ref, choice) {
  await press(page, choice === DONT ? `${CARD.dialog} ${CARD.dismiss}`
    : `${CARD.dialog} ${CARD.choice}[data-choice="${choice}"]`);
  return waitFor(async () => {
    const card = await readCard(page);
    return !card.open || card.ref !== ref;
  }, { timeoutMs: 30_000, stepMs: 100, what: "the card answered and gone" }).then(() => true).catch(() => false);
}

// The answers of the open card that are not whole and pressable before a
// scroll, at two phones' sizes and a desk's, Details closed and then open:
// each by its size, Details and words, so none is an empty list. The page's
// own viewport and a closed Details are put back.
const SIZES = [{ width: 390, height: 667 }, { width: 360, height: 640 }, { width: 1280, height: 800 }];
async function hiddenAnswers(page) {
  const summary = page.locator(`${CARD.dialog} ${CARD.details} > summary`);
  const hidden = [];
  for (const open of [false, true]) {
    if (open) await summary.click();
    for (const size of SIZES) {
      await page.setViewportSize(size);
      const seen = await page.evaluate(async (c) => {
        const card = document.querySelector(`${c.dialog} ${c.scroller}`);
        card.scrollTop = 0;
        await new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn)));
        const edge = card.getBoundingClientRect();
        return {
          opened: card.querySelector(c.details).open,
          answers: [...card.querySelectorAll(`${c.choice}, ${c.dismiss}`)].map((button) => {
            const at = button.getBoundingClientRect();
            const middle = at.left + at.width / 2;
            return {
              answer: button.textContent.trim(),
              whole: at.top >= edge.top && at.bottom <= edge.bottom &&
                [at.top + 2, at.bottom - 2].every((y) => button.contains(document.elementFromPoint(middle, y))),
            };
          }),
        };
      }, CARD);
      const where = `${size.width}x${size.height}, Details ${open ? "open" : "closed"}`;
      if (seen.opened !== open || seen.answers.length !== 4) hidden.push(`${where}: not the card expected`);
      hidden.push(...seen.answers.filter((a) => !a.whole).map((a) => `${where}: ${a.answer}`));
    }
  }
  await page.setViewportSize(viewport);
  await summary.click();
  return hidden;
}

// The card a step expects: the question `ref`'s credential line of the
// reagent `kind`, open, asked by the tincture or by her (`caller` null),
// offering `entries` in their order, and every choice in the caller's
// group once one of them is checked. A card never checks an entry for her
// but the one its run named or the one it offers alone, and with none
// checked it offers no allow: no choices and no group, "Don't allow"
// alone (`PrismWeb.SystemLayer.Question.selected/1`, `offered/1`).
const cardExpected = (ref, kind, caller, entries) => {
  const { name, host } = REAGENTS[kind];
  const chosen = entries.some((e) => e.checked);
  return {
    open: true,
    ref,
    line: "credential",
    state: "open",
    headline: `${caller ? `${caller} wants` : "You want"} ${name} to use api_key at ${host}.`,
    caller,
    reagent: name,
    need: "api_key",
    host,
    entries,
    no_entries: false,
    choices: chosen ? [CARD.once, CARD.minutes, CARD.always] : [],
    group: chosen ? `For ${caller || "you"}` : null,
    dismiss: DONT,
  };
};
const offered = (spec, { checked = false, allowed = false, suggested = false } = {}) =>
  ({ name: spec.name, checked, allowed, suggested });

// What a page shows when a step does not hold: a screenshot beside the
// record, taken only while the page holds no key the proof typed
// (`secretOnPage` clear). While it may hold one, no screenshot is taken and
// the record says it was withheld.
async function diagnose(page, name) {
  await page.screenshot({ path: join(outDir, `${name}.png`), fullPage: true }).catch(() => null);
}

async function main() {
  const proxy = await startProxy(readHomes(homesFile));
  const browser = await launchBrowser("chromium", proxy, POPUPS_BLOCKED);
  record.browser = browser.version();
  const page = await (await browserContext(browser)).newPage();
  const frames = [];
  page.on("websocket", (ws) => {
    ws.on("framesent", (f) => frames.push({ dir: "out", data: outputText(f.payload).slice(0, 600) }));
    ws.on("framereceived", (f) => frames.push({ dir: "in", data: outputText(f.payload).slice(0, 600) }));
  });

  try {
    // The proof's own model of everything the README names, changed at each
    // step only by what that step did: the athanor's entries and defaults,
    // its questions and its standing answers. After every step the whole of
    // it is compared with the whole of what the home holds, in one read,
    // every field through its class: a change behind the browser to any of
    // it fails the next step, whichever step that is.
    const model = { entries: [], defaults: [], questions: [], answers: [] };
    const passkey = await signUp(page);
    if (!passkey.ok) {
      record.account_choices = { passkey };
      row("account_choices", false, "the person's account sets home.test up and signs her in", { passkey });
      return;
    }
    const person = await ask({ op: "person" });
    // The database's time as the run starts: the window every stored time
    // is held to opens here, before anything the proof names is made.
    const run = { start: (await ask({ op: "clock" })).now };
    record.run_start = run.start;
    const sent = {};
    const implied = {};

    // The whole state against the model. A standing answer's id is named by
    // the identity of its own row of the same read.
    const stateHolds = async () => {
      const payloads = Object.fromEntries(TYPED_ENTRIES.filter((e) => ids[e.name])
        .map((e) => [ids[e.name], typedDigest(e)]));
      const state = await ask({ op: "state", payloads });
      const stored = Array.isArray(state && state.answers) ? state.answers : [];
      const read = {
        start: run.start,
        now: state && state.now,
        answers: Object.fromEntries(stored.filter((a) => a && ANSWER_ID.test(String(a.id)))
          .map((a) => [a.id, answerName(a)])),
      };
      const problems = [];
      const shaped = storedState(state, read, problems);
      return {
        held: problems.length === 0 && same(shaped, model, "state"),
        compared: { read: { start: read.start, now: read.now }, fields: problems, ...compared(shaped, model, "state") },
      };
    };

    // An entry row as the model holds it: its id as the Vault page lists
    // it, what she sent, what the request implies the owner stores, the
    // state a new entry starts in, the payload she typed and its clock's
    // times; `over` is what a later step changed.
    const entryRow = (spec, over = {}) => ({
      id: ids[spec.name],
      athanor_id: person.athanor_id,
      name: spec.name,
      provider_hint: spec.provider,
      kind: "api_key",
      field_names: JSON.stringify([spec.field]),
      binding_digest: implied[spec.name].binding_digest,
      oauth_endpoints: null,
      oauth_scopes: null,
      destination: implied[spec.name].destination,
      attach_only: true,
      status: "active",
      payload_rev: 0,
      sealed_payload: TYPED,
      last_used_at: null,
      inserted_at: IN_WINDOW,
      updated_at: IN_WINDOW,
      ...over,
    });
    const entryOver = {};
    const setEntries = (specs) => {
      model.entries = specs.map((s) => entryRow(s, entryOver[s.name] || {}));
    };
    const usedEntry = (spec) => {
      entryOver[spec.name] = { ...(entryOver[spec.name] || {}), last_used_at: IN_WINDOW };
    };
    const defaultRow = (provider, spec) => ({
      id: DEFAULT_ID, athanor_id: person.athanor_id, provider_hint: provider, vault_entry_id: ids[spec.name],
      inserted_at: IN_WINDOW, updated_at: IN_WINDOW,
    });

    // The questions as the model holds them, by root and call.
    const questions = {};
    const setQuestion = (key, value) => {
      questions[key] = value;
      model.questions = Object.values(questions);
    };
    // A question row as the model holds it: the call the fixture asked
    // under (`call`: its root, number, reagent kind and caller), the
    // attempt, release and deadline its admission named and the ref the
    // ask's read named, as a question opens; `over` is what its decision
    // changed.
    const questionRow = (call, asked, over = {}) => ({
      ref: asked.row && asked.row.ref,
      athanor_id: person.athanor_id,
      user_id: person.user_id,
      execution_id: ROOT[call.root],
      attempt_id: asked.attempt_id,
      root_execution_id: ROOT[call.root],
      ask_no: call.askNo,
      turn_id: null,
      step_id: null,
      vault_entry_id: null,
      share_id: null,
      visitor_id: null,
      request_digest: sha256(`${ROOT[call.root]} ${call.askNo} ${lineOf(call.kind)}`),
      reagent_ref: asked.reagent_ref,
      release_digest: asked.release_digest,
      line: lineOf(call.kind),
      title: "credential",
      summary: lineOf(call.kind),
      operation: lineOf(call.kind),
      masked: false,
      caller: call.caller === PERSON ? PERSON : TINCTURE_CALLER,
      opened_at: IN_WINDOW,
      deadline: instant(asked.deadline),
      state: "open",
      none_reason: null,
      decided_by: null,
      standing_answer_id: null,
      decided_at: null,
      ...over,
    });
    // Her answer, given on the card: who decided and when, and the entry
    // an allow names.
    const answeredBy = (state, spec = null) => ({
      state, decided_by: person.user_id, decided_at: IN_WINDOW, ...(spec ? { vault_entry_id: ids[spec.name] } : {}),
    });
    // A standing answer as the model holds it, its id named by its
    // identity.
    const standingRow = (kind, caller, spec, questionRef) => {
      const answer = {
        athanor_id: person.athanor_id, user_id: person.user_id, publisher: "local", kind: "r",
        name: REAGENTS[kind].name, line: lineOf(kind), declaration_digest: sha256(lineOf(kind)),
        caller, effect: "allow", vault_entry_id: ids[spec.name], share_id: null, until: null,
        answered_at: IN_WINDOW, question_ref: questionRef,
      };
      return { id: answerName(answer), ...answer };
    };

    // A line asked: the call `askNo` of the root `root`, a run of the
    // reagent `kind` its caller started, naming the entry `connection` or
    // none. Its answer is compared whole but the values its admission
    // names, which the model takes: the decision, the row as the store holds
    // it, and the reagent the release is of.
    const lineAsked = (call, connection = "") => ask({
      op: "ask", caller: call.caller === PERSON ? PERSON : TINCTURE, line: call.kind, root: ROOT[call.root],
      ask_no: call.askNo, connection,
    });
    const askedAs = (asked, call, decision, stored) => {
      const ref = asked && asked.row && asked.row.ref;
      const shown = asked && {
        admitted: asked.admitted, root: asked.root, asked: asked.asked, row: asked.row,
        reagent: String(asked.reagent_ref).split(":").slice(0, 2).join(":"),
        release: /^sha256:[0-9a-f]{64}$/.test(String(asked.release_digest)),
      };
      return same(shown, {
        admitted: true, root: ROOT[call.root], asked: decision === "pending" ? { decision, ref } : decision,
        row: {
          ref, line: lineOf(call.kind), caller: call.caller === PERSON ? PERSON : TINCTURE_CALLER,
          vault_entry_id: null, share_id: null, standing: false, ...stored,
        },
        reagent: REAGENTS[call.kind].ref, release: true,
      });
    };
    // The decision the run reads once she answered, read again while it
    // still waits, bounded.
    const decisionOf = (call) => waitFor(async () => {
      const read = await ask({ op: "decision", root: ROOT[call.root], ask_no: call.askNo });
      return read && read.decision !== "pending" ? read : null;
    }, { timeoutMs: 15_000, stepMs: 250, what: "the decision" }).catch(() => ({ decision: "pending" }));
    const allowedWith = (spec) => ({ decision: "allowed", entry: { vault_entry_id: ids[spec.name] } });
    const DENIED = { decision: "denied", entry: null };
    // A use, compared whole: the request as the proof sent it beside the
    // decision the proof expects for it.
    const useOf = (call, method, url) => ({ root: ROOT[call.root], ask_no: call.askNo, method, url });
    const used = (request) => ask({ op: "use", ...request });
    const admittedBy = (request, fields) => ({ request, admitted: true, fields, attach: BEARER });
    const refusedFor = (request, refusal) => ({ request, admitted: false, ...refusal });

    const openaiFields = { OPENAI_API_KEY: "OPENAI_API_KEY" };

    // -----------------------------------------------------------------------
    // account_choices
    // -----------------------------------------------------------------------
    const published = await ask({ op: "publish", manifest: MANIFEST, index: INDEX });
    const madeWork = await createOnVault(page, WORK);
    const madeHome = await createOnVault(page, HOME);
    Object.assign(ids, await vaultIds(page));
    sent[WORK.name] = sentDestination(madeWork.sent.hosts);
    sent[HOME.name] = sentDestination(madeHome.sent.hosts);
    const listedAll = ENTRIES.every((e) => ids[e.name]);
    const vaultHtml = await page.content();
    const requested = await ask({
      op: "requested",
      entries: ENTRIES.map((e) => ({ provider: e.provider, field: e.field, destination: sent[e.name] })),
    });
    ENTRIES.forEach((e, i) => { implied[e.name] = (requested.entries || [])[i] || {}; });
    // A root of the shipped OpenAI reagent naming no entry stands on its
    // manifest: its need, unbound.
    const admitted = await ask({ op: "admit", reference: OPENAI, connection: "" });
    // The tincture's run asks its credential line; she is on the Vault page,
    // whose layer draws the card. Both entries fit, ranked by name under
    // the same label and fit; OpenAI Work, the openai.com default (the first
    // she made), is suggested. The card checks neither as it opens and
    // offers no allow until she checks one; the allow comes once she does.
    const a1 = { root: "a", askNo: 1, kind: "openai", caller: TINCTURE };
    const askedA1 = await lineAsked(a1);
    const refA1 = askedA1.row && askedA1.row.ref;
    const cardA1 = await cardOf(page, refA1, "root A's first card");
    const cardA1Html = await page.content();
    const homeChecked = await checkEntry(page, HOME);
    const cardA1Checked = shownCard(await readCard(page));
    const hiddenA1 = await hiddenAnswers(page);
    const answeredA1 = await answerCard(page, refA1, CARD.once);
    const decidedA1 = await decisionOf(a1);
    // Its use admits a request inside OpenAI Home's destination, read by the
    // need's own field and attached by the Bearer rule, and refuses one to
    // another host.
    const usesA1 = [
      useOf(a1, "GET", "https://api.openai.com/v1/models"),
      useOf(a1, "GET", "https://openrouter.ai/api/v1/models"),
    ];
    const usedA1 = [await used(usesA1[0]), await used(usesA1[1])];
    // Two entries she made, each the one its request implies, holding what
    // she typed; the first her openai.com default; OpenAI Home used once;
    // the question answered "This time only" with it, and no standing
    // answer.
    usedEntry(HOME);
    setEntries(ENTRIES);
    model.defaults = [defaultRow("openai.com", WORK)];
    setQuestion("a1", questionRow(a1, askedA1, answeredBy("allowed", HOME)));
    const choicesState = await stateHolds();
    record.account_choices = {
      published, passkey, vault: { work: madeWork, home: madeHome }, ids, sent, admitted, asked: askedA1,
      card: cardA1, home_checked: homeChecked, card_checked: cardA1Checked,
      hidden: hiddenA1, answered: answeredA1,
      decided: decidedA1, uses: usedA1,
      roots: ROOT, state: choicesState.compared,
    };
    if (!row("account_choices",
      published.name === NAME && published.version === MANIFEST.version && !!published.entry &&
        listedAll && madeWork.created && madeHome.created && madeWork.cleared && madeHome.cleared &&
        madeWork.said_whole && madeHome.said_whole &&
        [madeWork, madeHome].every((m) => closedItself(m.proven)) &&
        same(admitted, { admitted: true, needs: OPENAI_NEEDS }) &&
        askedAs(askedA1, a1, "pending", { state: "open" }) &&
        same(cardA1, cardExpected(refA1, "openai", NAME, [
          offered(HOME), offered(WORK, { suggested: true }),
        ])) &&
        homeChecked &&
        same(cardA1Checked, cardExpected(refA1, "openai", NAME, [
          offered(HOME, { checked: true }), offered(WORK, { suggested: true }),
        ])) &&
        same(hiddenA1, []) &&
        answeredA1 && same(decidedA1, allowedWith(HOME)) &&
        same(usedA1, [
          admittedBy(usesA1[0], openaiFields),
          refusedFor(usesA1[1], { refusal: "destination_mismatch" }),
        ]) &&
        !holdsKey(vaultHtml) && !holdsKey(cardA1Html) && choicesState.held,
      "two OpenAI entries made on the Vault page, each confirmation's tab closing itself; a root of the OpenAI " +
        "reagent stands on its manifest's need; the tincture's run asks its line and the card offers both, " +
        "OpenAI Work suggested, none checked and no allow until she checks one; \"This time only\" with OpenAI " +
        "Home, which she checks, allows that call, whose use is admitted inside its destination and refused " +
        "outside it; the whole state is the model",
      { admitted, asked: askedA1, card: cardA1, card_checked: cardA1Checked, hidden: hiddenA1,
        decided: decidedA1, uses: usedA1,
        state: choicesState.compared })) {
      return;
    }

    // -----------------------------------------------------------------------
    // answer_scope
    // -----------------------------------------------------------------------
    // The same run's next call asks again: "This time only" covered its
    // number alone. Its card checks none again; she checks OpenAI Work.
    const a2 = { root: "a", askNo: 2, kind: "openai", caller: TINCTURE };
    const askedA2 = await lineAsked(a2);
    const refA2 = askedA2.row && askedA2.row.ref;
    const cardA2 = await cardOf(page, refA2, "root A's second card");
    const workChecked = await checkEntry(page, WORK);
    const cardA2Checked = shownCard(await readCard(page));
    const answeredA2 = await answerCard(page, refA2, CARD.always);
    const decidedA2 = await decisionOf(a2);
    const standing = standingRow("openai", TINCTURE_CALLER, WORK, refA2);
    // A new run of the same caller is decided at once by that answer, and
    // no card opens.
    const b1 = { root: "b", askNo: 1, kind: "openai", caller: TINCTURE };
    const askedB1 = await lineAsked(b1);
    const noCardB1 = await noCard(page);
    // Her own run is another caller: asked again.
    const c1 = { root: "c", askNo: 1, kind: "openai", caller: PERSON };
    const askedC1 = await lineAsked(c1);
    const refC1 = askedC1.row && askedC1.row.ref;
    const cardC1 = await cardOf(page, refC1, "root C's card");
    const answeredC1 = await answerCard(page, refC1, DONT);
    const decidedC1 = await decisionOf(c1);
    // "Always" wrote one standing answer for the tincture and OpenAI Work;
    // root B's question is answered by it; "Don't allow" is a no, once, and
    // writes none.
    model.answers = [standing];
    setQuestion("a2", questionRow(a2, askedA2, answeredBy("allowed", WORK)));
    setQuestion("b1", questionRow(b1, askedB1, {
      state: "allowed", vault_entry_id: ids[WORK.name], standing_answer_id: standing.id, decided_at: IN_WINDOW,
    }));
    setQuestion("c1", questionRow(c1, askedC1, answeredBy("denied")));
    const scopeState = await stateHolds();
    record.answer_scope = {
      asked: { a2: askedA2, b1: askedB1, c1: askedC1 }, cards: { a2: cardA2, a2_checked: cardA2Checked, c1: cardC1 },
      work_checked: workChecked,
      answered: { a2: answeredA2, c1: answeredC1 }, decided: { a2: decidedA2, c1: decidedC1 }, no_card_b1: noCardB1,
      state: scopeState.compared,
    };
    if (!row("answer_scope",
      askedAs(askedA2, a2, "pending", { state: "open" }) &&
        same(cardA2, cardExpected(refA2, "openai", NAME, [
          offered(HOME), offered(WORK, { suggested: true }),
        ])) &&
        workChecked &&
        same(cardA2Checked, cardExpected(refA2, "openai", NAME, [
          offered(HOME), offered(WORK, { checked: true, suggested: true }),
        ])) &&
        answeredA2 && same(decidedA2, allowedWith(WORK)) &&
        askedAs(askedB1, b1, allowedWith(WORK), { state: "allowed", vault_entry_id: ids[WORK.name], standing: true }) &&
        noCardB1 &&
        askedAs(askedC1, c1, "pending", { state: "open" }) &&
        same(cardC1, cardExpected(refC1, "openai", null, [
          offered(HOME), offered(WORK, { suggested: true }),
        ])) &&
        answeredC1 && same(decidedC1, DENIED) && scopeState.held,
      "root A's next call asks again, its card checking none, and \"Always\" with OpenAI Work, which she checks, " +
        "stands for the tincture alone: its next run is allowed OpenAI Work with no card, her own run is asked, " +
        "none checked, and \"Don't allow\" denies it and keeps nothing; the whole state is the model",
      { asked: { a2: askedA2, b1: askedB1, c1: askedC1 }, cards: { a2: cardA2, a2_checked: cardA2Checked, c1: cardC1 },
        decided: { a2: decidedA2, c1: decidedC1 }, no_card_b1: noCardB1, state: scopeState.compared })) return;

    // -----------------------------------------------------------------------
    // named_entry
    // -----------------------------------------------------------------------
    // A run naming none of her live entries is refused before anything is
    // read; one naming an entry of hers stands on the same need.
    const unnamed = await ask({ op: "admit", reference: OPENAI, connection: ACCOUNT });
    const named = await ask({ op: "admit", reference: OPENAI, connection: HOME.name });
    // The tincture's run naming OpenAI Home is asked for it: the standing
    // answer allows OpenAI Work, not the entry the run names. The question
    // opens naming that entry, and the card lists the allowed entry first.
    const d1 = { root: "d", askNo: 1, kind: "openai", caller: TINCTURE };
    const askedD1 = await lineAsked(d1, HOME.name);
    const refD1 = askedD1.row && askedD1.row.ref;
    const cardD1 = await cardOf(page, refD1, "root D's card");
    // As the card opens it checks the entry the run named, which its caller
    // chose; the allowed and suggested marks check nothing
    // (`PrismWeb.SystemLayer.Question.selected/1`).
    const checkedOnOpen = cardD1 && cardD1.open ? cardD1.entries.filter((e) => e.checked).map((e) => e.name) : null;
    const answeredD1 = await answerCard(page, refD1, CARD.once);
    const decidedD1 = await decisionOf(d1);
    setQuestion("d1", questionRow(d1, askedD1, answeredBy("allowed", HOME)));
    const namedState = await stateHolds();
    record.named_entry = {
      unnamed, named, asked: askedD1, card: cardD1, checked_on_open: checkedOnOpen,
      answered: answeredD1, decided: decidedD1, state: namedState.compared,
    };
    if (!row("named_entry",
      same(unnamed, { admitted: false, refusal: "connection_not_granted" }) &&
        same(named, { admitted: true, needs: OPENAI_NEEDS }) &&
        askedAs(askedD1, d1, "pending", { state: "open", vault_entry_id: ids[HOME.name] }) &&
        same(cardD1, cardExpected(refD1, "openai", NAME, [
          offered(WORK, { allowed: true, suggested: true }), offered(HOME, { checked: true }),
        ])) &&
        answeredD1 && same(decidedD1, allowedWith(HOME)) && namedState.held,
      `a run naming "${ACCOUNT}", none of her entries, is refused at admission (connection_not_granted); the ` +
        "tincture's run naming OpenAI Home is asked for it though OpenAI Work is allowed, its card checking " +
        "OpenAI Home as it opens, and \"This time only\" allows that call; the whole state is the model",
      { unnamed, named, asked: askedD1, card: cardD1, checked_on_open: checkedOnOpen, decided: decidedD1,
        state: namedState.compared })) return;

    // -----------------------------------------------------------------------
    // revocation
    // -----------------------------------------------------------------------
    await open(page, pagePath("/vault"));
    await page.locator(`[data-test="entry-manage"][phx-value-id="${ids[WORK.name]}"]`).click({ timeout: 30_000 });
    await page.locator(`button[phx-click="ask_revoke"][phx-value-id="${ids[WORK.name]}"]`).click({ timeout: 30_000 });
    await answerAsk(page);
    // The one reagent whose standing answer names it asks its line again.
    const revoked = await told(page, "Will ask again: ");
    // Root B's decided entry, held to its next use, is refused.
    const b1Use = useOf(b1, "GET", "https://api.openai.com/v1/models");
    const usedB1 = await used(b1Use);
    // The tincture's next run asks: the standing answer names an entry no
    // longer live, which allows nothing, and the card offers OpenAI Home
    // alone.
    const e1 = { root: "e", askNo: 1, kind: "openai", caller: TINCTURE };
    const askedE1 = await lineAsked(e1);
    const refE1 = askedE1.row && askedE1.row.ref;
    const cardE1 = await cardOf(page, refE1, "root E's card");
    const answeredE1 = await answerCard(page, refE1, DONT);
    const decidedE1 = await decisionOf(e1);
    // OpenAI Work is revoked; its standing answer stays.
    entryOver[WORK.name] = { ...(entryOver[WORK.name] || {}), status: "revoked" };
    setEntries(ENTRIES);
    setQuestion("e1", questionRow(e1, askedE1, answeredBy("denied")));
    const revokedState = await stateHolds();
    record.revocation = {
      revoked, use: usedB1, asked: askedE1, card: cardE1, answered: answeredE1, decided: decidedE1,
      native_boxes: nativeBoxes, state: revokedState.compared,
    };
    if (!row("revocation",
      revoked && nativeBoxes.length === 0 &&
        same(usedB1, refusedFor(b1Use, { refusal: "entry_unavailable", status: "revoked" })) &&
        askedAs(askedE1, e1, "pending", { state: "open" }) &&
        same(cardE1, cardExpected(refE1, "openai", NAME, [offered(HOME, { checked: true })])) &&
        answeredE1 && same(decidedE1, DENIED) && revokedState.held,
      "OpenAI Work revoked on the Vault page, asked on the system layer's card and in no browser box: root B's " +
        "next use of it is refused, and the tincture's next run asks again, its card offering OpenAI Home alone; " +
        "the whole state is the model",
      { revoked, native_boxes: nativeBoxes, use: usedB1, card: cardE1, decided: decidedE1,
        state: revokedState.compared })) return;

    // -----------------------------------------------------------------------
    // destination_match
    // -----------------------------------------------------------------------
    const madeRouter = await createOnVault(page, ROUTER);
    Object.assign(ids, await vaultIds(page));
    sent[ROUTER.name] = sentDestination(madeRouter.sent.hosts);
    const requestedRouter = await ask({
      op: "requested", entries: [{ provider: ROUTER.provider, field: ROUTER.field, destination: sent[ROUTER.name] }],
    });
    implied[ROUTER.name] = (requestedRouter.entries || [])[0] || {};
    // Her new entry, with no label and so no provider's default.
    setEntries([...ENTRIES, ROUTER]);
    const routerMadeState = await stateHolds();
    // Her own run of the shipped OpenRouter reagent asks its line: no
    // OpenAI entry fits openrouter.ai, and hers is offered alone, checked.
    const f1 = { root: "f", askNo: 1, kind: "openrouter", caller: PERSON };
    const askedF1 = await lineAsked(f1);
    const refF1 = askedF1.row && askedF1.row.ref;
    const cardF1 = await cardOf(page, refF1, "root F's card");
    // The card as she sees it, kept beside the record while the page holds
    // no key she typed.
    const pictured = !secretOnPage && !(await pageHolds(page)) &&
      await page.screenshot({ path: join(outDir, "approval-proof-destination-match.png"), fullPage: true })
        .then(() => "approval-proof-destination-match.png").catch(() => null);
    const cardF1Html = await page.content();
    const answeredF1 = await answerCard(page, refF1, CARD.once);
    const decidedF1 = await decisionOf(f1);
    // Its use reads her field "API key" for the need's OPENROUTER_API_KEY.
    const f1Use = useOf(f1, "GET", "https://openrouter.ai/api/v1/models");
    const usedF1 = await used(f1Use);
    usedEntry(ROUTER);
    setEntries([...ENTRIES, ROUTER]);
    setQuestion("f1", questionRow(f1, askedF1, answeredBy("allowed", ROUTER)));
    const routerState = await stateHolds();
    // Each part's verdict, so a failed row names the part that did not hold.
    const parts = {
      made: madeRouter.created && madeRouter.cleared && !!ids[ROUTER.name],
      said: madeRouter.said_whole,
      refused_under_its_field: same(madeRouter.refused, {
        shown: true, kept: { name: ROUTER.name, hosts: ROUTER.host, fields: ROUTER.refused_first },
        under_form: 0, gone: true, still_open: 1,
      }),
      tab_closed: closedItself(madeRouter.proven),
      made_state: routerMadeState.held,
      asked: askedAs(askedF1, f1, "pending", { state: "open" }),
      shown: same(cardF1, cardExpected(refF1, "openrouter", null, [offered(ROUTER, { checked: true })])),
      no_key_shown: !holdsKey(cardF1Html),
      answered: answeredF1,
      decided: same(decidedF1, allowedWith(ROUTER)),
      used: same(usedF1, admittedBy(f1Use, { OPENROUTER_API_KEY: ROUTER.field })),
      state: routerState.held,
    };
    record.destination_match = {
      vault: madeRouter, id: ids[ROUTER.name], sent: sent[ROUTER.name], made_state: routerMadeState.compared,
      asked: askedF1, card: cardF1, screenshot: pictured || null, decided: decidedF1, use: usedF1,
      state: routerState.compared, parts,
    };
    row("destination_match",
      Object.values(parts).every(Boolean),
      `"${ROUTER.name}", made on the Vault page with no label for ${ROUTER.host} under the field ` +
        `"${ROUTER.field}", is offered alone to the shipped OpenRouter reagent's need by its destination; ` +
        `"This time only" allows it, and its use reads "${ROUTER.field}" for OPENROUTER_API_KEY by the Bearer ` +
        "rule; the whole state is the model",
      { parts, card: cardF1, decided: decidedF1, use: usedF1, state: routerState.compared });
  } catch (error) {
    row(STEPS[rows.length] || "error", false, "the step ran to its end", String(error && error.stack || error));
  } finally {
    const failed = rows.length !== STEPS.length || !rows.every((r) => r.held);
    if (failed) {
      // The screenshot, unless the page could show a key she typed: then it
      // is withheld, and the record says so with lib.mjs's MARKER.
      const screenshot = { secret_on_page: secretOnPage };
      if (secretOnPage) {
        screenshot.withheld = `${MARKER}: withheld, since the page could show a key she typed`;
      } else {
        await diagnose(page, "approval-proof");
        screenshot.file = "approval-proof.png";
      }
      record.screenshot = screenshot;
      // Collect the page's tokens before closing it. Every later writer,
      // including an error while closing, keeps these values redacted too.
      for (const token of await pageTokens(page)) knownPageTokens.add(token);
      writeFileSync(join(outDir, "approval-proof-frames.json"),
        JSON.stringify(redactFrames(frames.slice(-40), outputSecrets()), null, 1));
    }
    await browser.close();
    await proxy.close();
    // No key, nor a digest of a key or of a typed payload, reached an
    // answer, the record or a question left in the output directory.
    const recorded = JSON.stringify({ rows, record });
    const asks = readdirSync(outDir).filter((f) => f.startsWith("ask-"))
      .map((f) => readFileSync(join(outDir, f), "utf8"));
    const leaked = holdsKey(recorded) || answers.some(holdsKey) || asks.some(holdsKey);
    if (leaked) rows.push({ step: "material", held: false, what: "a key reached an answer or the record", detail: {} });
    writeFileSync(join(outDir, "approval-proof.json"), recordText({
      viewport: record.viewport, browser: record.browser, rows, record, material_in_answers: leaked,
    }, outputSecrets()));
    const table = [`Viewport: ${viewportName} (${viewport.width}×${viewport.height}), Chromium ${record.browser || "?"}`, "",
      "| Step | Held | What |", "|---|---|---|",
      ...rows.map((r) => `| \`${r.step}\` | ${r.held ? "held" : "FAILED"} | ${r.what} |`)].join("\n");
    const shownTable = outputText(table);
    writeFileSync(join(outDir, "approval-proof.md"), shownTable + "\n");
    console.log(shownTable);
  }
}

main()
  .then(() => process.exit(rows.length === STEPS.length && rows.every((r) => r.held) ? 0 : 1))
  .catch((error) => {
    console.error(outputText(String(error && error.stack || error)));
    process.exit(1);
  });
