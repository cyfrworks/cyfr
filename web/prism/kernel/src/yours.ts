// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's own CYFRs in the desktop app's window, as pages that each have
// one thing to do: the one that adds a CYFR, the one of a CYFR that asks for
// a passkey, the one that stands over the system's own window for it, the one
// for what a browser brought, the one that has the keyring unlocked, and the
// list. The host says how all
// stands in one page (`homes`), and which of these it is follows from that.
// What a press does is the host's to decide, as of every page.

import { placeOf } from "../../shared/src/address.ts";
import { aquaFace, drawing, shape } from "../../shared/src/aqua.ts";
import { account, quoted } from "../../shared/src/names.ts";
import { RUNS } from "../../shared/src/runs.ts";
import { tile } from "../../shared/src/tile.ts";
import { el, passing } from "./dom.ts";
import { type FormDialog, line } from "./form.ts";
import type { Draws } from "./signin.ts";
import type { FromSurface, HomeRow, HostPage, LetsIn, Note, Submission, Unheld } from "./wire/surface.ts";

type Homes = Extract<HostPage, { page: "homes" }>;
type Act = Extract<Submission, { page: "homes" }>["act"];

/** What is typed where a CYFR's link goes. It is one for all the pages that have a field for it, and each writes to it: so it stands there again as the host tells the page anew, until a CYFR comes of it or its person lets go of it. */
export interface Pasted {
  /** The field that is there now. */
  address?: HTMLInputElement | undefined;
  /** How many CYFRs were listed beside it. */
  homes: number;
  /** What stands in the field, as its person left it: the field itself is emptied as its page goes. */
  typed: string;
  /** Its person typed in it, in this page or one before. */
  isTheirs: boolean;
  /** That CYFR is gone to. */
  isGoing: boolean;
  /** Where in it the keyboard was as the page was told anew, which goes on there. */
  at?: [from: number, to: number] | undefined;
  /** The link that was pressed elsewhere and put there, which is put there once. */
  offered?: string | undefined;
  /** The list, and how far down it its person was: it is there again as the host tells the page anew, so that no other row comes under a press. */
  list?: HTMLElement | undefined;
  scrolled: number;
  /** The CYFR whose three dots got the keyboard back as Escape put its menu away: where the list is drawn anew at that, they have it there. */
  dots?: string | undefined;
}

/** Nothing typed yet, and nothing any more. */
export const nothingPasted = (): Pasted => ({ homes: Infinity, typed: "", isTheirs: false, isGoing: false, scrolled: 0 });

/** Whether what is done with one CYFR beside opening it stands open in `within`: nothing is drawn under it meanwhile. */
export const menuOpen = (within: HTMLElement): boolean => [...within.querySelectorAll("details")].some((made) => made.getAttribute("class") === "manage" && made.getAttribute("open") !== null);

/** How a CYFR stands, in words. */
const STANDS: Record<NonNullable<HomeRow["state"]>, string> = {
  live: "Connected",
  lost: "Out of reach",
  locked: "Locked",
  key_locked: "Keyring locked",
  mismatch: "Another version",
  signed_out: "Signed out",
};

/** What is said of a CYFR: one sentence, whether the app goes on trying by itself, what stands under Details, and what its person can do from its row where that is not to open it. */
interface Said {
  says: string;
  tries?: true;
  more?: string;
  does?: ("again" | "browser" | "confirm" | "open" | "stop")[];
  /** It is only out of reach: one that let this computer in before is opened all the same, and says so itself. */
  away?: true;
  /** The home said no: its row is marked as what is not well, and no other as that. */
  no?: true;
  /** What this computer is listed by there, which its person finds it by. */
  code?: string;
}

