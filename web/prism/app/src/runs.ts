// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What ran for a person, and one run as it goes.

import { type View, button, el } from "./dom.ts";
import type { Run } from "./gen/run.ts";
import { reading } from "./reading.ts";
import { type Ground, type Listing, Page, facts, metadata, part, pill, row, statePill, when } from "./parts.ts";

/** Whether what a run returned is its reagent's own word that it did not do what it was asked. */
const erred = ({ answered }: { answered?: Run["answered"] | undefined }) => answered === "err";
const ERRED = "returned an error";
/** What a run came of, as its person reads it. */
const cameOf = ({ origin, thread }: { origin: Run["origin"]; thread?: Run["thread"] | undefined }) => (thread === undefined ? origin : "your Aqua");

/** The runs of a person, the last first. `afresh` is called whenever they are read from the last one on. */
export function runs(ground: Ground, page: Page, afresh: () => unknown): Listing {
  const { kernel, go } = ground;
  const entry = el("input", { type: "search", maxlength: "200", placeholder: "Filter by reagent", "aria-label": "Filter runs by reagent" });
  const going = el("input", { type: "checkbox" });
  const list = page.list(
    async (before) => {
      if (before === undefined) afresh();
      const { runs } = await kernel.call("run.list", { ...(before ? { before } : {}), ...(entry.value.trim() ? { named: entry.value.trim() } : {}), ...(going.checked ? { open: true } : {}) });
      return { items: runs.runs, next: runs.next };
    },
    ({ run, entry, function: called, state, answered, input, origin, thread, started_at, reason }) => row(
      el("span", { class: "mono" }, `${entry} ${called}`),
      metadata(
        erred({ answered }) ? pill(ERRED, "bad") : statePill(state),
        cameOf({ origin, thread }),
        when(started_at),
        input !== undefined && el("code", { class: "metadata-detail" }, input),
        reason && el("span", { class: "metadata-detail" }, reason),
      ),
      button("Details", () => go({ page: "automation", run })),
    ),
    "No runs match this view.",
  );
  entry.addEventListener("change", () => void list.again());
  going.addEventListener("change", () => void list.again());
  return {
    element: part("Runs", el("div", { class: "acts filter-bar", role: "group", "aria-label": "Filter runs" }, entry, el("label", { class: "inline" }, going, "Active only")), list.element),
    again: list.again,
  };
}

const OVER = ["completed", "failed", "stopped", "lapsed", "uncertain"];

/** One run: how it stands, what it said as it went, and what it returned. */
export function run(ground: Ground, named: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Run", named);
  const about = el("div", { class: "detail-content" }, el("p", { class: "quiet", role: "status" }, "Reading the run…"));
  const input = el("pre", {});
  const given = part("Input", input);
  given.hidden = true;
  const output = el("pre", { hidden: "" });
  const emptyOutput = el("p", { class: "quiet", hidden: "" }, "No output has been returned.");
  const said = el("ol", { class: "events" });
  const emptyEvents = el("p", { class: "quiet" }, "No events shown yet.");
  let shown = false;
  let asked = 0;
  const read = async () => {
    const current = ++asked;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page.does(() => kernel.call("run.get", { run: named, ...(start > 0 ? { from: start } : {}) }), "That run could not be read.");
      if (current !== asked) return;
      if (!answer) {
        if (!shown) about.replaceChildren(button("Try again", read));
        return;
      }
      const { run, input: calledWith, output: text, next, uncertain } = answer.run;
      if (start === 0) {
        output.replaceChildren();
        input.textContent = calledWith ?? "";
        given.hidden = calledWith === undefined;
        const { entry, function: called, state, reason, thread, started_at, ended_at, parent } = run;
        about.replaceChildren(
          facts({ reagent: entry, function: called, state: erred(run) ? ERRED : state, why: reason, started_by: cameOf(run), started: when(started_at), ended: ended_at && when(ended_at) }),
          el(
            "div",
            { class: "acts" },
            !OVER.includes(state) && page.act("run.stop", { run: named }, read),
            parent !== undefined && button("What started it", () => go({ page: "automation", run: parent })),
            thread !== undefined && button("Open the thread", () => go({ page: "thread", thread })),
          ),
          ...(uncertain.length > 0 ? [part("May or may not have been done", ...uncertain.map(({ op, key }) => row(op, key)))] : []),
        );
        shown = true;
      }
      output.append(text ?? "");
      output.hidden = output.textContent === "";
      emptyOutput.hidden = !output.hidden;
      from = next;
    }
  };
  let over = false;
  const events = reading(kernel, "this run", "run.events", { run: named }, {
    item(event) {
      emptyEvents.hidden = true;
      if ("said" in event) return said.append(el("li", {}, JSON.stringify(event.said)));
      said.append(el("li", {}, erred(event.state) ? ERRED : event.state.state));
      over = OVER.includes(event.state.state);
      if (over) void read();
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
  page.actions(button("All of it", () => go({ page: "automation" }), { class: "back-link" }));
  page.add(about, given, part("Events", emptyEvents, said, events.element), part("Output", emptyOutput, output));
  void read();
  return { element: page.element, end() { asked++; events.end(); } };
}
