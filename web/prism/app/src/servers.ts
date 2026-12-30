// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The servers whose tools a person's Aqua and reagents may use: which
// there are, what each offers, and one of its tools tried by hand.

import { button, el } from "./dom.ts";
import type { At, Patterns } from "./gen/toolserver.ts";
import { type Ground, Missing, Page, facts, part, pill, row, several } from "./parts.ts";

const FIELDS = [
  { name: "url", label: "Its address", optional: true, like: "https://mcp.example/mcp" },
  { name: "program", label: "Or a program of yours", optional: true },
  { name: "entry", label: "A credential it takes", optional: true, like: "ent_…" },
  { name: "header", label: "The header that credential goes in", optional: true, value: "authorization" },
  { name: "template", label: "How it stands there", optional: true, value: "Bearer {}" },
  { name: "tools", label: "Only these tools", optional: true, like: "search, read_*" },
];

/** How a server is reached, as its person filled it in. */
export function atOf({ url, program, entry, header, template }: Record<string, any>): At {
  if (program && (url || entry)) throw new Missing("It is a program of yours, or at an address with its credential: clear the other.");
  if (program) return { program };
  if (!url) throw new Missing("Its address is missing, or the program it is.");
  if (entry && !header) throw new Missing("The header its credential goes in is missing.");
  return { url: { url, ...(entry ? { attached: { entry, header, ...(template ? { template } : {}) } } : {}) } };
}

const written = (tools: Patterns | undefined) => tools?.join(", ") ?? "";

/** The tools a server may offer, as its person filled them in. Left as they were written, they are those there `were`. */
function toolsOf({ tools }: Record<string, any>, were?: Patterns): { tools?: Patterns } {
  if (!tools) return {};
  return { tools: were && tools === written(were) ? were : several(tools) };
}

/** The form a server is changed by, filled in as it is. */
function filledAs({ at, tools }: { at: At; tools?: Patterns }) {
  const attached = "url" in at ? at.url.attached : undefined;
  const is: Record<string, string> = {
    url: "url" in at ? at.url.url : "",
    program: "program" in at ? at.program : "",
    // The credential alone where no template is said, which is not how a new one stands there.
    ...(attached && { entry: attached.entry, header: attached.header, template: attached.template ?? "" }),
    tools: written(tools),
  };
  return FIELDS.map((field) => ({ ...field, value: is[field.name] ?? field.value ?? "" }));
}

export function servers(ground: Ground, page: Page): void {
  const { kernel } = ground;
  const shown = el("div", { class: "setting-detail" });
  const list = page.list(
    async () => {
      const answer = await kernel.call("toolserver.list", {});
      return { items: "servers" in answer ? answer.servers.servers : [] };
    },
    ({ server, reached, state, reason, tools }, again) => {
      const reachedAt = "url" in reached ? reached.url : `Program: ${reached.program}`;
      const change = async () => {
        const inspected = await page.does(() => kernel.call("toolserver.inspect", { server }));
        if (!inspected) return;
        const is = inspected.server;
        const form = page.form("toolserver.update", filledAs(is), (filled) => ({ server, seen: is.revision, at: atOf(filled), ...toolsOf(filled, is.tools) }), () => (shown.replaceChildren(), again()), `Change ${server}`);
        form.setAttribute("open", "");
        shown.replaceChildren(form);
      };
      const status = state === "connected" ? pill("Connected", "good") : state === "failing" ? pill("Failing", "bad") : pill("Unasked");
      const count = `${tools.toLocaleString()} ${tools === 1 ? "tool" : "tools"}`;
      return row(
        server,
        el("span", { class: "setting-meta" }, status, [reachedAt, count, reason].filter(Boolean).join(" · ")),
        button("Its tools", () => shown.replaceChildren(offered(server))),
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
          return "tools" in answer ? { items: answer.tools.tools, next: answer.tools.next } : { items: [] };
        },
        ({ tool, description }) => row(tool, description, button("Try it", () => tried(server, tool))),
        "This server offers no tools.",
      ).element,
    );
  async function tried(server: string, tool: string): Promise<void> {
    const answer = await page.does(() => kernel.call("toolserver.list", { server, tool }));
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
    shown.replaceChildren(part(tool, description !== undefined && el("p", {}, description), facts({ takes: input_schema }), form, returned, button("All its tools", () => shown.replaceChildren(offered(server)))));
  }
  const connect = page.form(
    "toolserver.create",
    [{ name: "server", like: "search" }, ...FIELDS],
    (filled) => ({ server: filled.server, at: atOf(filled), ...toolsOf(filled) }),
    () => list.again(),
  );
  page.add(part("Your servers", list.element, connect), shown);
}