const NOT_RUNNING = "That CYFR may not be running, or this computer can’t reach it.";
/** Where a new computer of somebody who is in a CYFR already gets the link it comes by. */
const BY_SECURITY = "open Security and press “Add another computer”. Or ask an administrator there for a link.";
const OWN_LINK = `On a computer that already opens that CYFR, ${BY_SECURITY}`;
/** The same before anything was tried, for whoever has no link. */
const IN_ALREADY = `Already in a CYFR? On a computer that opens it, ${BY_SECURITY}`;
/** What to do first about a link that no CYFR here is known by: with one wrong letter it leads nowhere, or to what it doesn’t name, and nobody can tell that from the rest. */
const LOOK_AGAIN = "Check the link, or copy it again.";
/** What lets one in who is new is used up with the first of them, and nobody new is answered by the link then: nor is a new computer of somebody who is in. */
const USED_UP = `Couldn’t connect. ${LOOK_AGAIN} If it’s right, the invitation may have been used.`;
const USED_UP_MORE = `Check that this computer is online. If you’re a member there already, this computer needs its own link. ${OWN_LINK} If you’re new there, ask the person who invited you for a new link, or whether that CYFR is running.`;
/** What to look at where nothing came by a link: nobody can tell whether it is this computer, what leads there or the CYFR. */
const LOOK_AT = "Check that this computer is online and that CYFR is running. If so,";
/** One that was copied as it was given leads nowhere all the same once that CYFR has another, or takes nobody new by it. */
const NOT_BY_LINK = `${LOOK_AT} the link may have expired or been replaced. ${OWN_LINK}`;
const NO_RELAY = "The service that link goes through can’t be reached. Check that this computer is online.";
/** Of one that only its link leads to, and that has not let this computer in by its key: what it may be, and who can help. */
const NO_PLACE = `${LOOK_AT} it may not know this computer. ${OWN_LINK}`;
/** What the page of a CYFR that asks says where that CYFR had let this computer in before: it was removed there, or everything of its person's account was replaced, and the CYFR tells the two apart for nobody. */
const NO_LONGER = "This computer is no longer let in there.";
/** A passkey of no account, as of one that its person began and did not finish. Where the page has the key for whoever has no account, the sentence names that way too, and no way that the page lacks. */
export const NO_ACCOUNT = { alone: "That account doesn’t exist. Try another passkey.", orNew: "That account doesn’t exist. Try another passkey, or get your @name." } as const;
/** The system's window for a passkey went wrong: that says nothing of whether theirs is there, so nobody is told that it is gone. Only a Mac says it. */
export const WINDOW_FAILED = "Your Mac’s passkey window didn’t open. Your passkey may still be there";
/** Why what a passkey signed was not told to its CYFR: it does not hold by its account's record, or the system's window went wrong. */
const UNHELD: Record<Unheld, string> = {
  unknown_passkey: "Your account doesn’t list that passkey. Try another.",
  not_trusted: "Your account couldn’t be verified, so nothing was sent.",
  account_newer: "Update this app to use this account here.",
  no_such_account: NO_ACCOUNT.alone,
  window_failed: `${WINDOW_FAILED}; try again.`,
};
const NOT_IN = "It answered, but this computer didn’t get in this time.";
/** What stands there shows by no key that it is the CYFR that is meant. A computer whose date is days off takes the right one for it too. */
const NOT_ITS_KEY = "It didn’t show this CYFR’s key. If this computer’s date is wrong, fix that. If the CYFR was set up again, remove it here and add it again.";
/** The same of one that is not here yet. Its private link names its key, and has to be another where it was set up again. */
const CHECK_DATE = "If the link is right, check this computer’s date.";
const NOT_AS_LINKED = `${CHECK_DATE} If that CYFR was set up again, ask for its new link.`;
const APP_OLDER = "This app is too old for that CYFR. Update the app.";
const HOME_OLDER = "That CYFR is too old for this app. Update it.";
const UPDATES = "Run “cyfr update” on the computer where it runs.";
const OTHER_ACCOUNTS = "It uses a different account service than this app.";
const NO_BROWSER = "No browser opened. Set a default browser, then try again.";
const own = (says: string | undefined) => (says ? `It says: ${quoted(says, says.length)}` : "");

/** The note `note` has, by its name, the CYFR's own words where it has any, and the code of this computer's key where it is found by that there. */
function noted(note: Note): [is: string, says: string | undefined, code: string | undefined] {
  const [is = "", of] = Object.entries(note)[0] ?? [];
  const { says, code } = (of ?? {}) as { says?: string; code?: string };
  return [is, says, code];
}

/** What came of it that the person of a CYFR that waits was to let this computer in by their passkey: one sentence, which is `waiting` before they pressed, and what stands under Details. The CYFR's own words are why it waits, or why it did not take what was signed. */
function passkeyOf(note: Note, waiting: string): Pick<Said, "says" | "more" | "tries"> {
  const { says: why, passkey } = "waits" in note ? note.waits : { says: undefined, passkey: undefined };
  if (passkey && "opened" in passkey) return { says: passkey.opened.instead ? "This computer gave this app no passkey. Confirm in your browser, and it opens here automatically." : "Confirm in your browser. It opens here automatically." };
  if (passkey && "pressed" in passkey) return { says: "Waiting for its answer." };
  if (passkey && "signed" in passkey) return passkey.signed.held_up ? { says: "Confirmed with your passkey. Your account can’t be read yet.", tries: true } : { says: "Confirmed with your passkey. Waiting for its answer." };
  if (passkey && "failed" in passkey) return { says: UNHELD[passkey.failed.why] };
  if (passkey && "no_browser" in passkey) return { says: NO_BROWSER };
  if (passkey && "clock" in passkey) return { says: "This computer’s clock may be wrong. Set it, then try again." };
  if (passkey && "over" in passkey) return { says: "That took too long. Try again." };
  if (passkey && "other_account" in passkey) return { says: "That passkey is for another account. Use one for the account you’re signed in to here." };
  if (passkey && "refused" in passkey) return { says: "It wasn’t confirmed. Try again.", more: own(passkey.refused.says) };
  return { says: waiting, more: own(why) };
}

/** What came of their passkey at a CYFR that waits, by its name, where anything did. */
const cameOf = (note: Note): string | undefined => ("waits" in note && note.waits.passkey ? Object.keys(note.waits.passkey)[0] : undefined);

/** What is `said`, with the `code` its person finds this computer by, where there is one. */
const found = (said: Said | undefined, code: string | undefined): Said | undefined => said && (code ? { ...said, code } : said);

