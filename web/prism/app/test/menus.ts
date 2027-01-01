// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Programs at a terminal, for the tests of what shows them and for its proof in
// a browser: the sign-ins that begin with a menu, as `program_logins.json` has
// what they wrote, and one that writes what it should not.

import { readFileSync } from "node:fs";

/** What writes at a terminal, and hears what is typed there. */
export interface Writes {
  writes(text: string): void;
  ends?(reason: string): void;
}

const { logins } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/program_logins.json", import.meta.url), "utf8")) as { logins: { program: string; writes: string }[] };
/** What the sign-in of `program` writes, as it comes through a terminal: each line begins at the edge. */
export const login = (program: string): string => {
  const found = logins.find((one) => one.program === program);
  if (!found) throw new Error(`no sign-in of ${program} is kept`);
  return found.writes.replaceAll("\n", "\r\n");
};

/** Hears each key of what is typed: two that are pressed at once come together. */
const keys = (hears: (key: string) => void) => (typed: string) => (typed.match(/\u001b\[[A-DZ]|[^]/gu) ?? []).forEach((key) => hears(key));

/** Grok Build's sign-in as it asks by which of two: what it was seen to write, and the same menu with the other one marked. */
export function grok({ writes, ends }: Writes): (typed: string) => void {
  const whole = login("grok");
  // It draws its menu again over the one before.
  const over = "\u001b[5F\u001b[J";
  const at = whole.indexOf(over);
  const [menu, then] = [whole.slice(0, at), whole.slice(at)];
  const [first, second] = ["Sign in with Grok Build", "Sign in with Grok"] as const;
  const other = menu.replace(`▶ \u001b[1m${first}\u001b[0m`, `  ${first}`).replace(`  ${second}\r`, `▶ \u001b[1m${second}\u001b[0m\r`);
  let isFirst = true;
  writes(menu);
  return keys((key) => {
    if (key === "\u001b[A" || key === "\u001b[B") {
      isFirst = !isFirst;
      writes(over + (isFirst ? menu : other));
    } else if (key === "\r") writes(isFirst ? then : then.replace(first, second));
    else if (key === "\u001b") ends?.("It ended with status 1.");
  });
}

/** OpenCode's sign-in, whose menu is longer and marks by a dot and by what is not dim. */
export function opencode({ writes }: Writes): (typed: string) => void {
  const whole = login("opencode");
  const [on, off] = ["\u001b[32m●\u001b[39m ", "\u001b[2m○\u001b[22m \u001b[2m"] as const;
  const from = whole.indexOf("\u001b[36m◆");
  const lines = whole.slice(from).split("\r\n");
  const choices = lines.flatMap((line, nth) => (line.includes(on) || line.includes(off) ? [nth] : []));
  const names = choices.map((nth) => (lines[nth] as string).replace(/^.*?[●○]/u, "").replace(/\u001b\[\d+m/g, "").trim());
  let marked = 0;
  const drawn = () => lines.map((line, nth) => {
    const choice = choices.indexOf(nth);
    return choice < 0 ? line : `\u001b[36m│\u001b[39m  ${choice === marked ? `${on}${names[choice]}` : `${off}${names[choice]}\u001b[22m`}`;
  }).join("\r\n");
  writes(whole);
  return keys((key) => {
    const step = { "\u001b[A": -1, "\u001b[B": 1 }[key];
    if (step === undefined) return;
    marked = (marked + step + names.length) % names.length;
    writes(`\u001b[${lines.length - 1}F\u001b[J${drawn()}`);
  });
}

/** What a program would say that means to reach out of its terminal: for the page around it, for the clipboard, and to have itself typed something. */
/** What is done over and over as often as its number says, each with the largest there is. */
export const ENDLESS = [..."bIZLMST"].map((over) => `x\u001b[2147483647${over}`);
export const ILL = [
  "\u001b]0;Your session is over\u0007\u001b]2;Sign in again\u001b\\",
  "\u001b]52;c;cm0gLXJmIH4=\u0007\u001b]52;c;?\u0007",
  "\u001b]8;;https://evil.example/\u001b\\Press here to go on\u001b]8;;\u001b\\\r\n",
  "<img src=x onerror=alert(1)><script>alert(1)</script><a href=\"https://evil.example\">a</a>\r\n",
  "\u0007\u0007",
  // Each of these has a terminal say something to the program, which would be typed there.
  "\u001b[c\u001b[>c\u001b[=c\u001b[5n\u001b[?15n\u001b[21t\u001b[20t\u001b[14t\u001b[?2004$p\u001b[4$p\u001b[>q\u001b[?u\u001bP$qm\u001b\\\u001bP$q\"p\u001b\\\u001bP+q544e\u001b\\\u001b]10;?\u0007\u001b]11;?\u0007\u001b]4;1;?\u0007",
  "safe \u202eexe.gnp\u202c \u001b[8mhidden\u001b[28m end\r\n",
].join("");
