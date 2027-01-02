// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Draws the app's picture smaller, from its own: that of a window on Linux
// (`src/windows.rs`), and that beside the clock of Windows and in a Linux panel
// (`src/tray.rs`), without a dot and with the one that says that something
// waits. Chrome draws them.
//
//   node apps/prism/shell/icons/draw.mjs

import { readFile, writeFile } from "node:fs/promises";
import { createServer } from "node:http";

import { browser } from "../../../../web/prism/test/browser.mjs";

const icon = await readFile(new URL("icon.png", import.meta.url));
const server = createServer(({ url }, answer) => {
  if (url === "/icon.png") answer.writeHead(200, { "content-type": "image/png" }).end(icon);
  else answer.writeHead(200, { "content-type": "text/html" }).end("<!doctype html><title>pictures</title>");
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const page = await browser();
await page.goto(`http://127.0.0.1:${server.address().port}/`);
for (const [called, size, waits] of [
  ["window", 256, false],
  ["tray/plain-32", 32, false],
  ["tray/waits-32", 32, true],
  ["tray/plain-64", 64, false],
  ["tray/waits-64", 64, true],
]) {
  const drawn = await page.call(/^http:\/\/127\.0\.0\.1:/, async (size, waits) => {
    const picture = new Image();
    picture.src = "/icon.png";
    await picture.decode();
    const canvas = document.createElement("canvas");
    canvas.width = canvas.height = size;
    const to = canvas.getContext("2d");
    to.imageSmoothingQuality = "high";
    to.drawImage(picture, 0, 0, size, size);
    if (waits) {
      const at = (radius) => {
        to.beginPath();
        to.arc(size * 0.76, size * 0.24, size * radius, 0, 2 * Math.PI);
        to.fill();
      };
      // It stands apart from whatever is under it.
      to.globalCompositeOperation = "destination-out";
      at(0.3);
      to.globalCompositeOperation = "source-over";
      to.fillStyle = "#e0405e";
      at(0.22);
    }
    return canvas.toDataURL("image/png").split(",")[1];
  }, size, waits);
  await writeFile(new URL(`${called}.png`, import.meta.url), Buffer.from(drawn, "base64"));
}
await page.close();
server.close();
