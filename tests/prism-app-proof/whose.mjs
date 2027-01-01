// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where the proof stops, whose that is to look into first: the app, or the
// proof and the machine it runs on. What can be told from outside is asked of
// the system itself and not of the proof: whether the app runs, which window is
// in front and which lies where its person pressed last, and whether the homes
// and the account pages answer that computer.

import { within } from "../../web/prism/test/browser.mjs";

const ANSWERS_MS = 10_000;

/**
 * Keeps account of whether the app is to be there, by what its person does at
 * `desk`, and answers what says whose a failure is.
 */
export function watched(desk, hosts) {
  let isOpen;
  for (const [does, opens] of Object.entries({ starts: true, opens: true, closes: false })) {
    const did = desk[does];
    desk[does] = async (...rest) => {
      // Closed it is from when they press to, and open from when it is there.
      if (!opens) isOpen = false;
      await did(...rest);
      isOpen = opens;
    };
  }
  /** What a system could not tell either, and why, in place of what was asked. */
  const told = (asks) => within(asks(), "an answer", ANSWERS_MS).catch((why) => `unknown (${String(why?.message ?? why).split("\n")[0].slice(0, 160)})`);
  return async () => {
    const isThere = await told(desk.isRunning);
    const { front = "unknown", under = "unknown" } = await told(desk.before);
    const answers = await Promise.all(hosts.map((host) => told(() => desk.asks(`https://${host}/`).then(() => true))));
    const silent = hosts.filter((_, nth) => answers[nth] !== true);
    const isOurs = (window) => window.startsWith("prism:") || window.startsWith("unknown");
    const first =
      isOpen === undefined ? "the proof or its machine: the app had not been opened yet"
      : isOpen && isThere === false ? "the app: it is gone, and nobody closed it"
      : silent.length > 0 ? `the proof or its machine: ${silent.join(" and ")} did not answer this computer`
      : !isOpen ? "the proof or its machine: its person had closed the app"
      : !isOurs(under) ? `the proof or its machine: where its person pressed last lies ${under}`
      : !isOurs(front) ? `the app, which is not in front: that is ${front}`
      : "the app: it runs, is in front, and its homes answer. What it showed is above, and what was looked for in it";
    return [
      "── as it stopped ──",
      `the app ${isThere === true ? "runs" : isThere === false ? "does not run" : `is ${isThere}`}, and its person ${isOpen === undefined ? "had not opened it yet" : isOpen ? "had it open" : "had closed it"}`,
      `in front: ${front}`,
      `where they pressed last: ${under}`,
      `no answer from: ${silent.join(", ") || "nobody, all answer"}`,
      `==> look first at ${first}`,
    ].join("\n");
  };
}
