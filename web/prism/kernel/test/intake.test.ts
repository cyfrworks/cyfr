// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { mock, test } from "node:test";

import { fromBase64Url, toBase64Url, utf8 } from "../src/bytes.ts";
import { GUARD_MS, Guard } from "../src/guard.ts";
import { Confirmations, ELSEWHERE_DONE } from "../src/confirm.ts";
import { Forms } from "../src/forms.ts";
import { type Credential, destinationOf, documentOf, newEntry, readIntake, sealedPut, tradedAt, unfit } from "../src/intake.ts";
import { misplaced, placeAt, placementOf } from "../src/placement.ts";
import { isPlaced } from "../../shared/src/called.ts";
import { misdirected } from "../../shared/src/destinations.ts";
import { canonical } from "../src/jcs.ts";
import { copied } from "../src/outcome.ts";
import { refused } from "../src/wire/rejection.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { type FakeDocument, type FakeElement, FakeStore, type Json, LENT, LENT_IN, fakeDocument, hand, opensShare, send, settle, unguarded, until, watchedBy, wired, known } from "./fakes.ts";
import { ME, OTHER_PERSON } from "./stub-roster.ts";
import { curve, open } from "./teller.ts";

const HOME = "abcdefghijklmnop";
const ATHANOR = "ath_01a09fee-045b-770b-b745-a62792bb8798";
const SECRET = "sk-test-not-a-real-key-4729";
const CARD = "card_01a09fee-045b-770b-b745-a62792bb8798";
const confirm = { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: CARD };

async function teller() {
  const key = await crypto.subtle.generateKey(curve, true, ["deriveBits"]);
  const point = new Uint8Array(await crypto.subtle.exportKey("raw", key.publicKey));
  return { key, intake: { home: HOME, athanor: ATHANOR, kid: "k1", public_key: toBase64Url(point) } };
}

/** What is sent nowhere is bound to this: no host, by no method. */
const NOWHERE = { hosts: [], scheme: "https", port: 443, methods: [], paths: [] };

/** The binding a home rebuilds of what a `vault.put` says. */
function bindingOf({ entry, revision, kind, destination = NOWHERE, placement, disclosable, client }: Json): Json {
  const oauth = client ? { oauth: { client_id: client.id, token_endpoint: client.exchange_url } } : {};
  return { home: HOME, athanor: ATHANOR, entry, revision, kind, destination, ...(placement ? { placement } : {}), disclosable, ...oauth };
}

/** Opens a `vault.put` as a home's teller does: under the binding its own arguments spell. */
async function opened(key: CryptoKeyPair, args: Json): Promise<Json> {
  const { sealed } = args;
  const binding = bindingOf(args);
  const plain = await open(
    key,
    utf8(`cyfr-teller/v1/intake${sealed.kid}`),
    utf8(canonical(binding)),
    fromBase64Url(sealed.enc)!,
    fromBase64Url(sealed.ciphertext)!,
  );
  return JSON.parse(new TextDecoder().decode(plain));
}

const typed: Credential = {
  name: "OpenAI",
  kind: "api_key",
  destination: { hosts: ["api.openai.com"], scheme: "https", port: 443, methods: ["POST"], paths: ["/v1"] },
  placement: "authorization: Bearer {}",
  disclosable: false,
};
/** What a key is sealed as. */
const KEPT = documentOf("api_key", SECRET);

test("a new entry's id is a version 7 UUID of now", () => {
  const entry = newEntry(0x0123456789ab);
  assert.match(entry, /^ent_01234567-89ab-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  assert.notEqual(entry, newEntry(0x0123456789ab));
});

test("an intake is read whole or not at all", async () => {
  const { intake } = await teller();
  assert.deepEqual(readIntake({ intake }), intake);
  for (const answer of [null, {}, { intake: { ...intake, public_key: "BHB1YmxpYw" } }, { intake: { ...intake, kid: "" } }, { intake: { ...intake, home: 7 } }]) {
    assert.equal(readIntake(answer), undefined);
  }
});

test("a secret is sealed to the teller under the binding the call's own arguments spell", async () => {
  const { key, intake } = await teller();
  const args = await sealedPut(intake, typed, KEPT);
  assert.deepEqual(Object.keys(args).sort(), ["destination", "disclosable", "entry", "kind", "name", "placement", "revision", "sealed"]);
  assert.deepEqual([args.revision, args.disclosable, args.sealed.kid, args.sealed.enc.length], [1, false, "k1", 87]);
  assert.equal(JSON.stringify(args).includes(SECRET), false);
  assert.deepEqual(await opened(key, args), { value: SECRET });

  // Any other fact than those it was sealed under, and it does not open.
  for (const changed of [
    { destination: { ...typed.destination, hosts: ["api.openai.com", "evil.example"] } },
    { destination: { ...typed.destination, paths: [] } },
    { placement: "x-note: {}" },
    { placement: undefined },
    { disclosable: true },
    { kind: "chat" },
    { kind: "signing" },
    { revision: 2 },
    { entry: newEntry() },
    { sealed: { ...args.sealed, kid: "k2" } },
  ]) {
    await assert.rejects(opened(key, { ...args, ...changed }), JSON.stringify(changed));
  }
  // The name is no part of the binding: it is a label, and may change.
  assert.deepEqual(await opened(key, { ...args, name: "Other" }), { value: SECRET });
});

test("every kind a person enters is sealed as the vectors have it: its document, and the binding its arguments spell", async () => {
  const { key, intake } = await teller();
  const { cases } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/teller_intake.json", import.meta.url), "utf8")) as { cases: Json[] };
  const kinds = new Set<string>();
  for (const { why, binding, aad, document } of cases) {
    kinds.add(binding.kind);
    const { kind, disclosable, oauth } = binding;
    const destination = kind === "signing" || kind === "bundle" ? undefined : binding.destination;
    if (!destination) assert.deepEqual(binding.destination, NOWHERE, why);
    const client = oauth && { client: { id: oauth.client_id, sign_in_url: "https://oauth2.example.com/auth", exchange_url: oauth.token_endpoint } };
    if (oauth) assert.deepEqual(tradedAt(oauth.token_endpoint), destination);
    const held = JSON.parse(document);
    const typed = kind === "bundle" ? held : documentOf(kind, Object.values<string>(held)[0]!);
    assert.equal(unfit(kind, typed), undefined, why);
    const args = await sealedPut(intake, { name: "It", kind, ...(destination ? { destination } : {}), ...(binding.placement ? { placement: binding.placement } : {}), disclosable, provider: "Example", ...client }, typed, { entry: binding.entry, revision: binding.revision });
    assert.equal(canonical(bindingOf(args)), aad, why);
    assert.equal(canonical(await opened(key, args)), document, why);
    assert.deepEqual([args.provider, args.client], ["Example", client?.client], why);
  }
  assert.deepEqual([...kinds].sort(), ["api_key", "bundle", "chat", "oauth_client", "registry", "signing"]);
});

test("what a kind's secret cannot be is said before anyone signs, as its teller would say it after", () => {
  // crates/teller/src/document.rs, `a_document_has_its_kinds_fields_and_no_other`.
  const cases: [Credential["kind"], string, boolean][] = [
    ["api_key", "sk-a/b+c=", true], ["api_key", "sk-a ", false], ["api_key", "s k", false], ["api_key", "sk\r\nx: y", false], ["api_key", "\u00e9", false], ["api_key", 'a"b', false], ["api_key", "a\\b", false],
    ["registry", "dXNlcjpwYXNz", true], ["registry", "user pass", false],
    ["chat", "123:AB-c_d", true], ["chat", "12/3", false], ["chat", "123?x", false], ["chat", "123%2f", false],
    ["signing", 'a "quoted" one', true], ["signing", "a\nb", false],
    ["oauth_client", "GOCSPX-a b", true], ["oauth_client", "\u00e9", false],
    ["bundle", "-----BEGIN\nx\u0001\u00e9", true],
  ];
  const as = (kind: Credential["kind"], value: string) => (kind === "bundle" ? { one: value } : documentOf(kind, value));
  for (const [kind, value, fits] of cases) assert.equal(unfit(kind, as(kind, value)) === undefined, fits, `${kind} ${JSON.stringify(value)}`);
  for (const kind of ["api_key", "bundle"] as const) {
    assert.equal(unfit(kind, as(kind, "")), "Type the credential.");
    assert.equal(unfit(kind, as(kind, "x".repeat(8192))), undefined);
    assert.equal(unfit(kind, as(kind, "x".repeat(8193))), "That is too long for a credential.");
  }
  assert.equal(unfit("bundle", { a: "x".repeat(8192), b: "x".repeat(8192) }), "That is too long for a credential.");
});

test("whoever pasted a secret that was hidden already is told so, whichever kind it is for", () => {
  // The same file, `no_credential_is_the_mask_itself`.
  const hidden = "This was hidden where you copied it: it reads [REDACTED]. Copy it from where it is shown in full.";
  const as = (kind: Credential["kind"], value: string) => (kind === "bundle" ? { id: "AKIA", key: value } : documentOf(kind, value));
  for (const kind of ["api_key", "registry", "chat", "signing", "oauth_client", "bundle"] as const) {
    for (const value of ["[REDACTED]", "Bearer [REDACTED]"]) assert.equal(unfit(kind, as(kind, value)), hidden, `${kind} ${value}`);
  }
  for (const value of ["REDACTED", "[REDACTED", "[REDACTED]x", "x[REDACTED]", "[REDACTED] x"]) assert.equal(unfit("signing", as("signing", value)), undefined, value);
});

test("a client's secret goes to the one address it is traded at, over HTTPS", () => {
  const at = { hosts: ["id.example"], scheme: "https", methods: ["POST"] };
  assert.deepEqual(tradedAt("https://id.example/token/"), { ...at, port: 443, paths: ["/token"] });
  assert.deepEqual(tradedAt("https://id.example:8443/o/token"), { ...at, port: 8443, paths: ["/o/token"] });
  for (const address of ["", "id.example/token", "http://id.example/token", "javascript:alert(1)"]) assert.equal(tradedAt(address), undefined, address);
});

test("a destination is held in the home's one form of it before it is shown, sealed or sent", async () => {
  // crates/prima/src/dest.rs, `PathPrefix::parse`: a path loses the slash it ends in, and `/` stays.
  assert.deepEqual(destinationOf("API.OpenAI.com", "/v1/\n/\n /v1 \n\n/a/b/\n/c,/d", "post, get").paths, ["/v1", "/", "/v1", "/a/b", "/c,/d"]);
  assert.deepEqual(destinationOf(" Api.Example.COM,b.example ", "", "post get"), {
    hosts: ["api.example.com", "b.example"],
    scheme: "https",
    port: 443,
    methods: ["POST", "GET"],
    paths: [],
  });

  // Typed as `/v1/`, the secret opens under the binding the home rebuilds, which says `/v1`.
  const { key, intake } = await teller();
  const destination = destinationOf("api.openai.com", "/v1/", "POST");
  const args = await sealedPut(intake, { ...typed, destination }, KEPT);
  assert.deepEqual(args.destination?.paths, ["/v1"]);
  assert.deepEqual(await opened(key, { ...args, destination: { ...destination, paths: ["/v1"] } }), { value: SECRET });
  await assert.rejects(opened(key, { ...args, destination: { ...destination, paths: ["/v1/"] } }));
});

test("where in a request a secret goes is held in the home's one form of it, and is judged as the home judges it", () => {
  const { comment: _, cases, refused: others, typed, ...more } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/placements.json", import.meta.url), "utf8")) as Record<"comment" | "cases" | "refused" | "typed", Json[]>;
  assert.deepEqual(more, {});
  for (const { typed: said, held } of typed) assert.equal(placementOf(said), held);
  for (const { placement, in: where, socket } of cases) {
    // One that is held already is typed as it is.
    assert.equal(placementOf(placement), placement);
    assert.equal(misplaced(placement, "chat"), undefined, placement);
    // A bot's token alone goes in a path or a socket.
    for (const kind of ["api_key", "registry", "oauth"]) assert.equal(misplaced(placement, kind) === undefined, where !== "path" && !socket, `${placement} of ${kind}`);
  }
  for (const { placement, why } of others) assert.ok(misplaced(placement, "chat"), why);
  assert.deepEqual(["api_key", "bundle", "chat", "oauth", "oauth_client", "registry", "signing"].filter(isPlaced), ["api_key", "chat", "oauth", "registry"]);
});

test("a secret goes where the service at its hosts reads it", () => {
  for (const [kind, host, placement] of [
    ["chat", "api.telegram.org", "/bot{}"],
    ["chat", "slack.com", "authorization: Bearer {}"],
    ["chat", "graph.facebook.com", "authorization: Bearer {}"],
    ["chat", "discord.com", "socket /d/token + authorization: Bot {}"],
    ["chat", "*.discord.gg", "socket /d/token + authorization: Bot {}"],
    ["api_key", "api.anthropic.com", "x-api-key: {}"],
    ["api_key", "generativelanguage.googleapis.com", "x-goog-api-key: {}"],
    ["api_key", "api.openai.com", "authorization: Bearer {}"],
    // It is the host that says so, and the kind: no name that only ends alike.
    ["api_key", "notapi.anthropic.com.example", "authorization: Bearer {}"],
    ["api_key", "api.telegram.org", "authorization: Bearer {}"],
    ["chat", "nodiscord.com", ""],
    ["chat", "chat.example", ""],
  ] as const) {
    const fits = placeAt(kind, ["other.example", host]);
    assert.equal(fits.placement, placement, `${kind} at ${host}`);
    if (placement) assert.equal(misplaced(placement, kind), undefined);
  }
});

test("the form seals what was typed, sends only what is sealed, and waits for the signature", async () => {
  fakeDocument();
  const { key, intake } = await teller();
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const store = new FakeStore();
  const forms = new Forms(new Confirmations(sync, store, "https://accounts.example", () => {}, () => {}), () => false, known(new Guard(unguarded())), { alone() {}, shown() {}, copy: async () => ({ ok: {} }), changed() {} });
  const dialog = forms.dialog as unknown as FakeElement;

  const filled = forms.secret();
  const [name, secret, hosts, methods, placement] = dialog.querySelectorAll("input") as FakeElement[];
  const [paths] = dialog.querySelectorAll("textarea") as FakeElement[];
  const [kind] = dialog.querySelectorAll("select") as FakeElement[];
  assert.deepEqual([kind?.value, methods?.value, placement?.value], ["api_key", "POST", "authorization: Bearer {}"]);
  // No browser offers to keep a secret, no keyboard learns it, and nothing checks how it is spelled.
  assert.deepEqual(["type", "autocomplete", "autocorrect", "autocapitalize", "spellcheck"].map((of) => secret?.getAttribute(of)), ["password", "one-time-code", "off", "none", "false"]);
  name!.value = " OpenAI ";
  secret!.value = SECRET;
  hosts!.value = "API.OpenAI.com, api.example.com";
  paths!.value = "/v1/";
  methods!.value = "post";
  placement!.value = "X-API-Key: {}";
  send(dialog);

  const asked = home.sent.at(-1) as Json;
  assert.deepEqual([asked.op, asked.args], ["vault.intake", {}]);
  home.say({ t: "ret", id: asked.id, ok: { intake } });
  await until(() => home.sent.at(-1)?.op === "vault.put");

  const put = home.sent.at(-1) as Json;
  assert.equal(put.op, "vault.put");
  assert.deepEqual(put.args.destination, { hosts: ["api.openai.com", "api.example.com"], scheme: "https", port: 443, methods: ["POST"], paths: ["/v1"] });
  assert.deepEqual([put.args.name, put.args.kind, put.args.placement, put.args.disclosable, put.args.revision], ["OpenAI", "api_key", "x-api-key: {}", false, 1]);
  assert.deepEqual(await opened(key, put.args), { value: SECRET });
  // The form shows where it goes as it was bound, not as it was typed.
  assert.deepEqual([hosts?.value, paths?.value, methods?.value, placement?.value], ["api.openai.com, api.example.com", "/v1", "POST", "x-api-key: {}"]);
  // The secret is in nothing the kernel sent or kept, and in the form until that is over.
  assert.equal(JSON.stringify(home.sockets).includes(SECRET), false);

  home.say({ t: "ret", id: put.id, refusal: confirm });
  assert.deepEqual(await filled, { state: "signing" });
  assert.deepEqual([dialog.open, secret?.value], [false, ""]);
  assert.equal(JSON.stringify([...store.held]).includes(SECRET), false);
  assert.deepEqual(Object.keys(JSON.parse(store.getItem("cyfr.waiting") ?? "{}")), [CARD]);

  // Once the call was made again and stored, its entry is a bot a chat can name.
  forms.done({ op: "vault.put", args: { ...put.args, kind: "chat" }, idem: put.idem }, { ok: { stored: { entry: put.args.entry, revision: 1 } } });
  // That it is stored has no page of its own: the page it was asked from shows it.
  assert.deepEqual(dialog.querySelectorAll("h2").map((made) => made.textContent), []);
  // The home says which are stored: this tab need not be the one that stored them.
  void forms.pair();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { entries: { entries: [{ entry: put.args.entry, name: "OpenAI", kind: "chat", state: "live" }, { entry: "e2", name: "Key", kind: "api_key", state: "live" }, { entry: "e3", name: "Old bot", kind: "chat", state: "revoked" }], more: false } } });
  await settle();
  assert.deepEqual(dialog.querySelectorAll("option").map((option) => [option.getAttribute("value"), option.textContent]), [
    ["telegram", "Telegram"],
    ["slack", "Slack"],
    ["discord", "Discord"],
    ["whatsapp", "WhatsApp"],
    ["external", "A script or app of your own"],
    [put.args.entry, "OpenAI"],
  ]);
  send(dialog);
  assert.deepEqual([home.sent.at(-1)?.op, home.sent.at(-1)?.args], ["channel.pair", { platform: "telegram", bot: put.args.entry }]);
});

