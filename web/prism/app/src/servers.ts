// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The servers whose tools a person's Aqua and reagents may use: which
// there are, what each offers, and one of its tools tried by hand.

import { button, el } from "./dom.ts";
import type { At, Patterns, ServerState } from "./gen/toolserver.ts";
import { type Field, type Ground, Missing, Page, facts, part, pill, row } from "./parts.ts";
import { type NamedWords, named } from "./rows.ts";

const TOOLS: NamedWords = { all: "Every tool it offers", only: "Only these", one: "A tool", like: "search, or read_* for each that begins so" };

/** What a server is asked about, filled in as it `is`, or as a new one is. */
function fieldsOf(is?: { at: At; tools?: Patterns }): Field[] {
  const address = is && "url" in is.at ? is.at.url : undefined;
  const attached = address?.attached;
  return [
    { name: "url", label: "Its address", optional: true, value: address?.url ?? "", like: "https://mcp.example/mcp" },
    { name: "program", label: "Or a program of yours", optional: true, value: is && "program" in is.at ? is.at.program : "" },
    { name: "entry", label: "A credential it takes", optional: true, value: attached?.entry ?? "", like: "ent_…" },
    { name: "header", label: "The header that credential goes in", optional: true, value: attached?.header ?? "authorization" },
    { name: "template", label: "How it stands there, or nothing for the credential alone", optional: true, exact: true, value: attached ? (attached.template ?? "") : "Bearer {}" },
    named("tools", "Tools", TOOLS, is && (is.tools ?? "all")),
  ];
}

/** How a server is reached, as its person filled it in. */
export function atOf({ url, program, entry, header, template }: Record<string, any>): At {
  if (program && (url || entry)) throw new Missing("It is a program of yours, or at an address with its credential: clear the other.");
  if (program) return { program };
  if (!url) throw new Missing("Its address is missing, or the program it is.");
  if (entry && !header) throw new Missing("The header its credential goes in is missing.");
  return { url: { url, ...(entry ? { attached: { entry, header, ...(template ? { template } : {}) } } : {}) } };
}

/** Why a server may offer something else later, or nothing where what it said stands. */
const unsettled = (state: ServerState, reason: string | undefined): string | undefined =>
  state === "unasked" ? "It has not answered yet. What it offers is listed once it has."
  : state === "failing" ? `It is failing, and what it offers now is not known${reason === undefined ? "." : `: ${reason}`}`
  : undefined;

const toolsOf = ({ tools }: Record<string, any>): { tools?: Patterns } => (tools === "all" ? {} : { tools });

export function servers(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const shown = el("div", { class: "setting-detail" });
  let choice = 0;
  /** Something is chosen to be shown here. What still comes for what was chosen before is neither shown nor said. */
  const chooses = () => {
    const mine = ++choice;
    return {
      shows: (...what: Node[]) => void (mine === choice && shown.replaceChildren(...what)),
      says: (sentence: string) => void (mine === choice && page.say(sentence)),
    };
  };
  const list = page.list(
    async () => {
      const answer = await kernel.call("toolserver.list", {});
      return { items: "servers" in answer ? answer.servers.servers : [] };
    },
    ({ server, reached, state, reason, tools }, again) => {
      const reachedAt = "url" in reached ? reached.url : `Program: ${reached.program}`;
      const change = async () => {
        const { shows, says } = chooses();
        const inspected = await page.does(() => kernel.call("toolserver.inspect", { server }), undefined, says);
        if (!inspected) return;
        const is = inspected.server;
        const form = page.form("toolserver.update", fieldsOf(is), (filled) => ({ server, seen: is.revision, at: atOf(filled), ...toolsOf(filled) }), () => (shows(), again()), `Change ${server}`);
        form.setAttribute("open", "");
        shows(form);
      };
      const status = state === "connected" ? pill("Connected", "good") : state === "failing" ? pill("Failing", "bad") : pill("Connecting");
      const count = `${tools.toLocaleString()} ${tools === 1 ? "tool" : "tools"}`;
      return row(
        server,
        el("span", { class: "setting-meta" }, status, [reachedAt, count, reason].filter(Boolean).join(" · ")),
        button("Its tools", () => chooses().shows(offered(server))),
        button("Change", change),
        page.act("toolserver.delete", { server }, again),
      );
    },
    "No tool servers are connected.",
  );
  const offered = (server: string) =>
    part(
      `What ${server} offers`,
      page.list(
        async (after) => {
          const answer = await kernel.call("toolserver.list", { server, ...(after ? { after } : {}) });
          if (!("tools" in answer)) return { items: [] };
          const { tools, next, state, reason } = answer.tools;
          return { items: tools, next, says: unsettled(state, reason) };
        },
        ({ tool, description }) => row(tool, description, button("Try it", () => tried(server, tool))),
        "This server offers no tools, or none of those it may.",
      ).element,
    );
  async function tried(server: string, tool: string): Promise<void> {
    const { shows, says } = chooses();
    const answer = await page.does(() => kernel.call("toolserver.list", { server, tool }), undefined, says);
    if (!answer || !("tool" in answer)) return;
    const { declared, description, input_schema } = answer.tool;
    const returned = el("pre", { hidden: "" });
    const form = page.form("toolserver.call", [{ name: "arguments", kind: "json", value: "{}" }], ({ arguments: given }) => ({ server, tool, declared, arguments: given }), (called) => {
      if (!("returned" in called)) return;
      const { content, cut, failed } = called.returned;
      returned.hidden = false;
      returned.textContent = `${failed ? "Tool call failed:\n" : ""}${content}${cut ? "\n…" : ""}`;
    });
    form.setAttribute("open", "");
    shows(part(tool, description !== undefined && el("p", {}, description), facts({ takes: input_schema }), form, returned, button("All its tools", () => chooses().shows(offered(server)))));
  }
  const connect = page.form(
    "toolserver.create",
    [{ name: "server", like: "search" }, ...fieldsOf()],
    (filled) => ({ server: filled.server, at: atOf(filled), ...toolsOf(filled) }),
    () => list.again(),
  );
  page.add(part("Your servers", list.element, connect), shown);
}
