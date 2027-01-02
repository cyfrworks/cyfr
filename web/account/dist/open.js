// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
// Built from web/account/src by web/account/build.mjs: 4acbac0953089d66
(() => {
  // build_mark.js
  var BUILD = "4acbac0953089d66";
  var isOfThisBuild = (doc) => doc.querySelector('meta[name="build"]')?.content === BUILD;
  function showChanged(doc, reload) {
    const made = (tag, props) => Object.assign(doc.createElement(tag), props);
    const key = made("button", { type: "button", className: "primary", textContent: "Load it again" });
    key.addEventListener("click", reload);
    const title = made("h1", { textContent: "This page was changed meanwhile" });
    doc.querySelector("main").replaceChildren(title, key);
  }

  // browser_asks.js
  var ASKS = "If you have the app, let your browser open it. On Linux it may ask about \u201Cxdg-open\u201D instead of CYFR.";
  var ASKS_WITH_SIGNED = `${ASKS} If the app is not on this computer, press Cancel.`;

  // base64url.js
  function b64url(bytes) {
    const view = bytes instanceof ArrayBuffer ? new Uint8Array(bytes) : new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    let binary2 = "";
    for (const byte of view) binary2 += String.fromCharCode(byte);
    return btoa(binary2).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  }
  function fromB64url(text) {
    if (typeof text !== "string" || !/^[A-Za-z0-9_-]*$/.test(text)) throw new TypeError("not unpadded base64url");
    const base64 = text.replace(/-/g, "+").replace(/_/g, "/");
    const binary2 = atob(base64 + "=".repeat((4 - base64.length % 4) % 4));
    const bytes = new Uint8Array(binary2.length);
    for (let i = 0; i < binary2.length; i++) bytes[i] = binary2.charCodeAt(i);
    return bytes;
  }

  // encoding.js
  var MAX_INTEGER = Number.MAX_SAFE_INTEGER;
  function unb64(value, min, max = min) {
    if (typeof value !== "string") return null;
    let bytes;
    try {
      bytes = fromB64url(value);
    } catch (_error) {
      return null;
    }
    if (bytes.length < min || bytes.length > max || b64url(bytes) !== value) return null;
    return bytes;
  }

  // open_link.js
  var VERSION = "1";
  var MAX_BYTES = 1024;
  var SCHEME = "cyfr://link/";
  var isPort = (text) => /^[1-9][0-9]{0,4}$/.test(text) && Number(text) <= 65535;
  var is32 = (text) => unb64(text, 32) !== null;
  function kindOf(text) {
    if (/\/setup(?:[/#]|$)/.test(text)) return "setup";
    const [version, port, address, key, role, code, ...more] = text.split("/");
    if (/^[1-9][0-9]*$/.test(version) && version !== VERSION && port !== void 0) return "newer";
    const reaches = version === VERSION && isPort(port ?? "") && /^tc[A-Za-z0-9_-]+$/.test(address ?? "") && is32(key ?? "") && `${SCHEME}${version}/${port}/${address}/${key}`.length <= MAX_BYTES;
    if (!reaches || more.length > 0) return "broken";
    if (role === void 0) return "reaches";
    return role === "invite" && is32(code ?? "") ? "invitation" : "broken";
  }
  var appLink = (text) => SCHEME + text.replace("/invite/", "/invite#");

  // attempts.js
  var LIFETIME_MS = 24 * 60 * 60 * 1e3;

  // identity.js
  var SMALL_ORDER = [
    "00".repeat(32),
    "01" + "00".repeat(31),
    "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
    "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
    "ec" + "ff".repeat(30) + "7f",
    "ed" + "ff".repeat(30) + "7f",
    "ee" + "ff".repeat(30) + "7f"
  ];

  // network.js
  var ANSWER_MS = 15 * 1e3;

  // view.js
  var LONGEST_HOLD_S = 60 * 60;
  var $ = (doc, id) => doc.getElementById(id);
  var waitSaid = /* @__PURE__ */ new WeakMap();
  function only(doc, id) {
    const sections = [...doc.querySelectorAll("main > section")];
    const from = sections.find((section) => !section.hidden);
    for (const section of sections) section.hidden = section.id !== id;
    if (!from || ["opening", id].includes(from.id)) return;
    const heading = sections.find((section) => section.id === id).querySelector("h1");
    doc.title = heading.textContent;
    focusOn(heading);
  }
  function say(doc, id, text) {
    const element = $(doc, id);
    waitSaid.delete(element);
    element.textContent = text;
    element.hidden = text === "";
  }
  function focusOn(element) {
    element.tabIndex = -1;
    element.focus();
  }

  // pages/open.js
  var TITLES = {
    invitation: "You've been invited to a CYFR",
    reaches: "Open this CYFR in the app"
  };
  var isPhone = ({ userAgent, maxTouchPoints }) => /Android|iPhone|iPad|iPod/.test(userAgent) || userAgent.includes("Macintosh") && maxTouchPoints > 1;
  function shows(doc, env2) {
    $(doc, "phone").hidden = !env2.isPhone;
    for (const id of ["go", "computer", "get"]) $(doc, id).hidden = env2.isPhone;
    const text = env2.location.hash.slice(1);
    const shown = () => env2.location.hash.slice(1) === text;
    const kind = kindOf(text);
    for (const id of ["copied", "copy-error"]) say(doc, id, "");
    if (!TITLES[kind]) return only(doc, kind);
    $(doc, "link-title").textContent = TITLES[kind];
    say(doc, "opens", ASKS);
    $(doc, "go").onclick = () => env2.navigate(appLink(text));
    $(doc, "copy").onclick = async () => {
      for (const id of ["copied", "copy-error"]) say(doc, id, "");
      try {
        await env2.copy(`${env2.location.origin}/open#${text}`);
        say(doc, "copied", shown() ? "Copied." : "");
      } catch (_error) {
        if (shown()) say(doc, "copy-error", "The link could not be copied. Copy this page's whole address instead.");
      }
    };
    only(doc, "link");
  }

  // open.js
  var env = {
    isPhone: isPhone(navigator),
    location: window.location,
    navigate: (url) => window.location.assign(url),
    copy: (text) => navigator.clipboard.writeText(text)
  };
  if (isOfThisBuild(document)) {
    shows(document, env);
    window.addEventListener("hashchange", () => shows(document, env));
  } else {
    showChanged(document, () => window.location.reload());
  }
})();
