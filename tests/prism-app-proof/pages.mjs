// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The app's own pages, for proof.mjs: what says that one of them is there, and
// what its person does on it. What a page calls itself, its fields and its
// buttons stands here and nowhere else in the proof. Which of them are pressed,
// and what is to come of it, is each step's.

import { basename } from "node:path";

/** What a page or a card says by which it is known. */
export const SAYS = {
  /** The window's title, as long as nothing in it is new to its person. */
  title: "CYFR",
  signIn: "Sign in to CYFR",
  browser: "Go on in your browser",
  who: "Is this you?",
  homes: "Your CYFRs",
  live: (host) => `Live · ${host}`,
  locked: (host) => `Locked · ${host}`,
  today: "Today is your thread with your Aqua",
  carries: (name) => `Take ${name} off`,
  sent: (name) => `${name},`,
  // Cards, by what they ask, and what is said of one that was signed.
  link: "Open this in your browser?",
  use: "Use a credential",
  request: "Send a request",
  store: "Store this credential",
  stored: "Stored",
  notDone: "That was not done",
  // What a home says that did not do in time what was asked of it, and what one
  // says in the thread that did not begin to answer in time.
  tooSlow: "That took too long.",
  nothingRuns: "This CYFR cannot run anything just now.",
  // An update.
  update: "Update CYFR?",
  offer: (newer, own) => `Version ${newer} is ready. You have ${own}.`,
  notTaken: "It was not taken, and nothing was changed.",
  install: "is ready to install",
};

/** What their person does on the app's pages, with the hands of `desk`. */
export function pages(desk) {
  const presses = (called) => desk.presses("button", called);
  const app = {
    async signsIn() {
      await presses("Sign in");
      await desk.sees(SAYS.browser);
    },
    async isThem() {
      await presses("This is me");
      await desk.sees(SAYS.homes);
    },

    looksAtHomes: () => presses("Your CYFRs"),
    /** Adds a home by the link to it, with the page of their homes before them. */
    async adds(host, link) {
      await desk.types("entry", "A link to it, or its address", link);
      await presses("Add");
      await desk.sees(SAYS.live(host));
      await desk.sees(SAYS.today);
    },
    /** Has the app show the other of their two homes. */
    async goesOver() {
      await app.looksAtHomes();
      await presses("Open");
    },
    /** The same, where that is the home at `host`. */
    async goes(host) {
      await app.goesOver();
      await desk.sees(SAYS.live(host));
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

    looksAtSettings: () => presses("Settings"),
    /** Fills in the form for the credential `name`, and sends it. */
    async asksToStore(name, secret) {
      await presses("Add a credential");
      await desk.types("entry", "Name", name);
      await desk.types("password text", "Secret", secret);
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
    /** Puts away what the app only tells them. */
    closes: () => presses("Close"),

    updates: () => presses("Update"),
  };
  return app;
}