/** What a row says of its CYFR beside how it is connected. Of one that is reached `byLink` no browser is offered. */
function ofRow(note: Note, byLink?: true): Said | undefined {
  const [is, says, code] = noted(note);
  const rows: Record<string, Said> = {
    // Whoever pressed or signed may let go of it: nothing is kept of what they signed before it is told.
    waits: { ...passkeyOf(note, "Asks for your passkey."), does: { pressed: ["stop" as const], signed: ["stop" as const] }[cameOf(note) ?? ""] ?? ["confirm"] },
    later: { says: "Can’t let you in right now.", tries: true, more: own(says) },
    unreached: { says: "Couldn’t connect.", tries: true, more: NOT_RUNNING, away: true },
    unplaced: { says: "Couldn’t be reached by its link.", tries: true, more: NO_PLACE },
    unrelayed: { says: "Couldn’t connect.", tries: true, more: NO_RELAY, away: true },
    not_this_time: { says: "Couldn’t get in.", tries: true, more: NOT_IN, away: true },
    untrusted: { says: "Certificate not trusted. Nothing is sent there.", tries: true },
    another: { says: "Something else answers there. Nothing is sent.", tries: true, more: NOT_ITS_KEY },
    elsewhere: { says: "Says it is at another address.", tries: true, more: `It says that it is at ${says}, so this computer doesn’t sign in there. An administrator there can fix that.` },
    refused: { says: "Didn’t let this computer in.", more: own(says), does: ["again"], no: true },
    ended: { says: "No longer lets this computer in.", does: ["again"], no: true },
    no_home: { says: "No CYFR at this address.", does: ["again"] },
    unusable: { says: "Its answer can’t be used.", does: ["again"] },
    other_directory: { says: "This app can’t sign in there.", more: OTHER_ACCOUNTS, does: ["browser"] },
    app_older: { says: "Newer than this app. Update the app.", does: ["browser"] },
    home_older: { says: "Older than this app. Update this CYFR.", more: UPDATES, does: ["browser"] },
    unlike: { says: "Doesn’t match this app. Update both.", does: ["browser"] },
    stopped: { says: "Keeps stopping on this computer.", does: ["open", "browser"] },
  };
  const said = rows[is];
  return found(byLink && said?.does ? { ...said, does: said.does.filter((it) => it !== "browser") } : said, code);
}

/** What the page that adds a CYFR says of the one at `host` that it goes to, which answers at `home`. One that `isHere` already is known by its key. */
function ofAdding(note: Note, host: string, home: string, isHere: boolean): Said | undefined {
  const [is, says, code] = noted(note);
  const adding: Record<string, Said> = {
    later: { says: `${host} can’t let you in right now.`, tries: true, more: own(says) },
    unreached: { says: `Couldn’t connect to ${host}. Check the link.`, tries: true, more: NOT_RUNNING },
    not_this_time: { says: `Couldn’t get in at ${host}.`, tries: true, more: NOT_IN },
    untrusted: { says: `${host}’s certificate isn’t trusted. Nothing is sent there.`, tries: true, more: "It may have expired, or be for another address." },
    elsewhere: { says: `${host} says it is at another address.`, tries: true, more: `It says that it is at ${says}, and not at ${home}, so this computer didn’t sign in there. An administrator there can fix that: its log says how.` },
    refused: { says: `${host} didn’t let this computer in.`, more: own(says) },
    another: isHere ? { says: `Something else answers at ${host}. Nothing is sent.`, tries: true, more: NOT_ITS_KEY } : { says: `This app couldn’t verify the CYFR at ${host}. Check the link.`, tries: true, more: CHECK_DATE },
    app_older: { says: APP_OLDER, tries: true },
    home_older: { says: HOME_OLDER, tries: true, more: UPDATES },
    no_home: { says: `No CYFR at ${host}. Check the link.` },
    unusable: { says: `${host}’s answer can’t be used.` },
    other_directory: { says: `This app can’t sign in at ${host}. Open it in your browser.`, more: OTHER_ACCOUNTS },
  };
  return found(adding[is], code);
}

/** The same of one that a private link leads to, whose address says nothing to anybody. */
function ofLinked(note: Note, isHere: boolean, invited?: true): Said | undefined {
  const [is, says, code] = noted(note);
  const adding: Record<string, Said> = {
    later: { says: "That CYFR can’t let you in right now.", tries: true, more: own(says) },
    unreached: invited ? { says: USED_UP, tries: true, more: USED_UP_MORE } : { says: `Couldn’t connect. ${LOOK_AGAIN} If it’s old, ask for a new one.`, tries: true, more: NOT_BY_LINK },
    unplaced: { says: "Couldn’t reach that CYFR by its link.", tries: true, more: NO_PLACE },
    unrelayed: { says: isHere ? "Couldn’t connect to that CYFR." : "Couldn’t connect. Check the link, and that this computer is online.", tries: true, more: NO_RELAY },
    not_this_time: { says: "Couldn’t get in at that CYFR.", tries: true, more: NOT_IN },
    elsewhere: { says: "That CYFR says it is at another address.", tries: true, more: `It says that it is at ${says}, so this computer didn’t sign in there. An administrator there can fix that: its log says how.` },
    refused: { says: "That CYFR didn’t let this computer in.", more: own(says) },
    another: isHere ? { says: "Something else answers by that link. Nothing is sent.", tries: true, more: NOT_ITS_KEY } : { says: `This app couldn’t verify the CYFR. ${LOOK_AGAIN}`, tries: true, more: NOT_AS_LINKED },
    app_older: { says: APP_OLDER, tries: true },
    home_older: { says: HOME_OLDER, tries: true, more: UPDATES },
    no_home: { says: "No CYFR at that link. Ask for it again." },
    unusable: { says: "That CYFR’s answer can’t be used." },
    other_directory: { says: "This app can’t sign in at that CYFR.", more: OTHER_ACCOUNTS },
  };
  return found(adding[is], code);
}

