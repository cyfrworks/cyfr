// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What ran for a person, and one run as it goes.

import { type View, button, el } from "./dom.ts";
import type { CallRefusal, Run, Uncertain } from "./gen/run.ts";
import { reading } from "./reading.ts";
import { type Ground, type Listing, Page, facts, isAt, metadata, onceFree, part, pill, row, stands, statePill, when } from "./parts.ts";

/** Whether what a run returned is its reagent's own word that it did not do what it was asked. */
const erred = ({ answered }: Pick<Run, "answered">) => answered === "err";
const ERRED = "Returned an error";
/** Who or what a run may come of, in words. */
const ORIGINS: Record<Run["origin"], string> = { interactive: "You", programmatic: "A connected chat", schedule: "A schedule", webhook: "A webhook", feed: "A feed" };
/** What a run came of, as its person reads it. */
const cameOf = ({ origin, thread }: Pick<Run, "origin" | "thread">) => (thread === undefined ? ORIGINS[origin] : "Your Aqua");
/** What a run asked for whose effect nobody knows, by how many of each kind: a request to another service, or something of this CYFR. */
function unknown(uncertain: readonly Uncertain[]): string {
  const of = (asked: string) => uncertain.filter(({ op }) => op === asked).length;
  const [requests, calls, changes] = [of("fetch"), of("tool_call"), of("storage")];
  const counted = (count: number, one: string, many: string) => (count === 0 ? [] : [count === 1 ? one : `${count} ${many}`]);
  const what = [...counted(requests, "a request to another service", "requests to other services"), ...counted(calls, "a call to a tool server", "calls to tool servers"), ...counted(changes, "a change on this CYFR", "changes on this CYFR"), ...counted(uncertain.length - requests - calls - changes, "another step", "other steps")];
  return `CYFR doesn’t know whether ${what.join(", ").replace(/, ([^,]*)$/, " and $1")} went through. Check before you run it again.`;
}

const CALL_REFUSAL_WORDS: Record<CallRefusal, string> = {
  call_unknown_function: "The reagent has no function by that name. Choose one it has.",
  call_missing_argument: "A required input is missing. Add it and try again.",
  call_invalid_arguments: "The inputs don’t match what the function takes. Check their names and types.",
  call_unsupported_type: "This function takes or returns something that isn’t JSON. Choose another function.",
  call_arguments_too_large: "The inputs are too large. Make them smaller and try again.",
};

function runReason({ call_refusal, reason }: Run): string | undefined {
  return call_refusal === undefined ? reason : CALL_REFUSAL_WORDS[call_refusal];
}

/** How long after the home said that runs changed they are read: once for all that it says until then. */
const AGAIN_MS = 1_000;

/** The runs of a person, the last first, read anew as they begin and end until `ends` are called. `afresh` is called whenever they are read from the last one on. */
export function runs(ground: Ground, page: Page, afresh: () => unknown, ends: (() => void)[]): Listing {
  const { kernel, go } = ground;
  /** How far the list is shown, or asked for: read anew, it goes as far. */
  let depth = 0;
  /** Which runs are looked for, as that was last sent: what is typed is no part of it yet, and one list is of one of them. */
  let sought: { named?: string; open?: true } = {};
  const readAt = el("small", { class: "quiet numeric" });
  const entry = el("input", { type: "search", maxlength: "200", placeholder: "Filter by reagent", "aria-label": "Filter runs by reagent" });
  const going = el("input", { type: "checkbox" });
  const list = page.list(
    async (before) => {
      if (before === undefined) afresh();
      const [shown, most] = before === undefined ? [0, depth] : [depth, 0];
      const of = sought;
      depth = Math.max(depth, shown + 1);
      const items: Run[] = [];
      let next = before;
      do {
        const { runs } = await kernel.call("run.list", { ...(next ? { before: next } : {}), ...of });
        items.push(...runs.runs);
        next = runs.next;
      } while (next !== undefined && items.length < most);
      if (of === sought) depth = shown + items.length;
      const at = new Date().toLocaleTimeString(undefined, { timeStyle: "short" });
      return { items, next, shown: () => void (before === undefined && (readAt.textContent = `Updated ${at}.`)) };
    },
    (item, _, started) => {
      const { run, entry, function: called, state, input } = item;
      const reason = runReason(item);
      return row(
        el("span", { class: "mono" }, `${entry} ${called}`),
        metadata(
          erred(item) ? pill(ERRED, "bad") : statePill(state),
          cameOf(item),
          started,
          input !== undefined && el("code", { class: "metadata-detail" }, input),
          reason && el("div", { class: "metadata-detail" }, reason),
        ),
        button("Details", () => go({ page: "automation", run })),
      );
    },
    () => (sought.named === undefined && !sought.open ? "No runs yet. They stay listed here for up to 30 days." : "No runs match."),
    // A run has no name. When it started tells it from any other.
    ({ run, started_at }) => [run, when(started_at)],
  );
  // Others are looked for: they are listed from their first page on.
  const filters = () => {
    depth = 0;
    sought = { ...(entry.value.trim() ? { named: entry.value.trim() } : {}), ...(going.checked ? { open: true } : {}) };
    void list.again();
  };
  entry.addEventListener("change", filters);
  going.addEventListener("change", filters);
  let waits: ReturnType<typeof setTimeout> | undefined;
  /** Reads the list again in a moment, and not while somebody is at a row, of this list or of one that is read with it. */
  const hears = () => {
    waits ??= setTimeout(() => {
      waits = undefined;
      if (document.activeElement?.closest(".rows") && isAt(page.element)) return hears();
      void list.again();
    }, AGAIN_MS);
  };
  const changes = reading(kernel, "updates to your runs", "runs.changes", {}, {
    // What it begins with are the runs as they stand. The word that this was all of it is the first to read by: one may have ended since the list was read.
    item: (item) => void (("snapshot" in item || ("item" in item && !item.item.refresh)) && hears()),
    reread: () => {},
  });
  ends.push(() => {
    clearTimeout(waits);
    changes.end();
  });
  return {
    element: part("Runs", el("div", { class: "acts filter-bar", role: "group", "aria-label": "Filter runs" }, entry, el("label", { class: "inline" }, going, "Active only")), list.element, readAt, changes.element),
    again: list.again,
  };
}