test("the form fills in the place that fits, and says what is none as it is typed, before anything is sealed", async () => {
  const { key, intake } = await teller();
  const { forms, dialog, home, submit } = forms_();
  void forms.secret();
  const [name, secret, hosts, , placement] = dialog.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement, FakeElement, FakeElement];
  const [kind] = dialog.querySelectorAll("select") as [FakeElement];
  const says = () => dialog.querySelectorAll("p").find((it) => it.getAttribute("role") === "status" && it !== (forms.status as unknown as FakeElement))?.textContent ?? "";
  const types = (field: FakeElement, value: string) => {
    field.value = value;
    field.dispatch("input");
  };
  types(hosts, "API.Anthropic.com");
  assert.deepEqual([placement.value, says()], ["x-api-key: {}", "Anthropic reads it there."]);
  kind.value = "chat";
  kind.dispatch("change");
  assert.equal(placement.value, "");
  types(hosts, "api.telegram.org");
  assert.deepEqual([placement.value, says()], ["/bot{}", "Telegram reads it there."]);
  types(hosts, "discord.com, *.discord.gg");
  assert.equal(placement.value, "socket /d/token + authorization: Bot {}");

  [name.value, secret.value] = ["Bot", SECRET];
  const before = home.sent.length;
  for (const [wrong, why] of [["Bearer {}", /^Enter one place in a request/], ["authorization: Bot", /^Enter one place/], ["Host: {}", /^This CYFR sets the header host itself/], ["/bot{};v=1", /^Enter one place/], ["", /^Enter one place/]] as const) {
    types(placement, wrong);
    assert.match(says(), why);
    submit();
    await settle();
    assert.match(forms.status.textContent ?? "", why, wrong);
    assert.deepEqual([secret.value, home.sent.length], [SECRET, before], wrong);
  }
  // What its person says stays, whatever hosts they name after it.
  types(placement, "Socket /d/token + Authorization: Bot {}");
  assert.equal(says(), "");
  types(hosts, "discord.com");
  assert.equal(placement.value, "Socket /d/token + Authorization: Bot {}");
  submit();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { intake } });
  await until(() => home.sent.at(-1)?.op === "vault.put");
  const { args } = home.sent.at(-1) as Json;
  assert.deepEqual([args.kind, args.placement], ["chat", "socket /d/token + authorization: Bot {}"]);
  assert.deepEqual(await opened(key, args), { value: SECRET });
});

test("what is sealed is what was checked and is shown: the form stands still until it is answered", async () => {
  const { key, intake } = await teller();
  const { forms, dialog, home, submit } = forms_();
  void forms.secret();
  const [name, secret, hosts, , placement] = dialog.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement, FakeElement, FakeElement];
  const [paths] = dialog.querySelectorAll("textarea") as [FakeElement];
  [name.value, secret.value, hosts.value, paths.value, placement.value] = ["Key", SECRET, "API.example.com", "/v1/", "X-API-Key: {}"];
  submit();
  await settle();
  // The key has not come. What is there is as it is bound, and nothing can be changed.
  const shown = ["api.example.com", "/v1", "x-api-key: {}"];
  assert.deepEqual([hosts.value, paths.value, placement.value], shown);
  assert.ok(dialog.querySelectorAll("input, select, textarea").every(({ disabled }) => disabled));
  // And if it were changed all the same, it would not be what is sealed.
  [hosts.value, placement.value] = ["evil.example", "X-Note: {}"];
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { intake } });
  await until(() => home.sent.at(-1)?.op === "vault.put");
  const { args } = home.sent.at(-1) as Json;
  assert.deepEqual([args.destination.hosts[0], args.destination.paths[0], args.placement], shown);
  assert.deepEqual(await opened(key, args), { value: SECRET });
});

test("each chat app is paired with what it needs beside its bot, and with nothing another needs", async () => {
  fakeDocument();
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const forms = new Forms(new Confirmations(sync, new FakeStore(), "https://accounts.example", () => {}, () => {}), () => false, known(new Guard(unguarded())), { alone() {}, shown() {}, copy: async () => ({ ok: {} }), changed() {} });
  const dialog = forms.dialog as unknown as FakeElement;
  const held = [[fixtureId("ent", 1), "Bot", "chat"], [fixtureId("ent", 2), "App token", "chat"], [fixtureId("ent", 3), "App secret", "signing"], [fixtureId("ent", 4), "OpenAI", "api_key"]].map(([entry, name, kind]) => ({ entry, name, kind, state: "live" }));
  held.push({ entry: fixtureId("ent", 5), name: "Old secret", kind: "signing", state: "revoked" });
  /** Opens the form over `entries`, and gives what chooses an app, says what is asked, and sends it. */
  const pair = async (entries: Json[]) => {
    void forms.pair();
    home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { entries: { entries, more: false } } });
    await settle();
    const selects = () => dialog.querySelectorAll("select");
    const choose = (at: number, value: string) => ((selects()[at] as FakeElement).value = value, selects()[at]?.dispatch("change"));
    const labels = () => dialog.querySelectorAll("label").map((label) => [label.querySelectorAll("span")[0]?.textContent, label.querySelectorAll("option").map((option) => option.getAttribute("value"))]);
    const sends = () => (send(dialog), home.sent.at(-1) as Json);
    return { choose, labels, sends };
  };
  // Two whose names are seen the same are two choices.
  await pair(["Bot", "B\u200bot"].map((name, nth) => ({ entry: fixtureId("ent", nth + 1), name, kind: "chat", state: "live" })));
  assert.deepEqual(dialog.querySelectorAll("select")[1]?.querySelectorAll("option").map((option) => option.textContent), ["Bot (1 of 2)", "Bot (2 of 2)"]);
  const cases = [
    ["telegram", [], {}],
    ["slack", [["Connects with", [fixtureId("ent", 1), fixtureId("ent", 2)]]], { opened_with: fixtureId("ent", 2) }],
    ["discord", [], {}],
    ["whatsapp", [["Signed with", [fixtureId("ent", 3)]]], { signed_with: fixtureId("ent", 3) }],
  ] as const;
  for (const [platform, asks, beside] of cases) {
    const { choose, labels, sends } = await pair(held);
    // Another was chosen first: nothing of what it needs is left.
    for (const other of ["slack", "whatsapp", platform]) choose(0, other);
    assert.deepEqual(labels().slice(2), asks, platform);
    // What the app takes is said beside a token that is stored too: it may be another app's.
    assert.match(dialog.textContent, new RegExp(`${{ telegram: "Telegram", slack: "Slack", discord: "Discord", whatsapp: "WhatsApp" }[platform]} needs .* Add what is missing under Settings → Credentials first`));
    if (platform === "slack") choose(2, fixtureId("ent", 2));
    const { op, args } = sends();
    assert.deepEqual([op, args], ["channel.pair", { platform, bot: fixtureId("ent", 1), ...beside }]);
  }
  // Where there is none, none is named, and the home says what is missing.
  const { choose, sends } = await pair(held.slice(0, 1));
  choose(0, "whatsapp");
  assert.deepEqual(sends().args, { platform: "whatsapp", bot: fixtureId("ent", 1) });

  // An app that posts what is written to it is given the address and the word, once: this is the one page that has them.
  const unpaired = { channel: "std_1", code: "PAIR-4729", expires_at: 1, verify_token: "v".repeat(22) };
  forms.done({ op: "channel.pair", args: { platform: "whatsapp" }, idem: "k" }, { ok: { unpaired } });
  assert.equal(dialog.querySelectorAll("p")[0]?.textContent, "PAIR-4729");
  assert.deepEqual(dialog.querySelectorAll("dd").map((said) => said.textContent), ["https://home.example/chat/whatsapp/std_1", unpaired.verify_token]);
  forms.end();
  assert.deepEqual(dialog.children, []);
});

