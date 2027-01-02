// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own page: what lets something act for its person, and only
// the kernel may change. Where they are signed in, which devices sign in as
// them, what they answered for good, which chats reach their Aqua and what
// each may allow, what starts by itself and is paused, what a restore
// suspended, and who is invited. It is opened from the kernel's bar, or as
// the application asks, which learns no more of it than how it ended, and
// that something was done there.

import { codeOf } from "../../shared/src/code.ts";
import { el } from "./dom.ts";
import type { Filled } from "./form.ts";
import { type Forms, chatApp, isOwn, timed } from "./forms.ts";
import { type Home, type Ways, administers, readList, readWays } from "./home.ts";
import { isObject } from "./wire/port.ts";
import { isByLink } from "../../shared/src/address.ts";
import { ANOTHER_CHAT } from "../../shared/src/called.ts";
import { apart, quoted, titled } from "../../shared/src/names.ts";
import { more } from "./yours.ts";

/** Something its person can do about one thing here. One that `takes` something away, or refuses it, is done whoever the line says is signed in; anything else waits for that. */
type Act = [label: string, op: string, args: Record<string, unknown>, takes?: "takes"];

/** Why a chat does not reach its Aqua, as the home says it. */
type Reason = "unpaired" | "paused" | "restore" | "person_denied" | "athanor_archived" | "token_unfit";
/** How a chat that does not reach its Aqua stands, by why. One whose token cannot be used is active to the home, and is not to its person. */
const SUSPENDED: Record<Reason, string> = {
  unpaired: "waiting for its code",
  paused: "paused",
  restore: "suspended by a restore",
  person_denied: "suspended while you were blocked",
  athanor_archived: "suspended while your account was archived",
  token_unfit: "its token can’t be used",
};
const isReason = (reason: unknown): reason is Reason => typeof reason === "string" && Object.hasOwn(SUSPENDED, reason);

/** What the row of a sign-in says that a paired device opened, in the place of a key that signs it out. */
const COMES_BACK = ". It signs in again automatically. To stop it, remove it under Devices.";
/** What stands beneath the sign-ins where a device is paired, or may be: one that is off or locked has no row there. */
const STAYS_PAIRED = "To sign a device out, remove it under Devices.";
/** Why a device has no key that signs it out. */
const SIGNS_IN_AGAIN = "A device signs in again automatically, so it can’t be signed out here.";
/** What stops a chat, or has it reach its Aqua again. `paired` is whether it is known who writes there: a bridge's chat is once it sent its code. */
function turns(channel: unknown, state: unknown, reason: unknown, paired: boolean): Act[] {
  if (state === "active") return [["Pause", "channel.update", { channel, paused: true }, "takes"]];
  // Only its code has a chat act that never sent it, whatever it is suspended for.
  if (!paired || reason === "unpaired") return [];
  // What a restore suspended is given back under a signature.
  if (reason === "restore") return [["Use again", "system.reenable", { item: channel }]];
  return [["Resume", "channel.update", { channel, paused: false }]];
}

/** Whether `one` starts something once, at a time that has passed: it starts nothing any more. */
const isOver = ({ when }: Record<string, unknown>) => isObject(when) && typeof when.at === "number" && when.at <= Date.now();

/** A list of the home's as it was read, or nothing where it could not be. */
type Listed = Record<string, unknown>[] | undefined;

/** All that the page shows of the home, as one reading finds it. What could not be read is none of it. */
interface All {
  /** Who waits to be let in, and whether a door stands open for one (`expected`). */
  asking: { devices: Record<string, unknown>[]; expected: unknown } | undefined;
  /** The devices that were let in or put out. */
  known: Listed;
  /** Where its person is signed in. */
  sessions: Listed;
  /** What they always allow. */
  answers: Listed;
  chats: Listed;
  schedules: Listed;
  feeds: Listed;
  webhooks: Listed;
  credentials: Listed;
  isAdministrator: boolean | undefined;
  /** How others reach the home, as it tells an administrator alone: none to anybody else. */
  ways: Ways | "none" | undefined;
}

