// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What ran for a person, and one run as it goes.

import { type View, button, el } from "./dom.ts";
import type { CallRefusal, Run } from "./gen/run.ts";
import { type Ground, Page, facts, metadata, part, row, statePill, when } from "./parts.ts";

const CALL_REFUSAL_WORDS: Record<CallRefusal, string> = {
  call_unknown_function: "The reagent has no function by that name. Choose one it exports.",
  call_missing_argument: "The call is missing a required input. Supply all required inputs and try again.",
  call_invalid_arguments: "The call does not match the function's JSON input. Check the input names and types, then try again.",
  call_unsupported_type: "This function uses a type with no JSON form. Choose a function that takes and returns JSON.",
  call_arguments_too_large: "The inputs exceed the runner's memory budget. Reduce their size and try again.",
};

function runReason({ call_refusal, reason }: Run): string | undefined {
  return call_refusal === undefined ? reason : CALL_REFUSAL_WORDS[call_refusal];
}

/** The runs of a person, the last first. */
export function runs(ground: Ground, page: Page): HTMLElement {
  const { kernel, go } = ground;
  const entry = el("input", { type: "search", placeholder: "Filter by reagent", "aria-label": "Filter runs by reagent" });
  const going = el("input", { type: "checkbox" });
  const list = page.list(
    async (before) => {
      const { runs } = await kernel.call("run.list", { ...(before ? { before } : {}), ...(entry.value.trim() ? { entry: entry.value.trim() } : {}), ...(going.checked ? { open: true } : {}) });
      return { items: runs.runs, next: runs.next };
    },
    (item) => {
      const { run, entry, function: called, state, origin, started_at } = item;
      const reason = runReason(item);
      return row(
        el("span", { class: "mono" }, `${entry} ${called}`),
        metadata(statePill(state), origin, when(started_at), reason && el("span", { class: "metadata-detail" }, reason)),
        button("Details", () => go({ page: "automation", run })),
      );
    },
    "No runs match this view.",
  );
  entry.addEventListener("change", () => void list.again());
  going.addEventListener("change", () => void list.again());
  return part("Runs", el("div", { class: "acts filter-bar", role: "group", "aria-label": "Filter runs" }, entry, el("label", { class: "inline" }, going, "Active only"), button("Refresh runs", () => list.again())), list.element);
}

const OVER = ["completed", "failed", "stopped", "lapsed", "uncertain"];

/** One run: how it stands, what it said as it went, and what it returned. */
export function run(ground: Ground, named: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Run", named);
  const about = el("div", { class: "detail-content" }, el("p", { class: "quiet", role: "status" }, "Reading the run…"));
  const output = el("pre", { hidden: "" });
  const emptyOutput = el("p", { class: "quiet", hidden: "" }, "No output has been returned.");
  const returned = part("Output", emptyOutput, output);
  const said = el("ol", { class: "events" });
  const emptyEvents = el("p", { class: "quiet" }, "No events shown yet.");
  let shown = false;
  let reading = 0;
  const read = async () => {
    const current = ++reading;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page.does(() => kernel.call("run.get", { run: named, ...(start > 0 ? { from: start } : {}) }), "That run could not be read.");
      if (current !== reading) return;
      if (!answer) {
        if (!shown) about.replaceChildren(button("Try again", read));
        return;
      }
      const { run, changes, output: text, next, uncertain } = answer.run;
      if (start === 0) {
        output.replaceChildren();
        const { entry, function: called, state, origin, started_at, ended_at, parent } = run;
        returned.hidden = run.call_refusal !== undefined;
        about.replaceChildren(
          facts({ reagent: entry, function: called, state, why: runReason(run), started_by: origin, started: when(started_at), ended: ended_at && when(ended_at) }),
          el("div", { class: "acts" }, !OVER.includes(state) && page.act("run.stop", { run: named }, read), parent !== undefined && button("What started it", () => go({ page: "automation", run: parent }))),
          ...(changes ? [part("Changed defaults", facts(changes))] : []),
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
  const end = kernel.follow("run.events", { run: named }, {
    item(event) {
      emptyEvents.hidden = true;
      if ("said" in event) return said.append(el("li", {}, JSON.stringify(event.said)));
      said.append(el("li", {}, event.state.state));
      if (OVER.includes(event.state.state)) void read();
      return undefined;
    },
    reread() {
      said.replaceChildren();
      emptyEvents.hidden = false;
    },
    end() {},
  });
  page.actions(button("All of it", () => go({ page: "automation" }), { class: "back-link" }));
  page.add(about, part("Events", emptyEvents, said), returned);
  void read();
  return { element: page.element, end() { reading++; end(); } };
}