/** The host of an address, as a person looks for it, or all of it where it is none. */
const hostOf = (origin: string) => {
  try {
    return new URL(origin).host;
  } catch {
    return origin;
  }
};

/** Something that turns while the app is at work, and says so to whoever does not see it, where it is not said beside it. */
export const spin = (says?: string) => el("span", says ? { class: "spin", role: "img", "aria-label": says } : { class: "spin", "aria-hidden": "true" });
/** A line that moves for as long as something goes on. */
export const moving = () => el("div", { class: "moving", "aria-hidden": "true" });
/** What says that the app goes on by itself, in the place of a sentence that would: it turns, and says what goes on. */
export const goesOn = (says = "Trying again…") => el("p", { class: "goes-on", role: "status" }, spin(), says);
/** Aqua over the title of a page that begins something: the whole of it, as its logo has it. */
export const aqua = () => el("div", { class: "mark", "aria-hidden": "true" }, el("div", { class: "bust" }, aquaFace("whole")));
/** What there is more to say, closed behind what `asks` for it until its person opens it. */
const behind = (asks: string, ...said: string[]) => el("details", { class: "more" }, el("summary", {}, asks), ...said.filter(Boolean).map((it) => el("p", {}, it)));
/** The same behind Details. */
export const more = (...said: string[]) => behind("Details", ...said);

/** A drawing of one round stroke. */
function stroke(d: string, width = "1.9"): SVGSVGElement {
  const svg = drawing("0 0 24 24", "glyph");
  svg.append(shape("path", { d, fill: "none", stroke: "currentColor", "stroke-width": width, "stroke-linecap": "round", "stroke-linejoin": "round" }));
  return svg;
}
const ALERT = "M10 4.5C6.2 5.3 3.9 8.8 4.3 12.5C4.7 16.6 8 19.7 12.1 19.7C16.4 19.7 19.8 16.2 19.7 12C19.6 8.3 17.1 5.2 13.5 4.5M12 8.2V12.9M12 16H12.01";
const DOTS = "M6 12H6.01M12 12H12.01M18 12H18.01";
const LOCK = "M7.6 10.5V8.2C7.6 5.7 9.4 4 12 4C14.6 4 16.4 5.7 16.4 8.2V10.5M9 10.6H16.8C18.1 10.6 18.9 11.4 18.9 12.7V17.9C18.9 19.2 18.1 20 16.8 20H7.2C5.9 20 5.1 19.2 5.1 17.9V12.7C5.1 11.7 5.6 11 6.4 10.7M12 14.2V16.4";
const ARROW = "M12 4.8V14.6M7.6 10.2L12 14.6L16.4 10.2M5.5 15.4V17.1C5.5 18.3 6.4 19.2 7.6 19.2H16.4C17.6 19.2 18.5 18.3 18.5 17.1V15.4";

const OUT = "M13.5 5.5H18.5V10.5M18 6L11 13M9.5 7H7.6C6.4 7 5.5 7.9 5.5 9.1V16.4C5.5 17.6 6.4 18.5 7.6 18.5H14.9C16.1 18.5 17 17.6 17 16.4V14.5";
/** What a key carries that continues in the browser. */
export const leaves = () => stroke(OUT, "1.8");

/** The page that asks where a passkey is, where the system had none to give, under no line: one that is in a browser may be on this very computer. Two ways stay in the app, and two continue in the browser, which their keys show by a mark and say at the end of their name. `way` makes each key by what the page that it stands for sends. */
export function elsewhere(form: FormDialog, way: (label: string, is: "phone" | "new" | "browser" | "lost" | "back", look: string) => HTMLElement): void {
  const out = (label: string, is: "browser" | "lost") => {
    const made = way(label, is, "quiet wide goes-out");
    made.append(leaves());
    made.setAttribute("aria-label", `${label}, opens your browser`);
    return made;
  };
  void form.ask("Where’s your passkey?", "", [way("It’s on my phone", "phone", "quiet wide"), way("Get your @name", "new", "quiet wide"), out("It’s in my browser", "browser"), out("I lost it", "lost"), el("p", { class: "quiet-line" }, way("Back", "back", "plain"))], undefined, { face: "signin", callsOff: true, above: [medal("lock")] });
}

/** A round mark over a page's title, of what the page is about. */
export const medal = (of: "lock" | "update") => el("div", { class: "mark", "aria-hidden": "true" }, el("div", { class: `medal ${of}` }, stroke(of === "lock" ? LOCK : ARROW)));

/** What this computer is found by at a CYFR, on a line of its own under what is said of it. It stands in a `div`, but in a key, which takes only a `span` and is named by all that is in it. */
const coded = (code: string, part: "div" | "span" = "div") => el(part, { class: "code" }, `Code ${code}`);

/** What went wrong, in one shape wherever it is said: one sentence, the code this computer is found by where its person is to look for it, something that turns while the app tries again by itself, and the rest under Details. The sentence is a paragraph: WebKitGTK gives a screen reader nothing of a `span` that the style lays out in a row or a grid. */
export function trouble({ says, code, tries, more: rest }: Said): HTMLElement {
  return el("div", { class: "trouble", role: "status" }, el("div", { class: "head" }, stroke(ALERT), el("p", { class: "msg" }, says)), ...(code ? [coded(code)] : []), ...(tries ? [goesOn()] : []), ...(rest ? [more(rest)] : []));
}

