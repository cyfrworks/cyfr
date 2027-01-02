// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The services whose models an Aqua uses by a key, through a reagent that
// every CYFR comes with. The application offers them by this, and the kernel
// fills in its form for a key of one by this and by nothing a page hands it.

export interface Service {
  /** What it is known by between the application and its host (contracts/vectors/host_bridge.json). */
  name: string;
  title: string;
  reagent: string;
  /** Where the key goes, and nowhere else. */
  host: string;
  /** The one its reagent's own example asks for. */
  model: string;
}
export const SERVICES: readonly Service[] = [
  { name: "openai", title: "OpenAI", reagent: "r:local.openai", host: "api.openai.com", model: "gpt-5.2" },
  { name: "openrouter", title: "OpenRouter", reagent: "r:local.openrouter", host: "openrouter.ai", model: "openai/gpt-5.2" },
];

/** The service that is known by `name`. */
export const serviceOf = (name: unknown): Service | undefined => SERVICES.find((one) => one.name === name);