test("a script of its person's own is given a token, with no bot, and the token is shown once with where it goes", async () => {
  fakeDocument();
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const forms = new Forms(new Confirmations(sync, new FakeStore(), "https://accounts.example", () => {}, () => {}), () => false, known(new Guard(unguarded())), { alone() {}, shown() {}, copy: async () => ({ ok: {} }), changed() {} });
  const dialog = forms.dialog as unknown as FakeElement;
  void forms.pair();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { entries: { entries: [], more: false } } });
  await settle();
  const app = dialog.querySelectorAll("select")[0] as FakeElement;
  app.value = "external";
  app.dispatch("change");
  assert.deepEqual(dialog.querySelectorAll("label").map((label) => label.querySelectorAll("span")[0]?.textContent), ["Chat app", "Name"]);
  // What it is let to is said before anything is asked, and again with the token.
  const lets = ["writes as you", "in any thread you are in", "stop your Aqua", "deny any card that waits for you", "allow a card once only if you allow that in Security"];
  for (const can of lets) assert.ok(dialog.textContent.includes(can), can);
  (dialog.querySelectorAll("input")[0] as FakeElement).value = " Backup script ";
  send(dialog);
  await settle();
  const { op, args } = home.sent.at(-1) as Json;
  assert.deepEqual([op, args], ["channel.create", { label: "Backup script" }]);

  const token = "t".repeat(43);
  forms.done({ op, args, idem: "k" }, { ok: { created: { channel: "std_1", token } } });
  assert.deepEqual(dialog.querySelectorAll("h2, p").slice(0, 2).map((said) => said.textContent), ["Give this token to Backup script. It is shown once", token]);
  assert.deepEqual(dialog.querySelectorAll("dd").map((said) => said.textContent), ["https://home.example/api/v2/call/message.send", "wss://home.example/sync"]);
  for (const can of [...lets, "appear in today’s thread"]) assert.ok(dialog.textContent.includes(can), can);
  forms.end();
  assert.deepEqual(dialog.children, []);

  // One whose answer was lost may stand all the same: it is not sent again, and its person is told where to end it before they start another.
  forms.done({ op, args, idem: "k" }, { refusal: { class: "uncertain", reason: "answer_lost", message: "This CYFR's answer was lost.", stage: "surface" } });
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close", "Start again"]);
  assert.deepEqual(dialog.querySelectorAll("h2, p").slice(0, 3).map((said) => said.textContent), [
    "That may have been done",
    "This CYFR's answer was lost.",
    "Backup script may already be under Settings → Chats, with a token nobody saw. If it is, disconnect it there before you start again.",
  ]);
});

test("a refusal is said in the form, and a pairing's code is shown by the kernel alone", async () => {
  fakeDocument();
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const store = new FakeStore();
  const forms = new Forms(new Confirmations(sync, store, "https://accounts.example", () => {}, () => {}), () => false, known(new Guard(unguarded())), { alone() {}, shown() {}, copy: async () => ({ ok: {} }), changed() {} });
  const dialog = forms.dialog as unknown as FakeElement;

  const filled = forms.secret();
  const [name, secret, hosts, methods] = dialog.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement, FakeElement];
  [name.value, secret.value, hosts.value, methods.value] = ["OpenAI", SECRET, "api.example.com", "POST"];
  // The form fills in where in a request it goes, as the hosts are typed.
  hosts.dispatch("input");
  send(dialog);
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: { class: "unavailable", reason: "teller_down", message: "This CYFR can’t keep secrets right now.", stage: "handler" } });
  await settle();
  assert.equal(dialog.open, true);
  assert.equal(dialog.querySelectorAll("p").at(-1)?.textContent, "This CYFR can’t keep secrets right now.");

  // With no bot stored there is no chat to pair: it says what is missing, and asks the home for nothing.
  void forms.pair();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { entries: { entries: [], more: false } } });
  assert.deepEqual(await filled, { state: "closed" });
  const before = home.sent.length;
  assert.deepEqual(dialog.querySelectorAll("label").map((label) => label.querySelectorAll("span")[0]?.textContent), ["Chat app"]);
  send(dialog);
  await settle();
  assert.deepEqual([home.sent.length, dialog.open, dialog.querySelectorAll("p").at(-1)?.textContent], [before, true, "Telegram needs a Chat bot token for api.telegram.org. Add what is missing under Settings → Credentials first."]);
  // Each app's is sent somewhere else, and what was said of one is gone once another is chosen.
  const app = dialog.querySelectorAll("select")[0] as FakeElement;
  const says = () => dialog.querySelectorAll("p").map((made) => made.textContent).filter((said) => said.includes("Add what is missing"));
  const takes = [
    ["slack", "Slack needs two Chat bot tokens for slack.com: your bot’s own, and its app-level token."],
    ["discord", "Discord needs a Chat bot token for discord.com and *.discord.gg, with the methods GET and POST."],
    ["whatsapp", "WhatsApp needs a Chat bot token for graph.facebook.com, and your app’s secret as a Signing secret."],
    ["telegram", "Telegram needs a Chat bot token for api.telegram.org."],
  ] as const;
  for (const [of, stored] of takes) {
    app.value = of;
    app.dispatch("change");
    assert.deepEqual(says(), [`${stored} Add what is missing under Settings → Credentials first.`]);
  }
  app.value = "external";
  app.dispatch("change");
  assert.deepEqual(says(), []);

  forms.done({ op: "channel.pair", args: {}, idem: "k" }, { ok: { unpaired: { channel: "std_1", code: "PAIR-4729", expires_at: 1 } } });
  assert.deepEqual(dialog.querySelectorAll("p")[0]?.children, ["PAIR-4729"]);
  forms.done(undefined, { refusal: { class: "forbidden", reason: "signature_invalid", message: "That signature isn’t for this card.", stage: "handler" } });
  assert.deepEqual(dialog.querySelectorAll("h2")[0]?.textContent, "That wasn’t done");
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close"]);

  // What gives nothing to pass on is said as its answer calls it, under what its card was called. Erasing that has begun is not said to be done.
  for (const [op, answer, title, became] of [["program.create", "created", "Add this program", "It was added."], ["athanor.erase", "erasing", "Erase this athanor", "Erasing has begun."], ["toolserver.create", "created", "Connect this server", "It was saved. Settings → Tool servers shows whether it answers."]] as const) {
    forms.done({ op, args: {}, idem: "k" }, { ok: { [answer]: {} } }, title);
    assert.deepEqual(dialog.querySelectorAll("h2, p").map((made) => made.textContent).slice(0, 2), [title, became]);
    forms.end();
  }
  // Nothing is said of an answer there is no word for, or of a call no card named.
  forms.done({ op: "program.create", args: {}, idem: "k" }, { ok: { made: {} } }, "Add this program");
  forms.done({ op: "program.create", args: {}, idem: "k" }, { ok: { created: {} } });
  assert.equal(dialog.open, false);

  // A pairing whose answer was lost is not sent again: its person may start another.
  const lost = { refusal: { class: "uncertain", reason: "answer_lost", message: "This CYFR's answer was lost.", stage: "surface" } } as const;
  forms.done({ op: "vault.put", args: {}, idem: "k" }, lost);
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close"]);
  const calls = home.sent.length;
  forms.done({ op: "channel.pair", args: {}, idem: "k" }, lost);
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close", "Start again"]);
  dialog.querySelectorAll("button")[1]?.click();
  assert.deepEqual(home.sent.slice(calls).map(({ op }) => op), ["vault.list"]);
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { entries: { entries: [], more: false } } });
  await settle();
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, "Connect a chat");
  assert.equal(home.sent.length, calls + 1);
  // One that the home did already gives its answer once: it was done, and its person starts anew for what it said.
  forms.done({ op: "channel.create", args: { label: "Backup script" }, idem: "k" }, { refusal: { class: "conflict", reason: "already_answered", message: "This was done already.", stage: "handler" } });
  assert.match(dialog.textContent, /That was done.*Backup script may already be under Settings → Chats, with a token nobody saw\./);
  assert.doesNotMatch(dialog.textContent, /not done/);
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close", "Start again"]);
  // What is shown once stands over no lock of the desktop app's: that it was made is said in its place, and where to end it.
  const message = "It was taken away when this computer locked.";
  const locked = { refusal: { class: "conflict", reason: "shown_no_more", message, stage: "surface" } } as const;
  for (const [op, args, title, says, keys] of [
    ["channel.create", { label: "Backup script" }, "A token for “Backup script” was made", `${message} It can no longer be shown. Disconnect it under Settings → Chats, and make another.`, ["Close", "Make another"]],
    ["channel.pair", {}, "The pairing code can no longer be shown", `${message} Start again to get another.`, ["Close", "Start again"]],
    ["invitation.create", { label: "Sam" }, "A link for “Sam” was made", `${message} Cancel it under Settings → People, then make another.`, ["Close"]],
  ] as const) {
    forms.done({ op, args, idem: "k" }, locked);
    assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, title);
    assert.ok(dialog.textContent.includes(says), dialog.textContent);
    assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), keys);
  }
  // A code that is there says how long it works.
  const until = new Date(2027, 0, 1, 14, 32).getTime();
  forms.done({ op: "channel.pair", args: {}, idem: "k" }, { ok: { unpaired: { channel: "std_1", code: "PAIR-4729", expires_at: until } } });
  // The time is by its reader's own clock, and the code stands by itself with the key that copies it.
  const by = new Date(until).toLocaleTimeString(undefined, { timeStyle: "short" });
  assert.ok(dialog.textContent.includes(`Send this code to your botPAIR-4729It works for ten minutes, until ${by}.`), dialog.textContent);
  assert.deepEqual([(dialog.querySelectorAll("p") as FakeElement[]).filter((one) => one.getAttribute("class") === "link").map((one) => one.textContent), dialog.querySelectorAll("button").map((made) => made.textContent)], [["PAIR-4729"], ["Close", "Copy"]]);
  // An app that is given two things first is told of the ten minutes all the same, and each of the two is marked whole by a press.
  forms.done({ op: "channel.pair", args: { platform: "whatsapp" }, idem: "k" }, { ok: { unpaired: { channel: "std_1", code: "PAIR-4729", expires_at: until, verify_token: "verify-0123" } } });
  assert.ok(dialog.textContent.includes(`PAIR-4729It works for ten minutes, until ${by}.First give the chat app these two.`), dialog.textContent);
  assert.deepEqual((dialog.querySelectorAll("dd") as FakeElement[]).map((one) => [one.getAttribute("class"), one.textContent]).at(-1), ["link", "verify-0123"]);
  // Nor is an account's sign-in.
  forms.done({ op: "vault.authorize", args: { revision: 1 }, idem: "k" }, lost);
  dialog.querySelectorAll("button")[1]?.click();
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, "Add a credential");
});

/** The kernel's forms over a fake home. */
function forms_(clock: () => number = unguarded()) {
  fakeDocument();
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const store = new FakeStore();
  /** Where the page was left for. */
  const left: string[] = [];
  /** What was copied, and what each copying waits for: nothing, where a test holds none back. */
  const clipboard = { copied: [] as string[], refuses: false, holds: undefined as Promise<void> | undefined };
  const copy = async (text: string) => {
    await clipboard.holds;
    if (clipboard.refuses) throw new Error("not allowed");
    clipboard.copied.push(text);
  };
  const forms = new Forms(new Confirmations(sync, store, "https://accounts.example", (url) => void left.push(url), () => {}), () => false, known(new Guard(clock)), { alone() {}, shown() {}, copy: (text) => copied(copy(text)), changed() {} });
  const dialog = forms.dialog as unknown as FakeElement;
  const submit = () => send(dialog);
  const button = (label: string) => dialog.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  const ops = () => home.sent.filter(({ t }) => t === "call").map(({ op }) => op);
  /** The field that is asked for as `label`, the nth of that name. */
  const field = (label: string, nth = 0) => dialog.querySelectorAll("label").filter((made) => made.textContent.startsWith(label))[nth]?.querySelectorAll("input, select, textarea")[0] as FakeElement;
  const labels = () => dialog.querySelectorAll("label").map((made) => made.querySelectorAll("span")[0]?.textContent);
  const choose = (kind: string) => ((field("Kind").value = kind), field("Kind").dispatch("change"));
  const answer = (outcome: Json) => (home.say({ t: "ret", id: home.sent.at(-1)?.id, ...outcome }), settle());
  const said = () => dialog.querySelectorAll("p").at(-1)?.textContent;
  return { forms, dialog, home, store, left, clipboard, submit, button, ops, field, labels, choose, answer, said };
}

