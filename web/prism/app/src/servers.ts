// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The servers whose tools a person's Aqua and reagents may use: which
// there are, what each offers, and one of its tools tried by hand.

import { button, el, focuses } from "./dom.ts";
import type { At, FailingFor, Patterns, Server, ServerState } from "./gen/toolserver.ts";
import { Refused } from "./kernel.ts";
import { Choices, type Field, type Ground, type Listing, Missing, Page, facts, part, pill, row, turns } from "./parts.ts";
import { nothingYet } from "./nothing.ts";
import { programChoices } from "./programs.ts";
import { type NamedWords, named } from "./rows.ts";
import { credentialChoices, listed } from "./settings/credentials.ts";
import { quoted } from "../../shared/src/names.ts";

const TOOLS: NamedWords = { all: "Every tool it offers", only: "Only these", one: "A tool", like: "search, or read_* for each that begins so" };

/** What a person has that a server may be reached by. */
interface Has {
  programs: Choices;
  credentials: Choices;
}

/** What a server is asked about, filled in as it `is`, or as a new one is. */
function fieldsOf({ programs, credentials }: Has, is?: { at: At; tools?: Patterns }): Field[] {
  const address = is && "url" in is.at ? is.at.url : undefined;
  const attached = address?.attached;
  return [
    { name: "url", label: "Its address", optional: true, value: address?.url ?? "", like: "https://mcp.example/mcp" },
    { name: "program", label: "Or a program of yours", optional: true, kind: "pick", choices: programs, value: is && "program" in is.at ? is.at.program : "" },
    { name: "entry", label: "A credential it takes", optional: true, kind: "pick", choices: credentials, value: attached?.entry ?? "" },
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

/** Why a server fails, and what its person can do about it. */
const FAILING: Record<FailingFor, string> = {
  unreachable: "Nothing answers at its address. See that it runs, and that this CYFR can reach it.",
  troubled: "It says that it cannot answer now. Try again later, or look at what it writes down itself.",
  credential: "It does not take its credential, or that cannot be used any more. Look at it under Credentials, then press Change to name one that works.",
  address: "It is at an address this CYFR sends nothing to. Press Change to give its https address, or have whoever runs this CYFR let it be reached.",
  moved: "It sends whoever asks to another address. If you trust that one, press Change to name it.",
  unreadable: "It answers what your CYFR cannot read: something that is not MCP, or more at once than is read. See that its address, or the command of its program, is the one its maker gives for MCP.",
  too_many: "It has more tools than are kept of one server. Press Change to name those it may offer.",
  too_long: "Its list of tools is longer than your CYFR reads, whichever of them you name. Ask its maker for an address, or a command, that offers fewer.",
  starting: "Its program is still starting. The first start of one can take minutes, and it is asked again by itself.",
  program: "Its program did not start, ended, or gave no answer. Look under Automation, at Programs, how it ended and what it wrote.",
};

/** How a server stands: said once, wherever it is shown. */
interface Stands {
  state: ServerState;
  reason?: FailingFor | undefined;
  count: number;
}
const isSame = (one: Stands, other: Stands) => one.state === other.state && one.reason === other.reason && one.count === other.count;
const whyOf = ({ state, reason }: Stands) => (state !== "failing" ? undefined : reason ? FAILING[reason] : "It does not answer as it should.");
/** Whether it is still to answer, as it is or as it starts: how it stands is another in a moment, without anybody's doing. */
const isComing = ({ state, reason }: Pick<Stands, "state" | "reason">) => state === "unasked" || reason === "starting";
/** How often the list is read again while one in it is still to answer. */
const ASKED_EVERY = 3000;
/** Why it may offer something else later, or nothing where what it said stands. */
const unsettled = (stands: Stands): string | undefined => (stands.state === "unasked" ? "It has not answered yet. What it offers is listed once it has." : stands.state === "failing" ? `What it offers now is not known. ${whyOf(stands)}` : undefined);

const toolsOf = ({ tools }: Record<string, any>): { tools?: Patterns } => (tools === "all" ? {} : { tools });

export function servers(ground: Ground, page: Page): () => void {
  const { kernel } = ground;
  const has: Has = { programs: new Choices("You added no program that is a server of tools"), credentials: new Choices("You stored no credential one could take") };
  void has.programs.offer(() => programChoices(ground, "mcp"));
  void has.credentials.offer(() => credentialChoices(ground, "api_key", "oauth"));
  const detail = page.detail();
  /** The server whose tools are shown, as it stood when they were read. */
  let offers: { server: string; stands?: Stands; list: Listing } | undefined;
  /** What says of each server in the list how it stands. */
  const standing = new Map<string, (stands: Stands) => void>();
  /** What each server is asked now, by its person: whoever reads of it meanwhile waits for what comes of that. */
  const checks = new Map<string, Promise<unknown>>();
  const check = (server: string): Promise<unknown> => {
    const going = checks.get(server) ?? kernel.call("toolserver.check", { server }).finally(() => checks.delete(server));
    checks.set(server, going);
    return going;
  };
  /** The server that what stands in the detail is of. */
  let about: string | undefined;
  const chooses = (server?: string) => {
    offers = undefined;
    about = server;
    return detail.chooses();
  };
  /** The form that stands in the detail, and what it is there for. */
  let editing: { form: HTMLElement; says: string } | undefined;
  /** `form` was to be shown: one that another took the place of meanwhile stands nowhere. */
  const edits = (form: HTMLElement, says = "A change is open"): void => {
    if (form.isConnected) editing = { form, says };
  };
  /** How each server stands, as the reading that began last says it: a reading is numbered as it begins, and what an earlier one says after that is old. */
  const known = new Map<string, { at: number; stands: Stands }>();
  let readings = 0;
  /** The last reading of the whole list that was gone by. */
  let whole = 0;
  let over = false;
  let waits: ReturnType<typeof setTimeout> | undefined;
  /** Reads again how each stands for as long as one of them is still to answer, wherever that was read. What else is on the page stays as it is. */
  const follow = (): void => {
    const isAny = () => !over && [...known.values()].some(({ stands }) => isComing(stands));
    if (waits !== undefined || !isAny()) return;
    waits = setTimeout(async () => {
      if (isAny()) await all().catch(() => undefined);
      waits = undefined;
      follow();
    }, ASKED_EVERY);
  };
  /** Goes by what the reading `at` says of `server`, or by a later one where there was one, and has its tools read anew where they were read as it stood otherwise. */
  const hears = (server: string, at: number, says: Stands): void => {
    const held = known.get(server);
    const last = held && held.at > at ? held : { at, stands: says };
    const { stands } = last;
    known.set(server, last);
    standing.get(server)?.(stands);
    if (offers?.server === server && offers.stands && !isSame(offers.stands, stands)) void offers.list.again();
    follow();
  };
  const all = async (): Promise<Server[]> => {
    const at = ++readings;
    const answer = await kernel.call("toolserver.list", {});
    const servers = "servers" in answer ? answer.servers.servers : [];
    if (at > whole) {
      whole = at;
      for (const [server, { at: read }] of known) if (read < at && !servers.some((it) => it.server === server)) known.delete(server);
      for (const { server, state, reason, tools } of servers) hears(server, at, { state, reason, count: tools });
    }
    return servers;
  };
  const list = page.list(
    async () => ({ items: await all() }),
    ({ server, reached, state, reason, tools }, again) => {
      const reachedAt = "url" in reached ? reached.url : `Program: ${reached.program}`;
      const change = async () => {
        const { shows, says } = chooses(server);
        const inspected = await page.does(() => kernel.call("toolserver.inspect", { server }), undefined, says);
        if (!inspected) return;
        const is = inspected.server;
        const form = page.form("toolserver.update", fieldsOf(has, is), (filled) => ({ server, seen: is.revision, at: atOf(filled), ...toolsOf(filled) }), () => (shows(), again()), `Change ${server}`, undefined, { of: () => server });
        form.setAttribute("open", "");
        shows(form);
        edits(form);
      };
      const meta = el("span", { class: "setting-meta" });
      const tells = (stands: Stands) => {
        const { state, count } = stands;
        const status = state === "connected" ? pill("Connected", "good") : isComing(stands) ? pill("Connecting") : pill("Failing", "bad");
        meta.replaceChildren(status, [reachedAt, `${count.toLocaleString()} ${count === 1 ? "tool" : "tools"}`, whyOf(stands)].filter(Boolean).join(" · "));
      };
      standing.set(server, tells);
      tells(known.get(server)?.stands ?? { state, reason, count: tools });
      return row(
        server,
        meta,
        button("Its tools", () => chooses(server).shows(offered(server))),
        button("Change", change),
        page.act("toolserver.delete", { server }, () => {
          // What stood open of it is of nothing any more.
          if (about === server) chooses().shows();
          again();
        }),
      );
    },
    () => nothingYet("No tool servers yet", "Connect one, and your Aqua and your reagents can use the tools it offers.", button("Connect a server", () => {
      connect.setAttribute("open", "");
      focuses(connect.querySelector<HTMLElement>("input"));
    }, { class: "primary" })),
  );
  const offered = (server: string) => {
    /** Which list the pieces on the page are of, and how the server stood as it said that. */
    let first: { of: string | undefined; stands: Stands } | undefined;
    const reads = turns();
    const reading = async (after?: string) => {
      const at = ++readings;
      const answer = await kernel.call("toolserver.list", { server, ...(after ? { after } : {}) });
      if (!("tools" in answer)) throw new Missing("Its tools could not be read.");
      const { tools, next, of, state, reason, count } = answer.tools;
      return { at, tools, next, of, stands: { state, reason, count } };
    };
    const list: Listing = page.list(
      async (after) => {
        const isLast = reads();
        await checks.get(server)?.catch(() => {});
        let piece = await reading(after);
        const anew = after !== undefined && (piece.of !== first?.of || !isSame(piece.stands, first?.stands ?? piece.stands));
        if (anew) piece = await reading();
        const { at, tools, next, of, stands } = piece;
        if (isLast()) {
          if (anew || after === undefined) first = { of, stands };
          if (offers?.list === list) offers.stands = stands;
          // Where its tools are shown anew, that says how it stands.
          if (offers?.server !== server || offers.list === list) hears(server, at, stands);
        }
        const says = unsettled(stands);
        return { items: tools, next, anew, says, asks: says === undefined ? undefined : () => check(server) };
      },
      ({ tool, description }, _, called) => row(called, description, button("Try it", () => tried(server, tool, called))),
      "This server offers no tools, or none of those it may.",
      ({ tool }) => [tool, tool],
    );
    offers = { server, list };
    return part(`What ${server} offers`, list.element);
  };
  async function tried(server: string, tool: string, title: string): Promise<void> {
    const { shows, says } = chooses(server);
    const answer = await page.does(() => kernel.call("toolserver.list", { server, tool }), undefined, says);
    if (!answer || !("tool" in answer)) return;
    const { declared, description, input_schema } = answer.tool;
    const returned = el("pre", { hidden: "" });
    const form = page.form("toolserver.call", [{ name: "arguments", kind: "json", value: "{}" }], ({ arguments: given }) => ({ server, tool, declared, arguments: given }), (called) => {
      if (!("returned" in called)) return;
      const { content, cut, failed } = called.returned;
      returned.hidden = false;
      returned.textContent = `${failed ? "Tool call failed:\n" : ""}${content}${cut ? "\n…" : ""}`;
    }, undefined, undefined, {
      of: () => `${server} ${tool}`,
      ended: ({ returned }) => (returned.failed ? "The tool was called, and it failed." : "The tool was called, and it answered."),
    });
    form.setAttribute("open", "");
    shows(part(title, description !== undefined && el("p", {}, description), facts({ takes: input_schema }), form, returned, button("All its tools", () => chooses(server).shows(offered(server)))));
    edits(form, `${quoted(title)} is open to try`);
  }
  /** The form that connects a server, begun empty or `filled` in with what was handed back, for a server of that name. */
  const connects = (filled?: { server: string; at: At; tools?: Patterns }) =>
    page.form(
      "toolserver.create",
      [{ name: "server", like: "search", value: filled?.server ?? "" }, ...fieldsOf(has, filled)],
      (filled) => ({ server: filled.server, at: atOf(filled), ...toolsOf(filled) }),
      () => list.again(),
    );
  /** The form that connects a server, as it stands now. */
  let connect = connects();
  const connecting = el("div", { class: "opens" }, connect);
  /** What was sent of a server, as text to take over by hand: its credential by what it is called. */
  const sentOf = ({ at, tools }: { at: At; tools?: Patterns }, called: (entry: string) => string, server?: string) =>
    facts({
      ...(server === undefined ? {} : { server }),
      reached: "url" in at ? at.url.url : `Program: ${at.program}`,
      credential: "url" in at && at.url.attached ? `${called(at.url.attached.entry)}, in ${at.url.attached.header}${at.url.attached.template ? ` as ${at.url.attached.template}` : ""}` : "None",
      tools: tools ? tools.join(", ") || "None" : "All it offers",
    });
  /** Why nothing is opened over a form that stands open: what its person filled in there is theirs to send or to leave first. */
  const unleft = (): string | undefined => {
    const open = editing?.form.isConnected && editing.form.hasAttribute("open") ? editing.says : connect.hasAttribute("open") ? "Connect this server is open" : undefined;
    return open && `${open}, and what you filled in there is still there. Send or close it, and then open this again.`;
  };
  /**
   * Opens what was handed back, once its person asks for it. It is filled in as it was sent only where nothing moved: the
   * server at the revision it was sent for, and the credential it names still the very same. Anywhere else the form opens
   * on what is there now, and what was sent stands above it as text. Resolves to why it was not opened.
   */
  async function reopens(sent: { server: string; seen?: number; at: At; tools?: Patterns }, isWanted: () => boolean): Promise<string | undefined> {
    const { server, seen, ...filled } = sent;
    const entry = "url" in filled.at ? filled.at.url.attached?.entry : undefined;
    const [all, inspected] = await Promise.all([
      listed(ground),
      seen === undefined ? undefined : kernel.call("toolserver.inspect", { server }).catch((error: unknown) => (error instanceof Refused && error.refusal.class === "not_found" ? undefined : Promise.reject(error))),
    ]);
    // A credential is chosen in the form by what it is called, so the form's own list is read too.
    if (entry !== undefined) await has.credentials.again();
    if (!isWanted()) return undefined;
    if (entry !== undefined && has.credentials.state !== "whole") return "Your credentials could not be read just now.";
    // Whatever was opened or typed while that was read stays as it is.
    const open = unleft();
    if (open) return open;
    const called = (entry: string) => all.find((one) => one.entry === entry)?.name ?? "a credential that cannot be read any more";
    const isHeld = entry === undefined || all.some((one) => one.entry === entry);
    const is = inspected && "server" in inspected ? inspected.server : undefined;
    if (seen !== undefined && inspected && !is) return "It could not be read just now.";
    if (is) {
      const isAsSent = is.revision === seen && isHeld;
      const { shows } = chooses(server);
      const form = page.form("toolserver.update", fieldsOf(has, isAsSent ? filled : is), (filled) => ({ server, seen: is.revision, at: atOf(filled), ...toolsOf(filled) }), () => (shows(), list.again()), `Change ${server}`, undefined, { of: () => server });
      shows(form);
      edits(form);
      page.again(form, isAsSent ? undefined : { why: is.revision === seen ? `The credential you gave ${server} is not the same any more.` : `${server} was changed since you sent this, so the form shows it as it is now.`, was: sentOf(filled, called) });
      return undefined;
    }
    const isAsSent = seen === undefined && isHeld;
    connect = isAsSent ? connects({ ...filled, server }) : connects();
    connecting.replaceChildren(connect);
    page.again(connect, isAsSent ? undefined : { why: seen === undefined ? "The credential you gave it is not the same any more." : `${server} is gone, so this is the form for a new server.`, was: sentOf(filled, called, server) });
    return undefined;
  }
  for (const op of ["toolserver.create", "toolserver.update"] as const) page.hands(op, ({ server }) => server, reopens);
  page.add(part("Your servers", list.element, connecting), detail.element);
  return () => {
    over = true;
    clearTimeout(waits);
  };
}
