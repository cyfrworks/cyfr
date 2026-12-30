// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Where help is: the guide, at the part that is about what is on the screen.

import type { Place, Section } from "./places.ts";

const GUIDE = "https://github.com/cyfrworks/cyfr/blob/main/README.md";

/** The heading of the guide about a section of the settings, where one is about it alone. */
const SETTINGS: Partial<Record<Section, string>> = {
  aqua: "4-give-aqua-a-model",
  credentials: "4-give-aqua-a-model",
  devices: "reaching-it-from-other-devices",
  home: "running-it",
  people: "letting-people-in",
  servers: "tool-servers",
};
const PAGES: Partial<Record<Place["page"], string>> = { entries: "reagents", automation: "programs" };

export const help = (place: Place): string => `${GUIDE}#${(place.page === "settings" ? SETTINGS[place.section] : PAGES[place.page]) ?? "in-prism"}`;
