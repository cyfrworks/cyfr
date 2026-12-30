// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { fromBase64Url, toBase64Url, utf8 } from "../src/bytes.ts";
import { Guard } from "../src/cards.ts";
import { Confirmations } from "../src/confirm.ts";
import { Forms } from "../src/forms.ts";
import { type Credential, destinationOf, newEntry, readIntake, sealedPut } from "../src/intake.ts";
import { isPlaced, misplaced, placeAt, placementOf } from "../src/placement.ts";
import { canonical } from "../src/jcs.ts";
import { type FakeElement, FakeStore, type Json, fakeDocument, settle, until, wired } from "./fakes.ts";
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

/** Opens a `vault.put` as a home's teller does: under the binding its own arguments spell. */
async function opened(key: CryptoKeyPair, args: Json): Promise<Json> {
  const { entry, revision, kind, destination, placement, disclosable, sealed } = args;
  const binding = { home: HOME, athanor: ATHANOR, entry, revision, kind, destination, ...(placement ? { placement } : {}), disclosable };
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
};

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
  const args = await sealedPut(intake, typed, SECRET);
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

test("a destination is held in the home's one form of it before it is shown, sealed or sent", async () => {
  // crates/prima/src/dest.rs, `PathPrefix::parse`: a path loses the slash it ends in, and `/` stays.
  assert.deepEqual(destinationOf("API.OpenAI.com", "/v1/ / /v1 /a/b/", "post, get").paths, ["/v1", "/", "/v1", "/a/b"]);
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
  const args = await sealedPut(intake, { ...typed, destination }, SECRET);
  assert.deepEqual(args.destination.paths, ["/v1"]);
  assert.deepEqual(await opened(key, { ...args, destination: { ...args.destination, paths: ["/v1"] } }), { value: SECRET });
  await assert.rejects(opened(key, { ...args, destination: { ...args.destination, paths: ["/v1/"] } }));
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
  const forms = new Forms(new Confirmations(sync, store, "https://accounts.example", () => {}), () => false, new Guard(() => performance.now()));
  const dialog = forms.dialog as unknown as FakeElement;

  const filled = forms.secret();
  const [name, secret, hosts, paths, methods, placement] = dialog.querySelectorAll("input") as FakeElement[];
  const [kind] = dialog.querySelectorAll("select") as FakeElement[];
  assert.deepEqual([secret?.getAttribute("type"), secret?.getAttribute("autocomplete"), kind?.value, methods?.value], ["password", "off", "api_key", "POST"]);
  assert.equal(placement?.value, "authorization: Bearer {}");
  name!.value = " OpenAI ";
  secret!.value = SECRET;
  hosts!.value = "API.OpenAI.com, api.example.com";
  paths!.value = "/v1/";
  methods!.value = "post";
  placement!.value = "X-API-Key: {}";
  dialog.querySelectorAll("form")[0]?.dispatch("submit");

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
  // The secret is in nothing the kernel sent or kept, and no longer in the form.
  assert.equal(JSON.stringify(home.sockets).includes(SECRET), false);
  assert.equal(secret?.value, "");

  home.say({ t: "ret", id: put.id, refusal: confirm });
  assert.deepEqual(await filled, { state: "signing" });
  assert.equal(dialog.open, false);
  assert.equal(JSON.stringify([...store.held]).includes(SECRET), false);
  assert.deepEqual(Object.keys(JSON.parse(store.getItem("cyfr.waiting") ?? "{}")), [CARD]);

  // Once the call was made again and stored, its entry is a bot a chat can name.
  forms.done({ op: "vault.put", args: { ...put.args, kind: "chat" }, idem: put.idem }, { ok: { stored: { entry: put.args.entry, revision: 1 } } });
  assert.deepEqual(dialog.querySelectorAll("h2").map((made) => made.textContent), ["Stored"]);
  // The home says which are stored: this tab need not be the one that stored them.
  void forms.pair();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { entries: { entries: [{ entry: put.args.entry, name: "OpenAI", kind: "chat", state: "live" }, { entry: "e2", name: "Key", kind: "api_key", state: "live" }, { entry: "e3", name: "Old bot", kind: "chat", state: "revoked" }], more: false } } });
  await settle();
  assert.deepEqual(dialog.querySelectorAll("option").map((option) => [option.getAttribute("value"), option.textContent]), [
    ["telegram", "Telegram"],
    ["slack", "Slack"],
    ["discord", "Discord"],
    ["whatsapp", "WhatsApp"],
    [put.args.entry, "OpenAI"],
  ]);
  dialog.querySelectorAll("form")[0]?.dispatch("submit");
  assert.deepEqual([home.sent.at(-1)?.op, home.sent.at(-1)?.args], ["channel.pair", { platform: "telegram", bot: put.args.entry }]);
});

