// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application: one thread, the kernel's forms, and one tincture. It
// draws inside its own frame and asks the kernel for everything else.

import { Kernel, type Opened, Refused } from "./kernel.ts";
import { type State, Thread } from "./thread.ts";

const TINCTURE = "t:local.weather-lookup";

function el<Tag extends keyof HTMLElementTagNameMap>(
  tag: Tag,
  attributes: Record<string, string> = {},
  ...children: (Node | string)[]
): HTMLElementTagNameMap[Tag] {
  const made = document.createElement(tag);
  for (const [name, value] of Object.entries(attributes)) made.setAttribute(name, value);
  made.append(...children);
  return made;
}

function start(port: MessagePort): void {
  const said = el("ol", { class: "said", "aria-label": "Messages" });
  const turn = el("p", { class: "turn", role: "status" });
  const trouble = el("p", { class: "trouble", role: "alert" });
  const body = el("textarea", { rows: "2", placeholder: "Say something to your Aqua", "aria-label": "Message" });
  const send = el("button", { type: "button", class: "send" }, "Send");
  const stop = el("button", { type: "button", hidden: "" }, "Stop");
  // No form: a sandboxed frame submits none.
  const composer = el("div", { class: "composer" }, body, send, stop);
  const asking = el("p", { class: "asking", role: "status", hidden: "" });
  const slot = el("div", { class: "slot" });
  const slotTitle = el("strong");
  const close = el("button", { type: "button" }, "Close");
  const pane = el("aside", { class: "pane", hidden: "" }, el("header", {}, slotTitle, close), slot);
  const tools = ["Add a credential", "Pair a chat", "Open Weather Lookup"].map((label) => el("button", { type: "button" }, label));
  const [addSecret, pairChat, openTincture] = tools as [HTMLButtonElement, HTMLButtonElement, HTMLButtonElement];

  let open: Opened | undefined;
  const kernel = new Kernel((message) => port.postMessage(message), {
    sysState(isOpen, waiting) {
      asking.hidden = !isOpen;
      asking.textContent = waiting > 0 ? `Your CYFR is asking you something. ${waiting} more wait.` : "Your CYFR is asking you something.";
    },
    frameVerb({ frame_id, verb, args }) {
      if (frame_id !== open?.frame_id) return;
      if (verb === "title" && typeof args.title === "string") slotTitle.textContent = args.title;
      if (verb === "ready") place();
      if (verb === "close") shut();
    },
  });
  port.onmessage = (event) => kernel.heard(event.data);

  const thread = new Thread(kernel, draw);
  function draw(state: State): void {
    said.replaceChildren(...state.said.map(({ mine, body: text }) => el("li", { class: mine ? "mine" : "theirs" }, text)));
    said.lastElementChild?.scrollIntoView({ block: "end" });
    turn.textContent = thread.working ? "Your Aqua is working…" : state.turn?.state === "failed" ? "Your Aqua could not answer." : "";
    trouble.textContent = state.trouble ?? "";
    send.disabled = state.sending;
    stop.hidden = !thread.working;
  }

  function say(): void {
    const text = body.value;
    body.value = "";
    void thread.send(text);
  }
  send.addEventListener("click", say);
  body.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.shiftKey) {
      event.preventDefault();
      say();
    }
  });
  stop.addEventListener("click", () => void thread.stop());
  addSecret.addEventListener("click", () => void kernel.form("secret_form"));
  pairChat.addEventListener("click", () => void kernel.form("pair_form"));

  /** Tells the kernel where the open frame goes: the slot, as it is now. */
  function place(): void {
    if (!open) return;
    const { x, y, width, height } = slot.getBoundingClientRect();
    kernel.placeFrame(open.frame_id, { x, y, width, height }, true);
  }
  function shut(): void {
    open = undefined;
    pane.hidden = true;
  }
  new ResizeObserver(place).observe(slot);
  addEventListener("resize", place);
  addEventListener("scroll", place, { capture: true, passive: true });

  openTincture.addEventListener("click", async () => {
    if (open) return;
    trouble.textContent = "";
    try {
      open = await kernel.openFrame(TINCTURE, "tincture");
      slotTitle.textContent = open.title;
      pane.hidden = false;
      place();
    } catch (why) {
      trouble.textContent = why instanceof Refused ? why.message : "That could not be opened.";
    }
  });
  close.addEventListener("click", () => {
    if (open) kernel.closeFrame(open.frame_id);
  });

  document.body.append(
    el("section", { class: "thread" }, el("h1", {}, "Today"), asking, said, turn, trouble, composer),
    el("nav", { "aria-label": "Tools" }, ...tools),
    pane,
  );
}

// The port is the first the kernel's page sends, and no other.
addEventListener("message", function take(event) {
  const [port] = event.ports;
  if (event.source !== parent || event.data?.cyfr !== "port" || !port) return;
  removeEventListener("message", take);
  start(port);
});
