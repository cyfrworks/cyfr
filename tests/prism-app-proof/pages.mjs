// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The app's own pages, for proof.mjs: what says that one of them is there, and
// what its person does on it. What a page calls itself, its fields and its
// buttons stands here and nowhere else in the proof. Which of them are pressed,
// and what is to come of it, is each step's.

import assert from "node:assert/strict";
import { basename } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

import { HAND_MS, until } from "./waits.mjs";

/** How long a press by a hand counts (`COUNTS` in `shell/src/presses.rs`), and a while more: one by none counts after that. */
const SEEN_MS = 11_000;

/**
 * Whether what the app `shows` says that it is at the home at `host`: that it is connected there, or, under a card or a
 * page of CYFR's own, by its window's title. The page under one takes nothing and says nothing but that something is open.
 */
export const isAt = (shows, host) => shows.includes(SAYS.live(host)) || (shows.includes(`frame: ${host} · `) && (shows.includes(SAYS.asks) || shows.includes(SAYS.stands)));

/** What a page or a card says by which it is known. */
export const SAYS = {
  /** The window's title at the home at `host`, as long as nothing there is new to its person. */
  title: (host) => `${host} · CYFR`,
  /** What the program is called, in that title too, while a card waits at another home that was set aside. */
  elsewhere: "CYFR · 1 card waiting in another CYFR",
  /** The same while another home has something new. */
  newElsewhere: "CYFR · New in another CYFR",
  /** What that one's line of the menu says after its name. */
  isNew: " · New",
  /** The app's first page, by its title: the same for whoever is new and whoever signed out. */
  signIn: "Welcome to CYFR",
  /** The way on of the page that asks whoever signs out how, which leaves nothing of theirs there: the page is known by it, whatever its title says of what is not sent. */
  removes: "Sign out and remove everything from this computer",
  browser: "Continue in your browser",
  /** The page that asks whoever is new here for their CYFR, by the way on for who has none yet. */
  noneYet: "Sign in without one",
  /** What is asked of whoever is new here once they come back from their browser, over whose passkey it was and for which CYFR. */
  adds: "Let this computer in",
  /** What the page of a CYFR that asks calls the code of this computer's key. */
  itsCode: "This computer’s code",
  /** The code of this computer's key, which the account's page says too. */
  code: /[0-9a-f]{4}(?: [0-9a-f]{4}){3}/,
  /** Whose account it is: by its name, which is all that a foot says of one that has a name. */
  signedIn: (name) => new RegExp(`Signed in as @${name}`),
  first: "Add a CYFR",
  // An account that is made in the app, and what its person is asked over the system's window for a passkey.
  signingIn: (host) => `Signing in to ${host}`,
  letsIn: "Let this computer in?",
  where: "Where’s your passkey?",
  making: "Making your passkey",
  saved: "Did you save it?",
  getting: (name) => `Getting @${name}`,
  accepts: "Accepting the terms",
  forName: "One touch of your passkey makes it yours.",
  unreached: (accounts) => `Couldn’t reach ${accounts}`,
  finish: (name) => `Finish getting @${name}`,
  twoTouches: "Two touches of your passkey finish it: one for the terms, one for your name.",
  /** A line of the menu at the name of the home that is shown, which it has whatever homes there are. */
  another: "Add a CYFR…",
  /** The page that lists them all. */
  all: "Your CYFRs",
  /** What is at the head of the strip, by which its person goes to another. */
  named: (host) => `${host}, your CYFRs`,
  live: (host) => `Connected · ${host}`,
  locked: (host) => `Locked · ${host}`,
  keyless: "Connect a program or an API key so your Aqua can reply",
  /** What Today says to whoever has a key and nobody in their crew yet, the one press for it, and what it says once somebody is their Aqua by that. */
  keyed: "You have a key for OpenAI. Use it, and your Aqua can reply.",
  usesKey: "Use your key",
  ready: "Your Aqua is ready. Write below.",
  /** The first step of what shows whoever is new at a home around, and each step after it as far as the one of the home's name, which the app alone has. */
  around: "This is your Aqua",
  aroundSteps: ["Today and your threads", "Entries, Automation, Files", "This is the CYFR you are in."],
  carries: (name) => `Take ${name} off`,
  sent: (name) => `${name},`,
  // Cards, by what they ask, and what is said of one that was signed.
  link: "Open this in your browser?",
  use: "Use a credential",
  request: "Send a request",
  store: "Store this credential",
  unanswered: "Your computer got no answer from you, so nothing was signed.",
  /** What stands in the app's own window while what was signed for is done. */
  atWork: "This CYFR is working on it…",
  notDone: "That wasn’t done",
  // What a home says that did not do in time what was asked of it.
  tooSlow: "That took too long.",
  // The app that goes on once its window is closed, and how it ends.
  keepsRunning: "CYFR keeps running",
  keeps: "Keep running when the window is closed",
  // What asks whoever leaves with something not sent, by the line that says when it is lost: the title says only that it is not sent.
  quits: "It’ll be lost when CYFR quits.",
  newer: "It’ll be lost when the new version starts.",
  // What its application says while the host asks something, and the host of a way back that leads to nothing.
  asks: "A card from this CYFR is open.",
  /** The same of something of CYFR's own that is no card of this home. */
  stands: "CYFR has something open. Close it to continue here.",
  notFinished: "Account not connected",
  // Notices of what CYFR asks or says itself, which say no more than this.
  word: "CYFR has something to tell you.",
  signedInAgain: "You’re signed in.",
  letIn: "You’re in.",
  // An update.
  /** The page that asks whether the app becomes a newer one, by its title: of whichever version, and of one. */
  update: /^heading: CYFR \S+ is ready$/m,
  updateTo: (version) => `CYFR ${version} is ready`,
  notUpdated: "CYFR wasn’t updated",
  notTaken: "Couldn’t verify the download, so it wasn’t installed. Try again later.",
  install: "Install CYFR ",
  updated: (version) => `CYFR is now ${version}`,
};