test("a signing secret is asked for no place in a request, and is sealed for none", async () => {
  const { key, intake } = await teller();
  const { forms, dialog, home, submit } = forms_();
  void forms.secret();
  const [name, secret, hosts] = dialog.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement];
  const [kind] = dialog.querySelectorAll("select") as [FakeElement];
  const asks = () => dialog.querySelectorAll("label").map((label) => label.querySelectorAll("span")[0]?.textContent);
  const place = "Sent as, with {} for the secret";
  for (const [chosen, isAsked] of [["chat", true], ["signing", false], ["api_key", true], ["signing", false]] as const) {
    kind.value = chosen;
    kind.dispatch("change");
    assert.equal(asks().includes(place), isAsked, chosen);
  }
  [name.value, secret.value, hosts.value] = ["App secret", SECRET, "graph.facebook.com"];
  submit();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { intake } });
  await until(() => home.sent.at(-1)?.op === "vault.put");
  const { args } = home.sent.at(-1) as Json;
  assert.deepEqual([args.kind, "placement" in args], ["signing", false]);
  assert.deepEqual(await opened(key, args), { value: SECRET });
});

test("the form fills in the place that fits, and says what is none as it is typed, before anything is sealed", async () => {
  const { key, intake } = await teller();
  const { forms, dialog, home, submit } = forms_();
  void forms.secret();
  const [name, secret, hosts, , , placement] = dialog.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement, FakeElement, FakeElement, FakeElement];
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
  for (const [wrong, why] of [["Bearer {}", /^Say one place in a request/], ["authorization: Bot", /^Say one place/], ["Host: {}", /^Your CYFR sets the header host itself/], ["/bot{};v=1", /^Say one place/], ["", /^Say one place/]] as const) {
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
  assert.deepEqual([args.kind, args.placement, secret.value], ["chat", "socket /d/token + authorization: Bot {}", ""]);
  assert.deepEqual(await opened(key, args), { value: SECRET });
});

test("a credential that is entered again opens with what the home knows of it, and is a new one with a name of its own", async () => {
  const { key, intake } = await teller();
  const { forms, dialog, home, submit } = forms_();
  const old = "ent_01a09fee-045b-770b-b745-a62792bb8798";
  void forms.secret(undefined, old);
  const asked = home.sent.at(-1) as Json;
  assert.deepEqual([asked.op, asked.args], ["vault.list", { entry: old }]);
  const destination = { hosts: ["discord.com", "*.discord.gg"], scheme: "https", port: 443, methods: ["GET", "POST"], paths: ["/api"] };
  home.say({ t: "ret", id: asked.id, ok: { entry: { entry: { entry: old, revision: 1, name: "My bot", kind: "chat", destination, disclosable: false, default: false, state: "live" } } } });
  await until(() => dialog.querySelectorAll("form").length > 0);
  const [name, secret, hosts, paths, methods, placement] = dialog.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement, FakeElement, FakeElement, FakeElement];
  const [kind] = dialog.querySelectorAll("select") as [FakeElement];
  assert.deepEqual([kind.value, hosts.value, paths.value, methods.value], ["chat", "discord.com, *.discord.gg", "/api", "GET, POST"]);
  // It lacks what the old one lacked and what nobody can read back.
  assert.deepEqual([placement.value, name.value, secret.value], ["socket /d/token + authorization: Bot {}", "", ""]);
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, "Enter “My bot” again");
  assert.match(dialog.textContent ?? "", /“My bot” stays until you end it, and keeps its name: give the new one another\. Once it is stored, pair the chat again with the new one/);
  [name.value, secret.value] = ["My bot, anew", SECRET];
  submit();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { intake } });
  await until(() => home.sent.at(-1)?.op === "vault.put");
  const { args } = home.sent.at(-1) as Json;
  assert.notEqual(args.entry, old);
  assert.deepEqual([args.revision, args.name, args.kind, args.destination], [1, "My bot, anew", "chat", destination]);
  assert.deepEqual(await opened(key, args), { value: SECRET });

  // One the home says nothing of is a form like any other. A key is chosen anew where the old one was.
  for (const [ok, title, said] of [
    [{ refusal: { class: "not_found", reason: "credential_not_found", message: "No.", stage: "handler" } }, "Add a credential", /^((?!stays until you end it).)*$/s],
    [{ ok: { entry: { entry: { name: "OpenAI", kind: "api_key", destination } } } }, "Enter “OpenAI” again", /choose the new one in each tool server and program that uses the old one/],
  ] as const) {
    void forms.secret(undefined, old);
    home.say({ t: "ret", id: home.sent.at(-1)?.id, ...ok });
    await until(() => dialog.querySelectorAll("h2")[0]?.textContent === title);
    assert.match(dialog.textContent ?? "", said);
  }
});