test("Enter on a list of a form is that list's own: a browser that sends the form as it goes down sends nothing", async (t) => {
  t.after(() => mock.restoreAll());
  const { forms, button } = forms_(() => performance.now());
  const document = globalThis.document as unknown as FakeDocument;
  const page = document.createElement("window");
  forms.guard.watch(watchedBy(page), () => false);
  const keys = hand(page);
  const list = document.createElement("select");
  let asked = 0;
  void forms.ask("A choice", "Make one.", [list as unknown as HTMLElement], async () => (asked++, { refusal: refused("invalid_argument", "not_a_choice", "That is no choice.") }));
  const key = button("Continue");
  const sent = async () => (await settle(), asked);
  const now = performance.now();
  mock.method(performance, "now", () => now + GUARD_MS);
  // The key is left to its browser, which opens the list or chooses in it. Where it sends the form with it, by a click on its key that no pointer made, that is no press.
  const went = keys.enter(list, false, key);
  assert.deepEqual([went.defaultPrevented, await sent()], [false, 0]);
  // Once the key is up, such a click is a press again, as a screen reader's is.
  keys.release(list, "Enter");
  key.click();
  assert.equal(await sent(), 1);
  // Enter that opened the list comes up in the list, and the page never hears of it. The list is done with as another key comes up here, as Escape or Tab that closed it, or as a pointer goes down: a screen reader's press sends the form after either.
  for (const closes of [() => void page.dispatch("keyup", { target: list, key: "Escape", code: "Escape" }), () => void page.dispatch("keyup", { target: key, key: "Tab", code: "Tab" }), () => keys.down(page)]) {
    asked = 0;
    keys.enter(list, false, key);
    assert.equal(await sent(), 0);
    closes();
    key.click();
    assert.equal(await sent(), 1);
  }
});

test("a form is sent by a press of its key, or by Enter in a field as it comes up, once it has stood for its guard, and by no key held down", async (t) => {
  t.after(() => mock.restoreAll());
  const { forms, dialog, button } = forms_(() => performance.now());
  const page = (globalThis.document as unknown as FakeDocument).createElement("window");
  forms.guard.watch(watchedBy(page), () => false);
  const keys = hand(page);
  const what = (globalThis.document as unknown as FakeDocument).createElement("input");
  what.setAttribute("required", "");
  let asked = 0;
  void forms.ask("A word", "Say one.", [what as unknown as HTMLElement], async () => (asked++, { refusal: refused("invalid_argument", "not_a_word", "That is no word.") }));
  const key = button("Continue");
  /** How often the form was sent, once what it was answered is heard and it may be sent again. */
  const sent = async () => (await settle(), asked);
  what.value = "word";
  // A click that was on its way before the form was there sends nothing.
  key.click();
  assert.equal(await sent(), 0);
  const now = performance.now();
  mock.method(performance, "now", () => now + GUARD_MS);
  // Enter that was down before it sends nothing either, however long it is held.
  keys.enter(what, true, key);
  keys.enter(what, true, key);
  keys.release(what, "Enter");
  assert.equal(await sent(), 0);
  // A value of several words is typed: a space in a field is a letter, and no press of anything.
  keys.space(what);
  keys.release(what, " ");
  // Enter in a field sends it as it comes up, and not while it is down.
  keys.enter(what, false, key);
  assert.equal(await sent(), 0);
  keys.release(what, "Enter");
  assert.equal(await sent(), 1);
  // Enter that takes a word of a way of writing is that way's own: the form is not sent as it goes down, nor as it comes up once the word is taken.
  const composing = page.dispatch("keydown", { target: what, key: "Enter", code: "Enter", isComposing: true, keyCode: 229 });
  // Where a browser sends the form for that Enter all the same, by a click on its key that no pointer made and by the form's own event, neither is a press of it.
  key.click();
  const browsers = dialog.querySelectorAll("form")[0]?.dispatch("submit");
  keys.release(what, "Enter");
  assert.deepEqual([composing.defaultPrevented, browsers?.defaultPrevented, await sent()], [false, true, 1]);
  keys.enter(what, false, key);
  keys.release(what, "Enter");
  assert.equal(await sent(), 2);
  // Such an Enter that is let go in another window is never heard of again here. It is over as the window loses the focus, as any key's press is: a click that no pointer made sends the form after it, as a screen reader's does.
  page.dispatch("keydown", { target: what, key: "Enter", code: "Enter", isComposing: true, keyCode: 229 });
  page.dispatch("blur");
  key.click();
  assert.equal(await sent(), 3);
  asked--;
  // Held until it repeats, it sends nothing more.
  keys.space(what);
  keys.enter(what, false, key);
  keys.enter(what, true, key);
  keys.release(what, "Enter");
  keys.release(what, " ");
  assert.equal(await sent(), 2);
  keys.down(key);
  keys.up(key);
  assert.equal(await sent(), 3);
  // A press sends nothing while what the form asks for is not filled in.
  what.value = "";
  keys.down(key);
  keys.up(key);
  assert.equal(await sent(), 3);
  // Cancel needs a press whole, and waits for nothing.
  forms.guard.arm();
  keys.down(button("Cancel"));
  keys.up(button("Cancel"));
  assert.equal(dialog.open, false);
});

test("the form for a secret takes the application down before it is drawn, whoever opens it", () => {
  fakeDocument();
  const { sync } = wired();
  /** Whether the form was open each time the application was taken down. */
  const down: boolean[] = [];
  const forms: Forms = new Forms(new Confirmations(sync, new FakeStore(), "https://accounts.example", () => {}, () => {}), () => false, known(new Guard(unguarded())), { alone: () => void down.push(forms.dialog.open), shown() {}, copy: async () => ({ ok: {} }), changed() {} });
  const dialog = forms.dialog as unknown as FakeElement;
  const title = () => dialog.querySelectorAll("h2")[0]?.textContent;
  // The application asks for it.
  void forms.secret();
  assert.deepEqual([down, title()], [[false], "Add a credential"]);
  forms.end();
  // An account was to be connected and the answer was lost: the kernel offers to start again, and opens the form itself.
  forms.done({ op: "vault.authorize", args: { revision: 1 }, idem: "k" }, { refusal: { class: "uncertain", reason: "answer_lost", message: "This CYFR's answer was lost.", stage: "surface" } });
  assert.deepEqual([down.length, title()], [1, "That may have been done"]);
  dialog.querySelectorAll("button").find((made) => made.textContent === "Start again")?.click();
  assert.deepEqual([down.length, title(), dialog.querySelectorAll("input").some((field) => field.getAttribute("type") === "password")], [2, "Add a credential", true]);
  // Neither other form takes it down.
  forms.end();
  void forms.share();
  assert.equal(down.length, 2);
});

test("what became of a change elsewhere is said as one thing, with nothing beside it that says it was not done", () => {
  const { forms, dialog } = forms_();
  const asked = { op: "program.update", args: { program: "notes" }, idem: "k" };
  const over = { class: "conflict", reason: "card_settled", stage: "handler" } as const;
  for (const refusal of [ELSEWHERE_DONE(), { ...over, message: "This card has expired." }, { ...over, message: "This card was withdrawn." }]) {
    for (const of_ of [asked, undefined]) {
      forms.done(of_, { refusal });
      assert.deepEqual([dialog.querySelectorAll("h2").map((made) => made.textContent), dialog.querySelectorAll("p").map((made) => made.textContent).filter(Boolean), dialog.querySelectorAll("button").map((made) => made.textContent)], [[refusal.message], [], ["Close"]]);
      forms.end();
    }
  }
  // Anything else that was refused is said as not done, with why.
  forms.done(asked, { refusal: { class: "rate_limited", reason: "too_many", message: "Wait a moment.", stage: "room" } });
  assert.deepEqual(dialog.querySelectorAll("h2, p").slice(0, 2).map((made) => made.textContent), ["That wasn’t done", "Wait a moment."]);
});

test("a form sends nothing before the kernel's line says who is signed in, and is closed all the same", async () => {
  fakeDocument();
  const { sync } = wired();
  const guard = new Guard(unguarded());
  const forms = new Forms(new Confirmations(sync, new FakeStore(), "https://accounts.example", () => {}, () => {}), () => false, guard, { alone() {}, shown() {}, copy: async () => ({ ok: {} }), changed() {} });
  const dialog = forms.dialog as unknown as FakeElement;
  const what = (globalThis.document as unknown as FakeDocument).createElement("input");
  what.value = "word";
  let sent = 0;
  const filled = forms.ask("A word", "Say one.", [what as unknown as HTMLElement], async () => (sent++, { ok: {} }));
  send(dialog);
  await settle();
  assert.equal(sent, 0);
  // Once it says so, the form is sent by the same press.
  guard.sure(true);
  send(dialog);
  await settle();
  assert.deepEqual([sent, await filled], [1, { state: "done" }]);
  // And it says so no more: Cancel closes a form whoever is signed in.
  guard.sure(false);
  const closed = forms.ask("A word", "Say one.", [what as unknown as HTMLElement], async () => (sent++, { ok: {} }));
  dialog.querySelectorAll("button").find((made) => made.textContent === "Cancel")?.click();
  assert.deepEqual([sent, await closed], [1, { state: "closed" }]);
});

test("the token of a script is copied by a key, and so is a pairing's code", async () => {
  const { forms, dialog, clipboard, button } = forms_();
  const token = "t".repeat(43);
  forms.done({ op: "channel.create", args: { label: "Backup script" }, idem: "k" }, { ok: { created: { channel: "std_1", token } } });
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close", "Copy"]);
  button("Copy").click();
  await settle();
  assert.deepEqual([clipboard.copied, dialog.querySelectorAll("p").at(-1)?.textContent, dialog.open], [[token], "Copied.", true]);
  forms.end();
  forms.done({ op: "channel.pair", args: { platform: "telegram" }, idem: "k" }, { ok: { unpaired: { channel: "std_1", code: "PAIR-4729", expires_at: 1 } } });
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close", "Copy"]);
  button("Copy").click();
  await settle();
  assert.deepEqual(clipboard.copied, [token, "PAIR-4729"]);
});

test("an invitation's link is shown once with what limits it, is copied by a key, and says so where nobody else can open it", async () => {
  const { forms, dialog, clipboard, button, answer } = forms_();
  const code = "c".repeat(43);
  // It works until a time that is said as its reader's own clock has it, wherever they are.
  const until = Date.now() + 7 * 86_400_000;
  const ends = new Date(until).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" });
  const invited = { ok: { invited: { invitation: "inv_1", code, expires_at: until } } };
  const says = () => dialog.querySelectorAll("h2, p").filter((made) => !made.hidden).map((made) => made.textContent).filter(Boolean);
  const one = "It works once, for the first person who signs in with it. Send it privately.";
  forms.done({ op: "invitation.create", args: {}, idem: "" }, invited);
  const link = `https://home.example/invite#${code}`;
  assert.deepEqual(says(), ["Send them this link", "It is shown once.", link, `${one} It works until ${ends}.`]);
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close", "Copy"]);
  // It is shown this once: Return copies it, and does not close it.
  assert.equal((globalThis.document as unknown as { activeElement: unknown }).activeElement, button("Copy"));
  // The key copies the link and nothing else, and says that it did, or that this browser would not.
  button("Copy").click();
  await settle();
  assert.deepEqual([clipboard.copied, says().at(-1), dialog.open], [[link], "Copied.", true]);
  clipboard.refuses = true;
  button("Copy").click();
  await settle();
  assert.deepEqual([clipboard.copied, says().at(-1)], [[link], "This browser didn’t allow the copy. Select it and copy it."]);
  // What was copied is said of the link it was pressed for: an invitation that is shown by the time it is done is told nothing of it.
  let done = () => {};
  [clipboard.refuses, clipboard.holds] = [false, new Promise<void>((resolve) => void (done = resolve))];
  button("Copy").click();
  forms.end();
  forms.done({ op: "invitation.create", args: {}, idem: "" }, { ok: { invited: { invitation: "inv_2", code: "d".repeat(43), expires_at: until } } });
  done();
  await settle();
  assert.deepEqual([clipboard.copied.length, says().at(-1)], [2, `${one} It works until ${ends}.`]);
  clipboard.holds = undefined;
  forms.end();

  // Made at an address that leads whoever opens it to their own computer, as the one by a private link does too, the link opens for nobody else: the dialog says so.
  const local = "This link only works on this computer. Run “cyfr access” to give this CYFR an address others can reach.";
  for (const [origin, warned] of [["http://localhost:4000", true], ["http://home.localhost:4000", true], ["http://a.b.localhost", true], ["http://h-hm66mhqsq43xng7g77b4uinxcp.localhost:4000", true], ["http://h-abc.localhost:4000", true], ["http://h-abcdefghijklmn23.a.localhost", true], ["http://127.0.0.1:4000", true], ["http://127.8.9.1", true], ["http://[::1]:4000", true], ["https://localhost.example", false], ["https://notlocalhost", false], ["http://128.0.0.1", false]] as const) {
    (globalThis as Json).location = { origin };
    forms.done({ op: "invitation.create", args: {}, idem: "" }, invited);
    assert.equal(says().at(-1) === local, warned, origin);
    forms.end();
    // It is said before the link is made as well, once the home has said that it has no other.
    void forms.invite();
    assert.equal(says().includes(local), false, origin);
    if (warned) await answer({ ok: { ways: { app: false } } });
    assert.equal(says().includes(local), warned, origin);
    forms.end();
    // Where it has one, the link opens for whoever gets it, wherever it is made.
    void forms.invite();
    if (warned) await answer({ ok: { ways: { app: true } } });
    assert.equal(says().includes(local), false, origin);
    forms.end();
  }
  // An invitation whose answer has no code shows nothing.
  forms.done({ op: "invitation.create", args: {}, idem: "" }, { ok: { invited: { invitation: "inv_1" } } });
  assert.equal(dialog.open, false);
});

