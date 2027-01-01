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
import { CHATS, type Forms, isOwn, timed } from "./forms.ts";
import { type Ways, readList, readWays } from "./home.ts";
import type { Outcome } from "./outcome.ts";
import { isObject } from "./wire/port.ts";
import { isByLink } from "../../shared/src/address.ts";
import { apart, quoted, titled } from "../../shared/src/names.ts";

/** Something its person can do about one thing here. One that `takes` something away, or refuses it, is done whoever the line says is signed in; anything else waits for that. */
type Act = [label: string, op: string, args: Record<string, unknown>, takes?: "takes"];

/** How a chat that does not reach its Aqua stands, by why it is suspended. */
const SUSPENDED = new Map<unknown, string>([
  ["unpaired", "waits for its code"],
  ["paused", "paused"],
  ["restore", "suspended by a restore"],
  ["person_denied", "suspended while you were kept out"],
  ["athanor_archived", "suspended while its athanor was archived"],
]);

/** What the row of a sign-in says that a paired device opened, in the place of a key that signs it out. */
const COMES_BACK = ". It signs in again by itself: to shut it out, remove it under Devices.";
/** What stands beneath the sign-ins where a device is paired, or may be: one that is off or locked has no row there. */
const STAYS_PAIRED = "A paired device signs in again by itself, so it is not signed out here. To shut one out, remove it above, under Devices.";
/** What stops a chat, or has it reach its Aqua again. `paired` is whether it is known who writes there: a bridge's chat is once it sent its code. */
function turns(channel: unknown, state: unknown, reason: unknown, paired: boolean): Act[] {
  if (state === "active") return [["Pause", "channel.update", { channel, paused: true }, "takes"]];
  // Only its code has a chat act that never sent it, whatever it is suspended for.
  if (!paired || reason === "unpaired") return [];
  // What a restore suspended is given back under a signature.
  if (reason === "restore") return [["Use again", "system.reenable", { item: channel }]];
  return [["Go on", "channel.update", { channel, paused: false }]];
}

/** Whether `one` starts something once, at a time that has passed: it starts nothing any more. */
const isOver = ({ when }: Record<string, unknown>) => isObject(when) && typeof when.at === "number" && when.at <= Date.now();

/** What is paused of the schedules, feeds and webhooks `listed`, and has something left to start, as rows of `row`. No list says why: whatever paused one, a signature has it act again. */
function paused(kind: string, listed: readonly Record<string, unknown>[] | undefined, row: (of: unknown, name: unknown, stands: string, acts: Act[]) => Row): Row[] {
  return (listed ?? []).filter((one) => one.state === "paused" && !isOver(one)).map((one) => row(one[kind], quoted(String(one.title ?? one.label)), ` ${kind}, paused`, [["Use again", "system.reenable", { item: one[kind] }]]));
}

/** What is read of the devices: who waits to be let in, whether a door stands open for one (`expected`), and those that were let in or put out. What could not be read is none of it. */
interface Read {
  waiting: Record<string, unknown>[] | undefined;
  expected: unknown;
  known: Record<string, unknown>[] | undefined;
}

/** One thing of the page: its id, its name, and what makes its row with what it is called among those beside it. */
type Row = { of: unknown; name: unknown; made: (called: string) => HTMLElement };

/** The most sign-ins the home tells of (`maxItems` of `session.list`): this window's, and the newest of the others. */
const MOST_SIGN_INS = 64;

