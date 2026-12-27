// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Pictures a page shows: the bytes came over the port, and stand under an
// address of this page's own (`blob:`) for as long as they are shown.

import { el } from "./dom.ts";

/** What is shown as a picture. One that could hold a script or an address of its own is not. */
const PICTURES: Record<string, string> = { png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", gif: "image/gif", webp: "image/webp", avif: "image/avif" };

export const pictureType = (name: string): string | undefined => PICTURES[name.slice(name.lastIndexOf(".") + 1).toLowerCase()];
export const isPicture = (type: string): boolean => Object.values(PICTURES).includes(type);

/** The bytes of base64 `text`. */
export const fromBase64 = (text: string): Uint8Array<ArrayBuffer> => Uint8Array.from(atob(text), (unit) => unit.charCodeAt(0));

export function toBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let at = 0; at < bytes.length; at += 0x8000) binary += String.fromCharCode(...bytes.subarray(at, at + 0x8000));
  return btoa(binary);
}

/** The pictures one page shows, whose bytes are let go with it. */
export class Pictures {
  readonly #addresses: string[] = [];

  show(bytes: Uint8Array<ArrayBuffer>, type: string, name: string): HTMLImageElement {
    const address = URL.createObjectURL(new Blob([bytes], { type }));
    this.#addresses.push(address);
    const picture = el("img", { alt: name });
    picture.src = address;
    return picture;
  }

  end(): void {
    for (const address of this.#addresses.splice(0)) URL.revokeObjectURL(address);
  }
}