/** Reads all of it: nothing that the page shows of the home is read anywhere else. */
async function readAll(home: Home): Promise<All> {
  const held = (op: string, name: string, list: string) => home.call(op, {}).then((answer) => {
    const whole = "ok" in answer && isObject(answer.ok) ? answer.ok[name] : undefined;
    const items = isObject(whole) ? whole[list] : undefined;
    return isObject(whole) && Array.isArray(items) ? { whole, items: items.filter(isObject) } : undefined;
  });
  const administrator = home.call("athanor.get", {}).then((me) => ("refusal" in me ? undefined : administers(me)));
  const [asking, known, signedIn, answers, chats, schedules, feeds, webhooks, credentials, isAdministrator, ways] = await Promise.all([
    held("pairing.waiting", "waiting", "devices"),
    readList(home, "session.list", "listed", "device", "devices"),
    held("session.list", "listed", "sessions"),
    readList(home, "system.answers", "answers", "answer"),
    readList(home, "channel.list", "channels", "channel"),
    readList(home, "schedule.list", "schedules", "schedule"),
    readList(home, "feed.list", "feeds", "name"),
    readList(home, "webhook.list", "webhooks", "webhook"),
    readList(home, "vault.list", "entries", "entry"),
    administrator,
    readWays(home, administrator.then((is) => is === true)),
  ]);
  return { asking: asking && { devices: asking.items, expected: asking.whole.expected }, known, sessions: signedIn?.items, answers, chats, schedules, feeds, webhooks, credentials, isAdministrator, ways: isAdministrator === false ? "none" : ways };
}

/** Whether something of it could not be read. */
const isMissing = (all: All): boolean => Object.values(all).includes(undefined);
/** The ways that were told of. */
const told = ({ ways }: All): Ways | undefined => (ways === "none" ? undefined : ways);

/** What was read `now`, and of what was not what was read `before`. A device that waited and is listed since, or the other way round, is what the newer list says, and never both. */
function joined(now: All, before: All): All {
  const without = (list: Record<string, unknown>[], others: Listed) => list.filter(({ device }) => !others?.some((other) => other.device === device));
  const all = { ...before, ...Object.fromEntries(Object.entries(now).filter(([, read]) => read !== undefined)) };
  const { asking, known } = all;
  return now.known ? { ...all, asking: asking && { ...asking, devices: without(asking.devices, known) } } : { ...all, known: known && without(known, asking?.devices) };
}

/** What is said where not all of it could be read as the page was opened. */
const NOT_ALL = "Some of this couldn’t be read. Open this page again.";

/** One thing of the page: its id, its name, and what makes its row with what it is called among those beside it. */
type Row = { of: unknown; name: unknown; made: (called: string) => HTMLElement };

/** The most sign-ins the home tells of (`maxItems` of `session.list`): this window's, and the newest of the others. */
const MOST_SIGN_INS = 64;

/** Who opened the private link's door for a computer of its person's. */
const OPENED_BY: Record<string, string> = { you: "You", administrator: "An administrator", server: "Someone on this CYFR’s server" };
/** That the door stands open, as the home tells `expected` of it, while it does: one line, in the same place whoever opens it again. */
function opened(expected: unknown, callsOff: HTMLElement): HTMLElement[] {
  if (!isObject(expected)) return [];
  const until = new Date(Number(expected.until)).toLocaleTimeString(undefined, { timeStyle: "short" });
  return [el("div", { class: "row" }, el("p", {}, `${OPENED_BY[String(expected.by)] ?? "Someone"} made a link for a new computer of yours. It works until ${until}.`), callsOff)];
}

/**
 * The ways to another computer of one's own. At an address it signs in as
 * any does, with no door. By the private link it knocks only while the door
 * is open, so there is a key that opens it. A home tells how it is reached
 * to whoever administers it alone: where it did not say, the address is the
 * one this page was opened at, unless that is the link's own name or this
 * computer, and the key is there for a link the home may have. Where it said
 * that there is no link, there is no key.
 */