/** The tile of the CYFR at `origin` that is called `name`. Where it stands in a line of words its letters are `drawn` and no text of that line. */
export function tiled(name: string, origin: string, drawn = false): HTMLElement {
  const { letters, ground } = tile(name, origin);
  const made = drawn ? el("span", { class: "tile", "aria-hidden": "true", "data-letters": letters }) : el("span", { class: "tile", "aria-hidden": "true" }, letters);
  // The document's policy takes no style that is written as text: the colour is set on the element itself.
  made.style.backgroundColor = ground;
  return made;
}

/** The most of an address that has room over the system's window: two lines, of whatever letters. */
const MOST = 52;
/** The CYFR that a passkey is asked for, by the address that is signed and as every page says where it is: of one that is longer the end, which says whose it is. */
function asked({ origin }: LetsIn): string {
  const place = placeOf(origin);
  return place.length > MOST ? `…${place.slice(1 - MOST)}` : place;
}

/** What is called `name` and is at `origin`, as every page names a CYFR. The address of one that is reached `byLink` says nothing to anybody but by its end, which tells it from the next, here and on the page where its person lets this computer in. Where it is stands in no `span`, as with `trouble`. */
const named = (name: string, origin: string, byLink?: true) => [tiled(name, origin), el("span", { class: "meta" }, el("strong", {}, name), ...(hostOf(origin) === name ? [] : [el("small", { class: "host" }, byLink ? placeOf(origin) : hostOf(origin))]))];

