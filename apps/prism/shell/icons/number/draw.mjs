// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Draws the pictures with a number that Windows lays over the app's button in
// the taskbar (`src/notice/number.rs`): 1 to 9, and 9+ for all that are more.
// Chrome draws them, in the app's own letters.
//
//   node apps/prism/shell/icons/number/draw.mjs

import { readFile, writeFile } from "node:fs/promises";
import { createServer } from "node:http";

import { browser } from "../../../../../web/prism/test/browser.mjs";

const font = await readFile(new URL("../../../../../web/prism/app/static/nunito.woff2", import.meta.url));
const server = createServer(({ url }, answer) => {
  if (url === "/nunito.woff2") answer.writeHead(200, { "content-type": "font/woff2" }).end(font);
  else answer.writeHead(200, { "content-type": "text/html" }).end("<!doctype html><title>numbers</title>");
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const page = await browser();
await page.goto(`http://127.0.0.1:${server.address().port}/`);
for (const says of ["1", "2", "3", "4", "5", "6", "7", "8", "9", "9+"]) {
  const drawn = await page.call(/^http:\/\/127\.0\.0\.1:/, async (says) => {
    const face = new FontFace("Nunito", "url(/nunito.woff2)", { weight: "200 1000" });
    document.fonts.add(await face.load());
    const canvas = document.createElement("canvas");
    canvas.width = canvas.height = 32;
    const to = canvas.getContext("2d");
    to.fillStyle = "#a72c42";
    to.arc(16, 16, 16, 0, 2 * Math.PI);
    to.fill();
    to.fillStyle = "#ffffff";
    to.font = `900 ${says.length > 1 ? 20 : 25}px Nunito`;
    to.textAlign = "center";
    const { actualBoundingBoxAscent: above, actualBoundingBoxDescent: below } = to.measureText(says);
    to.fillText(says, 16, 16 + (above - below) / 2);
    return canvas.toDataURL("image/png").split(",")[1];
  }, says);
  await writeFile(new URL(`${says === "9+" ? "more" : says}.png`, import.meta.url), Buffer.from(drawn, "base64"));
}
await page.close();
server.close();
