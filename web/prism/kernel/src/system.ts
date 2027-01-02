// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's system document: the one page in the window that the
// application can neither reach nor cover, and what its script has of that
// window. Its first act hands the host its channel, and before that the
// host says nothing.

import { native } from "../../shared/src/native.ts";
import { Guard } from "./guard.ts";
import style from "./kernel.css";
import tokens from "./tokens.css";
import face from "./type.css";
import { surface } from "./surface.ts";
import { type ToSurface, commandOf } from "./wire/surface.ts";

const sheet = new CSSStyleSheet();
// The roles of every page stand before the rules that name them.
sheet.replaceSync(face + tokens + style);
document.adoptedStyleSheets = [sheet];

const guard = new Guard(() => performance.now());
// Whether another window is in front is the host's to say.
guard.watch(window);

const host = native();
if (host) {
  // An answer the host refuses is of a presentation that is gone.
  const { tell, looks } = surface(guard, (under, answer) => void host.invoke(commandOf(answer), { message: JSON.stringify({ ...answer, ...under }) }).catch(() => {}));
  setInterval(looks, 50);
  void host.invoke("system_listen", { channel: host.channel((message) => tell(message as ToSurface)) });
}