function another(ways: Ways | undefined, origin: string, opens: () => unknown, gives: (label: string, run: () => unknown) => HTMLElement): HTMLElement[] {
  const here = isByLink(origin) || isOwn(new URL(origin).hostname) ? undefined : origin;
  const at = ways?.browser ?? ways?.network ?? here;
  const signs = at === undefined ? "" : `A new computer signs in at ${at}`;
  if (ways && !ways.app) return [el("p", {}, at === undefined ? "To add another computer, this CYFR first needs an address others can reach. Run “cyfr access” on the computer it runs on." : `${signs}.`)];
  // Whoever came by the link knows of it as the home does.
  const has = ways?.app === true || isByLink(origin);
  const link = has ? "a link from here." : "a link from here, if this CYFR has a private link.";
  const says = at === undefined ? `A new computer of yours needs ${link}` : `${signs}, or with ${link}`;
  return [el("div", { class: "row" }, el("p", {}, says), gives("Add another computer", opens))];
}

/** What there is under `title`, each called so that whoever ends one knows which: by its name as that is `seen`, where that is not as any name is. What of it was `unread` is said, and is never taken for nothing. */
function part(title: string, rows: readonly Row[], none: string, unread: readonly (string | false)[], seen?: (words: string) => string): HTMLElement[] {
  const names = apart(rows.map(({ of, name }) => [String(of), String(name)]), [], seen);
  const missing = unread.filter((one) => one !== false).map((one) => el("p", {}, `${one} couldn’t be read.`));
  return [el("h3", {}, title), ...rows.map(({ made }, nth) => made(names[nth]?.[1] ?? "")), ...missing, ...(rows.length + missing.length > 0 ? [] : [el("p", {}, none)])];
}