/** What their person does on the app's pages, with the hands of `desk`. */
export function pages(desk) {
  const presses = (called) => desk.presses("button", called);
  /** Types the link to a home where the page asks for it, which has their browser open for their passkey. Answers the code of this computer that the page says then. */
  async function gives(link) {
    await desk.types("entry", "Link", link);
    await presses("Add");
    await desk.sees(SAYS.itsCode);
    return SAYS.code.exec(await desk.shows())[0];
  }
  /** Leaves what shows them around, at whichever step of it they are. */
  async function skips() {
    await presses("Skip");
    await until("the end of what shows them around", async () => !/^button: Skip$/m.test(await desk.shows()));
  }
  const app = {
    async signsIn() {
      await presses("Sign in");
      await desk.sees(SAYS.browser);
    },
    /** The same on a computer that knows nobody, as somebody who has no CYFR yet. */
    async signsInWithoutOne() {
      await presses("Sign in");
      await desk.sees(SAYS.noneYet);
      await presses(SAYS.noneYet);
      await desk.sees(SAYS.browser);
    },
    /** Has their Aqua use the key they stored, in one press on Today: that adds the first of their crew, who is their Aqua by that. */
    async usesKey() {
      await desk.sees(SAYS.keyed);
      await presses(SAYS.usesKey);
      await desk.sees(SAYS.ready);
    },
    /** Signs out, in the list of their homes, and says `how` as the app asks. Its first page names nobody then. */
    async signsOut(how = "Sign out") {
      await app.looksAtHomes();
      await desk.presses("menu item", "Your CYFRs…");
      await presses("Sign out");
      await desk.sees(SAYS.removes);
      await desk.picture("asks-how-they-sign-out");
      await presses(how);
      await desk.sees(SAYS.signIn);
    },

    /** Has the menu come up at the name of the home that is shown. */
    async looksAtHomes() {
      await presses(await until("the name of the home that is shown", async () => /^button: (.+, your CYFRs)$/m.exec(await desk.shows())?.[1]));
      await desk.sees(SAYS.another);
    },
    /** Puts it away, chooses nothing, and reads what is before them again. What comes as fast as the press that closed a menu opens none. */
    async leavesMenu() {
      await desk.keys("Escape");
      await until("the menu's end", async () => !(await desk.shows()).includes(SAYS.another));
      await desk.sees("your CYFRs");
    },
    /** Has the name of the home at `host` pressed by no hand, a while after the last press by one, and comes to the list of them all, where no menu is. */
    async comesToAll(host) {
      await sleep(SEEN_MS);
      await desk.acts("button", SAYS.named(host));
      await desk.sees(SAYS.all);
      assert.ok(!(await desk.shows()).includes(SAYS.another), "a menu came for a press that nobody saw");
      await desk.picture("all-homes");
      // No key of the list only closes it. They leave it by Escape, which does what the window's own button does.
      await app.leaves();
      await until("the list's end", async () => !(await desk.shows()).includes(SAYS.all));
    },
    /** Comes to the list of them all by the menu at the name of the home that is shown, at `host`, and leaves it by the row of that very home, which says Back: the way back for whoever came there by mistake. */
    async goesBackByRow(host) {
      await app.looksAtHomes();
      await desk.presses("menu item", "Your CYFRs…");
      await desk.sees(SAYS.all);
      const row = new RegExp(`^button: (.*${host.replaceAll(".", "\\.")}.*\\bBack\\b.*)$`, "m");
      await presses(await until("the row of the home that is open", async () => row.exec(await desk.shows())?.[1]));
      await until("the list's end", async () => !(await desk.shows()).includes(SAYS.all));
    },
    /** Is shown around at a home they are new at, step by step as far as the one of the home's name, and leaves it there. */
    async isShownAround() {
      await desk.sees(SAYS.around);
      for (const step of SAYS.aroundSteps) {
        await presses("Next");
        await desk.sees(step);
      }
      await desk.picture("shown-around");
      await skips();
    },
    /** Leaves what shows them around, which stands beside the message box until they do. */
    async leavesAround() {
      await desk.sees(SAYS.around);
      await skips();
    },
    /** Gives the link of their first home, for which the app asks before they have said who they are. */
    async givesLink(link) {
      await presses("Sign in");
      await desk.sees(SAYS.noneYet);
      // The key that sends it there signs in: the page asks for their CYFR, and what their passkey signs for it says who they are.
      await desk.types("entry", "Link", link);
      await presses("Sign in");
    },
    /** The same where their browser opens for that, and the code of this computer that the page says then. */
    async givesFirst(link) {
      await app.givesLink(link);
      await desk.sees(SAYS.itsCode);
      return SAYS.code.exec(await desk.shows())[0];
    },
    /** Says that what came back from their browser is theirs: who it is, by `name`, and for the home at `host`. */
    async addsComputer(name, host, code) {
      await desk.sees(SAYS.adds);
      const shown = await desk.shows();
      for (const its of [`@${name}`, host, code]) assert.ok(shown.includes(its), `it does not say ${its}`);
      await desk.picture("whose-it-is");
      await presses(SAYS.adds);
    },
    /** Says, where the system has no passkey of theirs, that they have none yet. */
    isNew: () => presses("I’m new here"),
    /** The same on the first page. */
    getsTheirName: () => presses("Get your @name"),
    /** Chooses `name`, which the page says is free, and accepts the terms. */
    async isCalled(name) {
      await desk.types("entry", "Your @name", name);
      await desk.sees(`@${name} is free.`);
      await desk.presses("check box", "I accept the terms");
      await desk.picture(`is-called-${name}`);
      await presses("That’s me");
    },
    /** Reads the recovery code, as a screen reader says it, and has it copied. */
    async readsCode() {
      await desk.sees("Your recovery code");
      await presses("Copy");
      await desk.sees("Copied.");
      const shown = await desk.shows();
      return shown.slice(shown.indexOf("CYFR-")).match(/CYFR-|\b[0-9A-Z]{8}-?(?=$|\s)/gm).join("");
    },
    /** Says that they saved it, and once more as they are asked. */
    async savesCode() {
      await presses("I saved it");
      await desk.sees(SAYS.saved);
      await presses("Yes");
    },
    /** Goes on with the account that they began before. */
    goesOn: () => presses("Continue"),
    /** Gives another, by the menu. */
    async gives(link) {
      await app.looksAtHomes();
      await desk.presses("menu item", SAYS.another);
      return gives(link);
    },
    /** Is at the home at `host`, which let this computer in. */
    async isLetIn(host) {
      await desk.sees(SAYS.live(host));
      await desk.sees(SAYS.keyless);
    },
    /** Opens the home at `host`, which is not the one that is shown, by its line of the menu, which is `marked` where something is new there. */
    async opens(host, marked = "") {
      await app.looksAtHomes();
      await desk.presses("menu item", `${host}${marked}`);
    },
    /** The same, until it is there. */
    async goes(host, marked) {
      await app.opens(host, marked);
      await desk.sees(SAYS.live(host));
      await desk.sees(SAYS.named(host));
    },

    writes: (words) => desk.types("entry", "Message", words),
    sends: () => presses("Send"),
    /** Has the file at `path` go with the message, by the system's own window for files. */
    async attaches(path) {
      await presses("Attach files");
      await desk.picks(path);
      await desk.sees(SAYS.carries(basename(path)));
    },
    /** Has a file that was sent shown, once the page only names it. */
    async looksAt(name) {
      await desk.sees(SAYS.sent(name));
      await presses("Show");
    },

    /** Begins the thread `title`, and is in it. */
    async begins(title) {
      await desk.presses("summary", "New thread");
      await desk.types("entry", "Title", title);
      // The fold is called as the key in it, and to Windows is one too.
      await desk.keys("Return");
      await app.isIn(title);
    },
    /** Sees that the thread before them is `title`. */
    isIn: (title) => until(`the thread ${title}`, async () => (await desk.shows()).split("\n").includes(`heading: ${title}`)),
    /** Goes to the thread `title`, by the list of them. */
    async goesTo(title) {
      await presses(title);
      await app.isIn(title);
    },

    looksAtSettings: () => presses("Settings"),
    /** Fills in the form for the credential `name`, and sends it. */
    async asksToStore(name, secret) {
      await presses("Add a credential");
      await desk.types("entry", "Name", name);
      await desk.types("password text", "API key", secret);
      await desk.types("entry", "Hosts it may be sent to", "api.openai.com");
      await desk.keys("Return");
      await desk.sees(SAYS.store);
    },

    /** Presses the card that asks `what` where it answers nothing. A press counts only in a window that has the keyboard, and this one brings it there. */
    comesTo: (what) => desk.presses("heading", what),
    signs: () => desk.answers("Sign"),
    allows: () => desk.answers("Allow once"),
    allowsAlways: () => desk.answers("Always allow"),
    cancels: () => desk.answers("Cancel"),
    setsAside: () => desk.answers("Later"),
    /** Takes up again the one card that they set aside, by the program's menu, which is called by what it says of it. */
    async takesUp() {
      await desk.presses("menu", SAYS.elsewhere);
      await desk.presses("menu item", "1 card waiting");
    },
    /** Puts away what a CYFR's form only tells them, by the key that says so. */
    closes: () => presses("Close"),
    /** Leaves a page of the app's own, which has no key that only closes it: by Escape, which does what the window's own button does. */
    leaves: () => desk.keys("Escape"),

    /** Its page says that a card is open over it, to whoever hears that: it is looked for alone, and nothing is pressed again meanwhile. */
    saysThatACardIsOpen: () => until("the page saying that a card is open", async () => (await desk.shows()).includes(SAYS.asks), 2 * HAND_MS),
    /** Has read that the app keeps running once its window is closed. */
    takesIt: () => presses("OK"),
    /** Goes on to what they were asked about, whatever is not sent. */
    quits: () => presses("Quit"),
    startsNewer: () => presses("Start"),

    /** The app becomes the newer one: the first time, or `again` once it did not. */
    updates: (again = false) => presses(again ? "Try again" : "Update"),
    /** Reads that the app is of `version` now, which it says once, and puts that away. */
    async isUpdated(version) {
      await desk.sees(SAYS.updated(version));
      await app.takesIt();
    },
  };
  return app;
}