test("what is sealed is what was checked and is shown: the form stands still until it is answered", async () => {
  const { key, intake } = await teller();
  const { forms, dialog, home, submit } = forms_();
  void forms.secret();
  const inputs = dialog.querySelectorAll("input") as [FakeElement, FakeElement, FakeElement, FakeElement, FakeElement, FakeElement];
  const [name, secret, hosts, paths, , placement] = inputs;
  [name.value, secret.value, hosts.value, paths.value, placement.value] = ["Key", SECRET, "API.example.com", "/v1/", "X-API-Key: {}"];
  submit();
  await settle();
  // The key has not come. What is there is as it is bound, and nothing can be changed.
  const shown = ["api.example.com", "/v1", "x-api-key: {}"];
  assert.deepEqual([hosts.value, paths.value, placement.value], shown);
  assert.deepEqual([...inputs, ...dialog.querySelectorAll("select")].map(({ disabled }) => disabled), Array(7).fill(true));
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
  const forms = new Forms(new Confirmations(sync, new FakeStore(), "https://accounts.example", () => {}), () => false, new Guard(() => performance.now()));
  const dialog = forms.dialog as unknown as FakeElement;
  const held = [["ent_bot", "Bot", "chat"], ["ent_app", "App token", "chat"], ["ent_sign", "App secret", "signing"], ["ent_key", "OpenAI", "api_key"]].map(([entry, name, kind]) => ({ entry, name, kind, state: "live" }));
  held.push({ entry: "ent_old", name: "Old secret", kind: "signing", state: "revoked" });
  /** Opens the form over `entries`, and gives what chooses an app, says what is asked, and sends it. */
  const pair = async (entries: Json[]) => {
    void forms.pair();
    home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { entries: { entries, more: false } } });
    await settle();
    const selects = () => dialog.querySelectorAll("select");
    const choose = (at: number, value: string) => ((selects()[at] as FakeElement).value = value, selects()[at]?.dispatch("change"));
    const labels = () => dialog.querySelectorAll("label").map((label) => [label.querySelectorAll("span")[0]?.textContent, label.querySelectorAll("option").map((option) => option.getAttribute("value"))]);
    const send = () => (dialog.querySelectorAll("form")[0]?.dispatch("submit"), home.sent.at(-1) as Json);
    return { choose, labels, send };
  };
  const cases = [
    ["telegram", [], {}],
    ["slack", [["Connects with", ["ent_bot", "ent_app"]]], { opened_with: "ent_app" }],
    ["discord", [], {}],
    ["whatsapp", [["Signed with", ["ent_sign"]]], { signed_with: "ent_sign" }],
  ] as const;
  for (const [platform, asks, beside] of cases) {
    const { choose, labels, send } = await pair(held);
    // Another was chosen first: nothing of what it needs is left.
    for (const other of ["slack", "whatsapp", platform]) choose(0, other);
    assert.deepEqual(labels().slice(2), asks, platform);
    if (platform === "slack") choose(2, "ent_app");
    const { op, args } = send();
    assert.deepEqual([op, args], ["channel.pair", { platform, bot: "ent_bot", ...beside }]);
  }
  // Where there is none, none is named, and the home says what is missing.
  const { choose, send } = await pair(held.slice(0, 1));
  choose(0, "whatsapp");
  assert.deepEqual(send().args, { platform: "whatsapp", bot: "ent_bot" });

  // An app that posts what is written to it is given the address and the word, once: this is the one page that has them.
  const unpaired = { channel: "std_1", code: "PAIR-4729", expires_at: 1, verify_token: "v".repeat(22) };
  forms.done({ op: "channel.pair", args: { platform: "whatsapp" }, idem: "k" }, { ok: { unpaired } });
  assert.equal(dialog.querySelectorAll("p")[0]?.textContent, "PAIR-4729");
  assert.deepEqual(dialog.querySelectorAll("dd").map((said) => said.textContent), ["https://home.example/chat/whatsapp/std_1", unpaired.verify_token]);
  forms.end();
  assert.deepEqual(dialog.children, []);
});