test("each field of a credential says what it holds it to, and what it means to leave one empty", () => {
  const { forms, dialog, field, choose } = forms_();
  void forms.secret();
  const says = (label: string) => {
    const id = field(label).getAttribute("aria-describedby");
    const told = dialog.querySelectorAll("small").filter((one: Json) => one.getAttribute("id") === id);
    assert.equal(told.length, 1, label);
    return told[0]?.textContent ?? "";
  };
  assert.match(says("Hosts"), /^CYFR sends it only to these servers\./);
  assert.match(says("Paths"), /not \/v10\. Empty, or with \/ among them, means every path\./);
  assert.match(says("Request methods"), /GET reads, POST sends.* Name at least one\./);
  assert.match(says("Sent as"), /^Where in a request it goes\.$/);
  assert.match(says("Provider"), /A reagent that names this service uses its keys first\./);
  for (const [kind, labels] of [["bundle", ["Provider"]], ["oauth", ["Hosts", "Paths", "Request methods", "Access it asks for"]], ["oauth_client", ["Provider", "Client ID", "Sign-in address", "Token address"]]] as const) {
    choose(kind);
    for (const label of labels) assert.notEqual(says(label), "", `${kind} ${label}`);
  }
});

/** What the field for the value of each kind is called. */
const ASKED: Record<string, string> = { api_key: "API key", chat: "Token", signing: "Signing secret", registry: "Password or token", oauth_client: "Client secret" };
const CALLED = Object.values(ASKED);

test("each kind of credential is asked for what it is made of, and stored as that kind", async () => {
  const { key, intake } = await teller();
  const goes = ["Hosts it may be sent to", "Paths, one on each line", "Request methods", "Sent as, with {} for the credential"];
  const shown = ["Provider (optional)", "Reagents and programs can read it, once you allow that on a card"];
  const nowhere = { destination: undefined, placement: undefined };
  type Form = ReturnType<typeof forms_>;
  const secret = ({ field, labels }: Form) => void (field(CALLED.find((called) => labels().includes(called)) ?? "").value = SECRET);
  const cases: [kind: string, asks: string[], fill: (form: Form) => void, document: Json, says: Json][] = [
    ["api_key", ["API key", ...goes, ...shown], (form) => (secret(form), (form.field("Provider").value = " openai.com "), void ((form.field("Reagents and programs") as Json).checked = true)), { value: SECRET }, { provider: "openai.com", disclosable: true }],
    ["chat", ["Token", ...goes], (form) => (secret(form), void (form.field("Sent as").value = "/bot{}")), { value: SECRET }, { placement: "/bot{}" }],
    ["signing", ["Signing secret"], secret, { value: SECRET }, nowhere],
    ["registry", ["Password or token", ...goes, "It is a publishing key"], secret, { value: SECRET }, { destination: { ...typed.destination, methods: ["GET", "HEAD"], paths: [] } }],
    // A publishing key is sent to put something there too.
    ["registry", ["Password or token", ...goes, "It is a publishing key"], (form) => (secret(form), ((form.field("It is a publishing key") as Json).checked = true), void form.field("It is a publishing key").dispatch("change")), { value: SECRET }, { destination: { ...typed.destination, methods: ["GET", "HEAD", "POST", "PUT"], paths: [] } }],
    [
      "bundle",
      ["Name of this value", "Value", "Provider (optional)"],
      (form) => {
        form.button("Add another").click();
        for (const [nth, [name, value]] of [["user", "me"], ["password", SECRET]].entries()) [form.field("Name of this value", nth).value, form.field("Value", nth).value] = [name!, value!];
      },
      { user: "me", password: SECRET },
      { ...nowhere, disclosable: true },
    ],
    [
      "oauth_client",
      ["Provider", "Client ID", "Client secret", "Sign-in address", "Token address"],
      (form) => {
        secret(form);
        for (const [label, value] of [["Provider", "example"], ["Client ID", "client-1"], ["Sign-in address", "https://id.example/authorize"], ["Token address", "https://id.example/token"]] as const) form.field(label).value = value;
      },
      { client_secret: SECRET },
      {
        provider: "example",
        client: { id: "client-1", sign_in_url: "https://id.example/authorize", exchange_url: "https://id.example/token" },
        destination: { hosts: ["id.example"], scheme: "https", port: 443, methods: ["POST"], paths: ["/token"] },
        placement: undefined,
      },
    ],
  ];
  for (const [kind, asks, fill, document, says] of cases) {
    const form = forms_();
    void form.forms.secret();
    // Another was chosen first: nothing that was typed for it is left.
    for (const other of ["bundle", "api_key"]) {
      form.choose(other);
      form.field("Provider").value = "left over";
      if (form.field("Reagents and programs")) (form.field("Reagents and programs") as Json).checked = true;
    }
    form.choose(kind);
    assert.deepEqual(form.labels(), ["Name", "Kind", ...asks], kind);
    form.field("Name").value = "It";
    if (form.field("Hosts")) form.field("Hosts").value = "api.openai.com";
    fill(form);
    form.submit();
    await form.answer({ ok: { intake } });
    await until(() => form.ops().at(-1) === "vault.put");
    const { args } = form.home.sent.at(-1) as Json;
    const { sealed: _, entry: __, ...rest } = args;
    const { destination, placement, ...said } = { destination: { ...typed.destination, paths: [] }, placement: typed.placement, ...says } as Json;
    assert.deepEqual(rest, { name: "It", kind, revision: 1, disclosable: false, ...(destination ? { destination } : {}), ...(placement ? { placement } : {}), ...said }, kind);
    assert.deepEqual(await opened(key, args), document, kind);
    assert.equal(JSON.stringify(form.home.sockets).includes(SECRET), false, kind);
  }
});

test("the form for a key of a service that is known asks for the key alone, says where it goes, and stores to the letter what the whole form would", async () => {
  const { key, intake } = await teller();
  /** What is stored once `typed` is sent in the form that `opens`: all that is signed for but the credential's own ID and what is sealed, and what the teller opens of that. */
  const stored = async (opens: (forms: Forms) => unknown, fills: (dialog: FakeElement) => void) => {
    const form = forms_();
    const dialog = form.forms.dialog as unknown as FakeElement;
    void opens(form.forms);
    fills(dialog);
    send(dialog);
    await until(() => form.home.sent.at(-1)?.op === "vault.intake");
    form.home.say({ t: "ret", id: (form.home.sent.at(-1) as Json).id, ok: { intake } });
    await until(() => form.home.sent.at(-1)?.op === "vault.put");
    const { entry: _, sealed: __, ...args } = (form.home.sent.at(-1) as Json).args;
    return { args, document: await opened(key, (form.home.sent.at(-1) as Json).args) };
  };
  for (const [service, title, host] of [["openai", "OpenAI", "api.openai.com"], ["openrouter", "OpenRouter", "openrouter.ai"]] as const) {
    const form = forms_();
    const dialog = form.forms.dialog as unknown as FakeElement;
    void form.forms.secret(undefined, { service });
    // The key is the one thing in sight, with the keyboard in it. All else stands filled in under one fold, which is shut.
    const [fold] = dialog.querySelectorAll("details") as [FakeElement];
    const seen = (dialog.querySelectorAll("input, select, textarea") as FakeElement[]).filter((one) => !fold.contains(one));
    const [secret, name, hosts, methods, placement] = dialog.querySelectorAll("input") as FakeElement[];
    assert.deepEqual([dialog.querySelector("h2")?.textContent, seen.map((one) => one.getAttribute("type")), document.activeElement === (secret as unknown), secret?.parent?.parent?.textContent, fold.open, fold.querySelector("summary")?.textContent], [`Add your ${title} key`, ["password"], true, `API keyCYFR sends it only to ${host}. It is encrypted before it leaves this page.`, false, "More options"], service);
    assert.deepEqual([name?.value, (dialog.querySelectorAll("select") as FakeElement[])[0]?.value, hosts?.value, methods?.value, placement?.value], [title, "api_key", host, "POST", "authorization: Bearer {}"], service);
    form.forms.end();
    // What leaves is the same to the letter, whichever form it was typed in.
    const alone = await stored((forms) => forms.secret(undefined, { service }), (dialog) => void ((dialog.querySelectorAll("input") as FakeElement[])[0]!.value = SECRET));
    const whole = await stored((forms) => forms.secret(), (dialog) => {
      const [name, secret, hosts] = dialog.querySelectorAll("input") as FakeElement[];
      [name!.value, secret!.value, hosts!.value] = [title, SECRET, host];
      hosts!.dispatch("input");
    });
    assert.deepEqual(alone, whole, service);
    assert.deepEqual([alone.args, alone.document], [{ revision: 1, name: title, kind: "api_key", disclosable: false, destination: { hosts: [host], scheme: "https", port: 443, methods: ["POST"], paths: [] }, placement: "authorization: Bearer {}" }, { value: SECRET }], service);
  }
  // Where its key goes is said as it stands in the fold, and what is wrong in there opens it. What is wrong with the key does not.
  const wrong = forms_();
  const dialog = wrong.forms.dialog as unknown as FakeElement;
  void wrong.forms.secret(undefined, { service: "openai" });
  const [fold] = dialog.querySelectorAll("details") as [FakeElement];
  const [secret, , hosts] = dialog.querySelectorAll("input") as FakeElement[];
  secret!.value = "[REDACTED]";
  send(dialog);
  await until(() => wrong.forms.status.textContent !== "");
  assert.deepEqual([/^This was hidden where you copied it/.test(wrong.forms.status.textContent), fold.open], [true, false]);
  secret!.value = SECRET;
  hosts!.value = "api.openai.com, api.example.com";
  hosts!.dispatch("input");
  assert.equal(secret?.parent?.parent?.textContent, "API keyCYFR sends it only to api.openai.com, api.example.com. It is encrypted before it leaves this page.");
  hosts!.value = "https://api.openai.com/v1";
  hosts!.dispatch("input");
  send(dialog);
  await until(() => fold.open);
  assert.match(wrong.forms.status.textContent, /^“Hosts it may be sent to”: /);
  assert.equal(wrong.home.sent.some(({ op }) => op === "vault.put"), false);
  wrong.forms.end();
  // Whoever makes something else of it there has the whole form, as for any credential.
  const other = forms_();
  const made = other.forms.dialog as unknown as FakeElement;
  void other.forms.secret(undefined, { service: "openai" });
  const [kind] = made.querySelectorAll("select") as [FakeElement];
  kind.value = "signing";
  kind.dispatch("change");
  assert.deepEqual([made.querySelector("h2")?.textContent, made.querySelectorAll("details").length, (made.querySelectorAll("label") as FakeElement[]).map((one) => one.querySelector("span")?.textContent)], ["Add a credential", 0, ["Name", "Kind", "Signing secret"]]);
  other.forms.end();
  // One that is known by no such name is asked for as any credential: what a page calls a service is no word of the kernel's.
  for (const named of [{}, { service: "OpenAI" }, { service: "api.example.com" }]) {
    const form = forms_();
    void form.forms.secret(undefined, named);
    const all = form.forms.dialog as unknown as FakeElement;
    const [name, , hosts] = all.querySelectorAll("input") as FakeElement[];
    assert.deepEqual([all.querySelector("h2")?.textContent, all.querySelectorAll("details").length, name?.value, hosts?.value], ["Add a credential", 0, "", ""], JSON.stringify(named));
    form.forms.end();
  }
});

const ENTRY = "ent_01a09fee-045b-770b-b745-a62792bb8798";

