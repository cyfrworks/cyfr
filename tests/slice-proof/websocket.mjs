// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The far end of a WebSocket (RFC 6455), as far as a chat app's gateway needs
// one: it says JSON, hears the JSON its client says, each whole in one frame
// and masked, and closes with a code.

import { createHash } from "node:crypto";

const [TEXT, CLOSE, PING, PONG] = [1, 8, 9, 10];

/** Opens the socket `request` asks for over `stream`, `first` being what came behind it. `heard` is handed all its client says, and `over` is called once it ends. */
export function opened(request, stream, first, { heard, over }) {
  const accept = createHash("sha1").update(`${request.headers["sec-websocket-key"]}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64");
  stream.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  const send = (kind, payload) => {
    const long = payload.length > 125;
    const head = Buffer.alloc(long ? 4 : 2);
    head[0] = 0x80 | kind;
    head[1] = long ? 126 : payload.length;
    if (long) head.writeUInt16BE(payload.length, 2);
    stream.write(Buffer.concat([head, payload]));
  };
  /** The first frame of `bytes` and how long it is, or nothing before all of it came. */
  const frame = (bytes) => {
    if (bytes.length < 4) return undefined;
    const long = (bytes[1] & 0x7f) === 126;
    const mask = long ? 4 : 2;
    const [from, length] = [mask + 4, long ? bytes.readUInt16BE(2) : bytes[1] & 0x7f];
    if (bytes.length < from + length) return undefined;
    return { kind: bytes[0] & 0x0f, payload: bytes.subarray(from, from + length).map((byte, at) => byte ^ bytes[mask + (at % 4)]), length: from + length };
  };
  let came = Buffer.alloc(0);
  const take = (piece) => {
    came = Buffer.concat([came, piece]);
    for (let next = frame(came); next; next = frame(came)) {
      came = came.subarray(next.length);
      if (next.kind === TEXT) heard(JSON.parse(Buffer.from(next.payload).toString()));
      else if (next.kind === PING) send(PONG, next.payload);
      // Whoever closed first, the other's word on it ends the stream.
      else if (next.kind === CLOSE) return void stream.end();
    }
  };
  stream.on("data", take).on("error", () => {}).once("close", over);
  take(first);
  return {
    say: (value) => send(TEXT, Buffer.from(JSON.stringify(value))),
    close(code) {
      const payload = Buffer.alloc(2);
      payload.writeUInt16BE(code);
      send(CLOSE, payload);
    },
  };
}