test("a refusal is said in the form, and a pairing's code is shown by the kernel alone", async () => {
  fakeDocument();
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const store = new FakeStore();
  const forms = new Forms(new Confirmations(sync, store, "https://accounts.example", () => {}), () => false, new Guard(() => performance.now()));
  const dialog = forms.dialog as unknown as FakeElement;

  const filled = forms.secret();
  dialog.querySelectorAll("form")[0]?.dispatch("submit");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: { class: "unavailable", reason: "teller_down", message: "Your CYFR cannot keep secrets right now.", stage: "handler" } });
  await settle();
  assert.equal(dialog.open, true);
  assert.equal(dialog.querySelectorAll("p").at(-1)?.textContent, "Your CYFR cannot keep secrets right now.");

  // With no bot stored there is nothing to pair, and nothing to submit.
  void forms.pair();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { entries: { entries: [], more: false } } });
  assert.deepEqual(await filled, { state: "closed" });
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Cancel"]);

  forms.done({ op: "channel.pair", args: {}, idem: "k" }, { ok: { unpaired: { channel: "std_1", code: "PAIR-4729", expires_at: 1 } } });
  assert.deepEqual(dialog.querySelectorAll("p")[0]?.children, ["PAIR-4729"]);
  forms.done(undefined, { refusal: { class: "forbidden", reason: "signature_invalid", message: "That signature is not for this card.", stage: "handler" } });
  assert.deepEqual(dialog.querySelectorAll("h2")[0]?.textContent, "That was not done");
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close"]);

  // A pairing whose answer was lost is not sent again: its person may start another.
  const lost = { refusal: { class: "uncertain", reason: "answer_lost", message: "Your CYFR's answer was lost.", stage: "surface" } } as const;
  forms.done({ op: "vault.put", args: {}, idem: "k" }, lost);
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close"]);
  const calls = home.sent.length;
  forms.done({ op: "channel.pair", args: {}, idem: "k" }, lost);
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Close", "Start again"]);
  dialog.querySelectorAll("button")[1]?.click();
  assert.deepEqual(home.sent.slice(calls).map(({ op }) => op), ["vault.list"]);
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: { entries: { entries: [], more: false } } });
  await settle();
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, "Pair a chat");
  assert.equal(home.sent.length, calls + 1);
});

/** The kernel's forms over a fake home. */
function forms_() {
  fakeDocument();
  const { sync, home } = wired();
  sync.start();
  home.greet();
  const store = new FakeStore();
  const forms = new Forms(new Confirmations(sync, store, "https://accounts.example", () => {}), () => false, new Guard(() => performance.now()));
  const dialog = forms.dialog as unknown as FakeElement;
  const submit = () => dialog.querySelectorAll("form")[0]?.dispatch("submit");
  const button = (label: string) => dialog.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  const ops = () => home.sent.filter(({ t }) => t === "call").map(({ op }) => op);
  return { forms, dialog, home, store, submit, button, ops };
}

