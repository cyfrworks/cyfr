// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The programs a person added, and the terminal of each.

import { fromBase64, toBase64 } from "./blobs.ts";
import { button, el } from "./dom.ts";
import type { Made, Program, ProgramCreateArgs } from "./gen/program.ts";
import { type Choice, type Ground, type Listing, type Page, metadata, part, row } from "./parts.ts";
import { reading } from "./reading.ts";
import { byWords } from "../../shared/src/lists.ts";

/** Where each provider is asked, unless its key is one of another address. */
const PROVIDERS: Record<string, string> = { anthropic: "https://api.anthropic.com", openai: "https://api.openai.com/v1", xai: "https://api.x.ai/v1" };

/** The keys `text` gives, one to a line. A line that names no key is sent as it is, and turned away. */
const keysOf = (text: string) =>
  text.split("\n").filter((line) => line.trim() !== "").map((line) => {
    const [provider = "", ...rest] = line.split("=");
    const [entry = "", url] = rest.join("=").trim().split(/\s+/);
    return { provider: provider.trim(), entry, url: url ?? PROVIDERS[provider.trim()] ?? "" };
  });

/** The programs a person added that are used in the way `way`, by name. */
export async function programChoices({ kernel }: Ground, way: "mcp" | "brain"): Promise<Choice[]> {
  const { programs } = await kernel.call("program.list", {});
  return programs.programs.filter((one) => one.way === way).map(({ program }) => [program, program]);
}

