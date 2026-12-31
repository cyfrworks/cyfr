// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Pictures a page shows: the bytes came over the port, and stand under an
// address of this page's own (`blob:`) for as long as they are shown.

import { el } from "./dom.ts";

/** What is shown as a picture, by each ending that a browser knows of its type. One that could hold a script or an address of its own is not. */
const PICTURES = new Map(Object.entries({ png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", jpe: "image/jpeg", jfif: "image/jpeg", pjpeg: "image/jpeg", pjp: "image/jpeg", gif: "image/gif", webp: "image/webp" }));

/** What a file is sent as whose type nobody knew. */
export const UNTYPED = "application/octet-stream";

export const pictureType = (name: string): string | undefined => PICTURES.get(name.slice(name.lastIndexOf(".") + 1).toLowerCase());
const isPicture = (type: string): boolean => [...PICTURES.values()].includes(type);
/** The type of the picture that a file called `name` is shown as, or none: by the `type` it was sent with, and by its ending where that is what a file of no known type is sent with. */
export const picturedAs = (type: string, name: string): string | undefined => (type === UNTYPED ? pictureType(name) : isPicture(type) ? type : undefined);

/** The bytes of base64 `text`. */
export const fromBase64 = (text: string): Uint8Array<ArrayBuffer> => Uint8Array.from(atob(text), (unit) => unit.charCodeAt(0));

export function toBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let at = 0; at < bytes.length; at += 0x8000) binary += String.fromCharCode(...bytes.subarray(at, at + 0x8000));
  return btoa(binary);
}

/** `pieces` as one. */
export function joined(pieces: Uint8Array[]): Uint8Array<ArrayBuffer> {
  const whole = new Uint8Array(pieces.reduce((sum, { length }) => sum + length, 0));
  let at = 0;
  for (const piece of pieces) {
    whole.set(piece, at);
    at += piece.length;
  }
  return whole;
}

/** The text `bytes` spell in UTF-8, or nothing where they spell none. A mark of the encoding before it is none of it, unless it is to be `exact`, as what is written back has to be. */
export function textOf(bytes: Uint8Array, exact = false): string | undefined {
  try {
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: exact }).decode(bytes);
  } catch {
    return undefined;
  }
}

/** The pictures one page shows, whose bytes are let go with it. */
export class Pictures {
  readonly #addresses: string[] = [];

  /** The picture `bytes` are by their `type`, or, where the browser finds none in them, what is there `instead`. */
  show(bytes: Uint8Array<ArrayBuffer>, type: string, name: string, instead: () => HTMLElement[]): HTMLImageElement {
    const address = URL.createObjectURL(new Blob([bytes], { type }));
    this.#addresses.push(address);
    const picture = el("img", { alt: name });
    picture.addEventListener("error", () => picture.replaceWith(...instead()));
    picture.src = address;
    return picture;
  }

  end(): void {
    for (const address of this.#addresses.splice(0)) URL.revokeObjectURL(address);
  }
}