/** Who opened the private link's door for a computer of its person's. */
const OPENED_BY: Record<string, string> = { you: "You", administrator: "An administrator", server: "Whoever runs this CYFR’s server" };
/** That the door stands open, as the home tells `expected` of it, while it does: one line, in the same place whoever opens it again. */
function opened(expected: unknown, callsOff: HTMLElement): HTMLElement[] {
  if (!isObject(expected)) return [];
  const until = new Date(Number(expected.until)).toLocaleTimeString(undefined, { timeStyle: "short" });
  return [el("div", { class: "row" }, el("p", {}, `${OPENED_BY[String(expected.by)] ?? "Somebody"} made a link for a new computer of yours. It works until ${until}.`), callsOff)];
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
  const signs = at === undefined ? "" : `A new computer signs in at ${at}. `;
  if (ways && !ways.app) return [el("p", {}, at === undefined ? "To add another computer, this CYFR needs a way that others reach: “cyfr access”, on the computer it runs on." : signs.trim())];
  // Whoever came by the link knows of it as the home does.
  const has = ways?.app === true || isByLink(origin);
  const link = has ? "the private link: get it here." : "the private link, where this CYFR has one: get it here.";
  const says = at === undefined ? `A new computer of yours comes by ${link}` : `${signs}Or ${has ? "it comes " : ""}by ${link}`;
  return [el("div", { class: "row" }, el("p", {}, says), gives("Add another computer of yours", opens))];
}

/** Which sign-ins these are, by their ids. */
const idsOf = (sessions: readonly Record<string, unknown>[] | undefined): string => (sessions ?? []).map(({ session }) => session).join();

/** What there is under `title`, each called so that whoever ends one knows which: by its name as that is `seen`, where that is not as any name is. What of it was `unread` is said, and is never taken for nothing. */
function part(title: string, rows: readonly Row[], none: string, unread: readonly (string | false)[], seen?: (words: string) => string): HTMLElement[] {
  const names = apart(rows.map(({ of, name }) => [String(of), String(name)]), [], seen);
  const missing = unread.filter((one) => one !== false).map((one) => el("p", {}, `${one} could not be read.`));
  return [el("h3", {}, title), ...rows.map(({ made }, nth) => made(names[nth]?.[1] ?? "")), ...missing, ...(rows.length + missing.length > 0 ? [] : [el("p", {}, none)])];
}