/** Draws the page of a person's CYFRs in `form`, for the presentation `mine`, with what was `pasted` where a link goes: what they type there is written to that. */
export function yours<Mine extends { no: FromSurface }>(by: Draws<Mine>, mine: Mine, form: FormDialog, page: Homes, pasted: Pasted, shut: () => boolean, again: () => void): void {
  const { guard, sends, goes, aside } = by;
  const does = (act: Act): Submission => ({ page: "homes", act });
  const key = (label: string, act: Act, look = "") => {
    const made = goes(mine, form, label, does(act));
    if (look) made.setAttribute("class", look);
    return made;
  };
  const going = page.adding;
  const [waits] = going?.note ? noted(going.note) : [];
  // Who is signed in is said by their name, which a registry gives to one account alone, and by the end of the account's id only where it holds none. A card says both, and the line over one: there nothing is left to tell apart.
  const signedIn = page.account && `Signed in as ${page.account.name === undefined ? account(page.account.id, undefined) : `@${page.account.name}`}`;
  /** What was typed stays while the page becomes another one, but for a CYFR that came of it, or where another link is put there. */
  const isNew = page.offered !== undefined && page.offered !== pasted.offered;
  if (isNew || waits === "waits" || (!going && page.homes.length > pasted.homes)) Object.assign(pasted, { typed: page.offered !== undefined && isNew ? page.offered : "", isTheirs: false, at: undefined });
  /** Where its person was in the page before this one: in its list, if it had one, and with the keyboard in its field. */
  const { at, scrolled, dots: left } = pasted;
  const wasList = pasted.list !== undefined;
  Object.assign(pasted, { homes: page.homes.length, offered: page.offered, isGoing: going !== undefined, address: undefined, list: undefined, at: undefined, scrolled: 0, dots: undefined });
  /** Who is signed in, and the way out: with no CYFR yet no window has the menu that signs out. It is the last of the page, so that nothing stands between a link and the key that sends it. That line is there where nobody is signed in too: what closes the page stands at its end. */
  const last = (...parts: HTMLElement[]) => [el("p", { class: "foot" }, ...parts)];
  const foot = signedIn ? last(el("span", {}, signedIn), key("Sign out", { sign_out: {} }, "plain")) : last();
  /** The browser as the place of a passkey that this computer has not: offered where the system asks for it, in the words every such page has, with what is done there. */
  const there = (act: Act, does = "Confirm there") => el("p", { class: "quiet-line" }, "Is your passkey in your browser? ", key(does, act, "plain"), ", then you come back here.");
  /** The way to a CYFR of one's own: the page that says how is the host's to name. */
  const ways = el("p", { class: "ways" }, "Don’t have one? ", key("Set up your own", { guide: {} }, "plain"));
  const address = (attributes: Record<string, string>, label: string) => {
    const field = line({ autocapitalize: "none", spellcheck: "false", "aria-label": label, ...attributes });
    field.value = pasted.typed;
    field.addEventListener("input", () => void Object.assign(pasted, { typed: field.value, isTheirs: true }));
    return (pasted.address = field);
  };
  /** What is said to whoever comes in by an invitation: for as long as it is one that stands in `field`, or that the CYFR is gone to with. */
  const comes = (field: HTMLInputElement): HTMLElement => {
    const runs = el("p", { class: "runs" });
    const looks = () => void (runs.hidden = (runs.textContent = going?.invited || /\/invite[/#]/.test(field.value) ? RUNS : "") === "");
    field.addEventListener("input", looks);
    looks();
    return runs;
  };
  /** Its person goes on in the field that stands there now: with what they typed in it, which goes unsaid with the page, and with the keyboard where it was, but for what is typed for the system's own window. */
  const resumes = (field: HTMLInputElement, isAt: boolean) => {
    if (pasted.isTheirs) form.typed(field);
    if (!at || !isAt || guard.lent) return;
    field.focus({ preventScroll: true });
    field.setSelectionRange(...at);
  };

  // The system asks for a passkey in a window over this one, which says nothing of what is signed: that is said here, in the words of the account's page, and above that window. What can be pressed stands at the page's foot, clear of it: the way by the browser, and what lets go. Where this computer knows nobody, the same touch says who they are: the CYFR may still not let it in.
  if (page.confirms) {
    const { home, name, by_link: linked, code, removed } = page.confirms;
    mine.no = { t: "submit", submit: does({ stop: {} }) };
    const facts = el("dl", { class: "asked" }, el("dt", {}, "CYFR"), el("dd", linked ? {} : { class: "address" }, asked(page.confirms)), el("dt", {}, "Code"), el("dd", { class: "code" }, code));
    // The CYFR calls itself what it likes, in up to eighty letters: it is said once, in the title, which keeps to one line, so that what is signed for stands above that window whatever the name.
    const [title, says] = page.first ? [`Signing in to ${name}`, "One touch signs you in and asks it to let this computer in."] : [removed ? "Let this computer back in?" : "Let this computer in?", "It can then read and do everything as you there, until you remove it."];
    // Whoever is not signed in yet signs in there, and whoever is confirms.
    void form.ask(title, "", [facts, el("p", {}, says), there({ confirm: { home, in_browser: true } }, page.first ? "Sign in there" : "Confirm there")], undefined, { face: "signin", closes: "Cancel", under: true });
    return;
  }

  // The system had no passkey to give for the CYFR that was given first: where theirs is decides the way on, and the page is of that alone. The browser confirms for that CYFR, and the way back lets go of it.
  if (page.elsewhere && going?.home !== undefined) {
    const { home } = going;
    mine.no = { t: "submit", submit: does({ stop: {} }) };
    return void elsewhere(form, (label, is, look) => key(label, ({ phone: { phone: {} }, new: { new: {} }, browser: { confirm: { home, in_browser: true } }, lost: { lost: {} }, back: { stop: {} } } as const)[is], look));
  }

  // A browser brought a signature for an account that is not here yet: whose it is, for which CYFR, and the code that the browser's page showed. Nothing is kept of it, and the CYFR hears nothing, before its person says that it is theirs.
  if (page.computer) {
    const { account: whose, accounts, name, origin, by_link: byLink, code } = page.computer;
    mine.no = { t: "submit", submit: does({ stop: {} }) };
    const who = whose.name === undefined ? account(whose.id, undefined) : `@${whose.name}`;
    const facts = el("dl", { class: "listed" }, el("dt", {}, `Account at ${accounts}`), el("dd", {}, who), el("dt", {}, "This computer’s code"), el("dd", { class: "code" }, code));
    void form.ask("Is this you?", "You signed in with your browser. It showed the same code.", [el("div", { class: "chip" }, ...named(name, origin, byLink)), facts, key("Let this computer in", { add_computer: {} }, "approve wide"), key("That’s not me", { stop: {} }, "quiet wide")], undefined, { face: "waits", callsOff: true });
    return;
  }

  // The keyring is locked, and nothing opens before it is not: the system's own window for it may have been put away, and a press asks for it again.
  if (!going && page.homes.some(({ state }) => state === "key_locked")) {
    const unlock = key("Unlock keyring", { unlock: {} }, "approve wide");
    void form.ask("Your keyring is locked", "Your CYFRs open once it is unlocked.", [unlock], undefined, { face: "keyring", names: "Unlock your keyring", above: [medal("lock")], below: foot });
    // The key has the keyboard: it gives nothing away, since the system asks for the keyring's password itself. What is typed for the system's own window presses nothing here.
    if (!guard.lent) unlock.focus({ preventScroll: true });
    return;
  }

  // It has this computer wait for its person: the page waits with it, and the host opens that CYFR once it is let in.
  if (going && waits === "waits") {
    const { home = "", name = "", origin = home, by_link: byLink } = going;
    // The code is of this computer's own key, and what the account's page names it by: its person compares the two before they use their passkey.
    const [, , code] = noted(going.note as Note);
    // While the account's page is open nothing more is to be pressed here, unless it was put away, and nothing at all while the CYFR is to answer.
    const came = cameOf(going.note as Note);
    const browser: Act = { confirm: { home, ...(page.passkey ? { in_browser: true } : {}) } };
    // While it asks there is one key, and a quiet way back under it. While the CYFR is to answer, or their account's page is open, what lets go of it is a key: nobody is left at a CYFR that is away.
    const cancel = key("Cancel", { stop: {} }, "quiet wide");
    const back = el("p", { class: "quiet-line" }, key("Back", { stop: {} }, "plain"));
    // Whoever is not signed in may have no account yet, and gets one here where the system has a window for passkeys, before they used one and whatever came of it: the one that it offers may be somebody else's. The host goes on to this CYFR once they have their name.
    const newcomer = page.first && page.passkey;
    const waits = "waits" in (going.note as Note) ? (going.note as Extract<Note, { waits: unknown }>).waits : undefined;
    const isOfNone = waits?.passkey !== undefined && "failed" in waits.passkey && waits.passkey.failed.why === "no_such_account";
    const confirm = came === "pressed" || came === "signed" ? [cancel] : came === "opened" ? [key("Open the page again", browser, "quiet wide"), cancel] : [key("Let this computer in", { confirm: { home } }, "approve wide"), ...(newcomer ? [key("Get your @name", { new: {} }, "quiet wide")] : []), ...(page.passkey ? [there(browser, page.first ? "Sign in there" : "Confirm there")] : []), back];
    // What came of their passkey is the page's line. Before anything did, it says that this computer was let in there before, where the CYFR says so, and else nothing: why the CYFR asks is in its own words, under Details.
    const said = passkeyOf(going.note as Note, waits?.removed ? NO_LONGER : "");
    const chip = el("div", { class: "chip", role: "status" }, ...named(name, origin, byLink), ...(came === "pressed" || came === "signed" ? [spin("Waiting")] : []));
    // Leaving the page lets go of that CYFR too. Where nobody is signed in the foot has nothing to say and takes no room: the page has one key more then, and stands whole in the window.
    mine.no = { t: "submit", submit: does({ stop: {} }) };
    void form.ask(`${name} asks for your passkey`, newcomer && isOfNone ? NO_ACCOUNT.orNew : said.says, [chip, ...(code ? [el("dl", { class: "listed" }, el("dt", {}, "This computer’s code"), el("dd", { class: "code" }, code))] : []), ...(said.tries ? [goesOn()] : []), ...(said.more ? [more(said.more)] : []), ...confirm], undefined, { face: "waits", callsOff: true, below: signedIn ? foot : [] });
    return;
  }

  // A CYFR is added: with none yet, as its person asks for that, by a link that was pressed elsewhere, or from the list, whose page is that CYFR's until it answers for good or its person lets go of it.
  if (going || page.adds || page.offered || page.homes.length === 0) {
    const { home = "", by_link: byLink } = going ?? {};
    const isHere = page.homes.some((it) => it.home === home);
    const said = going?.note && (byLink ? ofLinked(going.note, isHere, going.invited) : ofAdding(going.note, hostOf(home), home, isHere));
    const back = (going || page.adds || page.offered) && page.homes.length > 0 ? [key("Your CYFRs", { stop: {} }, "plain")] : [];
    // Where this computer knows nobody the CYFR is asked for first: what their passkey signs for it says who they are. Whoever has none signs in by the passkey alone.
    const asks: [title: string, sentence: string] = [page.first ? "Where’s your CYFR?" : "Add a CYFR", "Paste its address or the link you were given."];
    const way = page.first ? el("p", { class: "ways alone" }, key("Sign in without one", { sign_in: {} }, "plain")) : ways;
    // Whoever has their name since just now hears so once, over the page that adds their first CYFR.
    const over = [...(page.named ? [passing("Your @name is ready.")] : []), aqua()];
    // Nothing is known of it yet: the link stands as it was sent, and only letting go of it is pressed.
    if (going && !said) {
      const sent = address({}, "Link");
      sent.value ||= byLink ? "cyfr://link/…" : home;
      const busy = el("button", { type: "button", class: "approve", "aria-busy": "true", "aria-label": page.first ? "Signing in" : "Adding" }, spin());
      sent.disabled = busy.disabled = true;
      void form.ask(...asks, [el("div", { class: "pasted" }, sent, busy), comes(sent), moving(), key("Cancel", { stop: {} }, "quiet")], undefined, { face: "add", callsOff: true, above: over, below: [way, ...foot] });
      return;
    }
    const link = address({ required: "", placeholder: "https://… or cyfr://…", ...(said ? { "aria-invalid": "true" } : {}) }, "Link");
    const offered = page.first ? "You opened a link to a CYFR. Sign in with it if you know who sent it." : "You opened a link to a CYFR. Add it if you know who sent it.";
    void form.ask(asks[0], page.offered && !said ? offered : asks[1], [link, comes(link)], () => sends(mine, does({ add: { address: link.value.trim() } })), { face: "add", ...(page.first ? { names: "Sign in to CYFR" } : {}), sends: page.first ? "Sign in" : "Add", closes: "Close", above: over, below: [...(said ? [trouble(said)] : page.offered || page.first ? [] : [el("p", { class: "hint" }, IN_ALREADY)]), ...back, way, ...foot] });
    return resumes(link, true);
  }

  const row = ({ home, name, origin, by_link: byLink, state, note, waiting, new: isNew, shown }: HomeRow) => {
    // One that let this computer in no more and has not said why yet is asked again: it is opened by no press, since nothing is there.
    const said = note ? ofRow(note, byLink) : state === "signed_out" ? { says: "Signed out.", tries: true as const } : undefined;
    const acts: Record<"again" | "browser" | "confirm" | "open" | "stop", [label: string, act: Act]> = { stop: ["Cancel", { stop: {} }], again: ["Ask again", { add: { address: home } }], browser: ["Open in browser", { browse: { home } }], confirm: ["Let in", { confirm: { home } }], open: ["Open again", { show: { home } }] };
    // The one that is open is the way back to it, for whoever came to the list and wants nothing of it.
    const open: [label: string, act: Act] = [shown ? "Back" : "Open", { show: { home } }];
    const opens = said?.does ? said.does.map((it) => acts[it]) : !said || (said.away && state === "lost") ? [open] : [];
    // What lets go of something is a key of its own, and never the whole row.
    const press = said?.does?.includes("stop") ? undefined : opens[0];
    const others = press ? opens.slice(1) : opens;
    const called = line({ required: "", maxlength: "80", value: name, "aria-label": "Name" });
    const dots = el("summary", { "aria-label": `More for ${name}` }, stroke(DOTS, "2.8"));
    if (left === home) back = dots;
    const menu = el("div", {},
      guard.button("Rename", () => aside(mine, form, again, `Rename ${quoted(name)}`, "", [called], () => does({ rename: { home, name: called.value.trim() } }), "Save", "Cancel")),
      guard.button("Remove", () => aside(mine, form, again, `Remove ${quoted(name)} from this app?`, "Nothing in it changes.", [more("It still lists this computer under Security. Remove it there too if you want it gone.")], () => does({ remove: { home } }), "Remove", "Keep")));
    const manage = el("details", { class: "manage" }, dots, menu);
    menus.set(manage, home);
    manage.addEventListener("toggle", () => {
      manage.removeAttribute("data-up");
      // Put away, the list is drawn as the host told it meanwhile: that one knows by now whose three dots had the keyboard.
      if (manage.getAttribute("open") === null) {
        shut();
        pasted.dots = undefined;
        return;
      }
      // Where there is no room under its row, as at the last that is seen, it opens upward.
      const within = manage.parentElement?.parentElement?.getBoundingClientRect();
      if (within && menu.getBoundingClientRect().bottom > within.bottom) manage.setAttribute("data-up", "");
    });
    // How it stands is laid out in a row. In a key that is a `span`, which is all a key takes, and the key is named by all that is in it. Where the row is no key it is a `div`: a screen reader on Linux is told nothing of a `span` that is laid out as a block.
    const part = press ? "span" : "div";
    // What waits for its person is marked as that, and what the home refused as not well. What the app goes on trying turns, and says so in words.
    const stands = said
      ? [said.tries ? spin() : el("span", { class: `dot ${said.no ? "bad" : note && "waits" in note ? "waits" : "rests"}`, "aria-hidden": "true" }), el(part, {}, said.says), ...(said.code ? [coded(said.code, part)] : []), ...(said.tries ? [el(part, { class: "tries" }, "Trying again…")] : [])]
      : state === undefined
        ? []
        : [state === "lost" ? spin() : el("span", { class: `dot ${state === "live" ? "live" : "rests"}`, "aria-hidden": "true" }), el(part, {}, STANDS[state]), ...(waiting > 0 ? [el(part, { class: "badge" }, `${waiting} ${waiting === 1 ? "card" : "cards"} waiting`)] : []), ...(isNew ? [el(part, { class: "badge" }, "New")] : [])];
    const whole = [el("span", { class: "top" }, ...named(name, origin, byLink), ...(press ? [el("span", { class: "does" }, press[0])] : [])), ...(stands.length > 0 ? [el(part, { class: "stands" }, ...stands)] : [])];
    // The whole row is the key that opens its CYFR, or does the one thing there is to do about it: what else there is stands under it.
    let head: HTMLElement = el("div", { class: "opens" }, ...whole);
    if (press) {
      head = key("", press[1], "opens");
      head.replaceChildren(...whole);
    }
    return el("div", { class: "cyfr" }, head, manage, ...(others.length > 0 ? [el("div", { class: "beside" }, ...others.map(([label, act]) => key(label, act, "quiet")))] : []), ...(said?.more ? [more(said.more)] : []));
  };
  const link = address({ required: "", placeholder: "Paste a link to add a CYFR" }, "Add a CYFR");
  /** Whose each menu is, and the three dots that have the keyboard again. */
  const menus = new Map<HTMLElement, string>();
  let back: HTMLElement | undefined;
  const list = el("div", { class: "cyfrs" }, ...page.homes.map(row));
  void form.ask("Your CYFRs", "", [list, link, comes(link)], () => sends(mine, does({ add: { address: link.value.trim() } })), { face: "list", sends: "Add", closes: "Close", reads: true, below: foot });
  pasted.list = list;
  // Its person is as far down the list as they were. Whoever comes to it from another page has not been at its field yet.
  if (scrolled) list.scrollTop = scrolled;
  resumes(link, wasList);
  back?.focus();
  /** Puts away whatever menu stands open, and answers which did. */
  const putAway = () => {
    const open = [...menus.keys()].filter((made) => made.getAttribute("open") !== null);
    for (const made of open) made.removeAttribute("open");
    return open;
  };
  // A press beside an open menu puts it away, as one puts a menu away, and does nothing else: not what stands where it fell. The menu went from under the pointer by that, so whatever is pressed next waits anew: the second press of two that follow fast opens nothing either.
  form.open?.addEventListener("click", (event) => {
    const inIt = [...menus.keys()].some((made) => made.getAttribute("open") !== null && made.contains(event.target as Node));
    if (inIt || putAway().length === 0) return;
    event.preventDefault();
    event.stopPropagation();
    guard.arm();
  }, true);
  // Escape puts the menu away, and not the page: the keyboard is on the three dots that it opened the menu from.
  form.open?.addEventListener("keydown", (event) => {
    if (event.key !== "Escape") return;
    const [menu] = putAway();
    if (!menu) return;
    event.preventDefault();
    event.stopPropagation();
    const home = menus.get(menu);
    if (home !== undefined) pasted.dots = home;
    menu.querySelector<HTMLElement>("summary")?.focus();
  }, true);
}