const OVER: readonly Run["state"][] = ["completed", "failed", "stopped", "lapsed", "uncertain"];

/** One run: how it stands, what it said as it went, and what it returned. */
export function run(ground: Ground, named: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Run", named);
  const about = el("div", { class: "detail-content" }, el("p", { class: "quiet", role: "status" }, "Loading…"));
  const input = el("pre", {});
  const given = part("Input", input);
  given.hidden = true;
  const output = el("pre", { hidden: "" });
  const emptyOutput = el("p", { class: "quiet", hidden: "" }, "No output.");
  const returned = part("Output", emptyOutput, output);
  const said = el("ol", { class: "events" });
  const emptyEvents = el("p", { class: "quiet" }, "No events yet.");
  let shown = false;
  let asked = 0;
  const read = async (isAsked = false) => {
    const current = ++asked;
    const at = isAsked ? document.activeElement : null;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page[isAsked ? "does" : "reads"](() => kernel.call("run.get", { run: named, ...(start > 0 ? { from: start } : {}) }), "That run couldn’t be read.");
      if (current !== asked) return;
      if (!answer) {
        if (!shown) about.replaceChildren(button("Try again", asks));
        return;
      }
      const { run, changes, input: calledWith, output: text, next, uncertain } = answer.run;
      if (start === 0) {
        output.replaceChildren();
        input.textContent = calledWith ?? "";
        given.hidden = calledWith === undefined;
        const { entry, function: called, state, thread, started_at, ended_at, parent } = run;
        returned.hidden = run.call_refusal !== undefined;
        const draw = () => about.replaceChildren(
          facts({ reagent: entry, function: called, state: erred(run) ? ERRED : stands(state), why: runReason(run), started_by: cameOf(run), started: when(started_at), ended: ended_at && when(ended_at) }),
          el(
            "div",
            { class: "acts" },
            !OVER.includes(state) && page.act("run.stop", { run: named }, asks),
            parent !== undefined && button("What started it", () => go({ page: "automation", run: parent })),
            thread !== undefined && button("Open the thread", () => go({ page: "thread", thread })),
          ),
          ...(changes ? [part("Changed defaults", facts(changes, (name) => name))] : []),
          ...(uncertain.length > 0 ? [part("Result unknown", el("p", {}, unknown(uncertain)))] : []),
        );
        // Whoever is at Stop keeps it until they leave it.
        onceFree(() => shown && current === asked && isAt(about, at), () => void (current === asked && draw()));
        shown = true;
      }
      output.append(text ?? "");
      output.hidden = output.textContent === "";
      emptyOutput.hidden = !output.hidden;
      from = next;
    }
  };
  const asks = () => read(true);
  let over = false;
  let waits: ReturnType<typeof setTimeout> | undefined;
  const events = reading(kernel, "this run", "run.events", { run: named }, {
    item(event) {
      emptyEvents.hidden = true;
      if ("said" in event) return said.append(el("li", {}, JSON.stringify(event.said)));
      said.append(el("li", {}, erred(event.state) ? ERRED : stands(event.state.state)));
      over = OVER.includes(event.state.state);
      clearTimeout(waits);
      // How it stands above is how it stands below. What it went through before is said in one go as the page opens, and is read once.
      if (over) void read();
      else waits = setTimeout(() => void read(), AGAIN_MS);
      return undefined;
    },
    reread() {
      said.replaceChildren();
      emptyEvents.hidden = false;
    },
    over: () => over,
    live(is) {
      emptyEvents.hidden = !is || said.children.length > 0;
    },
  });
  page.actions(button("All runs", () => go({ page: "automation" }), { class: "back-link" }));
  page.add(about, given, part("Events", emptyEvents, said, events.element), returned);
  void read();
  return { element: page.element, end() { asked++; clearTimeout(waits); events.end(); } };
}