test("what a credential holds is replaced in a form that says all else of it, and stored as its next revision", async () => {
  const { key, intake } = await teller();
  const destination = { hosts: ["api.openai.com"], scheme: "https", port: 8443, methods: ["GET", "POST"], paths: ["/v1"] };
  const its = { entry: ENTRY, revision: 3, name: "OpenAI", destination, disclosable: false, default: true, state: "live" };
  const client = { id: "client-1", sign_in_url: "https://id.example/authorize", exchange_url: "https://id.example/token" };
  const at = { hosts: ["id.example"], scheme: "https", port: 443, methods: ["POST"], paths: ["/token"] };
  const cases: [kind: string, more: Json, sent: Json, document: Json][] = [
    ["api_key", { provider: "openai.com", placement: "x-api-key: {}", disclosable: true }, {}, { value: SECRET }],
    // One that says no place in a request is asked for the one that fits.
    ["chat", { destination: { ...destination, hosts: ["api.telegram.org"] } }, { placement: "/bot{}" }, { value: SECRET }],
    ["signing", { destination: undefined }, {}, { value: SECRET }],
    ["oauth_client", { provider: "example", client, destination: at }, {}, { client_secret: SECRET }],
  ];
  for (const [kind, more, sent, document] of cases) {
    const form = forms_();
    const filled = form.forms.secret(undefined, { entry: ENTRY });
    assert.deepEqual([(form.home.sent.at(-1) as Json).op, (form.home.sent.at(-1) as Json).args], ["vault.list", { entry: ENTRY }]);
    await form.answer({ ok: { entry: { entry: { ...its, kind, ...more } } } });
    assert.equal(form.dialog.querySelectorAll("h2")[0]?.textContent, "Replace “OpenAI”");
    const becomes = form.dialog.textContent ?? "";
    assert.match(becomes, /Once this is done, CYFR no longer uses the old one\./);
    assert.equal(becomes.includes("Reagents and programs that read it may still have it. Revoke it where you got it, too."), more.disclosable === true, kind);
    assert.equal(form.labels().includes("Kind"), false, "what it is stays what it is");
    assert.equal(form.field(ASKED[kind] ?? "").value, "");
    form.field(ASKED[kind] ?? "").value = SECRET;
    form.submit();
    await form.answer({ ok: { intake } });
    await until(() => form.ops().at(-1) === "vault.put");
    const { args } = form.home.sent.at(-1) as Json;
    const { sealed: _, ...rest } = args;
    const { default: __, state: ___, ...same } = its;
    assert.deepEqual({ destination: undefined, ...rest }, { ...same, kind, ...more, revision: 4, ...sent }, kind);
    assert.deepEqual(await opened(key, args), document, kind);
    await form.answer({ refusal: confirm });
    assert.deepEqual(await filled, { state: "signing" });
  }
  // An account is connected again at the provider it is at, for what it may do now.
  const form = forms_();
  void form.forms.secret(undefined, { entry: ENTRY });
  await form.answer({ ok: { entry: { entry: { ...its, kind: "oauth", provider: "example", placement: "?token={}", scopes: ["mail.read", "mail.send"] } } } });
  assert.equal(form.dialog.querySelectorAll("h2")[0]?.textContent, "Connect “OpenAI” again");
  form.submit();
  const { op, args } = form.home.sent.at(-1) as Json;
  assert.deepEqual([op, args], ["vault.authorize", { entry: ENTRY, revision: 4, name: "OpenAI", provider: "example", destination, placement: "?token={}", returns: "browser", scopes: ["mail.read", "mail.send"] }]);
  assert.equal(form.ops().includes("vault.providers"), false);

  // One that is not there is said so, and nothing is asked.
  void form.forms.secret(undefined, { entry: ENTRY });
  await form.answer({ refusal: { class: "not_found", reason: "credential_not_found", message: "There is no such credential in your vault.", stage: "handler" } });
  assert.deepEqual([form.dialog.querySelectorAll("p")[0]?.textContent, form.dialog.querySelectorAll("input").length], ["There is no such credential in your vault.", 0]);
  // Nor is one opened on what cannot be read.
  void form.forms.secret(undefined, { entry: ENTRY });
  await form.answer({ ok: { entries: { entries: [], more: false } } });
  assert.deepEqual([form.dialog.querySelectorAll("h2")[0]?.textContent, form.dialog.querySelectorAll("input").length], ["That can’t be replaced", 0]);
  // Another form was opened while it was read: it is not opened over that one.
  const late = form.forms.secret(undefined, { entry: ENTRY });
  void form.forms.invite();
  const asked = form.home.sent.findLast(({ op }) => op === "vault.list") as Json;
  form.home.say({ t: "ret", id: asked.id, ok: { entry: { entry: { ...its, kind: "api_key" } } } });
  assert.deepEqual(await late, { state: "closed" });
  assert.equal(form.dialog.querySelectorAll("h2")[0]?.textContent, "Invite someone");
});

test("what its person leaves alone of a credential is asked for again exactly as it is kept", async () => {
  const { intake } = await teller();
  const kept = { entry: ENTRY, revision: 3, name: " Mail ", disclosable: false, default: false, state: "live" };
  const to = (paths: string[]) => ({ hosts: ["a.example", "b.example"], scheme: "https", port: 8443, methods: ["GET", "POST"], paths });
  /** The call that the form for `of` sends once `edit` was done to it. */
  const sends = async (of: Json, edit: (form: ReturnType<typeof forms_>) => void) => {
    const form = forms_();
    void form.forms.secret(undefined, { entry: ENTRY });
    await form.answer({ ok: { entry: { entry: { ...kept, ...of } } } });
    if (of.kind !== "oauth") form.field(ASKED[of.kind] ?? "").value = SECRET;
    edit(form);
    form.submit();
    if (of.kind === "oauth") return (form.home.sent.at(-1) as Json).args;
    await form.answer({ ok: { intake } });
    await until(() => form.ops().at(-1) === "vault.put");
    return (form.home.sent.at(-1) as Json).args;
  };
  const alone = () => {};
  const paths = ["/a", "/a,", "/a,b", "/v1"];
  const key = await sends({ kind: "api_key", provider: "one.example", destination: to(paths) }, alone);
  assert.deepEqual([key.name, key.destination], [" Mail ", to(paths)]);
  // One that is added to them, on a line of its own, leaves the others as they were.
  const more = await sends({ kind: "api_key", destination: to(paths) }, ({ field }) => void (field("Paths").value += "\n/c,/d"));
  assert.deepEqual(more.destination, to([...paths, "/c,/d"]));

  const account = { kind: "oauth", provider: "example", destination: to([]), scopes: ["mail,read", "mail.send"] };
  assert.deepEqual((await sends(account, alone)).scopes, ["mail,read", "mail.send"]);
  assert.deepEqual((await sends(account, ({ field }) => void (field("Access it asks for").value += " a,b"))).scopes, ["mail,read", "mail.send", "a,b"]);

  const client = { id: "client-1", sign_in_url: "https://id.example/authorize", exchange_url: "https://id.example/oauth/token" };
  const wide = { ...to(["/oauth"]), hosts: ["*.example.com", "id.example"] };
  const of = { kind: "oauth_client", provider: "example", client, destination: wide };
  assert.deepEqual((await sends(of, alone)).destination, wide);
  // One that trades somewhere else goes there.
  const moved = await sends(of, ({ field }) => void (field("Token address").value = "https://id.example/token"));
  assert.deepEqual(moved.destination, { hosts: ["id.example"], scheme: "https", port: 443, methods: ["POST"], paths: ["/token"] });
});

test("what is refused before it is signed leaves what was typed, and what cannot be sealed asks the home nothing", async () => {
  const { intake } = await teller();
  const { forms, dialog, submit, ops, field, labels, choose, answer, said, button } = forms_();
  void forms.secret();
  [field("Name").value, field("API key").value, field("Hosts").value] = ["OpenAI", SECRET, "api.openai.com"];
  submit();
  // Nothing is changed of what is on its way: what is sent is what was there, and only Cancel is pressed.
  const controls = () => dialog.querySelectorAll("input, select, textarea, button");
  assert.deepEqual(controls().filter(({ disabled }) => !disabled).map((it) => it.textContent), ["Cancel"]);
  await answer({ ok: { intake } });
  await until(() => ops().at(-1) === "vault.put");
  await answer({ refusal: { class: "rate_limited", reason: "too_many", message: "Wait a moment.", stage: "room" } });
  assert.deepEqual([said(), dialog.open, field("API key").value], ["Wait a moment.", true, SECRET]);
  assert.equal(controls().some(({ disabled }) => disabled), false);
  // A space at the end of what was copied is told before anyone signs.
  field("API key").value = `${SECRET} `;
  submit();
  await settle();
  assert.equal(said(), "That has a character this kind of credential never has, maybe a space. Copy it again.");
  const typedIn = field("API key");
  const asked = ops().length;
  choose("bundle");
  assert.equal(typedIn.value, "", "a secret that is asked for no more is in no field");
  button("Add another").click();
  for (const nth of [0, 1]) field("Name of this value", nth).value = "one";
  for (const nth of [0, 1]) field("Value", nth).value = SECRET;
  submit();
  await settle();
  assert.equal(said(), "Give each value of the bundle a name of its own.");
  // A name its teller would not take is said here, and what was typed stays.
  field("Value").value = "kept";
  for (const [name, why] of [["  ", "Give each value of the bundle a name."], ["a\tb", "A value’s name has a character that can’t be seen. Type it again."]] as const) {
    field("Name of this value").value = name;
    submit();
    await settle();
    assert.deepEqual([said(), field("Value").value, field("Value", 1).value], [why, "kept", SECRET]);
  }
  // One added too many is taken away again, with what was typed in it, and the rest stays.
  const extra = field("Value", 1);
  button("Remove").click();
  assert.deepEqual([extra.value, labels(), field("Value").value, button("Remove")], ["", ["Name", "Kind", "Name of this value", "Value", "Provider (optional)"], "kept", undefined]);
  choose("oauth_client");
  for (const [label, value] of [["Provider", "id.example"], ["Client ID", "one"], ["Client secret", SECRET], ["Sign-in address", "https://id.example/in"]] as const) field(label).value = value;
  field("Token address").value = "http://id.example/token";
  submit();
  await settle();
  assert.equal(said(), "“Token address”: write the whole address, such as https://id.example.com/token.");
  field("Sign-in address").value = "id.example/in";
  submit();
  await settle();
  assert.equal(said(), "“Sign-in address”: write the whole address, such as https://id.example.com/authorize.");
  // Where a key may be sent is told by the name each field has here, with what to write in it.
  choose("api_key");
  for (const [label, wrong, right, why] of [
    ["Hosts it may be sent to", "https://api.example.com", "api.example.com", "“Hosts it may be sent to”: write api.example.com, without https://."],
    ["Request methods", "SEND", "POST", "“Request methods” takes one or more of GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS."],
    ["Paths, one on each line", "v1", "/v1", "“Paths”: write the path after the host, such as /v1. It begins with / and has no ?, #, % or space."],
  ] as const) {
    for (const [other, value] of [["API key", SECRET], ["Hosts it may be sent to", "api.example.com"], [label, wrong]] as const) field(other).value = value;
    submit();
    await settle();
    assert.deepEqual([said(), field(label).value, field("API key").value], [why, wrong, SECRET]);
    field(label).value = right;
  }
  assert.equal(ops().length, asked);
});

test("a host, a method or a path the home would not take is told as such, and one it takes is not", () => {
  const to = { hosts: ["api.example.com"], methods: ["POST"], paths: [] as string[] };
  for (const host of ["localhost", "a", "10.0.0.1", "*.example.com", "a-b.example.com", `${"a".repeat(63)}.com`]) assert.equal(misdirected({ ...to, hosts: [host] }), undefined, host);
  for (const path of ["/", "/v1", "/v1/", "/bot123:abc/~a", "/v1/...", `/${"a".repeat(254)}`]) assert.equal(misdirected({ ...to, paths: [path] }), undefined, path);
  const why = "write a name such as api.example.com, or *.example.com for every name under it.";
  for (const [host, says] of [
    ["https://api.example.com/", "write api.example.com, without https:// and the path."],
    ["http://api.example.com:8080", "write api.example.com, without http:// and the port."],
    ["api.example.com/v1", "write api.example.com, without the path."],
    ["*.com", why], ["*", why], ["a..b", why], ["-a.com", why], ["a_b.com", why], ["a.com.", why], [`${"a".repeat(64)}.com`, why], ["https://", why],
  ]) assert.equal(misdirected({ ...to, hosts: ["ok.example", host as string] }), `“Hosts it may be sent to”: ${says}`, host);
  for (const path of ["v1", "//", "/a//b", "/a/../b", "/.", "/a?b", "/a#b", "/a%20b", "/a b", "https://api.example.com/v1"]) assert.match(misdirected({ ...to, paths: [path] }) ?? "", /^“Paths”: write the path after the host/, path);
  assert.match(misdirected({ ...to, paths: [`/${"a".repeat(255)}`] }) ?? "", /longer than 255/);
  assert.equal(misdirected({ ...to, hosts: Array(17).fill("a.example") }), "“Hosts it may be sent to” takes 16 at most, and has 17.");
  for (const none of [{ hosts: [] }, { methods: [] }]) assert.ok(misdirected({ ...to, ...none }));
});

test("the form says what becomes of each kind, and of a key as its person marks it", () => {
  const { forms, dialog, field, choose } = forms_();
  void forms.secret();
  const says = () => dialog.querySelectorAll("p")[1]?.textContent ?? "";
  const kept = "CYFR sends it only to the hosts you name. Nobody can read it back, unless you tick the box below.";
  assert.equal(says(), kept);
  const seen = field("Reagents and programs") as Json;
  seen.checked = true;
  field("Reagents and programs").dispatch("change");
  assert.equal(says(), "CYFR sends it only to the hosts you name. Reagents and programs you allow on a card can read it, and send it anywhere they can connect to.");
  assert.equal((choose("chat"), says()), "CYFR sends it only to the hosts you name. Nobody can read it back.");
  // The tick is made from the methods, whoever wrote them: taken out of them by hand, it is gone.
  choose("registry");
  const [tick, sent] = [field("It is a publishing key") as Json, field("Request methods")];
  tick.checked = true;
  field("It is a publishing key").dispatch("change");
  assert.deepEqual([sent.value, tick.checked], ["GET, HEAD, POST, PUT", true]);
  for (const [typed, is] of [["GET, HEAD", false], ["get head put post", true], ["POST", false]] as const) {
    sent.value = typed;
    sent.dispatch("input");
    assert.equal(tick.checked, is, typed);
  }
  choose("chat");
  // A registry's says where the tick for a publishing key is.
  assert.equal((choose("registry"), says()), "CYFR sends it only to the registry you name. Nobody can read it back. For a publishing key, tick the box below.");
  for (const [kind, said] of [
    ["bundle", "Reagents and programs you allow on a card can read it, and send it anywhere they can connect to. CYFR sends it nowhere itself."],
    ["signing", "sends it nowhere"],
    ["oauth", "CYFR uses that sign-in only at the hosts you name. The card shows where its tokens are fetched."],
    ["oauth_client", "Everyone on this CYFR connects their accounts at this provider with it."],
    ["oauth_client", "https://home.example/auth/oauth/callback"],
  ] as const) assert.ok((choose(kind), says()).includes(said), `${kind}: ${says()}`);
});