/** The programs a person added, and the terminal of each. */
export function programs(ground: Ground, page: Page, ends: (() => void)[]): HTMLElement {
  const { kernel } = ground;
  const terminal = el("div", { class: "terminal" });
  let close = () => {};
  ends.push(() => close());
  const ways: [string, string][] = [["terminal", "At its terminal"], ["mcp", "A server of tools"], ["brain", "What your Aqua thinks with"]];
  const list: Listing = page.list(
    async () => ({ items: (await kernel.call("program.list", {})).programs.programs }),
    (program, again) => {
      const { program: name, command, way, sessions, ended } = program;
      return row(
        name,
        metadata(way ? ways.find(([of]) => of === way)?.[1] : "Can no longer be used. You can remove it.", el("code", {}, command), `${sessions.length} open`, ended[0] && `Last ended: ${ended[0].reason}`),
        way === "terminal" && button("Open a terminal", () => open(name)),
        ...sessions.map(({ session }) => button(`Watch ${session}`, () => watch(name, session))),
        way && button("Change", () => changing.replaceChildren(change(program))),
        page.act("program.delete", { program: name }, again),
      );
    },
    "You have no programs.",
  );
  const [columns, rows] = [100, 30];
  const fields = (program?: Program) => [
    { name: "command", ...(program ? { value: program.command } : {}) },
    // What each was given is not said back: a program changed here is given them anew.
    { name: "environment", kind: "long" as const, optional: true, label: program?.environment.length ? `Environment (now ${program.environment.join(", ")}; written anew)` : "Environment", like: "NAME=value, or NAME=ent_… for a credential" },
    { name: "keys", kind: "long" as const, optional: true, label: program?.keys.length ? `Provider keys (now ${program.keys.join(", ")}; written anew)` : "Provider keys", like: "anthropic=ent_…, or openai or xai; the program never sees the key" },
    { name: "kept", kind: "number" as const, label: "Megabytes of a folder it keeps, or 0", value: program && "kept" in program.folder ? program.folder.kept.megabytes : 0 },
    { name: "hosts", optional: true, ...(program ? { value: program.hosts.join(", ") } : {}), like: "Hostnames separated by commas" },
  ];
  const given = ({ command, environment = "", keys = "", kept, hosts = "" }: Record<string, any>) => ({
    command,
    ...(keys.trim() ? { keys: keysOf(keys) as NonNullable<ProgramCreateArgs["keys"]> } : {}),
    folder: kept > 0 ? { kept: { megabytes: kept } } : { scratch: {} },
    hosts: byWords.read(hosts),
    environment: (environment as string)
      .split("\n")
      .filter((line) => line.includes("="))
      .map((line) => {
        const [name, value] = [line.slice(0, line.indexOf("=")).trim(), line.slice(line.indexOf("=") + 1).trim()];
        return { name, is: /^ent_[0-9a-f-]{36}$/.test(value) ? { credential: { entry: value } } : { text: value } };
      }),
  });
  /** How a program that was made or changed is spoken of later: with what its home warns of. */
  const made = ({ warnings = [] }: Made) => ["It is done.", ...warnings].join(" ");
  const changing = el("div", {});
  const change = (program: Program) => {
    const form = page.form("program.update", fields(program), (filled) => ({ ...given(filled), program: program.program, seen: program.revision }), () => (changing.replaceChildren(), list.again()), `Change ${program.program}`, undefined, { of: () => program.program, ended: ({ updated }) => made(updated) });
    form.setAttribute("open", "");
    return form;
  };
  const add = page.form("program.create", [{ name: "program", like: "claude" }, { name: "way", kind: "choice", options: ways }, ...fields()], (filled) => ({ ...given(filled), program: filled.program, way: filled.way as ProgramCreateArgs["way"] }), ({ created }) => (page.feedback((created.warnings ?? []).join(" ")), list.again()), undefined, undefined, { ended: ({ created }) => made(created) });

  async function open(program: string): Promise<void> {
    const answer = await page.does(() => kernel.call("program.session", { program, act: { open: { columns, rows } } }));
    if (answer && "opened" in answer) watch(program, answer.opened.session);
    void list.again();
  }
  function watch(program: string, session: string): void {
    close();
    const shown = el("pre", { class: "log", "aria-label": `What ${program} writes`, tabindex: "0" });
    const typed = el("input", { "aria-label": `Type to ${program}`, autocomplete: "off", placeholder: "Type a line, and press Enter" });
    let reads = new TextDecoder();
    const act = (act: object) => page.does(() => kernel.call("program.session", { program, act: act as never }));
    typed.addEventListener("keydown", (event) => {
      if (event.key !== "Enter" || event.isComposing) return;
      void act({ write: { session, base64: toBase64(new TextEncoder().encode(`${typed.value}\r`)) } });
      typed.value = "";
    });
    let begun = "";
    const write = (text: string) => {
      // The last of it is what is looked at: a program may write for days.
      const whole = begun + text;
      // What moves the cursor, or ends a line, may come in two pieces: its beginning waits for the rest.
      begun = /(?:\u001b(?:\[[0-?]*[ -/]*|\][^\u0007\u001b]{0,4096})?|\r)$/.exec(whole)?.[0] ?? "";
      shown.textContent = `${shown.textContent}${plain(whole.slice(0, whole.length - begun.length))}`.slice(-200_000);
      shown.scrollTop = shown.scrollHeight;
    };
    let over = false;
    /** Whether the home says its output anew. What is shown goes as the first of that comes: of a session that is over it holds none, and says the end alone. */
    let anew = false;
    const output = reading(kernel, "this terminal", "program.output", { program, session }, {
      item(written) {
        if (anew && !("ended" in written)) {
          shown.textContent = begun = "";
          reads = new TextDecoder();
        }
        anew = false;
        if ("base64" in written) write(reads.decode(fromBase64(written.base64), { stream: true }));
        else if ("missed" in written) write(`\n[${written.missed} bytes were written too fast to show]\n`);
        else {
          write(`\n[It ended${written.ended.reason ? `: ${written.ended.reason}` : ""}]\n`);
          over = typed.disabled = true;
          void list.again();
        }
      },
      reread() {
        anew = true;
      },
      over: () => over,
      live(is) {
        typed.disabled = !is;
      },
    });
    close = () => {
      output.end();
      terminal.replaceChildren();
      close = () => {};
    };
    terminal.replaceChildren(el("h3", {}, program), shown, output.element, typed, el("div", { class: "acts" }, button("Stop watching", () => close()), button("Close this terminal", async () => (await act({ close: { session } })) && (close(), list.again()))));
  }
  return part("Programs", list.element, changing, terminal, add);
}

/** What a terminal is told, without what moves its cursor and colours its letters: this shows lines, and is no terminal. */
export const plain = (text: string): string => text.replace(/\u001b(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001b]*(?:\u0007|\u001b\\)?|[@-Z\\-_])/g, "").replace(/\r(?!\n)/g, "\n").replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, "");