/** Reads how all of it stands and shows it, if `may` still says so by then and whoever asked did not call it off. */
export async function showOwn(forms: Forms, may: () => boolean, called?: AbortSignal): Promise<Filled> {
  const { home } = forms;
  /** What the key of a row does, and to what: a row that is drawn anew has others for the same. */
  const does = new WeakMap<Element, string>();
  /** A button that changes something: a press that was on its way before the page was there changes nothing, and neither does one before the kernel's line says who is signed in, but where it only takes something away. */
  const gives = (label: string, run: () => unknown, takes?: "takes") => forms.guard.button(label, () => void run(), {}, takes ? "guard" : "all");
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
        key.disabled = false;
        // What it says now moves the rows beneath it under the pointer.
        forms.guard.arm();
        if (!("refusal" in outcome)) made.replaceChildren(line(": done."));
        // A change to sign for is asked by the home's card, over this page.
        else if (outcome.refusal.class !== "confirmation_required") forms.status.textContent = outcome.refusal.message;
      }, takes);
      does.set(key, JSON.stringify([op, args]));
      keys.append(key);
    }
    return made;
  } });

  const readDevices = async (): Promise<Read> => {
    const [asking, known] = await Promise.all([home.call("pairing.waiting", {}), readList(home, "session.list", "listed", "device", "devices")]);
    const asks = "ok" in asking && isObject(asking.ok) && isObject(asking.ok.waiting) ? asking.ok.waiting : undefined;
    return { waiting: Array.isArray(asks?.devices) ? asks.devices.filter(isObject) : undefined, expected: asks?.expected, known };
  };
  const readAnswers = () => readList(home, "system.answers", "answers", "answer");
  const readTriggers = () => Promise.all([readList(home, "schedule.list", "schedules", "schedule"), readList(home, "feed.list", "feeds", "name"), readList(home, "webhook.list", "webhooks", "webhook")]);
  const [read, answers, entries, chats, triggers, signedIn, me, ways] = await Promise.all([
    readDevices(),
    readAnswers(),
    readList(home, "vault.list", "entries", "entry"),
    readList(home, "channel.list", "channels", "channel"),
    readTriggers(),
    home.call("session.list", {}),
    home.call("athanor.get", {}),
    readWays(home),
  ]);
  if (called?.aborted || !may()) return { state: "closed" };
  const isWhole = read.waiting !== undefined && read.known !== undefined;
  /** What was `read` of the devices now, and of what was not what was read `before`. One that waited and is listed since, or the other way round, is what the newer list says, and never both. */
  const joined = (read: Read, before: Read): Read => {
    const without = (list: Read["known"], others: Read["known"]) => list?.filter(({ device }) => !others?.some((other) => other.device === device));
    const { waiting, expected } = read.waiting ? read : before;
    return read.known ? { waiting: without(waiting, read.known), expected, known: read.known } : { waiting, expected, known: without(before.known, waiting) };
  };
  let { waiting, expected, known } = joined(read, read);
  /** What a device calls itself since its person let it in by the name it has here. */
  const since = (now: unknown) => {
    const seen = typeof now === "string" ? titled(now) : undefined;
    return seen === undefined ? "" : `, which calls itself ${quoted(seen)} now,`;
  };
  const listedIn = (answer: Outcome) => ("ok" in answer && isObject(answer.ok) && isObject(answer.ok.listed) && Array.isArray(answer.ok.listed.sessions) ? answer.ok.listed.sessions.filter(isObject) : undefined);
  const listed = listedIn(signedIn);
  /** The device that opened the sign-in this page is in, where one did. */
  const own = listed?.find(({ here }) => here === true)?.device;
  const devices = () => [
    ...(waiting ?? []).map(({ device, name }) => row(device, quoted(String(name)), ", asks to sign in as you", [["Refuse", "pairing.refuse", { device }, "takes"]], { code: codeOf(String(device)) })),
    ...(known ?? []).filter(({ state }) => state === "suspended").map(({ device, name, calls_itself }) => row(device, quoted(String(name)), `${since(calls_itself) || ","} put out by a restore`, [["Remove", "pairing.remove", { device }, "takes"]], { code: codeOf(String(device)) })),
    ...(known ?? []).filter(({ state }) => state === "admitted").map(({ device, name, calls_itself, at, here_at }) => row(device, quoted(String(name)), `${device === own ? `, this computer${since(calls_itself) || ","}` : since(calls_itself)} is paired, and opens this CYFR as you. Let in ${timed(at)}. ${device === own ? "Here now" : `Last here ${timed(here_at)}`}`, [["Remove", "pairing.remove", { device }, "takes"]], { code: codeOf(String(device)) })),
    ...(known ?? []).filter(({ state }) => state === "key_gone").map(({ device, name, calls_itself }) => row(device, quoted(String(name)), `${since(calls_itself) || ","} out since its key or its passkey was taken off your account; it may ask to come back`, [["Remove", "pairing.remove", { device }, "takes"]], { code: codeOf(String(device)) })),
    ...(known ?? []).filter(({ state }) => state === "removed").map(({ device, name, calls_itself }) => row(device, quoted(String(name)), `${since(calls_itself) || ","} removed`, [], { code: codeOf(String(device)) })),
  ];
  /** The paired device that opened a session, by the name it has here. */
  const by = (opened: unknown) => {
    const name = opened === undefined ? undefined : known?.find(({ device }) => device === opened)?.name;
    return opened === undefined ? "" : `, opened by ${typeof name === "string" ? quoted(name) : "a paired device"}`;
  };
  /** Whether a paired device opened a session. The home ends those of a device with the device, so it is paired still, whatever this page has read of it. Signed out, it is in again within seconds, so its row offers no such key: what shuts it out is removing the device, and the row says so. */
  const comesBack = (opened: unknown) => opened !== undefined;
  /** Where its person is signed in, as the home `listed` it. */
  const places = (listed: readonly Record<string, unknown>[] | undefined): HTMLElement[] => {
    const sessions = (listed ?? []).map(({ session, address, opened_at, here, device }) =>
      row(session, `Signed in ${timed(opened_at)}`, `${isByLink(String(address)) ? " by the private link" : ` at ${address}`}${by(device)}${here === true ? `, this ${home.shownIn}` : comesBack(device) ? COMES_BACK : ""}`, comesBack(device) ? [] : [here === true ? ["Sign out", "session.end", { session }, "takes"] : ["Sign out", "session.revoke", { session }, "takes"]]));
    const isElsewhere = (listed ?? []).some(({ here, device }) => here !== true && !comesBack(device));
    const all = "Everywhere else";
    return [
      ...part("Where you are signed in", sessions, "Nowhere.", [!listed && "Your sign-ins"]),
      ...(!isElsewhere ? [] : [row("others", all, " you are signed in", [["Sign out everywhere else", "session.revoke_others", {}, "takes"]]).made(all)]),
      ...(sessions.length < MOST_SIGN_INS ? [] : [el("p", {}, "You may be signed in at more places, longer ago than these. Sign out here what you do not need, then open this page again to see them.")]),
    ];
  };
  const signIns = el("div", {}, ...places(listed));
  const adds = another(ways, home.origin, () => forms.addComputer(ways?.app === true || isByLink(home.origin)), gives);
  /** Who waits and who is paired. Whoever waits to be let in is first: it is what this page is mostly opened for. */
  const callsOff = gives("Call it off", () => forms.callsOff(), "takes");
  const shownNow = () => [
    ...part("Devices", devices(), "None is paired, and none waits.", [!waiting && "Who asks to sign in", !known && "Your devices"]),
    ...opened(expected, callsOff),
    ...adds,
    ...(waiting?.length || known?.some(({ state }) => state !== "admitted") ? [el("p", {}, "To let one in, confirm with your passkey in the CYFR app there, which shows the same code.")] : []),
  ];
  const computers = el("div", {}, ...shownNow());
  /** What of them the page says, but for when each was here last. */
  const says = () => JSON.stringify([waiting?.map(({ device, name }) => [device, name]), expected, known?.map(({ device, name, calls_itself, state }) => [device, name, calls_itself, state])]);
  const { signOut } = forms;
  const signsOut = async () => {
    const came = await signOut?.();
    if (came && "refusal" in came) forms.status.textContent = came.refusal.message;
  };
  /** Those that stand there, by their ids. */
  let stand = idsOf(listed);
  /** Which reading of them is the last. */
  let reads = 0;
  /** Said beneath them while it is not known whether they are so now. */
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
    moves(() => old.replaceChildren(...(is ? [el("p", {}, "This list may be out of date."), gives("Try again", () => following.again())] : [])));
  };
  const following = home.follows("session.changes", {
    /** They may be others than stand there, a device that waited may have come in by one, and what its person always allows, and what is paused, may be more or less since this was last heard of: all of it is read again, and drawn again where it is another. */
    async heard() {
      const mine = ++reads;
      const [read, now, allowed, paused] = await Promise.all([readDevices(), home.call("session.list", {}).then(listedIn), readAnswers(), readTriggers()]);
      if (mine !== reads) return;
      isOld(!now || !read.waiting || !read.known || !allowed || paused.some((list) => !list));
      if (allowed && JSON.stringify(allowed) !== allows) {
        allows = JSON.stringify(allowed);
        moves(() => standing.replaceChildren(...always(allowed)));
      }
      // One of the three that could not be read leaves what stood there, which the page says is old.
      if (paused.every((list) => list) && sleeps(paused) !== sleep) {
        sleep = sleeps(paused);
        moves(() => resting.replaceChildren(...rests(paused)));
      }
      const before = says();
      ({ waiting, expected, known } = joined(read, { waiting, expected, known }));
      if (says() !== before) moves(() => computers.replaceChildren(...shownNow()));
      if (!now || idsOf(now) === stand) return;
      stand = idsOf(now);
      moves(() => signIns.replaceChildren(...places(now)));
    },
    lost() {
      reads++;
      isOld(true);
    },
  });
  /** What its person always allows, as the home `listed` it. The home spells out what an answer is about, as on the card: every space of it counts. */
  const always = (listed: typeof answers) => part("Answered for good", (listed ?? []).map(({ answer, caller, about, may_be_for_any }) => {
    const broaden: Act[] = may_be_for_any === true ? [["Allow for any reagent", "system.broaden", { answer }]] : [];
    const forget: Act = ["Forget", "system.forget", { answer }, "takes"];
    // An answer has no name: whom it is for and what about tells it from any other.
    return row(answer, `${caller} always allowed: ${about}`, "", [forget, ...broaden], { most: String(caller).length });
  }), "Nothing: you are asked each time.", [!listed && "Your answers"], (words) => words);
  const standing = el("div", {}, ...always(answers));
  /** What is paused of what the home `listed`, and can be used again. */
  const rests = ([schedules, feeds, webhooks]: typeof triggers) => part("Schedules, feeds and webhooks that are paused", [...paused("schedule", schedules, row), ...paused("feed", feeds, row), ...paused("webhook", webhooks, row)], "None.", [!schedules && "Your schedules", !feeds && "Your feeds", !webhooks && "Your webhooks"]);
  const resting = el("div", {}, ...rests(triggers));
  /** What of them makes the rows: when each ran last or runs next does not. */
  const sleeps = (lists: typeof triggers) => JSON.stringify(lists.map((list) => list?.filter((one) => one.state === "paused" && !isOver(one)).map(({ schedule, feed, webhook, title, label }) => [schedule ?? feed ?? webhook, title ?? label])));
  /** Those that stand there, each as it is shown. */
  let [allows, sleep] = [JSON.stringify(answers), sleeps(triggers)];
  const reaching = (chats ?? []).filter(({ state }) => state !== "revoked").map(({ channel, platform, label, chat, state, reason, allow_once }) => {
    const once: Act = allow_once === true ? ["Stop it allowing once", "channel.update", { channel, allow_once: false }, "takes"] : ["Let it allow once", "channel.update", { channel, allow_once: true }];
    const stands = state === "active" ? "active" : (SUSPENDED.get(reason) ?? "suspended");
    return row(channel, typeof label === "string" ? quoted(label) : (CHATS[String(platform)]?.[0] ?? "Another chat app"), ` ${[chat, stands, allow_once === true && "may allow something once"].filter(Boolean).join(", ")}`, [once, ...turns(channel, state, reason, platform === "external" || Boolean(chat))]);
  });
  const suspended = (entries ?? []).filter(({ state }) => state === "suspended").map(({ entry, name }) => row(entry, quoted(String(name)), " suspended", [["Use again", "system.reenable", { item: entry }]]));
  const isAdministrator = "ok" in me && isObject(me.ok) && isObject(me.ok.athanor) && me.ok.athanor.administrator === true;
  const filled = forms.ask("Security", "What may act for you here.", [
    computers,
    signIns,
    old,
    el("p", {}, `Each is one browser at one address, or a paired device. Signing out a browser closes this CYFR there at once, or as soon as that browser is back online. What already runs for you goes on.${home.accounts && ` A passkey on that computer can still sign in again. Removing the passkey at ${home.accounts} stops that, usually within five minutes, and signs out every browser and device it let in.`}`),
    ...(home.shownIn === "browser" ? [el("p", {}, `Signing out another place, or removing a device, takes your passkey. Without one here, do it in the CYFR app${home.accounts && `, or use your recovery code at ${home.accounts}`}.`)] : []),
    ...(known?.some(({ state }) => state === "admitted") === false ? [] : [el("p", {}, STAYS_PAIRED)]),
    ...(signOut ? [el("h3", {}, "This app"), el("div", { class: "row" }, el("p", {}, "You are signed in on this computer. Signing out closes every CYFR in this app, and drops what you wrote in them and did not send."), gives("Sign out of this app", signsOut, "takes"))] : []),
    standing,
    ...part("Chats", reaching, "None reaches your Aqua.", [!chats && "Your chats"]),
    resting,
    ...part("Credentials a restore suspended", suspended, "None.", [!entries && "Your credentials"]),
    ...(isAdministrator ? [el("h3", {}, "People"), gives("Invite someone", () => forms.invite()), ...(ways?.app ? [gives("Let someone add a new computer", () => forms.expects())] : [])] : []),
  ], undefined, { called });
  // What could not be read is said where it would stand, and what to do about it here.
  if (!isWhole || !answers || !entries || !chats || triggers.some((list) => !list) || !listed || "refusal" in me) forms.status.textContent = "Not all of this could be read. Open this page again.";
  return filled.finally(() => {
    reads++;
    following.end();
  });
}