test("the share form asks what and with whom, in the kernel alone, and its call waits for the signature", async () => {
  const { forms, dialog, home, store, submit } = forms_();
  const ENTRY = "ent_01a09fee-045b-770b-b745-a62792bb8798";
  const shared = () => home.sent.filter(({ op }) => op === "share.create").map(({ args }) => args);

  const filled = forms.share();
  const [what, who] = dialog.querySelectorAll("input") as [FakeElement, FakeElement];
  const [audience] = dialog.querySelectorAll("select") as [FakeElement];
  assert.deepEqual(audience.elements.map((option) => option.getAttribute("value")), ["person", "thread", "everyone"]);
  what.value = ENTRY;
  who.value = " sam ";
  submit();
  assert.deepEqual(shared(), [{ subject: ENTRY, audience: { person: "sam" } }]);
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: confirm });
  assert.deepEqual(await filled, { state: "signing" });
  assert.deepEqual([dialog.open, dialog.all, what.value, who.value], [false, [], "", ""]);
  assert.deepEqual(Object.values(JSON.parse(store.getItem("cyfr.waiting") ?? "{}")).map((asked) => (asked as Json).op), ["share.create"]);

  // A shared thread's members, and everyone: one audience each, and no name where everyone is meant.
  for (const [kind, named, sent] of [
    ["thread", "sth_01a09fee-045b-770b-b745-a62792bb8798", { thread: "sth_01a09fee-045b-770b-b745-a62792bb8798" }],
    ["everyone", "left over", { everyone: {} }],
  ] as const) {
    void forms.share();
    const [subject, name] = dialog.querySelectorAll("input") as [FakeElement, FakeElement];
    const [chosen] = dialog.querySelectorAll("select") as [FakeElement];
    subject.value = "t:local.weather-lookup:0.5.0";
    name.value = named;
    chosen.value = kind;
    chosen.dispatch("change");
    assert.equal(name.disabled, kind === "everyone");
    submit();
    assert.deepEqual(shared().at(-1), { subject: "t:local.weather-lookup:0.5.0", audience: sent });
  }

  // Signed for and made again, it is said by the kernel.
  forms.done({ op: "share.create", args: { subject: ENTRY, audience: { person: "sam" } }, idem: "k" }, { ok: { shared: {} } });
  assert.deepEqual(dialog.querySelectorAll("h2, p").slice(0, 2).map((made) => made.textContent), ["Shared", ENTRY]);
});

test("a secret form that is cancelled sends no secret, whether its key was being asked for or it was being sealed", async () => {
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
    if (cancelAt === "intake") cancel(dialog, button);
    home.say({ t: "ret", id: asked.id, ok: { intake } });
    // The answer is read and the seal begun in the same turn: the cancel comes while it is made.
    await Promise.resolve();
    if (cancelAt === "sealing") cancel(dialog, button);
    await new Promise((resolve) => setTimeout(resolve, 25));
    assert.deepEqual(ops(), ["vault.intake"], `${cancelAt}, ${how}`);
    // The browser tells of the close in the end, where it had not yet: the form is ended, and its fields are empty.
    dialog.dispatch("close");
    assert.deepEqual(await filled, { state: "closed" });
    assert.deepEqual([dialog.open, secret.value, name.value], [false, "", ""], `${cancelAt}, ${how}`);
  }
});

test("a late answer to a form that was cancelled is nothing to the form opened after it", async () => {
  const { forms, dialog, home, submit, button } = forms_();
  const first = forms.share();
  const [what, who] = dialog.querySelectorAll("input") as [FakeElement, FakeElement];
  what.value = "ent_1";
  who.value = "sam";
  submit();
  const pending = home.sent.at(-1) as Json;
  button("Cancel").click();
  assert.deepEqual(await first, { state: "closed" });
  // What was typed is in no field, though nothing holds the fields any more.
  assert.deepEqual([what.value, who.value, dialog.all], ["", "", []]);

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
  assert.equal(dialog.querySelectorAll("p").at(-1)?.textContent, "That could not be done here. Nothing was sent.");
  assert.deepEqual([button("Continue").disabled, dialog.open, ops()], [false, true, ["vault.intake"]]);
  submit();
  assert.deepEqual(ops(), ["vault.intake", "vault.intake"]);
});