/** Reads how all of it stands and shows it, if `may` still says so by then and whoever asked did not call it off. */
export async function showOwn(forms: Forms, may: () => boolean, called?: AbortSignal): Promise<Filled> {
  const { home } = forms;
  /** What a key does, and to what: what is drawn anew has others for the same. */
  const does = new WeakMap<Element, string>();
  /** A button that changes something: a press that was on its way before the page was there changes nothing, and neither does one before the kernel's line says who is signed in, but where it only takes something away. */
  const gives = (label: string, run: () => unknown, takes?: "takes") => {
    const key = forms.guard.button(label, () => void run(), {}, takes ? "guard" : "all");
    does.set(key, label);
    return key;
  };
  /** One thing, how it stands, and what its person can do about it. What somebody called it is `quoted`, since what is said of it goes on in the same sentence. Of its name the first `most` letters are the ones it is found by, or all of them. Where it is found by a `code`, that is first and apart: its name is its own to choose, and may hold another. */
  const row = (of: unknown, name: unknown, stands: string, acts: Act[], { most = Infinity, code }: { most?: number; code?: string } = {}): Row => ({ of, name, made: (called) => {
    const keys = el("div", { class: "beside" });
    const line = (says: string) => el("p", {}, ...(code === undefined ? [el("strong", {}, called.slice(0, most)), called.slice(most)] : [el("strong", {}, `Code ${code}`), `, called ${called}`]), says);
    const made = el("div", { class: "row" }, line(stands), keys);
    for (const [label, op, args, takes] of acts) {
      const key = gives(label, async () => {
        key.disabled = true;
        const page = forms.open;
        const live = () => forms.open === page;
        const outcome = await forms.does(op, args, live);
        // Its page was closed meanwhile, and what stands there now is another.
        if (!live()) return;
        // What was done is read, as all else that the page shows: no row says it by itself.
        if (!("refusal" in outcome)) await readsAgain();
        // A change to sign for is asked by the home's card, over this page.
        else if (outcome.refusal.class !== "confirmation_required") forms.status.textContent = outcome.refusal.message;
        key.disabled = false;
      }, takes);
      does.set(key, JSON.stringify([op, args]));
      keys.append(key);
    }
    return made;
  } });

  let all = await readAll(home);
  if (called?.aborted || !may()) return { state: "closed" };
  all = joined(all, all);
  /** What a device calls itself since its person let it in by the name it has here. */
  const since = (now: unknown) => {
    const seen = typeof now === "string" ? titled(now) : undefined;
    return seen === undefined ? "" : `, calls itself now ${quoted(seen)},`;
  };
  /** The parts of the page that say how something stands at the home. */
  const areas: { element: HTMLElement; shows(): void }[] = [];
  /** A part that says what is taken `of` all that was read, and is drawn anew where that is another: of that alone its rows are made. When a device was here last makes none. */
  const area = <Part>(of: (all: All) => Part, draws: (part: Part) => HTMLElement[]): HTMLElement => {
    const key = (part: Part) => JSON.stringify(part, (name, value) => (name === "here_at" ? undefined : value));
    let part = of(all);
    const element = el("div", {}, ...draws(part));
    areas.push({
      element,
      shows() {
        const now = of(all);
        if (key(now) === key(part)) return;
        part = now;
        moves(() => element.replaceChildren(...draws(now)));
      },
    });
    return element;
  };

  /** The device that opened the sign-in this page is in, where one did. */
  const ownOf = ({ sessions }: All) => sessions?.find(({ here }) => here === true)?.device;
  const devices = (waiting: Listed, known: Listed, own: unknown) => [
    ...(waiting ?? []).map(({ device, name }) => row(device, quoted(String(name)), ", asks to sign in as you", [["Refuse", "pairing.refuse", { device }, "takes"]], { code: codeOf(String(device)) })),
    ...(known ?? []).filter(({ state }) => state === "suspended").map(({ device, name, calls_itself }) => row(device, quoted(String(name)), `${since(calls_itself) || ","} suspended by a restore`, [["Remove", "pairing.remove", { device }, "takes"]], { code: codeOf(String(device)) })),
    ...(known ?? []).filter(({ state }) => state === "admitted").map(({ device, name, calls_itself, at, here_at }) => row(device, quoted(String(name)), `${device === own ? `, this computer${since(calls_itself) || ","}` : since(calls_itself)} opens this CYFR as you. Let in ${timed(at)}. ${device === own ? "In use now" : `Last used ${timed(here_at)}`}`, [["Remove", "pairing.remove", { device }, "takes"]], { code: codeOf(String(device)) })),
    ...(known ?? []).filter(({ state }) => state === "key_gone").map(({ device, name, calls_itself }) => row(device, quoted(String(name)), `${since(calls_itself) || ","} signed out since its key or its passkey was removed from your account. It can ask to be let back in`, [["Remove", "pairing.remove", { device }, "takes"]], { code: codeOf(String(device)) })),
    ...(known ?? []).filter(({ state }) => state === "removed").map(({ device, name, calls_itself }) => row(device, quoted(String(name)), `${since(calls_itself) || ","} removed`, [], { code: codeOf(String(device)) })),
  ];
  /** Whether a paired device opened a session. The home ends those of a device with the device, so it is paired still, whatever this page has read of it. Signed out, it is in again within seconds, so its row offers no such key: what shuts it out is removing the device, and the row says so. */
  const comesBack = (opened: unknown) => opened !== undefined;
  /** Where its person is signed in, each with the device that opened it `by` the name it has here. */
  const places = (sessions: (Record<string, unknown> & { by: unknown })[] | undefined): HTMLElement[] => {
    const rows = (sessions ?? []).map(({ session, address, opened_at, here, device, by }) =>
      row(session, `Signed in ${timed(opened_at)}`, `${isByLink(String(address)) ? " by the private link" : ` at ${address}`}${comesBack(device) ? `, opened by ${typeof by === "string" ? quoted(by) : "a device"}` : ""}${here === true ? `, this ${home.shownIn}` : comesBack(device) ? COMES_BACK : ""}`, comesBack(device) ? [] : [here === true ? ["Sign out", "session.end", { session }, "takes"] : ["Sign out", "session.revoke", { session }, "takes"]]));
    const isElsewhere = (sessions ?? []).some(({ here, device }) => here !== true && !comesBack(device));
    const all = "Everywhere else";
    return [
      ...part("Where you’re signed in", rows, "Nowhere.", [!sessions && "Your sign-ins"]),
      ...(!isElsewhere ? [] : [row("others", all, " you are signed in", [["Sign out everywhere else", "session.revoke_others", {}, "takes"]]).made(all)]),
      ...(rows.length < MOST_SIGN_INS ? [] : [el("p", {}, "There may be older sign-ins than these. Sign out the ones you don’t need, then open this page again.")]),
    ];
  };
  const { signOut } = forms;
  const signsOut = async () => {
    const came = await signOut?.();
    if (came && "refusal" in came) forms.status.textContent = came.refusal.message;
  };
  /** Which reading of it all is the last. */
  let reads = 0;
  /** Said while it is not known whether all of it is so now. */
  const old = el("div", { role: "status" });
  /** Has `change` move what stands beneath it, under the pointer. The keyboard stays at the key it was at, or at the one that does the same now, and is the page's where there is none. */
  const moves = (change: () => void) => {
    const { dialog } = forms;
    const at = document.activeElement as HTMLElement | null;
    const isThere = at !== null && at !== dialog && dialog.contains(at);
    change();
    if (isThere) {
      const same = dialog.contains(at) ? at : [...dialog.querySelectorAll("button")].find((key) => does.has(at) && does.get(key) === does.get(at));
      if (same !== document.activeElement) (same ?? dialog).focus({ preventScroll: true });
    }
    forms.guard.arm();
  };
  const isOld = (is: boolean) => {
    if (is === old.children.length > 0) return;
    moves(() => old.replaceChildren(...(is ? [el("p", {}, "This page may be out of date."), gives("Try again", () => following.again())] : [])));
  };
  /** Whether nothing is heard of what changes, for now. */
  let isLost = false;
  /** Reads all of it again, and shows it where no later reading was begun by then: what one before it still brings is of before. */
  const readsAgain = async () => {
    const mine = ++reads;
    const now = await readAll(home);
    if (mine !== reads) return;
    const isPart = isMissing(now);
    isOld(isPart || isLost);
    if (!isPart && forms.status.textContent === NOT_ALL) forms.status.textContent = "";
    all = joined(now, all);
    for (const { shows } of areas) shows();
  };
  const following = home.follows("session.changes", {
    /** Any of it may be another since this was last heard of: a device that waited may have come in, and a window that heard nothing for a while missed whatever was done in another. */
    heard() {
      isLost = false;
      void readsAgain();
    },
    lost() {
      reads++;
      isLost = true;
      isOld(true);
    },
  });
  /** What is paused of the schedules, feeds and webhooks `listed`, and has something left to start, by the id and the name of each. */
  const paused = (listed: Listed, id: string) => listed?.filter((one) => one.state === "paused" && !isOver(one)).map((one) => ({ of: one[id], name: String(one.title ?? one.label) }));
  /** No list says why one is paused: whatever paused it, a signature has it act again. */
  const rests = (kind: string, listed: ReturnType<typeof paused>) => (listed ?? []).map(({ of, name }) => row(of, quoted(name), ` ${kind}, ${kind === "webhook" ? "suspended" : "paused or suspended"}`, [["Use again", "system.reenable", { item: of }]]));
  const filled = forms.ask("Security", "Devices, browsers and permissions that can act for you.", [
    // Whoever waits to be let in is first: it is what this page is mostly opened for.
    area((all) => ({ waiting: all.asking?.devices.map(({ device, name }) => ({ device, name })), expected: all.asking?.expected, known: all.known, own: ownOf(all), ways: told(all) }), ({ waiting, expected, known, own, ways }) => [
      ...part("Devices", devices(waiting, known, own), "No device is let in, and none is asking.", [!waiting && "Who asks to sign in", !known && "Your devices"]),
      ...opened(expected, gives("Cancel the link", () => forms.callsOff(), "takes")),
      ...another(ways, home.origin, () => forms.addComputer(ways?.app === true || isByLink(home.origin)), gives),
      ...(waiting?.length || known?.some(({ state }) => state !== "admitted") ? [el("p", {}, "To let one in, confirm with your passkey in the CYFR app on that device. It shows the same code.")] : []),
    ]),
    area(({ sessions, known }) => sessions?.map(({ session, address, opened_at, here, device }) => ({ session, address, opened_at, here, device, by: known?.find((one) => one.device === device)?.name })), places),
    old,
    el("p", {}, "Signing out a browser closes this CYFR there, or as soon as that browser is back online."),
    ...(home.accounts ? [el("p", {}, `A passkey on that computer can still sign in again. Removing the passkey at ${home.accounts} stops that, usually within five minutes, and signs out every browser and device it let in.`)] : []),
    more("What already runs for you keeps running."),
    ...(home.shownIn === "browser" ? [el("p", {}, "Signing out somewhere else, or removing a device, needs your passkey."), more(`No passkey here? Do it in the CYFR app${home.accounts && `, or use your recovery code at ${home.accounts}`}.`)] : []),
    area(({ known }) => known?.some(({ state }) => state === "admitted") === false, (isNone) => (isNone ? [] : [el("p", {}, STAYS_PAIRED), more(SIGNS_IN_AGAIN)])),
    ...(signOut ? [el("h3", {}, "This app"), el("div", { class: "row" }, el("p", {}, "Signing out closes every CYFR in this app. You choose what stays on this computer."), gives("Sign out of this app", signsOut, "takes"))] : []),
    // The home spells out what an answer is about, as on the card: every space of it counts.
    area(({ answers }) => answers, (answers) => part("Always allowed", (answers ?? []).map(({ answer, caller, about, may_be_for_any }) => {
      const broaden: Act[] = may_be_for_any === true ? [["Allow for any reagent", "system.broaden", { answer }]] : [];
      const forget: Act = ["Remove", "system.forget", { answer }, "takes"];
      // An answer has no name: whom it is for and what about tells it from any other.
      return row(answer, `${caller} always allowed: ${about}`, "", [forget, ...broaden], { most: String(caller).length });
    }), "Nothing. You are asked each time.", [!answers && "What is always allowed"], (words) => words)),
    area(({ chats }) => chats?.filter(({ state }) => state !== "revoked").map(({ channel, platform, label, chat, state, reason, allow_once }) => ({ channel, platform, label, chat, state, reason, allow_once })), (chats) => part("Chats", (chats ?? []).map(({ channel, platform, label, chat, state, reason, allow_once }) => {
      const once: Act = allow_once === true ? ["Stop it allowing cards", "channel.update", { channel, allow_once: false }, "takes"] : ["Let it allow cards once", "channel.update", { channel, allow_once: true }];
      const stands = isReason(reason) ? SUSPENDED[reason] : state === "active" ? "active" : "suspended";
      return row(channel, typeof label === "string" ? quoted(label) : (chatApp(String(platform)) ?? ANOTHER_CHAT), ` ${[chat, stands, allow_once === true && "can allow a card once"].filter(Boolean).join(", ")}`, [once, ...turns(channel, state, reason, platform === "external" || Boolean(chat))]);
    }), "No chat is connected.", [!chats && "Your chats"])),
    area(({ schedules, feeds, webhooks }) => ({ schedules: paused(schedules, "schedule"), feeds: paused(feeds, "feed"), webhooks: paused(webhooks, "webhook") }), ({ schedules, feeds, webhooks }) => part("Paused or suspended schedules, feeds and webhooks", [...rests("schedule", schedules), ...rests("feed", feeds), ...rests("webhook", webhooks)], "None.", [!schedules && "Your schedules", !feeds && "Your feeds", !webhooks && "Your webhooks"])),
    area(({ credentials }) => credentials?.filter(({ state }) => state === "suspended").map(({ entry, name }) => ({ entry, name })), (credentials) => part("Credentials suspended by a restore", (credentials ?? []).map(({ entry, name }) => row(entry, quoted(String(name)), " suspended", [["Use again", "system.reenable", { item: entry }]])), "None.", [!credentials && "Your credentials"])),
    area((all) => ({ isAdministrator: all.isAdministrator, isLinked: told(all)?.app }), ({ isAdministrator, isLinked }) => (isAdministrator ? [el("h3", {}, "People"), gives("Invite someone", () => forms.invite()), gives("Allow someone again", () => void forms.allowsAgain()), ...(isLinked ? [gives("Let someone add a computer", () => forms.expects())] : [])] : [])),
  ], undefined, { called });
  if (isMissing(all)) forms.status.textContent = NOT_ALL;
  return filled.finally(() => {
    reads++;
    following.end();
  });
}