test("a publishing key has the host of its registry filled in where this CYFR uses the one of its accounts, and the form says where the host stands where it does not", async () => {
  const KEY = `cyfr_pt_${"a".repeat(52)}`;
  const standing = (own: string[], everyones: string[]) => ({ ok: { registries: { revision: 1, registries: own.map((address) => ({ address })), namespaces: [], defaults: { revision: 1, registries: everyones, namespaces: [] } } } });
  const UNKNOWN = "Enter the registry’s host. The page where you made the key names it.";
  const KNOWN = "Keys made at accounts.example are for registry.accounts.example.";
  const types = (field: FakeElement, value: string) => ((field.value = value), field.dispatch("input"));
  /** The form for a registry login, at a home whose registries stand so. */
  const at = async (stands: Json) => {
    const made = forms_();
    void made.forms.secret();
    made.choose("registry");
    assert.deepEqual(made.ops(), ["registry.inspect"]);
    await made.answer(stands);
    const [secret, host] = [made.field("Password or token"), made.field("Hosts it may be sent to")];
    const says = () => [UNKNOWN, KNOWN].filter((one) => made.dialog.querySelectorAll("p").some((said) => said.textContent === one));
    return { ...made, secret, host, says };
  };
  // Typed or pasted, such a key says itself what it is. Nothing is filled in for what is none.
  for (const stands of [standing([], ["https://registry.accounts.example"]), standing(["https://mine.example", "https://registry.accounts.example"], ["https://registry.accounts.example"])]) {
    const known = await at(stands);
    types(known.secret, "a-login");
    assert.deepEqual([known.host.value, known.says()], ["", []]);
    types(known.secret, KEY);
    assert.deepEqual([known.host.value, known.says()], ["registry.accounts.example", [KNOWN]]);
  }
  // So does the tick, and what its person said themselves stays.
  const ticked = await at(standing([], ["https://registry.accounts.example"]));
  types(ticked.host, "other.example");
  (ticked.field("It is a publishing key") as Json).checked = true;
  ticked.field("It is a publishing key").dispatch("change");
  assert.deepEqual([ticked.host.value, ticked.says()], ["other.example", [KNOWN]]);
  // None that goes with the accounts, more than one, one that only ends alike, and no answer: it is said, and nothing is guessed.
  for (const stands of [standing(["https://mine.example"], ["https://registry.cyfr.run"]), standing([], ["https://a.accounts.example", "https://b.accounts.example"]), standing([], ["https://notaccounts.example"]), { refusal: { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" } }]) {
    const unknown = await at(stands);
    types(unknown.secret, KEY);
    assert.deepEqual([unknown.host.value, unknown.says()], ["", [UNKNOWN]], JSON.stringify(stands));
  }
  // An answer that comes after another kind was chosen is nothing to that one.
  const late = forms_();
  void late.forms.secret();
  late.choose("registry");
  late.choose("api_key");
  types(late.field("API key"), KEY);
  await late.answer(standing([], ["https://registry.accounts.example"]));
  assert.equal(late.field("Hosts it may be sent to").value, "");
});

test("every operation that is signed for has a word for each way it is answered, said as its person comes back", async () => {
  const catalog = new URL("../../../../contracts/catalog/", import.meta.url);
  let signed = 0;
  for (const file of readdirSync(catalog).filter((name) => name.endsWith(".yaml"))) {
    // Each operation of the file, from its name on.
    for (const block of readFileSync(new URL(file, catalog), "utf8").split(/^(?=  [a-z_]+\.[a-z_]+:$)/m)) {
      const op = /^  ([a-z_]+\.[a-z_]+):$/m.exec(block)?.[1];
      if (op === undefined || !/^    fresh: /m.test(block)) continue;
      const { operations } = JSON.parse(readFileSync(new URL(`../../../../contracts/generated/conformance/${op.split(".")[0]}.json`, import.meta.url), "utf8"));
      signed++;
      for (const answer of Object.keys(operations[op].answers)) {
        // A card is asked of a turn's call, and nobody's own.
        if (answer === "asked") continue;
        const { forms, dialog } = forms_();
        forms.done({ op, args: { name: "a name", label: "a label", provider: "p.example" }, idem: "k" }, { ok: { [answer]: { url: "https://p.example/x", code: "c", token: "t", entry: "r:a.b:1.0.0", registry: "https://r.example", digest: "sha256:x" } } }, "Its title");
        const said = dialog.querySelectorAll("h2, p").map(({ textContent }) => textContent).filter(Boolean);
        // A credential that was stored is the one that says nothing here: its form is done with, and the page it was asked from shows it.
        if (op === "vault.put" && answer === "stored") {
          assert.deepEqual(said, [], "vault.put has no page for stored");
          continue;
        }
        assert.ok((dialog as unknown as { open: boolean }).open && said.length >= 2, `${op} says nothing of ${answer}`);
      }
    }
  }
  assert.ok(signed >= 20, `${signed} operations that are signed for`);
});

test("a card that this tab could not keep is the end of what was typed for it, and why is said", async () => {
  const { intake } = await teller();
  const { forms, dialog, store, submit, ops, field, choose, button, answer, said } = forms_();
  store.setItem = () => {
    throw new Error("QuotaExceededError");
  };
  void forms.secret();
  choose("bundle");
  button("Add another").click();
  for (const nth of [0, 1]) [field("Name of this value", nth).value, field("Value", nth).value] = [`s${nth}`, SECRET];
  field("Name").value = "Pair";
  submit();
  await answer({ ok: { intake } });
  await until(() => ops().at(-1) === "vault.put");
  await answer({ refusal: confirm });
  assert.ok(said()?.includes("couldn’t keep what this CYFR asks you to sign"));
  assert.deepEqual([dialog.open, field("Name").value, field("Value").value, field("Value", 1).value], [true, "Pair", "", ""]);
});

test("an account is connected at a provider this CYFR has a client at: signed for, then signed in to there", async () => {
  const { forms, dialog, home, store, left, submit, ops, field, labels, choose, answer, said, button } = forms_();
  const filled = forms.secret();
  choose("oauth");
  assert.deepEqual(labels(), ["Name", "Kind", "Provider", "Hosts it may be sent to", "Paths, one on each line", "Request methods", "Sent as, with {} for the credential", "Access it asks for, with a space between"]);
  assert.deepEqual(ops(), ["vault.providers"]);
  await answer({ ok: { providers: { providers: [{ provider: "example" }, { provider: "other.example" }], more: false } } });
  assert.deepEqual(field("Provider").elements.map((option) => option.textContent), ["example", "other.example"]);
  [field("Name").value, field("Hosts").value, field("Access it asks for").value] = ["Mail", "Mail.example", "mail.read mail.send"];
  submit();
  const { op, args } = home.sent.at(-1) as Json;
  const { entry, ...rest } = args;
  assert.match(entry, /^ent_/);
  const destination = { hosts: ["mail.example"], scheme: "https", port: 443, methods: ["GET", "POST"], paths: [] };
  assert.deepEqual([op, rest], ["vault.authorize", { revision: 1, name: "Mail", provider: "example", destination, placement: "authorization: Bearer {}", returns: "browser", scopes: ["mail.read", "mail.send"] }]);
  await answer({ refusal: confirm });
  assert.deepEqual(await filled, { state: "signing" });
  const asked = { op, args, idem: "k" };
  assert.deepEqual(Object.values(JSON.parse(store.getItem("cyfr.waiting") ?? "{}")).map((kept) => (kept as Json).op), ["vault.authorize"]);
  const url = "https://id.example/authorize?state=b.1";
  forms.done(asked, { ok: { authorizing: { entry, url, expires_at: 1 } } });
  assert.deepEqual([dialog.querySelectorAll("h2")[0]?.textContent, left], ["Sign in at example", []]);
  button("Continue").click();
  assert.deepEqual(left, [url]);
  // No page but one over HTTPS is gone to.
  forms.done(asked, { ok: { authorizing: { entry, url: "javascript:alert(1)", expires_at: 1 } } });
  assert.deepEqual([dialog.querySelectorAll("h2")[0]?.textContent, dialog.querySelectorAll("button").map((made) => made.textContent)], ["That wasn’t done", ["Close"]]);

  // With no client anywhere there is nothing to connect to, and nothing is asked.
  void forms.secret();
  choose("oauth");
  await answer({ ok: { providers: { providers: [], more: false } } });
  // Who adds one is said to whoever reads it: a member is sent to an administrator.
  await until(() => ops().at(-1) === "athanor.get");
  await answer({ ok: { athanor: { administrator: false } } });
  const none = "This CYFR has no provider set up yet. Ask an administrator to add one.";
  assert.equal(said(), none);
  const calls = home.sent.length;
  submit();
  await settle();
  assert.deepEqual([said(), home.sent.length], [none, calls]);
  // Whoever administers this CYFR adds one in this form, and is told how.
  choose("chat");
  choose("oauth");
  await answer({ ok: { providers: { providers: [], more: false } } });
  await until(() => ops().at(-1) === "athanor.get");
  await answer({ ok: { athanor: { administrator: true } } });
  assert.equal(said(), "This CYFR has no provider set up yet. Add one here first: choose “Client at a provider, for everyone here” as its kind.");
  // An answer that comes after another kind was chosen is nothing to that one.
  choose("oauth");
  choose("chat");
  await answer({ ok: { providers: { providers: [], more: false } } });
  assert.equal(said(), "");
});

test("the share form offers what can be shared and with whom by what each is called, and its call waits for the signature", async () => {
  const { forms, dialog, home, store, submit, field, said } = forms_();
  const shared = () => home.sent.filter(({ op }) => op === "share.create").map(({ args }) => args);
  const words = (label: string) => field(label).elements.map((option) => [option.getAttribute("value"), option.textContent]);

  const filled = forms.share();
  assert.equal(dialog.open, false);
  await opensShare(home);
  // Only a key that no code sees can be shared, and two of one name are told apart. Nobody shares with themself.
  assert.deepEqual(words("What"), [["", "Choose one"], [fixtureId("ent", 1), "“OpenAI” (1 of 2), may be sent to api.openai.com"], [fixtureId("ent", 2), "“OpenAI” (2 of 2), may be sent to api.openai.com"]]);
  // One that the home would refuse as it is stands beside them with what it lacks, and what it never shares is not there.
  assert.deepEqual(dialog.querySelectorAll("li").map((one) => one.textContent), ["“Wide”, may be sent to api.openai.com"]);
  assert.match(dialog.textContent, /Limit it to a path such as \/v1 under Credentials first\./);
  assert.doesNotMatch(dialog.textContent, /Seen|Bot/);
  assert.deepEqual(words("With"), [["person", "One person"], ["thread", "Everyone in a shared thread"], ["everyone", "Everyone on this CYFR"]]);
  assert.deepEqual(words("Who"), [["", "Choose one"], [OTHER_PERSON, "@bob"]]);
  assert.doesNotMatch(dialog.textContent, /usr_|sth_|ent_/);
  // Nothing is chosen for its person, and nothing is sent until they chose: the browser asks for either.
  submit();
  await settle();
  assert.deepEqual([said(), shared()], ["", []]);
  field("What").value = LENT;
  submit();
  await settle();
  assert.deepEqual([said(), shared()], ["", []]);
  field("Who").value = OTHER_PERSON;
  submit();
  await opensShare(home);
  assert.deepEqual(shared(), [{ subject: LENT, audience: { person: OTHER_PERSON } }]);
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: confirm });
  assert.deepEqual(await filled, { state: "signing" });
  assert.deepEqual([dialog.open, dialog.all], [false, []]);
  assert.deepEqual(Object.values(JSON.parse(store.getItem("cyfr.waiting") ?? "{}")).map((asked) => (asked as Json).op), ["share.create"]);

  // A shared thread's members, and everyone: one audience each, and nobody to choose where everyone is meant.
  for (const [kind, sent] of [["thread", { thread: LENT_IN }], ["everyone", { everyone: {} }]] as const) {
    void forms.share();
    await opensShare(home);
    field("What").value = fixtureId("ent", 2);
    field("With").value = kind;
    field("With").dispatch("change");
    if (kind === "thread") {
      assert.deepEqual(words("Which thread"), [["", "Choose one"], [LENT_IN, "Group with @bob: “Plans”"]]);
      field("Which thread").value = LENT_IN;
    } else assert.deepEqual([field("Who"), field("Which thread")], [undefined, undefined]);
    submit();
    await opensShare(home);
    assert.deepEqual(shared().at(-1), { subject: fixtureId("ent", 2), audience: sent });
  }

  // Signed for and made again, it is said by the kernel.
  forms.done({ op: "share.create", args: { subject: LENT, audience: { person: OTHER_PERSON } }, idem: "k" }, { ok: { shared: {} } });
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, "Shared");
  assert.doesNotMatch(dialog.textContent, /ent_/);
});

/** A thread as a home lists it. */
const sits = (nth: number, more: Json) => ({ thread: fixtureId("sth", nth), kind: "group", others: [], seated: 1, archived: false, aqua_listens: true, ...more });
const threadsOf = (...threads: Json[]) => ({ "shared_thread.list": { threads: { more: false, threads } } });

test("whatever a thread is titled, the share form says first what kind it is and who sits in it", async () => {
  const [EVE, NEW] = [fixtureId("usr", 7), fixtureId("usr", 8)];
  const { forms, home, field } = forms_();
  void forms.share();
  await opensShare(home, {
    "shared_thread.everyone": { everyone: { more: false, people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }, { person: EVE, name: "eve" }, { person: NEW }] } },
    ...threadsOf(
      sits(1, { kind: "pair", others: [OTHER_PERSON], seated: 2 }),
      sits(2, { kind: "pair", others: [OTHER_PERSON], seated: 2, title: "Plans" }),
      // Each is titled as a thread with Bob alone might be called, and he is in none of them.
      sits(3, { others: [EVE], seated: 2, title: "@bob" }),
      sits(4, { others: [EVE], seated: 2, title: "With @bob alone: “Plans”" }),
      sits(5, { others: [EVE], seated: 2, title: "@b\u200bob\u202e\u3164\u2800" }),
      sits(6, { others: [EVE, NEW], seated: 7, title: "\u2060" }),
      sits(9, { title: "Alone" }),
    ),
  });
  field("With").value = "thread";
  field("With").dispatch("change");
  const [, ...said] = field("Which thread").elements.map((option) => option.textContent);
  assert.deepEqual(said.map((words) => words?.replace(/, begun .* \((\d) of 2\)$/, " $1/2")), [
    "With @bob alone",
    "With @bob alone: “Plans”",
    // The two read alike once what nobody sees is taken out, and are told apart by when they were begun, and by a number.
    "Group with @eve: “@bob” 1/2",
    "Group with @eve: “With @bob alone: 'Plans'”",
    "Group with @eve: “@bob” 2/2",
    "Group with @eve, Someone (…0008) and 4 more",
    "Group with nobody else: “Alone”",
  ]);
});

test("what the share form says is read once more as it is sent: what is gone or called something else is looked at again", async () => {
  const { forms, dialog, home, submit, field, said } = forms_();
  const shared = () => home.sent.filter(({ op }) => op === "share.create").length;
  const people = (...more: Json[]) => ({ "shared_thread.everyone": { everyone: { more: false, people: [{ person: ME, name: "me" }, ...more] } } });
  const sends = async (more: Json) => (submit(), await opensShare(home, more), said());
  void forms.share();
  await opensShare(home, people({ person: OTHER_PERSON }));
  const nameless = field("Who").elements[1]?.textContent;
  assert.equal(nameless, "Someone (…8702)");
  field("What").value = LENT;
  field("Who").value = OTHER_PERSON;
  // Their name came meanwhile: it is said, who was chosen stays, and nothing went.
  const named = people({ person: OTHER_PERSON, name: "bob" });
  assert.match((await sends(named)) ?? "", /^What you chose was renamed\. Nothing was sent\./);
  assert.deepEqual([field("Who").value, field("Who").elements[1]?.textContent, field("What").value, shared()], [OTHER_PERSON, "@bob", LENT, 0]);
  // They left: they are chosen no more.
  assert.match((await sends(people())) ?? "", /^What you chose is no longer there\. Nothing was sent\./);
  assert.match(dialog.textContent, /Nobody else is here yet\./);
  assert.equal(shared(), 0);
  // A thread somebody else came into is another audience.
  field("With").value = "thread";
  field("With").dispatch("change");
  field("Which thread").value = LENT_IN;
  assert.match((await sends({ ...named, ...threadsOf(sits(1, { title: "Plans", others: [OTHER_PERSON, fixtureId("usr", 8)], seated: 3 })) })) ?? "", /was renamed/);
  assert.equal(field("Which thread").value, LENT_IN);
  // What cannot be read again is not sent on a guess, and is sent once it is as it was looked at.
  assert.match((await sends({ "shared_thread.list": undefined })) ?? "", /couldn’t be read again\. Nothing was sent\./);
  assert.equal(shared(), 0);
  await sends({ ...named, ...threadsOf(sits(1, { title: "Plans", others: [OTHER_PERSON, fixtureId("usr", 8)], seated: 3 })) });
  assert.equal(shared(), 1);
});

test("a group is chosen as it is called, for everybody who sits there: who they are beyond those named is the home's card's to hold", async () => {
  const { forms, dialog, home, submit, field, said } = forms_();
  const seats = [2, 3, 4, 5].map((nth) => fixtureId("usr", nth));
  const everyone = { "shared_thread.everyone": { everyone: { more: false, people: [ME, ...seats, fixtureId("usr", 6)].map((person, nth) => ({ person, name: `p${nth}` })) } } };
  const group = (...others: (string | undefined)[]) => ({ ...everyone, ...threadsOf({ ...sits(1, { others, seated: 5 }), thread: LENT_IN }) });
  void forms.share();
  await opensShare(home, group(...seats));
  field("What").value = LENT;
  field("With").value = "thread";
  field("With").dispatch("change");
  field("Which thread").value = LENT_IN;
  assert.match(field("Which thread").elements[1]?.textContent ?? "", /and 1 more$/);
  assert.match(dialog.textContent, /see its name, kind and hosts, also after you change them, and that it is yours\. They never see the key itself\./);
  assert.match(dialog.textContent, /Everyone in that thread can use it, also those whose names aren’t shown\. In a group, so can anyone who joins later\./);
  // The fourth of them is another by now. The thread is called as it was, and is what is asked for.
  submit();
  await opensShare(home, group(...seats.slice(0, 3), fixtureId("usr", 6)));
  assert.equal(said(), "");
  assert.deepEqual(home.sent.at(-1)?.args, { subject: LENT, audience: { thread: LENT_IN } });
});

test("the share form says what is missing where there is nothing to choose, and what could not be read", async () => {
  const { forms, dialog, home, field, labels } = forms_();
  const none = { entries: { entries: [], more: false } };
  for (const [more, says] of [[{ "vault.list": none }, /^Share a credentialYou have nothing to share yet\./], [{ "shared_thread.everyone": undefined }, /^Share a credentialWhat you have and who is here couldn’t be read\./]] as const) {
    void forms.share();
    await opensShare(home, more);
    assert.match(dialog.textContent, says);
    assert.deepEqual([labels(), dialog.querySelectorAll("button").map((made) => made.textContent)], [[], ["Close"]]);
  }
  // With nothing but what has to be narrowed there is nothing to send, and it says what to do.
  void forms.share();
  await opensShare(home, { "vault.list": { entries: { more: false, entries: [{ entry: LENT, name: "Wide", kind: "api_key", hosts: ["a.example"], state: "live", shareable: "narrowed" }] } } });
  assert.match(dialog.textContent, /^Share a credentialNothing you have can be shared as it is\. .*Limit it to a path such as \/v1.*“Wide”, may be sent to a\.example/);
  assert.deepEqual([labels(), dialog.querySelectorAll("button").map((made) => made.textContent)], [[], ["Close"]]);
  // Somebody alone here shares with nobody yet, and sits in no thread.
  void forms.share();
  await opensShare(home, { "shared_thread.everyone": { everyone: { more: false, people: [{ person: ME, name: "me" }] } }, "shared_thread.list": { threads: { more: false, threads: [] } } });
  assert.match(dialog.textContent, /Nobody else is here yet\./);
  field("With").value = "thread";
  field("With").dispatch("change");
  assert.match(dialog.textContent, /You aren’t in a shared thread\./);
});

test("a secret form that is cancelled sends no secret, whether its key was being asked for or it was being sealed", async (t) => {
  // A seal begins with reading the key it is made for, and its text is encrypted last. What is to happen while it is made happens in that first step: a fast machine has it made before anybody could look.
  const { importKey } = crypto.subtle;
  let meanwhile = () => {};
  const begins = t.mock.method(crypto.subtle, "importKey", (...of: Parameters<typeof importKey>) => (meanwhile(), importKey.apply(crypto.subtle, of))).mock;
  const ends = t.mock.method(crypto.subtle, "encrypt").mock;
  const { key: _, intake } = await teller();
  // Cancelled by its button, by Escape as the browser tells of it, or already closed by Escape before anything was told.
  const cancels: Record<string, (dialog: FakeElement, button: (label: string) => FakeElement) => void> = {
    button: (_, button) => button("Cancel").click(),
    escape: (dialog) => void dialog.dispatch("cancel"),
    closed: (dialog) => void (dialog.open = false),
  };
  for (const [cancelAt, how] of (["intake", "sealing"] as const).flatMap((at) => Object.keys(cancels).map((how) => [at, how] as const))) {
    const cancel = cancels[how]!;
    const { forms, dialog, home, submit, button, ops } = forms_();
    const filled = forms.secret();
    const [name, secret, hosts] = dialog.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement];
    name.value = "OpenAI";
    secret.value = SECRET;
    hosts.value = "api.openai.com";
    submit();
    const asked = home.sent.at(-1) as Json;
    const [begun, ended] = [begins.callCount(), ends.callCount()];
    if (cancelAt === "intake") cancel(dialog, button);
    else meanwhile = () => ((meanwhile = () => {}), cancel(dialog, button));
    home.say({ t: "ret", id: asked.id, ok: { intake } });
    // A seal that was begun is made to its end, and then there is nobody to send it for.
    if (cancelAt === "sealing") await until(() => ends.callCount() > ended);
    await ends.calls[ended]?.result;
    await settle();
    assert.equal(begins.callCount() > begun, cancelAt === "sealing", "none is begun for a form that is over");
    assert.deepEqual(ops(), ["vault.intake"], `${cancelAt}, ${how}`);
    // The browser tells of the close in the end, where it had not yet: the form is ended, and its fields are empty.
    dialog.dispatch("close");
    assert.deepEqual(await filled, { state: "closed" });
    assert.deepEqual([dialog.open, secret.value, name.value], [false, "", ""], `${cancelAt}, ${how}`);
  }
});

test("a late answer to a form that was cancelled is nothing to the form opened after it", async () => {
  const { forms, dialog, home, submit, button, field } = forms_();
  const first = forms.share();
  await opensShare(home);
  field("What").value = LENT;
  field("Who").value = OTHER_PERSON;
  submit();
  await opensShare(home);
  const pending = home.sent.at(-1) as Json;
  button("Cancel").click();
  assert.deepEqual(await first, { state: "closed" });
  assert.deepEqual(dialog.all, []);

  let second: unknown;
  void forms.secret().then((filled) => (second = filled));
  const [name, secret] = dialog.querySelectorAll("input") as [FakeElement, FakeElement];
  name.value = "OpenAI";
  secret.value = SECRET;
  for (const answer of [{ ok: { shared: {} } }, { refusal: confirm }]) {
    home.say({ t: "ret", id: pending.id, ...answer });
    await settle();
    assert.deepEqual([second, dialog.open, dialog.querySelectorAll("h2")[0]?.textContent, secret.value], [undefined, true, "Add a credential", SECRET]);
  }
  button("Cancel").click();
  await settle();
  assert.deepEqual(second, { state: "closed" });
});

test("a secret that cannot be sealed is said so, and may be tried again", async () => {
  const { forms, dialog, home, submit, button, ops } = forms_();
  void forms.secret();
  const [name, secret, hosts] = dialog.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement];
  name.value = "OpenAI";
  secret.value = SECRET;
  hosts.value = "api.openai.com";
  submit();
  // A key of the right length that is no point of the curve: nothing is sealed to it.
  const off = toBase64Url(new Uint8Array(65).fill(4));
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { intake: { home: HOME, athanor: ATHANOR, kid: "k1", public_key: off } } });
  await until(() => dialog.querySelectorAll("p").at(-1)?.textContent !== "");
  assert.equal(dialog.querySelectorAll("p").at(-1)?.textContent, "That couldn’t be done here. Nothing was sent.");
  assert.deepEqual([button("Continue").disabled, dialog.open, ops()], [false, true, ["vault.intake"]]);
  submit();
  assert.deepEqual(ops(), ["vault.intake", "vault.intake"]);
});
