// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
// Built from web/account/src by web/account/build.mjs: 8c3f118be255b704
(() => {
  var __defProp = Object.defineProperty;
  var __export = (target, all) => {
    for (var name in all)
      __defProp(target, name, { get: all[name], enumerable: true });
  };

  // build_mark.js
  var BUILD = "8c3f118be255b704";
  var isOfThisBuild = (doc) => doc.querySelector('meta[name="build"]')?.content === BUILD;
  function showChanged(doc, reload) {
    const made = (tag, props) => Object.assign(doc.createElement(tag), props);
    const key = made("button", { type: "button", className: "primary", textContent: "Load it again" });
    key.addEventListener("click", reload);
    const title = made("h1", { textContent: "This page was changed meanwhile" });
    doc.querySelector("main").replaceChildren(title, key);
  }

  // base64url.js
  function b64url(bytes2) {
    const view = bytes2 instanceof ArrayBuffer ? new Uint8Array(bytes2) : new Uint8Array(bytes2.buffer, bytes2.byteOffset, bytes2.byteLength);
    let binary2 = "";
    for (const byte of view) binary2 += String.fromCharCode(byte);
    return btoa(binary2).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  }
  function fromB64url(text) {
    if (typeof text !== "string" || !/^[A-Za-z0-9_-]*$/.test(text)) throw new TypeError("not unpadded base64url");
    const base64 = text.replace(/-/g, "+").replace(/_/g, "/");
    const binary2 = atob(base64 + "=".repeat((4 - base64.length % 4) % 4));
    const bytes2 = new Uint8Array(binary2.length);
    for (let i = 0; i < binary2.length; i++) bytes2[i] = binary2.charCodeAt(i);
    return bytes2;
  }

  // encoding.js
  var Refusal = class extends Error {
    constructor(reason, detail = {}) {
      super(detail.field ? `${reason}: ${detail.field}` : reason);
      this.reason = reason;
      this.detail = detail;
    }
    /** The refusal as the vectors spell it: `{reason}` plus `field` or `kind` when it names one. */
    toJSON() {
      return { reason: this.reason, ...this.detail };
    }
  };
  var refuse = (reason, detail) => {
    throw new Refusal(reason, detail);
  };
  var invalid = (field) => refuse("invalid_field", { field });
  var MAX_INTEGER = Number.MAX_SAFE_INTEGER;
  var DEFAULT_PORTS = { http: 80, https: 443 };
  var HOST = /^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$/;
  var DIGEST = /^sha256:[0-9a-f]{64}$/;
  var IDENTIFIER = /^per_[0-9a-f]{64}$/;
  var PATH = /^(?:\/[A-Za-z0-9._~!$&'()*+,;=:@%-]+)*$/;
  var ORIGIN = /^(https?):\/\/([^/:?#@]+)(?::(0|[1-9][0-9]{0,4}))?/;
  var MAX_URL_BYTES = 2048;
  var MAX_HOME_BYTES = 300;
  var utf8 = (text) => new TextEncoder().encode(text);
  var b64 = b64url;
  function unb64(value, min, max = min) {
    if (typeof value !== "string") return null;
    let bytes2;
    try {
      bytes2 = fromB64url(value);
    } catch (_error) {
      return null;
    }
    if (bytes2.length < min || bytes2.length > max || b64url(bytes2) !== value) return null;
    return bytes2;
  }
  function hex(bytes2) {
    return Array.from(bytes2, (byte) => byte.toString(16).padStart(2, "0")).join("");
  }
  function fromHex(text) {
    return new Uint8Array(text.match(/../g).map((pair) => parseInt(pair, 16)));
  }
  async function sha256(bytes2) {
    return new Uint8Array(await crypto.subtle.digest("SHA-256", typeof bytes2 === "string" ? utf8(bytes2) : bytes2));
  }
  async function digestOf(bytes2) {
    return "sha256:" + hex(await sha256(bytes2));
  }
  function concat(...parts) {
    const out = new Uint8Array(parts.reduce((size, part) => size + part.length, 0));
    let at = 0;
    for (const part of parts) {
      out.set(part, at);
      at += part.length;
    }
    return out;
  }
  var isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
  var isDigest = (value) => typeof value === "string" && DIGEST.test(value);
  var isIdentifier = (value) => typeof value === "string" && IDENTIFIER.test(value);
  var isHost = (value) => typeof value === "string" && HOST.test(value);
  var isMs = (value) => Number.isSafeInteger(value) && value >= 0 && value <= MAX_INTEGER;
  function jcs(value) {
    return write(value, []);
  }
  function write(value, path) {
    if (typeof value === "boolean" || typeof value === "string") return JSON.stringify(value);
    if (typeof value === "number" && Number.isSafeInteger(value)) return JSON.stringify(value);
    if (Array.isArray(value)) return "[" + value.map((item) => write(item, path)).join(",") + "]";
    if (isObject(value)) {
      const names2 = Object.keys(value).sort();
      return "{" + names2.map((name) => JSON.stringify(name) + ":" + write(value[name], path.length ? path : [name])).join(",") + "}";
    }
    return invalid(path[0] ?? "");
  }
  function fields(map, required, optional = []) {
    const allowed = /* @__PURE__ */ new Set([...required, ...optional]);
    const unknown = Object.keys(map).sort().find((name) => !allowed.has(name));
    if (unknown !== void 0) refuse("unknown_field", { field: unknown });
    const missing = required.find((name) => !Object.hasOwn(map, name));
    if (missing !== void 0) refuse("missing_field", { field: missing });
  }
  function check(map, field, valid) {
    return valid(map[field]) ? map[field] : invalid(field);
  }
  function binary(map, field, min, max = min) {
    return unb64(map[field], min, max) ?? invalid(field);
  }
  function protocol(map, expected) {
    if (!Object.hasOwn(map, "protocol")) refuse("missing_field", { field: "protocol" });
    if (map.protocol !== expected) refuse("wrong_protocol");
  }
  function splitOrigin(value) {
    const match = ORIGIN.exec(value);
    if (!match || !HOST.test(match[2])) return null;
    const [whole, scheme, host, port] = match;
    if (port !== void 0 && (Number(port) > 65535 || Number(port) === DEFAULT_PORTS[scheme])) return null;
    return { origin: whole, host, rest: value.slice(whole.length) };
  }
  function isHome(value) {
    if (typeof value !== "string" || utf8(value).length > MAX_HOME_BYTES) return false;
    const split = splitOrigin(value);
    return split !== null && split.rest === "";
  }
  function isDirectoryUrl(value) {
    if (typeof value !== "string" || utf8(value).length > MAX_URL_BYTES) return false;
    const split = splitOrigin(value);
    return split !== null && PATH.test(split.rest) && !/%(?![0-9A-Fa-f]{2})/.test(split.rest);
  }
  function directoryOrigin(url) {
    const { origin, host } = splitOrigin(url);
    return { origin, host };
  }

  // webauthn.js
  var FIXED_BYTES = 37;
  var USER_PRESENT = 1;
  var USER_VERIFIED = 4;
  async function verifyAssertion(assertion, pub, challenge2, origin, rpId) {
    const client = clientData(assertion.client_data);
    if (!client) return "malformed";
    if (client.type !== "webauthn.get") return "wrong_type";
    if (client.challenge !== b64(challenge2)) return "wrong_challenge";
    if (client.origin !== origin) return "wrong_origin";
    if (client.crossOrigin === true) return "cross_origin";
    const data = assertion.authenticator_data;
    if (data.length < FIXED_BYTES) return "malformed";
    if (!same(data.subarray(0, 32), await sha256(rpId))) return "wrong_rp";
    if ((data[32] & USER_PRESENT) === 0) return "user_not_present";
    if ((data[32] & USER_VERIFIED) === 0) return "user_not_verified";
    return await signed(assertion, pub) ? "ok" : "bad_signature";
  }
  function clientData(bytes2) {
    try {
      const client = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes2));
      return isObject(client) ? client : null;
    } catch (_error) {
      return null;
    }
  }
  function same(a, b) {
    return a.length === b.length && a.every((byte, i) => byte === b[i]);
  }
  async function signed(assertion, pub) {
    const raw = derToRaw(assertion.signature);
    if (!raw) return false;
    const message = concat(assertion.authenticator_data, await sha256(assertion.client_data));
    try {
      const key = await crypto.subtle.importKey("raw", pub, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
      return await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, raw, message);
    } catch (_error) {
      return false;
    }
  }
  function derToRaw(der) {
    if (der.length < 8 || der[0] !== 48 || der[1] !== der.length - 2) return null;
    const r = integer(der, 2);
    const s = r && integer(der, r.next);
    if (!s || s.next !== der.length) return null;
    return concat(r.value, s.value);
  }
  function integer(der, at) {
    if (der[at] !== 2) return null;
    const size = der[at + 1];
    if (size < 1 || size > 33 || at + 2 + size > der.length) return null;
    let value = der.subarray(at + 2, at + 2 + size);
    if (value[0] >= 128) return null;
    if (value[0] === 0 && value.length > 1) {
      if (value[1] < 128) return null;
      value = value.subarray(1);
    }
    if (value.length > 32) return null;
    const padded = new Uint8Array(32);
    padded.set(value, 32 - value.length);
    return { value: padded, next: at + 2 + size };
  }

  // identity.js
  var PROTOCOL = "cyfr-identity/v2";
  var MAX_ENTRY_BYTES = 16384;
  var MAX_RECOVERY = 8;
  var MAX_KEYS = 64;
  var KINDS = ["genesis", "add_key", "remove_key", "recover", "add_recovery"];
  var KEY_BYTES = 32;
  var SIGNATURE_BYTES = 64;
  var POINT_BYTES = 65;
  var MAX_CREDENTIAL_ID_BYTES = 1023;
  var MAX_ASSERTION_BYTES = 16384;
  var SIGNER = /^(?:recovery:)?sha256:[0-9a-f]{64}$/;
  var COMMON = ["protocol", "kind", "seq", "at", "signer"];
  var KIND_FIELDS = {
    genesis: ["directory", "recovery"],
    add_key: ["prev", "key"],
    remove_key: ["prev", "kid"],
    recover: ["prev", "keys", "recovery"],
    add_recovery: ["prev", "recovery"]
  };
  var OPTIONAL_FIELDS = { add_key: ["aaguid"] };
  var AAGUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
  var PKCS8_ED25519 = [48, 46, 2, 1, 0, 48, 5, 6, 3, 43, 101, 112, 4, 34, 4, 32];
  var kid = (pub) => digestOf(pub);
  var recoverySigner = async (pub) => "recovery:" + await kid(pub);
  async function ed25519Key(seed) {
    if (!(seed instanceof Uint8Array) || seed.length !== KEY_BYTES) return null;
    const pkcs8 = new Uint8Array([...PKCS8_ED25519, ...seed]);
    const exported = await crypto.subtle.importKey("pkcs8", pkcs8, { name: "Ed25519" }, true, ["sign"]);
    const pub = unb64((await crypto.subtle.exportKey("jwk", exported)).x, KEY_BYTES);
    const key = await crypto.subtle.importKey("pkcs8", pkcs8, { name: "Ed25519" }, false, ["sign"]);
    pkcs8.fill(0);
    return { pub, sign: async (bytes2) => new Uint8Array(await crypto.subtle.sign("Ed25519", key, bytes2)) };
  }
  function userId(identifier2) {
    return isIdentifier(identifier2) ? fromHex(identifier2.slice(4)) : null;
  }
  function identifierForUserId(bytes2) {
    return bytes2 instanceof Uint8Array && bytes2.length === 32 ? "per_" + hex(bytes2) : null;
  }
  async function keyOf({ pub, credentialId }) {
    return credentialId ? { kid: await kid(pub), alg: "es256", kind: "passkey", pub: b64(pub), credential_id: b64(credentialId) } : { kid: await kid(pub), alg: "ed25519", kind: "device", pub: b64(pub) };
  }
  async function passkeyAdded({ pub, credentialId, aaguid }) {
    const key = await keyOf({ pub, credentialId });
    return aaguid ? { key, aaguid } : { key };
  }
  function genesis({ directory: directory2, recovery: recovery2, at, signer }) {
    return { protocol: PROTOCOL, kind: "genesis", seq: 0, at, signer, directory: directory2, recovery: recovery2 };
  }
  function next(state, kind, own, { at, signer }) {
    return { protocol: PROTOCOL, kind, prev: state.head, seq: state.seq + 1, at, signer, ...own };
  }
  function signingBytes(entry) {
    const { sig: _sig, ...unsigned } = entry;
    return utf8(jcs(unsigned));
  }
  var challenge = (entry) => sha256(signingBytes(entry));
  async function signWith(entry, key) {
    return { ...entry, sig: b64(await key.sign(signingBytes(entry))) };
  }
  function attach(entry, assertion) {
    return { ...entry, sig: assertionJSON(assertion) };
  }
  function assertionJSON({ authenticator_data, client_data, signature: signature2 }) {
    return { authenticator_data: b64(authenticator_data), client_data: b64(client_data), signature: b64(signature2) };
  }
  var hash = (entry) => digestOf(utf8(jcs(entry)));
  async function identifier(genesisEntry) {
    return "per_" + hex(await sha256(utf8(jcs(genesisEntry))));
  }
  async function walk(entries) {
    const { error, state, spoiled } = await follow(entries);
    if (error) return { error };
    return spoiled === void 0 ? { state } : { error: { index: spoiled, reason: "wrong_signer" } };
  }
  async function follow(entries) {
    if (!Array.isArray(entries) || entries.length === 0) return { error: { index: 0, reason: "empty" } };
    let state;
    let spoiled;
    for (const [index, entry] of entries.entries()) {
      try {
        const by = index > 0 && listed(state, entry?.signer)?.kind;
        state = index === 0 ? await begin(entry) : await extend(state, entry);
        if (entry.kind === "recover") spoiled = void 0;
        else if (by === "device") spoiled = index;
      } catch (error) {
        if (error instanceof Refusal) return { error: { index, ...error.toJSON() } };
        throw error;
      }
    }
    return { state, spoiled };
  }
  async function extend(state, map) {
    const entry = await read(map);
    if (entry.kind === "genesis") refuse("unexpected_genesis");
    if (map.prev !== state.head || map.seq !== state.seq + 1) refuse("broken_link");
    await authorized(map, state);
    await signed2(entry, await signerKey(map.signer, state), state.directory);
    const after = await applied(map, state);
    return { ...after, head: await hash(map), seq: map.seq };
  }
  async function begin(map) {
    const entry = await read(map);
    if (entry.kind !== "genesis") refuse("not_genesis");
    const pub = await listedRecovery(map.recovery, map.signer);
    await signed2(entry, pub && { recovery: pub }, map.directory);
    return {
      identifier: await identifier(map),
      directory: map.directory,
      head: await hash(map),
      seq: 0,
      keys: [],
      recovery: map.recovery
    };
  }
  async function authorized(map, state) {
    const { kind, signer } = map;
    if (signer.startsWith("recovery:")) {
      if (await listedRecovery(state.recovery, signer)) return;
    } else if (kind === "add_key" || kind === "remove_key" && signer !== map.kid) {
      if (listed(state, signer)) return;
    }
    refuse("wrong_signer");
  }
  var listed = (state, kidValue) => state.keys.find((key) => key.kid === kidValue);
  async function listedRecovery(recovery2, signer) {
    for (const pub of recovery2) if (await recoverySigner(unb64(pub, KEY_BYTES)) === signer) return unb64(pub, KEY_BYTES);
    return null;
  }
  async function signerKey(signer, state) {
    if (signer.startsWith("recovery:")) {
      const pub = await listedRecovery(state.recovery, signer);
      return pub && { recovery: pub };
    }
    const key = listed(state, signer);
    return key && { key };
  }
  async function signed2(entry, signer, directory2) {
    const sig = entry.sig;
    let ok = false;
    if (signer?.recovery && sig instanceof Uint8Array) ok = await ed25519(entry.map, sig, signer.recovery);
    else if (signer?.key?.alg === "ed25519" && sig instanceof Uint8Array) ok = await ed25519(entry.map, sig, unb64(signer.key.pub, KEY_BYTES));
    else if (signer?.key?.alg === "es256" && sig && !(sig instanceof Uint8Array)) {
      const { origin, host } = directoryOrigin(directory2);
      ok = await verifyAssertion(sig, unb64(signer.key.pub, POINT_BYTES), await challenge(entry.map), origin, host) === "ok";
    }
    if (!ok) refuse("wrong_signer");
  }
  async function ed25519(map, sig, pub) {
    try {
      const key = await crypto.subtle.importKey("raw", pub, { name: "Ed25519" }, false, ["verify"]);
      return await crypto.subtle.verify("Ed25519", key, sig, signingBytes(map));
    } catch (_error) {
      return false;
    }
  }
  async function applied(map, state) {
    switch (map.kind) {
      case "add_key":
        if (listed(state, map.key.kid)) refuse("duplicate_key");
        return { ...state, keys: [...state.keys, map.key] };
      case "remove_key":
        if (!listed(state, map.kid)) invalid("kid");
        return { ...state, keys: state.keys.filter((key) => key.kid !== map.kid) };
      case "recover":
        if (new Set(map.keys.map((key) => key.kid)).size !== map.keys.length) refuse("duplicate_key");
        return { ...state, keys: map.keys, recovery: map.recovery };
      case "add_recovery": {
        const after = new Set(map.recovery);
        if (!state.recovery.every((pub) => after.has(pub)) || map.recovery.length <= state.recovery.length) invalid("recovery");
        return { ...state, recovery: map.recovery };
      }
    }
  }
  async function read(map) {
    if (!isObject(map)) invalid("entry");
    if (utf8(jcs(map)).length > MAX_ENTRY_BYTES) refuse("too_large");
    protocol(map, PROTOCOL);
    if (!Object.hasOwn(map, "kind")) refuse("missing_field", { field: "kind" });
    if (!KINDS.includes(map.kind)) refuse("unknown_kind", { kind: map.kind });
    const kind = map.kind;
    fields(map, [...COMMON, ...KIND_FIELDS[kind], "sig"], OPTIONAL_FIELDS[kind]);
    check(map, "seq", kind === "genesis" ? (seq) => seq === 0 : isMs);
    check(map, "at", isMs);
    check(map, "signer", (signer) => typeof signer === "string" && SIGNER.test(signer));
    if (kind !== "genesis") check(map, "prev", isDigest);
    if (kind === "genesis") {
      check(map, "directory", isDirectoryUrl);
      recovery(map);
    } else if (kind === "add_key") {
      if (!await decodeKey(map.key)) invalid("key");
      if (Object.hasOwn(map, "aaguid") && !(map.key.kind === "passkey" && typeof map.aaguid === "string" && AAGUID.test(map.aaguid))) invalid("aaguid");
    } else if (kind === "remove_key") {
      check(map, "kid", isDigest);
    } else if (kind === "recover") {
      await keys(map);
      recovery(map);
    } else {
      recovery(map);
    }
    return { map, kind, sig: signature(map.sig) };
  }
  function recovery(map) {
    const list = map.recovery;
    if (!Array.isArray(list) || list.length === 0 || list.length > MAX_RECOVERY) invalid("recovery");
    if (list.some((pub) => !unb64(pub, KEY_BYTES)) || new Set(list).size !== list.length) invalid("recovery");
  }
  async function keys(map) {
    const list = map.keys;
    if (!Array.isArray(list) || list.length > MAX_KEYS) invalid("keys");
    for (const key of list) if (!await decodeKey(key)) invalid("keys");
  }
  async function decodeKey(map) {
    if (!isObject(map)) return false;
    try {
      if (map.alg === "ed25519" && map.kind === "device") {
        fields(map, ["kid", "alg", "kind", "pub"]);
        const pub = unb64(map.pub, KEY_BYTES);
        return pub !== null && map.kid === await kid(pub);
      }
      if (map.alg === "es256" && map.kind === "passkey") {
        fields(map, ["kid", "alg", "kind", "pub", "credential_id"]);
        const pub = unb64(map.pub, POINT_BYTES);
        return pub !== null && pub[0] === 4 && unb64(map.credential_id, 1, MAX_CREDENTIAL_ID_BYTES) !== null && map.kid === await kid(pub);
      }
    } catch (error) {
      if (error instanceof Refusal) return false;
      throw error;
    }
    return false;
  }
  function signature(sig) {
    if (typeof sig === "string") return unb64(sig, SIGNATURE_BYTES) ?? invalid("sig");
    if (!isObject(sig)) invalid("sig");
    try {
      fields(sig, ["authenticator_data", "client_data", "signature"]);
      return {
        authenticator_data: binary(sig, "authenticator_data", 1, MAX_ASSERTION_BYTES),
        client_data: binary(sig, "client_data", 1, MAX_ASSERTION_BYTES),
        signature: binary(sig, "signature", 1, MAX_ASSERTION_BYTES)
      };
    } catch (error) {
      if (error instanceof Refusal) invalid("sig");
      throw error;
    }
  }

  // ceremony.js
  var ES256 = -7;
  var LIMIT_MS = 2 * 60 * 1e3;
  var P256_SPKI = [
    48,
    89,
    48,
    19,
    6,
    7,
    42,
    134,
    72,
    206,
    61,
    2,
    1,
    6,
    8,
    42,
    134,
    72,
    206,
    61,
    3,
    1,
    7,
    3,
    66,
    0
  ];
  var ATTESTED = 64;
  var AAGUID_AT = 37;
  var AAGUID_BYTES = 16;
  function makerOf(response) {
    const data = typeof response.getAuthenticatorData === "function" ? bytes(response.getAuthenticatorData()) : null;
    if (!data || data.length < AAGUID_AT + AAGUID_BYTES || !(data[32] & ATTESTED)) return void 0;
    const aaguid = data.subarray(AAGUID_AT, AAGUID_AT + AAGUID_BYTES);
    if (aaguid.every((byte) => byte === 0)) return void 0;
    const h = hex(aaguid);
    return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
  }
  function bytes(buffer) {
    if (!buffer) return null;
    return buffer instanceof ArrayBuffer ? new Uint8Array(buffer.slice(0)) : new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength).slice();
  }
  async function within(limit, timers, ask) {
    const controller = new AbortController();
    let timer;
    const gaveUp = new Promise((_resolve, reject) => {
      timer = timers.setTimeout(() => {
        controller.abort();
        reject(new Refusal("timed_out"));
      }, limit);
    });
    try {
      return await Promise.race([ask(controller.signal), gaveUp]);
    } catch (error) {
      if (controller.signal.aborted) refuse("timed_out");
      throw error;
    } finally {
      timers.clearTimeout(timer);
    }
  }
  function passkeys(credentials, rpId, { limit = LIMIT_MS, timers = globalThis, signals = globalThis.PublicKeyCredential } = {}) {
    return {
      rpId,
      /**
       * Have the browser delete the passkey `credentialId` (base64url), or hide
       * it, for good: no account is opened by it and none ever will be. Not every
       * browser can (Chrome and Edge from 132 and Safari from 26 do, Firefox does
       * not), nor every password manager, and none says whether it did.
       */
      async unknown(credentialId) {
        await signals?.signalUnknownCredential?.({ rpId, credentialId }).catch(() => {
        });
      },
      /**
       * An assertion over `challenge` (bytes) by a passkey of this host,
       * restricted to the credential ids in `allow` when given. Resolves to
       * the identifier its user handle names (null when it names none), the
       * credential's raw id and the three signed byte fields.
       */
      async assert({ challenge: challenge2, allow }) {
        const publicKey = { challenge: challenge2, rpId, userVerification: "required" };
        if (allow) publicKey.allowCredentials = allow.map((id) => ({ type: "public-key", id }));
        const credential = await within(limit, timers, (signal) => credentials.get({ publicKey, signal }));
        const response = credential.response;
        const userHandle = bytes(response.userHandle);
        return {
          identifier: userHandle ? identifierForUserId(userHandle) : null,
          credentialId: bytes(credential.rawId),
          authenticatorData: bytes(response.authenticatorData),
          clientData: bytes(response.clientDataJSON),
          signature: bytes(response.signature)
        };
      },
      /**
       * A new discoverable passkey for the account whose identifier's digest
       * bytes are `userId`, shown as `name`. An authenticator keeps one such
       * passkey per host and `userId` and overwrites it with a new one (CTAP
       * 2.1 §6.1.2 step 17), so `exclude`, raw credential ids, names the
       * passkeys an authenticator must refuse to replace: one that holds any
       * of them refuses with an `InvalidStateError`. Resolves to its raw
       * credential id, its 65-byte P-256 point and, when the browser reports
       * one, its maker's `aaguid`; rejects for any other algorithm.
       */
      async create({ userId: userId2, name, challenge: challenge2, exclude = [] }) {
        const credential = await within(limit, timers, (signal) => credentials.create({
          signal,
          publicKey: {
            challenge: challenge2,
            rp: { id: rpId, name: "CYFR" },
            user: { id: userId2, name, displayName: name },
            pubKeyCredParams: [{ type: "public-key", alg: ES256 }],
            excludeCredentials: exclude.map((id) => ({ type: "public-key", id })),
            authenticatorSelection: { residentKey: "required", requireResidentKey: true, userVerification: "required" },
            attestation: "none"
          }
        }));
        const response = credential.response;
        const spki = bytes(response.getPublicKey());
        const p256 = response.getPublicKeyAlgorithm() === ES256 && spki?.length === P256_SPKI.length + 65 && P256_SPKI.every((byte, i) => spki[i] === byte);
        if (!p256) refuse("no_public_key");
        const made = { credentialId: bytes(credential.rawId), pub: spki.subarray(P256_SPKI.length) };
        const aaguid = makerOf(response);
        return aaguid ? { ...made, aaguid } : made;
      }
    };
  }

  // pages/device.js
  var device_exports = {};
  __export(device_exports, {
    goToDevice: () => goToDevice,
    isOver: () => isOver,
    readDevice: () => readDevice,
    run: () => run,
    showWayToApp: () => showWayToApp,
    signedFor: () => signedFor
  });

  // sign_in.js
  var PROTOCOL2 = "cyfr-sign-in/v1";
  var CHALLENGE_BYTES = 32;
  var MAX_FRAGMENT_BYTES = 32768;
  var REQUIRED = ["protocol", "purpose", "audience", "challenge", "expires_at"];
  var BY_PURPOSE = { sign_in: ["return"], confirm: ["return", "subject"], let_in: ["kid"] };
  var OPTIONAL = { sign_in: [], confirm: ["record", "title"], let_in: ["removed"] };
  var MAX_TITLE_BYTES = 255;
  function readRequest(map) {
    if (!isObject(map)) refuse("invalid_field", { field: "request" });
    protocol(map, PROTOCOL2);
    if (!Object.hasOwn(map, "purpose")) refuse("missing_field", { field: "purpose" });
    if (!Object.hasOwn(BY_PURPOSE, map.purpose)) refuse("invalid_field", { field: "purpose" });
    fields(map, [...REQUIRED, ...BY_PURPOSE[map.purpose]], OPTIONAL[map.purpose]);
    check(map, "audience", isHome);
    binary(map, "challenge", CHALLENGE_BYTES);
    check(map, "expires_at", isMs);
    if (map.purpose === "let_in") {
      check(map, "kid", isDigest);
      if (Object.hasOwn(map, "removed")) check(map, "removed", (value) => value === true);
      return map;
    }
    check(map, "return", (value) => isDirectoryUrl(value) && directoryOrigin(value).origin === map.audience);
    if (Object.hasOwn(map, "subject")) check(map, "subject", isDigest);
    if (Object.hasOwn(map, "record")) check(map, "record", isObject);
    if (Object.hasOwn(map, "title")) check(map, "title", isTitle);
    else if (Object.hasOwn(map, "record")) refuse("missing_field", { field: "title" });
    return map;
  }
  var isTitle = (value) => isText(value) && utf8(value).length <= MAX_TITLE_BYTES;
  function isText(value) {
    return typeof value === "string" && value !== "" && ![...value].some((c) => c.charCodeAt(0) < 32 || c.charCodeAt(0) === 127);
  }
  async function named(request) {
    if (request.purpose !== "confirm") return null;
    if (!Object.hasOwn(request, "record")) refuse("missing_field", { field: "record" });
    if (await digestOf(utf8(jcs(request.record))) !== request.subject) refuse("invalid_field", { field: "record" });
    const { preview } = request.record;
    const facts = isObject(preview) ? factsOf(preview) : null;
    const named2 = isObject(preview) && Object.hasOwn(preview, "resource") ? [preview.resource] : [];
    if (!facts || !named2.every(isText)) refuse("invalid_field", { field: "record" });
    const unsaid = named2.filter((on) => !facts.some(([, lines]) => lines.length === 1 && lines[0] === on));
    return { what: request.title, facts: [...facts, ...unsaid.map((on) => ["On", [on]])] };
  }
  function factsOf({ athanor, home, details = {}, labels }) {
    if (!isObject(details) || !isText(athanor) || !isText(home)) return null;
    const names2 = Object.keys(details).sort();
    const pairs = labels === void 0 ? names2.map((name) => [name, name]) : labels;
    if (!Array.isArray(pairs) || !pairs.every((pair) => Array.isArray(pair) && pair.length === 2 && pair.every(isText))) return null;
    if (JSON.stringify(pairs.map(([name]) => name).sort()) !== JSON.stringify(names2)) return null;
    const facts = [["CYFR", home], ...pairs.map(([name, label]) => [label, details[name]])].map(([label, value]) => [label, [value].flat()]);
    return facts.every(([, lines]) => lines.every(isText)) ? facts : null;
  }
  var digest = (request) => sha256(utf8(jcs(request)));
  function answer(request, { identifier: identifier2, credentialId, authenticatorData, clientData: clientData2, signature: signature2 }) {
    return {
      challenge: request.challenge,
      identifier: identifier2,
      credential_id: b64(credentialId),
      authenticator_data: b64(authenticatorData),
      client_data: b64(clientData2),
      signature: b64(signature2)
    };
  }
  function fragment(object) {
    return b64(utf8(jcs(object)));
  }
  function parseFragment(text) {
    if (typeof text !== "string") refuse("invalid_fragment");
    if (text.length > MAX_FRAGMENT_BYTES || utf8(text).length > MAX_FRAGMENT_BYTES) refuse("too_large");
    try {
      const bytes2 = fromB64url(text);
      if (b64(bytes2) !== text) refuse("invalid_fragment");
      const json = new TextDecoder("utf-8", { fatal: true }).decode(bytes2);
      const object = JSON.parse(json);
      if (!isObject(object) || jcs(object) !== json) refuse("invalid_fragment");
      return object;
    } catch (_error) {
      return refuse("invalid_fragment");
    }
  }

  // ../../../contracts/vectors/native_sign_in.json
  var native_sign_in_default = { limits: { attempt_ms: 6e5, clock_ms: 3e5, kept_ms: 864e5, attempt_bytes: 32 }, scheme: "works.cyfr.prism" };

  // native_sign_in.js
  var PROTOCOL3 = "cyfr-native-sign-in/v2";
  var VERSION = 2;
  var ATTEMPT_BYTES = 32;
  var KEY_BYTES2 = 32;
  var FIELDS = ["v", "attempt", "key", "expires_at"];
  var LONGEST_MS = native_sign_in_default.limits.attempt_ms + native_sign_in_default.limits.clock_ms;
  function endsInTime(expiresAt, now) {
    if (!(expiresAt - now <= LONGEST_MS)) refuse("ends_too_late");
  }
  async function readRequest2(map, now) {
    if (!isObject(map)) invalid("request");
    fields(map, FIELDS, ["account", "known"]);
    check(map, "v", (v) => v === VERSION);
    binary(map, "attempt", ATTEMPT_BYTES);
    const device = await keyOf({ pub: binary(map, "key", KEY_BYTES2) });
    check(map, "expires_at", isMs);
    if (Object.hasOwn(map, "account")) check(map, "account", isIdentifier);
    if (Object.hasOwn(map, "known")) check(map, "known", isDigest);
    endsInTime(map.expires_at, now);
    return { attempt: map.attempt, device, expiresAt: map.expires_at, account: map.account, known: map.known };
  }
  var asked = ({ attempt: attempt2, device: { kid: kid2 } }) => sha256(utf8(jcs({ protocol: PROTOCOL3, attempt: attempt2, kid: kid2 })));
  var back = (place) => `${native_sign_in_default.scheme}:/account/${place}`;
  var doneLink = ({ attempt: attempt2 }, signed3) => back(`done?attempt=${attempt2}&signed=${fragment(signed3)}`);
  var noneLink = ({ attempt: attempt2 }) => back(`none?attempt=${attempt2}`);

  // remembered.js
  var KEY = "cyfr-account";
  function remembered(storage2) {
    const read2 = () => {
      try {
        return JSON.parse(storage2.getItem(KEY)) ?? {};
      } catch (_error) {
        return {};
      }
    };
    const writes = ({ identifier: identifier2, key: { credential_id } }, more = {}) => {
      try {
        storage2.setItem(KEY, JSON.stringify({ identifier: identifier2, key: { credential_id }, ...more }));
      } catch (_error) {
      }
    };
    return {
      /** The account `identifier` was signed in to with its passkey `key`. */
      keep(account) {
        const { identifier: identifier2, asked: asked2 } = read2();
        writes(account, identifier2 === account.identifier && asked2 !== void 0 ? { asked: asked2 } : {});
      },
      /** Whoever is of `account`, signed in with its passkey, answered for the recovery code that was made at `at`. */
      answers: (account, at) => writes(account, { asked: at }),
      /** Whether who is of the account `identifier` answered here for the recovery code that was made at `at`. */
      answered(identifier2, at) {
        const held = read2();
        return held.identifier === identifier2 && held.asked === at;
      },
      /** The next page to ask is to ask for `key` of the account `identifier`, in place of whoever was here. */
      expects: (account) => writes(account, { expected: true }),
      /** `{identifier, key: {credential_id}}`, or null. One that is only expected is answered once. */
      account() {
        try {
          const { identifier: identifier2, key: { credential_id }, expected } = JSON.parse(storage2.getItem(KEY));
          if (expected) storage2.removeItem(KEY);
          return isIdentifier(identifier2) && unb64(credential_id, 1, 1023) ? { identifier: identifier2, key: { credential_id } } : null;
        } catch (_error) {
          return null;
        }
      },
      drop() {
        try {
          storage2.removeItem(KEY);
        } catch (_error) {
        }
      }
    };
  }

  // registry.js
  var PROTOCOL4 = "cyfr-registry-request/v2";
  var HANDLE_PROTOCOL = "cyfr-handle/v1";
  var MAX_BYTES = 16384;
  var LIFETIME_MS = 12e4;
  var ROUTES = {
    "handle.claim": "/v1/namespaces/personal/claim",
    "policy.accept": "/v1/legal/accept",
    "tokens.mint": "/v1/tokens/mint",
    "tokens.list": "/v1/tokens/list",
    "tokens.revoke": "/v1/tokens/revoke"
  };
  var PERSONAL = /^[a-z0-9]+(-[a-z0-9]+)*$/;
  var PUBLISHER_LABEL = /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/;
  var LABEL = /^[\x20-\x7E]{1,64}$/;
  var TOKEN_ID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
  var TOKEN = /^cyfr_pt_[a-z2-7]{52}$/;
  var TIME = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/;
  var slug = (value) => typeof value === "string" && value.includes(".") && value.length <= 253 && value.split(".").every((label) => PUBLISHER_LABEL.test(label));
  var REFUSALS = {
    REQUEST_MALFORMED: "request_malformed",
    WRONG_PROTOCOL: "wrong_protocol",
    WRONG_REGISTRY: "wrong_registry",
    UNKNOWN_OPERATION: "unknown_operation",
    REQUEST_EXPIRED: "expired",
    EXPIRY_TOO_FAR: "expiry_too_far",
    UNKNOWN_IDENTITY: "unknown_identity",
    DIRECTORY_UNAVAILABLE: "directory_unavailable",
    WRONG_DIRECTORY: "wrong_directory",
    BAD_SIGNATURE: "bad_signature",
    REPLAYED: "replayed",
    IDENTITY_BANNED: "banned",
    NOT_APPELLANT_OF_RECORD: "not_appellant",
    ACTION_NOT_FOUND: "action_not_found",
    APPEAL_TOO_EARLY: "appeal_too_early",
    NAMESPACE_UNOWNED: "namespace_unowned",
    SLUG_TAKEN: "handle_taken",
    ALREADY_CLAIMED: "has_other_handle",
    INVALID_USERNAME: "handle_invalid",
    RESERVED: "handle_reserved",
    NAMESPACE_RESERVED: "namespace_reserved",
    CLAIM_NOT_PENDING: "claim_not_pending",
    DNS_UNVERIFIED: "dns_unverified",
    DNS_TIMEOUT: "dns_timeout",
    POLICY_ACCEPTANCE_REQUIRED: "policy_required",
    RATE_LIMITED: "rate_limited",
    NOT_YOUR_NAMESPACE: "not_your_namespace",
    TOKEN_NOT_FOUND: "token_not_found",
    HANDLE_NOT_FOUND: "handle_not_found"
  };
  function isHandle(value) {
    return typeof value === "string" && value.length <= 39 && PERSONAL.test(value);
  }
  function isLabel(value) {
    return typeof value === "string" && LABEL.test(value);
  }
  function compose({ registry: registry2, operation, identifier: identifier2, signer, nonce, now, body }) {
    return {
      protocol: PROTOCOL4,
      registry: registry2,
      operation,
      identifier: identifier2,
      signer,
      nonce: b64(nonce),
      expires_at: now + LIFETIME_MS,
      body
    };
  }
  function signingBytes2(request) {
    const { sig: _sig, ...unsigned } = request;
    return utf8(jcs(unsigned));
  }
  async function signWith2(request, key) {
    const signed3 = { ...request, sig: b64(await key.sign(signingBytes2(request))) };
    return sent(signed3);
  }
  function sent(signed3) {
    const bytes2 = jcs(signed3);
    if (utf8(bytes2).length > MAX_BYTES) throw new Refusal("request_malformed");
    return bytes2;
  }
  function refusal(bytes2) {
    const envelope = parse(bytes2);
    const first = isObject(envelope) && Array.isArray(envelope.errors) ? envelope.errors[0] : null;
    if (!isObject(first) || !Object.hasOwn(REFUSALS, first.code) || typeof first.message !== "string") return "malformed_answer";
    try {
      jcs(envelope);
    } catch (_error) {
      return "malformed_answer";
    }
    return REFUSALS[first.code];
  }
  function nameAnswer(bytes2, identifier2, registry2) {
    const found = handleAnswer(bytes2, parse(bytes2)?.handle, registry2);
    return found.answer && found.answer.identifier !== identifier2 ? { error: "malformed_answer" } : found;
  }
  function handleAnswer(bytes2, handle, registry2) {
    const answer2 = parse(bytes2);
    if (isObject(answer2) && Object.hasOwn(answer2, "errors")) return { error: refusal(bytes2) };
    try {
      if (!isObject(answer2)) throw new Refusal("malformed_answer");
      fields(answer2, ["protocol", "registry", "handle", "identifier", "directory"]);
      const ok = answer2.protocol === HANDLE_PROTOCOL && answer2.registry === registry2 && answer2.handle === handle && isHost(registry2) && isHandle(handle) && isIdentifier(answer2.identifier) && isDirectoryUrl(answer2.directory);
      if (!ok) throw new Refusal("malformed_answer");
    } catch (error) {
      if (error instanceof Refusal) return { error: "malformed_answer" };
      throw error;
    }
    const { protocol: _protocol, ...result } = answer2;
    return { answer: result };
  }
  var LISTED = ["id", "label", "namespace", "created_at"];
  var isNamespace = (value) => isHandle(value) || slug(value);
  var isId = (value) => typeof value === "string" && TOKEN_ID.test(value);
  var listed2 = (token, more = {}) => {
    const { last_used_at: used, ...rest } = token;
    fields(rest, [...LISTED, ...Object.keys(more)]);
    const time = (value) => typeof value === "string" && TIME.test(value);
    check(token, "id", isId);
    check(token, "label", isLabel);
    check(token, "namespace", isNamespace);
    check(token, "created_at", time);
    if (used !== void 0) check(token, "last_used_at", time);
    for (const [key, valid] of Object.entries(more)) check(token, key, valid);
  };
  var TOKENS = {
    "tokens.mint": (answer2) => listed2(answer2, { token: (value) => typeof value === "string" && TOKEN.test(value) }),
    "tokens.list": (answer2) => {
      fields(answer2, ["namespaces", "tokens"]);
      for (const all of [check(answer2, "namespaces", Array.isArray), check(answer2, "tokens", Array.isArray)]) for (const one of all) if (!isObject(one)) throw new Refusal("malformed_answer");
      for (const { role, ...held } of answer2.namespaces) {
        fields(held, ["namespace", "kind"]);
        check(held, "namespace", held.kind === "personal" ? isHandle : slug);
        if (held.kind === "personal" ? role !== void 0 : held.kind !== "publisher" || !["admin", "member"].includes(role)) throw new Refusal("malformed_answer");
      }
      for (const token of answer2.tokens) listed2(token);
    },
    "tokens.revoke": (answer2) => {
      fields(answer2, ["id"]);
      check(answer2, "id", isId);
    }
  };
  function tokensAnswer(bytes2, operation) {
    const answer2 = parse(bytes2);
    if (isObject(answer2) && Object.hasOwn(answer2, "errors")) return { error: refusal(bytes2) };
    try {
      if (!isObject(answer2)) throw new Refusal("malformed_answer");
      jcs(answer2);
      TOKENS[operation](answer2);
    } catch (error) {
      if (error instanceof Refusal) return { error: "malformed_answer" };
      throw error;
    }
    return { answer: answer2 };
  }
  function parse(bytes2) {
    try {
      return JSON.parse(bytes2);
    } catch (_error) {
      return null;
    }
  }

  // attempts.js
  var PREFIX = "cyfr-account-attempt:";
  var NOTED = "cyfr-account-unfinished:";
  var LIFETIME_MS2 = 24 * 60 * 60 * 1e3;
  function attempts(storage2, now) {
    const keys2 = (prefix) => {
      try {
        return Array.from({ length: storage2.length }, (_, i) => storage2.key(i)).filter((key) => key?.startsWith(prefix));
      } catch (_error) {
        return [];
      }
    };
    const read2 = (key) => {
      try {
        return JSON.parse(storage2.getItem(key));
      } catch (_error) {
        return null;
      }
    };
    const waitsOf = (identifier2) => read2(PREFIX + identifier2)?.waits ?? {};
    const write2 = (key, value) => {
      try {
        storage2.setItem(key, JSON.stringify(value));
      } catch (_error) {
      }
    };
    const note = ({ identifier: identifier2, credential_id, name, told }) => write2(NOTED + identifier2, { identifier: identifier2, credential_id, name, told });
    const drop = (key) => {
      try {
        storage2.removeItem(key);
      } catch (_error) {
      }
    };
    const list = () => {
      const open = [];
      for (const key of keys2(PREFIX)) {
        const attempt2 = read2(key);
        if (attempt2 && typeof attempt2.created_at === "number" && now() - attempt2.created_at < LIFETIME_MS2) {
          open.push(attempt2);
          continue;
        }
        const made = attempt2?.add_key?.key?.credential_id;
        if (made) note({ ...attempt2, credential_id: made });
        drop(key);
      }
      return open.sort((a, b) => a.created_at - b.created_at);
    };
    return {
      /** The attempts still open, oldest first; expired or unreadable ones are removed. */
      list,
      /** When each refused request of the attempt `identifier` may be sent again, as any tab saved it. */
      waits: waitsOf,
      save(attempt2) {
        const waits = { ...waitsOf(attempt2.identifier) };
        for (const [request, until] of Object.entries(attempt2.waits ?? {})) waits[request] = Math.max(until, waits[request] ?? 0);
        write2(PREFIX + attempt2.identifier, { ...attempt2, waits });
      },
      remove(identifier2) {
        drop(PREFIX + identifier2);
      },
      /** The passkeys noted, each `{identifier, credential_id, name, told}`, those of attempts that are over by now among them. */
      passkeys() {
        list();
        return keys2(NOTED).map(read2).filter((noted) => noted?.identifier && noted.credential_id);
      },
      note,
      forget(identifier2) {
        drop(NOTED + identifier2);
      }
    };
  }

  // network.js
  var MAX_PAGES = 64;
  var ANSWER_MS = 15 * 1e3;
  var Unreachable = class extends Error {
    constructor() {
      super("unreachable");
    }
  };
  async function call(fetchFn, url, { method = "GET", body } = {}) {
    let response;
    let text;
    const controller = new AbortController();
    let timer;
    const late = new Promise((_resolve, reject) => {
      timer = setTimeout(() => {
        controller.abort();
        reject(new Unreachable());
      }, ANSWER_MS);
    });
    const answer2 = async () => {
      response = await fetchFn(url, {
        method,
        body,
        headers: body ? { "content-type": "application/json" } : {},
        credentials: "omit",
        cache: "no-store",
        referrerPolicy: "no-referrer",
        signal: controller.signal
      });
      text = await response.text();
    };
    try {
      await Promise.race([answer2(), late]);
    } catch (_error) {
      throw new Unreachable();
    } finally {
      clearTimeout(timer);
    }
    if (response.status >= 500) throw new Unreachable();
    let json;
    try {
      json = JSON.parse(text);
    } catch (_error) {
      json = null;
    }
    const said = response.headers.get("retry-after") ?? "";
    const wait = /^[1-9][0-9]*$/.test(said) && Number(said) * 1e3 <= LIFETIME_MS2 ? Number(said) : void 0;
    return { status: response.status, text, json, wait };
  }
  var refused = (reason, wait, detail = {}) => refuse(reason, reason === "rate_limited" ? { ...detail, wait } : detail);
  async function readConfig(origin, fetchFn) {
    const { status, json } = await call(fetchFn, `${origin}/account/config.json`);
    const valid = status === 200 && isObject(json) && isDirectoryUrl(json.directory) && isHome(json.registry) && (json.policy === null || isPolicy(json.policy));
    if (!valid) refuse("bad_config");
    return { directory: json.directory, registry: json.registry, policy: json.policy };
  }
  function isPolicy(policy) {
    return isObject(policy) && typeof policy.version === "string" && policy.version !== "" && typeof policy.url === "string" && /^https?:\/\//.test(policy.url);
  }
  async function readTerms(url, fetchFn) {
    const { status, json } = await call(fetchFn, url);
    const valid = status === 200 && isObject(json) && typeof json.title === "string" && json.title.trim() !== "" && typeof json.content_markdown === "string";
    if (!valid) refuse("bad_terms");
    return { title: json.title.trim(), markdown: json.content_markdown };
  }
  function directory(url, fetchFn) {
    const base = `${url}/directory/v1`;
    async function write2(path, entry) {
      const { status, json, wait } = await call(fetchFn, `${base}${path}`, { method: "POST", body: jcs(entry) });
      if (status === 200 && isObject(json) && ["created", "exists", "accepted"].includes(json.result)) return json;
      if (status < 400 || !isObject(json) || typeof json.error !== "string") throw new Unreachable();
      const { error, ...detail } = json;
      return refused(error, wait, detail);
    }
    return {
      url,
      /**
       * The account's log read from its genesis, page by page, and walked:
       * `{state, entries}`. Throws `gone` for a tombstoned account,
       * `not_found` for one the directory does not hold, `spoiled` for one that
       * a device's key changed, which who is `mending` it is given with
       * `spoiled`, and the walk's refusal for a log that does not verify or does
       * not reach its head.
       */
      async read(identifier2, { mending = false } = {}) {
        const entries = [];
        let after = -1;
        for (let pages = 0; pages < MAX_PAGES; pages++) {
          const { status, json, wait } = await call(fetchFn, `${base}/${identifier2}?after=${after}`);
          if (status === 410) refuse("gone");
          if (status === 404) refuse("not_found");
          if (status === 429) refused("rate_limited", wait);
          if (status !== 200 || !isObject(json) || json.identifier !== identifier2 || json.from !== after + 1 || !Array.isArray(json.entries)) refuse("invalid_page");
          entries.push(...json.entries);
          if (json.next === null) {
            const { error, state, spoiled } = await follow(entries);
            if (error) refuse("unverified", error);
            if (spoiled !== void 0 && !mending) refuse("spoiled");
            if (state.identifier !== identifier2 || state.head !== json.head || state.seq + 1 !== json.length) refuse("invalid_page");
            return { state, entries, spoiled: spoiled !== void 0 };
          }
          if (json.next !== after + json.entries.length || json.entries.length === 0) refuse("invalid_page");
          after = json.next;
        }
        return refuse("invalid_page");
      },
      /** Register a genesis: resolves to the directory's answer, `created` or `exists`. */
      register: (genesis2) => write2("/register", genesis2),
      /** Append one entry: resolves to `accepted` or `exists`; throws `stale_head`, `duplicate_key` and the rest. */
      append: (identifier2, entry) => write2(`/${identifier2}/append`, entry)
    };
  }
  function registry(origin, fetchFn) {
    const host = new URL(origin).hostname;
    const asked2 = async (path, read2) => {
      const { text, wait } = await call(fetchFn, `${origin}${path}`);
      const found = read2(text);
      return found.error === "rate_limited" ? refused(found.error, wait) : found;
    };
    return {
      host,
      /** The host entries are published to and got from, which is not this one's: the registry says it in its discovery. Undefined where it does not say. */
      async publishes() {
        const { status, json } = await call(fetchFn, `${origin}/.well-known/cyfr-registry.json`).catch(() => ({}));
        return status === 200 && isObject(json) && isHost(json.registry) ? json.registry : void 0;
      },
      /** Who holds `name`: `{answer}`, or `{error}` (`handle_not_found` for a free name). */
      handle: (name) => asked2(`/v1/handles/${encodeURIComponent(name)}`, (text) => handleAnswer(text, name, host)),
      /** The name `identifier` holds: `{answer}`, or `{error}` (`handle_not_found` for an account with none). */
      nameOf: (identifier2) => asked2(`/v1/identities/${identifier2}/handle`, (text) => nameAnswer(text, identifier2, host)),
      /** Send a signed operation's bytes: resolves to the registry's answer, or throws its refusal. */
      async send(operation, bytes2) {
        const { status, text, json, wait } = await call(fetchFn, `${origin}${ROUTES[operation]}`, { method: "POST", body: bytes2 });
        if (status >= 200 && status < 300) return json;
        return refused(refusal(text), wait);
      },
      /** Send the bytes of a signed `operation` about tokens: resolves to its answer, throws its refusal, or `Unreachable` for one that does not read, which may have been carried out. */
      async tokens(operation, bytes2) {
        const { text, wait } = await call(fetchFn, `${origin}${ROUTES[operation]}`, { method: "POST", body: bytes2 });
        const found = tokensAnswer(text, operation);
        if (found.error === "malformed_answer") throw new Unreachable();
        return found.answer ?? refused(found.error, wait);
      }
    };
  }

  // local_time.js
  var FORM = { day: "numeric", month: "short", year: "numeric", hour: "numeric", minute: "2-digit", timeZoneName: "short" };
  function shownTime(at, locale = void 0, seconds = false) {
    const date = at instanceof Date ? at : new Date(at);
    if (Number.isNaN(date.getTime())) return null;
    return date.toLocaleString(locale, seconds ? { ...FORM, second: "2-digit" } : FORM);
  }

  // browser_asks.js
  var ASKS = "If you have the app, let your browser open it. On Linux it may ask about \u201Cxdg-open\u201D instead of CYFR.";
  var ASKS_WITH_SIGNED = `${ASKS} If the app is not on this computer, press Cancel.`;

  // unfinished.js
  var LOCK = "cyfr-account-unfinished:";
  var THERE = ["gone", "spoiled", "unverified"];
  function unfinished(env2) {
    const { locks, passkeys: passkeys2 } = env2;
    const kept = attempts(env2.storage, env2.now);
    const isKept = (identifier2) => kept.list().some((attempt2) => attempt2.identifier === identifier2);
    const isDead = async ({ identifier: identifier2, credential_id }, directory2) => {
      if (!locks) return false;
      return locks.request(LOCK + identifier2, { ifAvailable: true }, async (lock) => {
        if (!lock || isKept(identifier2)) return false;
        const why = await directory2.read(identifier2).then(() => "there", (error) => THERE.includes(error.reason) ? "there" : error.reason);
        if (why === "there") kept.forget(identifier2);
        if (why !== "not_found") return false;
        await passkeys2.unknown(credential_id);
        return true;
      });
    };
    return {
      /** This page goes on with the account `identifier`, until it calls what is answered, or is gone. */
      begins(identifier2) {
        let ends;
        const over = new Promise((does) => ends = does);
        locks?.request(LOCK + identifier2, () => over).catch(() => {
        });
        return ends;
      },
      /** The names of the dead passkeys that nobody was told of yet, each told once. */
      async untold(directory2) {
        const names2 = [];
        for (const note of kept.passkeys().filter(({ told }) => !told)) {
          if (!await isDead(note, directory2)) continue;
          kept.note({ ...note, told: true });
          names2.push(note.name);
        }
        return names2;
      },
      /**
       * Why the passkey that was `picked` opens nothing, where this browser made
       * it: `never_finished` for a dead one, `unfinished` for one whose account
       * can be finished here. Undefined for any other, and where the service,
       * which `at()` resolves to, has its account or does not answer.
       */
      async why({ identifier: identifier2, credentialId }, at) {
        const note = kept.passkeys().find(({ credential_id }) => credential_id === b64(credentialId));
        if (!note && !isKept(identifier2)) return void 0;
        try {
          const directory2 = await at();
          if (note && await isDead(note, directory2)) return "never_finished";
          await directory2.read(identifier2);
        } catch (error) {
          if (error.reason === "not_found") return "unfinished";
        }
        return void 0;
      }
    };
  }

  // view.js
  var WORDS = {
    unreachable: "CYFR could not be reached. Check your connection and try again.",
    expired: "This request has expired.",
    too_large: "This link does not work here.",
    invalid_fragment: "This link does not work here.",
    bad_link: "This link does not work here.",
    sign_in_over: "This sign-in ran out of time. Start it again in the CYFR app.",
    ends_too_late: "The CYFR app did not just make this link. Start again in the app. If you did not start there, close this page.",
    no_request: "The CYFR app opens this page when you sign in there.",
    bad_config: "This page is not set up correctly. Try again later.",
    gone: "This account no longer exists.",
    not_found: "This account is not known here.",
    never_finished: "This passkey is for an account that was never finished. Delete it in your password manager and use your other one, or get your @name again.",
    unfinished: "This account is not finished yet. Go back to \u201CGet your @name\u201D in this browser and finish there.",
    no_such_account: "No account was found for this passkey. If you saved a recovery code for it, finish in the browser you began in. If not, use another passkey, or get your @name again.",
    code_of_none: "No account was found for this recovery code. If you were still getting your @name, go back to \u201CGet your @name\u201D in the browser you began in and type the code there.",
    no_account: "That passkey does not belong to an account here.",
    unverified: "This account cannot be used here: its list of keys does not check out.",
    spoiled: "This account was changed by a device alone, so it cannot be used as it is. Use your recovery code and replace everything.",
    unknown_passkey: "That passkey was removed. Use another one. If every passkey is lost, use your recovery code.",
    not_proven: "That passkey could not be checked. Try again.",
    name_taken: "That name is taken. Choose another.",
    name_reserved: "That name is reserved. Choose another.",
    name_empty: "Type your @name.",
    name_invalid: "Use lowercase letters, digits and single hyphens, 39 at most.",
    policy_changed: "The terms changed. Accept them to finish.",
    code_empty: "Type your recovery code.",
    not_a_code: "That is not a recovery code. Check what you typed.",
    typo: "That recovery code has a typo. Check each group.",
    code_replaced: "That recovery code no longer works.",
    other_code: "That recovery code is for another account.",
    codes_full: "Your account has 8 recovery codes, the most it can have. To start again with one, press Replace everything.",
    stale_head: "Your account changed meanwhile. Start again.",
    duplicate_key: "That is already on your account.",
    cancelled: "The passkey was not used. Try again.",
    none_yet: "No passkey was used. If you are new to CYFR, get your @name first. If you already have an @name, try again, or use another passkey, such as the one on your phone. If every passkey is lost, use your recovery code.",
    none_picked: "No passkey was used. Try again, or use another one, such as the one on your phone. If every passkey is lost, use your recovery code.",
    made_not_added: "A new passkey was made on your device but was not added to your account, so it signs in nowhere. Press Add a passkey to try again, or delete that passkey from your device.",
    already_held: "You have a passkey there already. Choose another password manager, device or security key. If you have none, use your recovery code.",
    held_here: "This account has a passkey there already. Try to use that one, or choose another device or a security key.",
    timed_out: "That took too long. Try again.",
    label_empty: "Give the key a name.",
    label_invalid: "Use plain letters, digits and signs for the name, 64 at most.",
    perhaps_made: "No answer came, so the key may have been made. Look again before you make another.",
    perhaps_ended: "No answer came, so the key may have ended. Look again.",
    not_your_namespace: "You may not publish under that name any more.",
    namespace_reserved: "Nothing can be published under that name now.",
    banned: "This account may not publish.",
    no_public_key: "This browser's passkeys do not work here. Use Safari, Chrome or Firefox.",
    rate_limited: "Too many tries. Wait a minute and try again."
  };
  var MALFORMED = ["missing_field", "unknown_field", "invalid_field", "wrong_protocol"];
  var UNSHOWN = "This page cannot show the whole change it is asked to sign, so nothing can be signed here.";
  function words(error, request) {
    if (error instanceof Unreachable) return WORDS.unreachable;
    if (error instanceof Refusal && ["record", "title"].includes(error.detail.field)) return request ? `${UNSHOWN} Ask for the change again at ${request.audience}.` : UNSHOWN;
    if (error instanceof Refusal && error.reason === "rate_limited" && error.detail.wait) return tooMany(error.detail.wait);
    if (error instanceof Refusal && MALFORMED.includes(error.reason)) return WORDS.bad_link;
    if (error instanceof Refusal && error.reason === "other_account") return `The CYFR app belongs to ${error.detail.name ?? "another account"}. Use a passkey of that account, or choose \u201CUse another account\u201D in the app.`;
    if (error instanceof Refusal && error.reason === "code_of_another") return `That recovery code is for another account than the CYFR app\u2019s. Type the code of ${error.detail.name ?? "the app\u2019s account"}, or choose \u201CUse another account\u201D in the app.`;
    if (error instanceof Refusal) return WORDS[error.reason] ?? "Something went wrong. Try again.";
    if (refusedPasskey(error)) return WORDS.cancelled;
    if (error?.name === "InvalidStateError") return WORDS.already_held;
    return "Something went wrong. Try again.";
  }
  var LONGEST_HOLD_S = 60 * 60;
  function tooMany(seconds) {
    if (seconds > LONGEST_HOLD_S) return "Too many tries. Come back later.";
    const [count, unit] = seconds <= 90 ? [seconds, "second"] : [Math.ceil(seconds / 60), "minute"];
    return `Too many tries. Try again in ${count} ${unit}${count === 1 ? "" : "s"}.`;
  }
  var $ = (doc, id) => doc.getElementById(id);
  var waiting = /* @__PURE__ */ new WeakMap();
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
    const element2 = $(doc, id);
    waitSaid.delete(element2);
    element2.textContent = text;
    element2.hidden = text === "";
  }
  function tell(doc, id, error, request) {
    say(doc, id, words(error, request));
    if (error.detail?.request) showWayBack(doc, error.detail.request);
  }
  function showWayBack(doc, request) {
    const again = $(doc, "start-again");
    again.textContent = `${request.purpose === "sign_in" ? "Start again at" : "Go back to"} ${request.audience}`;
    again.setAttribute("href", request.return);
    again.hidden = false;
  }
  var refusedPasskey = (error) => error?.name === "NotAllowedError" || error?.name === "AbortError";
  function holdFor(doc, buttons, errorId, error) {
    const wait = error.reason === "rate_limited" ? error.detail.wait : void 0;
    if (!wait || wait > LONGEST_HOLD_S) return;
    const held = { until: Date.now() + wait * 1e3 };
    for (const button of buttons) {
      waiting.set(button, held);
      button.setAttribute("aria-disabled", "true");
    }
    const element2 = $(doc, errorId);
    waitSaid.set(element2, held);
    setTimeout(() => {
      for (const button of buttons) {
        if (waiting.get(button) !== held) continue;
        waiting.delete(button);
        button.removeAttribute("aria-disabled");
      }
      if (waitSaid.get(element2) === held) say(doc, errorId, "You can try again now.");
    }, wait * 1e3);
  }
  function stillWaits(doc, button, errorId) {
    const held = waiting.get(button);
    if (!held) return false;
    const left = held.until - Date.now();
    if (left <= 0) {
      waiting.delete(button);
      button.removeAttribute("aria-disabled");
      return false;
    }
    say(doc, errorId, tooMany(Math.ceil(left / 1e3)));
    waitSaid.set($(doc, errorId), held);
    return true;
  }
  async function attempt(doc, button, errorId, action, holds = () => [button]) {
    if (stillWaits(doc, button, errorId) || button.getAttribute("aria-disabled") === "true") return;
    const others = [...doc.querySelectorAll("main :is(button, input, select, textarea)")].filter((other) => other !== button && !other.disabled);
    for (const other of others) other.disabled = true;
    button.setAttribute("aria-disabled", "true");
    say(doc, errorId, "");
    try {
      await action();
    } catch (error) {
      tell(doc, errorId, error);
      if (error.detail?.request) button.hidden = true;
      if (button.offsetParent === null) focusOn($(doc, errorId));
      holdFor(doc, holds(), errorId, error);
    } finally {
      if (!waiting.has(button)) button.removeAttribute("aria-disabled");
      for (const other of others) other.disabled = false;
    }
  }
  function showWays(doc, forNew) {
    for (const id of ["new-way", "have-title"]) $(doc, id).hidden = !forNew;
  }
  var saidOnWays = (doc, error) => error.reason === "none_picked" && !$(doc, "new-way").hidden ? new Refusal("none_yet") : error;
  function focusOn(element2) {
    element2.tabIndex = -1;
    element2.focus();
  }
  function keyRow(doc, { kid: kid2, label, current: current2 }, remove, says = { press: "Remove", question: `Remove ${label}? It stops working at every CYFR, usually within five minutes. So does every browser it signed in and every device it let in. In a browser of your own, sign in again. On a device of your own, confirm with a passkey again in the CYFR app.` }) {
    const made = (word, press) => {
      const button = doc.createElement("button");
      button.type = "button";
      button.textContent = word;
      button.setAttribute("aria-label", `${word} ${label}`);
      button.addEventListener("click", press);
      return button;
    };
    const row = doc.createElement("li");
    row.setAttribute("data-kid", kid2);
    const text = doc.createElement("span");
    text.textContent = label;
    row.append(text);
    if (current2) return row;
    const ask = made(says.press, () => {
      const question = doc.createElement("span");
      question.textContent = says.question;
      const yes = made(says.press, () => remove(yes));
      yes.className = "danger";
      const keep = made("Keep", () => {
        row.replaceChildren(text, ask);
        ask.focus();
      });
      row.replaceChildren(text, question, yes, keep);
      focusOn(question);
    });
    row.append(ask);
    return row;
  }
  function showRows(doc, rows) {
    const list = $(doc, "keys");
    const at = [...list.children].findIndex((row) => row.contains(doc.activeElement));
    list.replaceChildren(...rows);
    if (at >= 0) focusOn(rows[Math.min(at, rows.length - 1)] ?? $(doc, "no-keys") ?? list);
  }
  function factRow(doc, [label, lines]) {
    const term = doc.createElement("dt");
    term.textContent = label;
    const value = doc.createElement("dd");
    value.append(
      ...lines.map((line) => {
        const text = doc.createElement("bdi");
        text.textContent = line;
        return text;
      })
    );
    return [term, value];
  }
  function drawCode(doc, slot, code) {
    const groups = code.split("-");
    slot.replaceChildren(
      ...groups.flatMap((group, i) => i < groups.length - 1 ? [doc.createTextNode(`${group}-`), doc.createElement("wbr")] : [doc.createTextNode(group)])
    );
  }
  var copies = /* @__PURE__ */ new Map();
  function copiesCode(button, code, clipboard = globalThis.navigator?.clipboard) {
    button.textContent = "Copy";
    button.onclick = null;
    copies.delete(button);
    if (code === void 0) return;
    copies.set(button, code);
    button.onclick = async () => {
      try {
        await clipboard.writeText(code);
      } catch (_error) {
        return;
      }
      for (const [one, its] of copies) one.textContent = its === code ? "Copied" : "Copy";
    };
  }

  // passkey_makers.json
  var passkey_makers_default = {
    "fbfc3007-154e-4ecc-8c0b-6e020557d7bd": "Apple Passwords",
    "dd4ec289-e01d-41c9-bb89-70fa845d4bf2": "Apple Passwords",
    "ea9b8d66-4d01-1d21-3ce4-b6b48cb575d4": "Google Password Manager",
    "adce0002-35bc-c60a-648b-0b25f1f05503": "Chrome",
    "771b48fd-d3d4-4f74-9232-fc157ab0507a": "Edge",
    "d3452668-01fd-4c12-926c-83a4204853aa": "Microsoft Password Manager",
    "08987058-cadc-4b81-b6e1-30de50dcbe96": "Windows Hello",
    "9ddd1817-af5a-4672-a2b9-3e3dd95000a9": "Windows Hello",
    "6028b017-b1d4-4c02-b4b3-afcdafc96bb2": "Windows Hello",
    "53414d53-554e-4700-0000-000000000000": "Samsung Pass",
    "bada5566-a7aa-401f-bd96-45619a55120d": "1Password",
    "d548826e-79b4-db40-a3d8-11116f7e8349": "Bitwarden",
    "531126d6-e717-415c-9320-3d9aa6981239": "Dashlane",
    "50726f74-6f6e-5061-7373-50726f746f6e": "Proton Pass",
    "b84e4048-15dc-4dd0-8640-f4f60813c8af": "NordPass",
    "0ea242b4-43c4-4a1b-8b17-dd6d0b6baec6": "Keeper",
    "b78a0a55-6ef8-d246-a042-ba0f6d55050c": "LastPass",
    "f3809540-7f14-49c1-a8b3-8f813b225541": "Enpass",
    "fdb141b2-5d84-443e-8a35-4698c205a502": "KeePassXC",
    "cb69481e-8ff7-4039-93ec-0a2729a154a8": "YubiKey",
    "ee882879-721c-4913-9775-3dfcce97072a": "YubiKey",
    "19083c3d-8383-4b18-bc03-8f1c9ab2fd1b": "YubiKey",
    "ff4dac45-ede8-4ec2-aced-cf66103f4335": "YubiKey",
    "fa2b99dc-9e39-4257-8f92-4a30d23c4118": "YubiKey",
    "2fc0579f-8113-47ea-b116-bb5a8db9202a": "YubiKey",
    "d7781e5d-e353-46aa-afe2-3ca49f13332a": "YubiKey",
    "a25342c0-3cdc-4414-8e46-f4807fca511c": "YubiKey",
    "c5ef55ff-ad9a-4b9f-b580-adebafe026d0": "YubiKey",
    "a02167b9-ae71-4ac7-9a07-06432ebb6f1c": "YubiKey",
    "24673149-6c86-42e7-98d9-433fb5b73296": "YubiKey",
    "d8522d9f-575b-4866-88a9-ba99fa02f35b": "YubiKey Bio",
    "dd86a2da-86a0-4cbe-b462-4bd31f57bc6f": "YubiKey Bio",
    "7409272d-1ff9-4e10-9fc9-ac0019c124fd": "YubiKey Bio",
    "f8a011f3-8c0a-4d15-8006-17111f9edc7d": "Yubico Security Key",
    "b92c3f9a-c014-4056-887f-140a2501163b": "Yubico Security Key",
    "149a2021-8ef6-4133-96b8-81f8d5b7f1f5": "Yubico Security Key",
    "6d44ba9b-f6ec-2e49-b930-0c8fe920cb73": "Yubico Security Key",
    "b7d3f68e-88a6-471e-9ecf-2df26d041ede": "Yubico Security Key",
    "a4e9fc6d-4cbe-4758-b8ba-37598bb5bbaa": "Yubico Security Key",
    "e77e3c64-05e3-428b-8824-0cbeb04b829d": "Yubico Security Key",
    "42b4fb4a-2866-43b2-9bf7-6c6669c2e5d3": "Google Titan Security Key"
  };

  // pages/common.js
  async function here(env2) {
    const config = await readConfig(env2.origin, env2.fetch);
    if (new URL(config.directory).origin !== env2.origin) refuse("bad_config");
    return { config, directory: directory(config.directory, env2.fetch), registry: registry(config.registry, env2.fetch) };
  }
  var LONGEST_TIMER_MS = 2 ** 31 - 1;
  var proofOf = ({ authenticatorData, clientData: clientData2, signature: signature2 }) => ({ authenticator_data: authenticatorData, client_data: clientData2, signature: signature2 });
  async function pickedPasskey(env2, challenge2) {
    try {
      return await env2.passkeys.assert({ challenge: challenge2 });
    } catch (error) {
      if (refusedPasskey(error)) refuse("none_picked");
      throw error;
    }
  }
  async function answeredBy(env2, challenge2, own = null) {
    if (!own) {
      const picked = await pickedPasskey(env2, challenge2);
      const why = await unfinished(env2).why(picked, async () => (await here(env2)).directory);
      return why ? refuse(why) : picked;
    }
    const answer2 = await env2.passkeys.assert({ challenge: challenge2, allow: [unb64(own.key.credential_id, 1, 1023)] });
    return { ...answer2, identifier: own.identifier };
  }
  async function namedByPasskey(env2, dir, own = null, asked2 = env2.random(32)) {
    const picked = await answeredBy(env2, asked2, own);
    if (!picked.identifier) refuse("no_account");
    const { state, entries } = await dir.read(picked.identifier).catch((error) => {
      throw error.reason === "not_found" && !own ? new Refusal("no_such_account") : error;
    });
    const passkey = state.keys.find((key) => key.kind === "passkey" && key.credential_id === b64(picked.credentialId));
    if (!passkey) refuse("unknown_passkey");
    const { origin, host } = directoryOrigin(dir.url);
    if (await verifyAssertion(proofOf(picked), unb64(passkey.pub, 65), asked2, origin, host) !== "ok") refuse("not_proven");
    return { identifier: picked.identifier, state, entries, passkey, answer: picked };
  }
  function untilOver(doc, env2, expiresAt, ends) {
    let over = false;
    const isOver2 = () => {
      if (!over && env2.now() >= expiresAt) {
        over = true;
        ends();
      }
      return over;
    };
    const waits = () => isOver2() || env2.after(Math.min(expiresAt - env2.now(), LONGEST_TIMER_MS), waits);
    doc.addEventListener("visibilitychange", isOver2);
    waits();
    return isOver2;
  }
  function endsForApp(doc, env2, own, { expiresAt, none }) {
    const back2 = $(doc, "return");
    let link2;
    const ends = (section, leads) => {
      link2 = leads;
      env2.readdress(own);
      say(doc, "opens", section === "signed" ? ASKS_WITH_SIGNED : "");
      back2.hidden = false;
      back2.disabled = false;
      only(doc, section);
    };
    const isOver2 = untilOver(doc, env2, expiresAt, () => ends(link2 === void 0 ? "over" : "handed", none));
    back2.addEventListener("click", () => {
      isOver2();
      env2.navigate(link2);
    });
    return {
      isOver: isOver2,
      hands(signed3) {
        if (isOver2()) return;
        ends("signed", signed3);
        env2.navigate(signed3);
      }
    };
  }
  var ownId = ({ passkey }) => unb64(passkey.credential_id, 1, 1023);
  async function signedByPasskey(env2, session, entry) {
    const made = await env2.passkeys.assert({ challenge: await challenge(entry), allow: [ownId(session)] });
    return attach(entry, proofOf(made));
  }
  async function requestByPasskey(env2, registry2, session, operation, body) {
    const request = compose({
      registry: registry2.host,
      operation,
      identifier: session.identifier,
      signer: session.passkey.kid,
      nonce: env2.random(16),
      now: env2.now(),
      body
    });
    const made = await env2.passkeys.assert({ challenge: await sha256(signingBytes2(request)), allow: [ownId(session)] });
    if (env2.now() >= request.expires_at) refuse("timed_out");
    return sent({ ...request, sig: Object.fromEntries(Object.entries(proofOf(made)).map(([part, bytes2]) => [part, b64(bytes2)])) });
  }
  var deviceAdded = (env2, session, device) => signedByPasskey(env2, session, next(session.state, "add_key", { key: device }, { at: env2.now(), signer: session.passkey.kid }));
  async function shownName(place, identifier2) {
    const found = await place.registry.nameOf(identifier2);
    if (found.answer) return `@${found.answer.handle}`;
    return found.error === "handle_not_found" ? identifier2 : refuse(found.error);
  }
  var tail = (identifier2) => `\u2026${identifier2.slice(-8)}`;
  var accountSaid = ({ identifier: identifier2, called: called2 }) => called2 === identifier2 ? `(${tail(identifier2)})` : `${called2} (${tail(identifier2)})`;
  function showAccount(doc, id, { identifier: identifier2, called: called2 }) {
    $(doc, `${id}-name`).textContent = accountSaid({ identifier: identifier2, called: called2 });
    $(doc, `${id}-tail`).textContent = tail(identifier2);
  }
  async function newPasskey(env2, identifier2, name, exclude = []) {
    return passkeyAdded(await env2.passkeys.create({ userId: userId(identifier2), name, challenge: env2.random(32), exclude }));
  }
  var listedPasskeys = ({ keys: keys2 }) => keys2.filter(({ kind }) => kind === "passkey").map(({ credential_id }) => unb64(credential_id, 1, 1023));
  async function appendOnce(dir, identifier2, entry, retry, refused2 = () => {
  }) {
    if (retry) {
      const read2 = await dir.read(identifier2);
      const held = read2.entries[entry.seq];
      if (held && jcs(held) === jcs(entry)) return read2;
    }
    try {
      await dir.append(identifier2, entry);
    } catch (error) {
      if (error instanceof Refusal && error.reason !== "rate_limited") refused2();
      throw error;
    }
    return dir.read(identifier2);
  }
  function removing(env2, place, session, kid2) {
    let kept = null;
    return async () => {
      const retry = kept !== null;
      if (!retry) {
        const read3 = await stillListed(place, session);
        if (!read3.state.keys.some((key) => key.kid === kid2)) return read3;
        kept = await signedByPasskey(env2, session, next(read3.state, "remove_key", { kid: kid2 }, { at: env2.now(), signer: session.passkey.kid }));
      }
      const read2 = await appendOnce(place.directory, session.identifier, kept, retry, () => kept = null);
      kept = null;
      return read2;
    };
  }
  async function stillListed(place, { identifier: identifier2, passkey }) {
    const read2 = await place.directory.read(identifier2);
    return read2.state.keys.some(({ kid: kid2 }) => kid2 === passkey.kid) ? read2 : refuse("unknown_passkey");
  }
  var shortCode = (kid2) => kid2.slice("sha256:".length, "sha256:".length + 16).match(/.{4}/g).join(" ");
  var toldApart = (items, text, code) => items.map((item) => items.filter((other) => text(other) === text(item)).length > 1 ? `${text(item)} (${code(item)})` : text(item));
  function addedAt(entries) {
    const added = /* @__PURE__ */ new Map();
    for (const entry of entries) {
      if (entry.kind === "add_key") added.set(entry.key.kid, { at: entry.at, maker: passkey_makers_default[entry.aaguid] });
      if (entry.kind === "recover") for (const key of entry.keys) added.set(key.kid, { at: entry.at });
    }
    return added;
  }
  function listing({ state, entries }, current2 = null) {
    const added = addedAt(entries);
    const keys2 = state.keys.map(({ kid: kid2, kind }) => {
      const key = { kid: kid2, kind, ...added.get(kid2), current: kid2 === current2 };
      return { ...key, label: keyLabel(key) };
    });
    const labels = toldApart(keys2, ({ label }) => label, ({ kid: kid2 }) => shortCode(kid2));
    return keys2.map((key, at) => ({ ...key, label: labels[at] }));
  }
  function keyLabel({ kid: kid2, kind, maker, at, current: current2 }, locale = void 0) {
    const what = kind === "device" ? `Device ${shortCode(kid2)}` : maker ? `${maker} passkey` : "Passkey";
    return `${what}${current2 ? " (the passkey in use)" : ""}, added ${shownTime(at, locale)}`;
  }

  // pages/device.js
  var NAME_MS = 1e3;
  var FIRST = "First: who you are.";
  var SECOND = "Once more: this lets the app on this computer into your account.";
  async function readDevice(text, now) {
    if (text === "") refuse("no_request");
    try {
      return await readRequest2(parseFragment(text), now);
    } catch (error) {
      return refuse(error.reason === "ends_too_late" ? "ends_too_late" : "bad_link");
    }
  }
  var goToDevice = (env2, text) => env2.navigate(`device#${text}`);
  function showWayToApp(doc, request) {
    const again = $(doc, "start-again");
    again.textContent = "Return to the CYFR app";
    again.setAttribute("href", noneLink(request));
    again.hidden = false;
  }
  var isOver = (request, now) => now >= request.expiresAt;
  async function sessionOf(place, { identifier: identifier2, key }) {
    const { state } = await place.directory.read(identifier2);
    const passkey = state.keys.find((listed3) => listed3.kind === "passkey" && listed3.credential_id === key.credential_id);
    return passkey ? { identifier: identifier2, state, passkey } : refuse("unknown_passkey");
  }
  async function signedFor(env2, place, request, own, { asks: asks2 = () => {
  }, named: named2 = () => {
  } } = {}) {
    const inTime = () => {
      if (isOver(request, env2.now())) refuse("sign_in_over");
    };
    const lists = ({ state }) => state.keys.some(({ kind, kid: kid2 }) => kind === "device" && [request.device.kid, request.known].includes(kid2));
    inTime();
    let session = own && await sessionOf(place, own);
    if (session === null || lists(session)) {
      if (session === null) asks2(FIRST);
      session = await namedByPasskey(env2, place.directory, own, await asked(request));
      const { identifier: identifier2 } = session;
      if (request.account && identifier2 !== request.account) refuse("other_account", { name: await shownName(place, request.account).catch(() => null) });
      inTime();
      named2({ identifier: identifier2, key: session.passkey });
      if (lists(session)) return { proof: answer({ challenge: request.attempt }, session.answer) };
      asks2(SECOND);
    }
    const entry = await deviceAdded(env2, session, request.device);
    inTime();
    return { account: session.identifier, entry };
  }
  async function run(doc, env2) {
    let request;
    let place;
    let app = null;
    try {
      request = await readDevice(env2.location.hash.slice(1), env2.now());
      app = endsForApp(doc, env2, "device", { expiresAt: request.expiresAt, none: noneLink(request) });
      place = await here(env2);
    } catch (error) {
      if (app?.isOver()) return;
      say(doc, "refused-text", words(error));
      only(doc, "refused");
      return;
    }
    for (const page of ["new", "recover"]) $(doc, `${page}-link`).setAttribute("href", `${page}#device=${env2.location.hash.slice(1)}`);
    const memory = remembered(env2.storage);
    let own = memory.account();
    if (own && request.account && own.identifier !== request.account) own = null;
    const shows = async () => {
      if (own) {
        const { identifier: identifier2 } = own;
        const says = (called2) => own?.identifier === identifier2 && ($(doc, "who-name").textContent = accountSaid({ identifier: identifier2, called: called2 }));
        const name = shownName(place, identifier2).catch(() => identifier2);
        says(await Promise.race([name, new Promise((over) => setTimeout(over, NAME_MS, identifier2))]));
        name.then(says);
      }
      for (const id of ["who", "other-way"]) $(doc, id).hidden = own === null;
      $(doc, "new-way").hidden = own !== null || request.account !== void 0;
    };
    const forgets = () => {
      memory.drop();
      own = null;
      return shows();
    };
    await shows();
    if (app.isOver()) return;
    only(doc, "ask");
    $(doc, "other").addEventListener("click", async () => {
      say(doc, "ask-error", "");
      await forgets();
      focusOn($(doc, "ask-title"));
    });
    const use = $(doc, "use-passkey");
    use.addEventListener(
      "click",
      () => attempt(doc, use, "ask-error", async () => {
        try {
          const signed3 = await signedFor(env2, place, request, own, {
            asks: (what) => say(doc, "touch", what),
            named(account) {
              own = account;
              memory.keep(account);
            }
          });
          memory.keep(own);
          app.hands(doneLink(request, signed3));
        } catch (error) {
          if (app.isOver()) return;
          if (own && ["unknown_passkey", "not_found", "gone"].includes(error.reason)) await forgets();
          else await shows();
          throw saidOnWays(doc, error);
        } finally {
          say(doc, "touch", "");
        }
      })
    );
  }

  // pages/devices.js
  var devices_exports = {};
  __export(devices_exports, {
    CODE_ASKED_MS: () => CODE_ASKED_MS,
    addition: () => addition,
    run: () => run2
  });
  var CODE_ASKED_MS = 7 * 24 * 60 * 60 * 1e3;
  var codeMade = (entries) => entries.findLast(({ kind }) => ["genesis", "recover", "add_recovery"].includes(kind)).at;
  async function addition(env2, session, name, made = () => {
  }) {
    const own = await newPasskey(env2, session.identifier, name, listedPasskeys(session.state));
    const entry = next(session.state, "add_key", own, { at: env2.now(), signer: session.passkey.kid });
    made();
    try {
      return await signedByPasskey(env2, session, entry);
    } catch (_error) {
      return refuse("made_not_added");
    }
  }
  async function run2(doc, env2) {
    let place;
    try {
      place = await here(env2);
    } catch (error) {
      say(doc, "refused-text", words(error));
      only(doc, "refused");
      return;
    }
    only(doc, "ask");
    let session = null;
    let kept = null;
    const removals = /* @__PURE__ */ new Map();
    const note = () => say(doc, "add-note", kept ? "Press Add a passkey again to add the one you made." : "");
    const act = (button, action) => attempt(doc, button, "list-error", async () => {
      try {
        await action();
      } catch (error) {
        if (error.reason !== "unknown_passkey") throw error;
        session = null;
        kept = null;
        removals.clear();
        for (const id of ["code-kept", "code-lost"]) $(doc, id).hidden = true;
        only(doc, "ask");
        tell(doc, "ask-error", error);
      }
    }).then(note);
    const remove = (button, kid2) => act(button, async () => {
      if (!removals.has(kid2)) removals.set(kid2, removing(env2, place, session, kid2));
      session = { ...session, ...await removals.get(kid2)() };
      draw();
      say(doc, "removed-note", "Removed. Was your recovery code with it, on paper or in a file? Then whoever has it can still open your account. If you have it too, use it and press Replace everything.");
      $(doc, "removed-way").hidden = false;
    });
    const draw = () => {
      const rows = listing(session, session.passkey.kid).map((key) => keyRow(doc, key, (button) => remove(button, key.kid)));
      showRows(doc, rows);
      const at = codeMade(session.entries);
      $(doc, "code-question").hidden = env2.now() - at < CODE_ASKED_MS || memory.answered(session.identifier, at);
      say(doc, "removed-note", "");
      $(doc, "removed-way").hidden = true;
      only(doc, "list");
    };
    const memory = remembered(env2.storage);
    for (const [id, says] of [["code-yes", "code-kept"], ["code-no", "code-lost"]]) {
      $(doc, id).addEventListener("click", () => {
        memory.answers({ identifier: session.identifier, key: session.passkey }, codeMade(session.entries));
        $(doc, "code-question").hidden = true;
        $(doc, says).hidden = false;
        focusOn($(doc, says));
      });
    }
    const add = $(doc, "add-passkey");
    add.addEventListener(
      "click",
      () => act(add, async () => {
        const retry = kept !== null;
        if (!retry) {
          session = { ...session, ...await stillListed(place, session) };
          const confirms = () => say(doc, "add-note", "Now confirm with the passkey in use.");
          const name = await shownName(place, session.identifier).catch(() => session.identifier);
          kept = await addition(env2, session, name, confirms);
        }
        let read2;
        try {
          read2 = await appendOnce(place.directory, session.identifier, kept, retry, () => kept = null);
        } catch (error) {
          if (kept === null) refuse("made_not_added");
          throw error;
        }
        kept = null;
        session = { ...session, ...read2 };
        draw();
      })
    );
    const open = $(doc, "open");
    open.addEventListener(
      "click",
      () => attempt(doc, open, "ask-error", async () => {
        session = await namedByPasskey(env2, place.directory);
        draw();
        const { identifier: identifier2 } = session;
        say(doc, "whose", "");
        shownName(place, identifier2).then((name) => session?.identifier === identifier2 && say(doc, "whose", name), () => {
        });
      })
    );
  }

  // pages/new.js
  var new_exports = {};
  __export(new_exports, {
    Creation: () => Creation,
    run: () => run4
  });

  // recovery_code.js
  var PROTOCOL5 = "cyfr-recovery-code/v1";
  var PREFIX2 = "CYFR";
  var ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
  var DIGEST_BYTES = 32;
  var SECRET_BYTES = 32;
  var CHECK_BYTES = 6;
  var SYMBOLS = (DIGEST_BYTES + SECRET_BYTES + CHECK_BYTES) * 8 / 5;
  var GROUP = 8;
  async function encodeRecoveryCode(identifier2, secret, crypto2 = globalThis.crypto) {
    if (!/^per_[0-9a-f]{64}$/.test(identifier2)) throw new TypeError("not an identifier");
    if (!(secret instanceof Uint8Array) || secret.length !== SECRET_BYTES) throw new TypeError("not a secret");
    const digest2 = new Uint8Array(identifier2.slice(4).match(/../g).map((pair) => parseInt(pair, 16)));
    const check2 = new Uint8Array(await crypto2.subtle.digest("SHA-256", checked(digest2, secret))).subarray(0, CHECK_BYTES);
    const bytes2 = new Uint8Array([...digest2, ...secret, ...check2]);
    let symbols2 = "";
    let held = 0;
    let bits = 0;
    for (const byte of bytes2) {
      held = held << 8 | byte;
      bits += 8;
      while (bits >= 5) {
        bits -= 5;
        symbols2 += ALPHABET[held >> bits & 31];
        held &= (1 << bits) - 1;
      }
    }
    return [PREFIX2, ...symbols2.match(new RegExp(`.{${GROUP}}`, "g"))].join("-");
  }
  async function decodeRecoveryCode(text, crypto2 = globalThis.crypto) {
    if (typeof crypto2?.subtle?.digest !== "function") throw new TypeError("no WebCrypto");
    const bytes2 = symbols(text);
    if (!bytes2) return { error: "not_a_code" };
    const digest2 = bytes2.subarray(0, DIGEST_BYTES);
    const secret = bytes2.subarray(DIGEST_BYTES, DIGEST_BYTES + SECRET_BYTES);
    const check2 = bytes2.subarray(DIGEST_BYTES + SECRET_BYTES);
    const expected = new Uint8Array(await crypto2.subtle.digest("SHA-256", checked(digest2, secret))).subarray(0, CHECK_BYTES);
    if (!check2.every((byte, i) => byte === expected[i])) return { error: "typo" };
    return { identifier: `per_${hex2(digest2)}`, secret: b64url(secret) };
  }
  function symbols(text) {
    if (typeof text !== "string") return null;
    const stripped = text.replace(/[ \t\n\r-]/g, "");
    if (/[\u0080-\uffff]/.test(stripped)) return null;
    const upper = stripped.replace(/[a-z]/g, (letter) => letter.toUpperCase());
    if (!upper.startsWith(PREFIX2)) return null;
    const body = upper.slice(PREFIX2.length).replace(/O/g, "0").replace(/[IL]/g, "1");
    if (body.length !== SYMBOLS) return null;
    const bytes2 = new Uint8Array(SYMBOLS * 5 / 8);
    let held = 0;
    let bits = 0;
    let at = 0;
    for (const symbol of body) {
      const value = ALPHABET.indexOf(symbol);
      if (value < 0) return null;
      held = held << 5 | value;
      bits += 5;
      if (bits >= 8) {
        bits -= 8;
        bytes2[at++] = held >> bits & 255;
        held &= (1 << bits) - 1;
      }
    }
    return bytes2;
  }
  function checked(digest2, secret) {
    const protocol2 = new TextEncoder().encode(PROTOCOL5);
    const bytes2 = new Uint8Array(protocol2.length + 1 + digest2.length + secret.length);
    bytes2.set(protocol2);
    bytes2.set(digest2, protocol2.length + 1);
    bytes2.set(secret, protocol2.length + 1 + digest2.length);
    return bytes2;
  }
  function hex2(bytes2) {
    return Array.from(bytes2, (byte) => byte.toString(16).padStart(2, "0")).join("");
  }

  // recovery.js
  var SECRET_BYTES2 = 32;
  async function recoveryKey(secret) {
    const key = await ed25519Key(secret);
    return { ...key, pubText: b64(key.pub), signer: await recoverySigner(key.pub) };
  }
  async function drawRecovery(random) {
    const secret = random(SECRET_BYTES2);
    const key = await recoveryKey(secret);
    return { secret, key };
  }
  var codeFor = (identifier2, secret) => encodeRecoveryCode(identifier2, secret);
  async function readCode(text) {
    if (!text.trim()) refuse("code_empty");
    const read2 = await decodeRecoveryCode(text);
    if (read2.error) refuse(read2.error);
    return { identifier: read2.identifier, key: await recoveryKey(fromB64url(read2.secret)) };
  }

  // pages/sign.js
  var sign_exports = {};
  __export(sign_exports, {
    goBack: () => goBack,
    readSigned: () => readSigned,
    run: () => run3,
    showAsked: () => showAsked,
    sign: () => sign
  });

  // pages/let_in.js
  var BY_LINK = /^http:\/\/h-[a-z2-7]{22}([a-z2-7]{4})\.localhost(?::\d+)?$/;
  var letInLink = (signed3) => back(`let-in?answer=${fragment(signed3)}`);
  var calledHome = (audience) => {
    const [, end] = BY_LINK.exec(audience) ?? [];
    return end ? `Private link \u2026${end}` : audience;
  };
  async function letsIn(doc, env2, request) {
    endsInTime(request.expires_at, env2.now());
    const app = endsForApp(doc, env2, "sign", { expiresAt: request.expires_at, none: noneLink({ attempt: request.challenge }) });
    if (app.isOver()) return;
    $(doc, "what").textContent = request.removed ? "Let this removed computer back in?" : "Let this computer in?";
    $(doc, "what-facts").replaceChildren(...[["CYFR", [calledHome(request.audience)]], ["Code", [shortCode(request.kid)]]].flatMap((fact) => factRow(doc, fact)));
    $(doc, "what-by").textContent = "It can then read and do everything as you there, until you remove it.";
    $(doc, "care").hidden = false;
    $(doc, "recover-way").hidden = true;
    showWays(doc, false);
    only(doc, "ask");
    const button = $(doc, "use-passkey");
    button.addEventListener(
      "click",
      () => attempt(doc, button, "ask-error", async () => {
        if (app.isOver()) return;
        try {
          const made = await answeredBy(env2, await digest(request));
          if (!made.identifier) refuse("no_account");
          app.hands(letInLink(answer(request, made)));
        } catch (error) {
          if (!app.isOver()) throw error;
        }
      })
    );
  }

  // pages/sign.js
  function showAsked(doc, id, request, change) {
    $(doc, id).textContent = change ? change.what : `Sign in to ${request.audience}`;
    $(doc, `${id}-facts`).replaceChildren(...(change ? change.facts : []).flatMap((fact) => factRow(doc, fact)));
    $(doc, `${id}-by`).textContent = `Asked by ${request.audience}, where your answer goes. Close this page if you did not expect that.`;
  }
  function current(request, now) {
    if (now >= request.expires_at) refuse("expired", { request });
    return request;
  }
  function readSigned(text, now) {
    const request = readRequest(parseFragment(text));
    if (request.purpose === "let_in") refuse("bad_link");
    return current(request, now);
  }
  async function goBack(request, env2, answered) {
    current(request, env2.now());
    const url = await answered().finally(() => current(request, env2.now()));
    env2.navigate(url);
  }
  async function sign(request, env2, made = null) {
    await named(request);
    const challenge2 = await digest(request);
    const assertion = await answeredBy(env2, challenge2, made);
    if (!assertion.identifier) refuse("no_account");
    return `${request.return}#${fragment(answer(request, assertion))}`;
  }
  async function run3(doc, env2) {
    let request;
    try {
      request = readRequest(parseFragment(env2.location.hash.slice(1)));
      if (request.purpose === "let_in") return await letsIn(doc, env2, request);
      current(request, env2.now());
      showAsked(doc, "what", request, await named(request));
    } catch (error) {
      tell(doc, "refused-text", error, request);
      only(doc, "refused");
      return;
    }
    $(doc, "recover-link").setAttribute("href", `recover#request=${env2.location.hash.slice(1)}`);
    $(doc, "new-link").setAttribute("href", `new#request=${env2.location.hash.slice(1)}`);
    showWays(doc, request.purpose === "sign_in");
    only(doc, "ask");
    const isOver2 = untilOver(doc, env2, request.expires_at, () => {
      tell(doc, "refused-text", new Refusal("expired", { request }));
      only(doc, "refused");
    });
    const button = $(doc, "use-passkey");
    button.addEventListener(
      "click",
      () => attempt(doc, button, "ask-error", async () => {
        try {
          await goBack(request, env2, () => sign(request, env2));
        } catch (error) {
          if (!isOver2()) throw saidOnWays(doc, error);
        }
      })
    );
  }

  // markdown.js
  var HEADING = /^ {0,3}(#{1,6})[ \t]+(.*?)(?:[ \t]+#+)?[ \t]*$/;
  var QUOTE = /^ {0,3}> ?/;
  var ITEM = /^ {0,3}(?:[-*+]|(\d{1,9})[.)])[ \t]+(.*)$/;
  var LINK_TARGET = /^(?:https?:\/\/|mailto:)/i;
  var ESCAPED = /\\([!-/:-@[-`{-~])/y;
  var LINKED = /\[([^[\]\n]*)\]\(([^()\s]*)\)/y;
  var STRONG = /(\*\*|__)(?=\S)([\s\S]*?\S)\1/y;
  var EMPHASIS = /([*_])(?=\S)([\s\S]*?\S)\1/y;
  var MAX_DEPTH = 8;
  function markdown(doc, text) {
    return blocks(doc, String(text).split(/\r\n|\r|\n/), 0);
  }
  var starts = (line, depth) => HEADING.test(line) || depth < MAX_DEPTH && QUOTE.test(line) || ITEM.test(line);
  function blocks(doc, lines, depth) {
    const out = [];
    let i = 0;
    while (i < lines.length) {
      const line = lines[i];
      const heading = HEADING.exec(line);
      const item = ITEM.exec(line);
      if (line.trim() === "") {
        i++;
      } else if (heading) {
        out.push(element(doc, `h${Math.min(heading[1].length + 1, 6)}`, inline(doc, heading[2], 0, true)));
        i++;
      } else if (depth < MAX_DEPTH && QUOTE.test(line)) {
        const quoted = [];
        while (i < lines.length && QUOTE.test(lines[i])) quoted.push(lines[i++].replace(QUOTE, ""));
        out.push(element(doc, "blockquote", blocks(doc, quoted, depth + 1)));
      } else if (item) {
        const ordered = item[1] !== void 0;
        const items = [];
        while (i < lines.length) {
          const next2 = ITEM.exec(lines[i]);
          if (next2 && next2[1] !== void 0 === ordered) items.push([next2[2]]);
          else if (!next2 && /^[ \t]+\S/.test(lines[i])) items.at(-1).push(lines[i].trim());
          else break;
          i++;
        }
        out.push(element(doc, ordered ? "ol" : "ul", items.map((parts) => element(doc, "li", inline(doc, parts.join(" "), 0, true)))));
      } else {
        const words2 = [];
        while (i < lines.length && lines[i].trim() !== "" && !starts(lines[i], depth)) words2.push(lines[i++].trim());
        out.push(element(doc, "p", inline(doc, words2.join(" "), 0, true)));
      }
    }
    return out;
  }
  function inline(doc, text, depth, links) {
    const nodes = [];
    let plain = "";
    const flush = () => {
      if (plain) nodes.push(doc.createTextNode(plain));
      plain = "";
    };
    let at = 0;
    while (at < text.length) {
      const char = text[at];
      const intraword = char === "_" && at > 0 && /[\p{L}\p{N}]/u.test(text[at - 1]);
      const match = char === "\\" ? sticky(ESCAPED, text, at) : char === "[" && links ? sticky(LINKED, text, at) : (char === "*" || char === "_") && !intraword && depth < MAX_DEPTH ? sticky(STRONG, text, at) ?? sticky(EMPHASIS, text, at) : null;
      if (!match) {
        plain += char;
        at++;
        continue;
      }
      at += match[0].length;
      if (char === "\\") {
        plain += match[1];
        continue;
      }
      flush();
      if (char === "[") nodes.push(...link(doc, match[1], match[2], depth));
      else nodes.push(element(doc, match[1].length === 2 ? "strong" : "em", inline(doc, match[2], depth + 1, links)));
    }
    flush();
    return nodes;
  }
  function link(doc, label, target, depth) {
    const text = inline(doc, label, depth + 1, false);
    if (!LINK_TARGET.test(target)) return text;
    const a = element(doc, "a", text);
    a.setAttribute("href", target);
    a.setAttribute("target", "_blank");
    a.setAttribute("rel", "noopener noreferrer");
    return [a];
  }
  function sticky(pattern, text, at) {
    pattern.lastIndex = at;
    return pattern.exec(text);
  }
  function element(doc, tag, children) {
    const made = doc.createElement(tag);
    made.append(...children);
    return made;
  }

  // pages/new.js
  var STEPS = ["register", "append", "name", "done"];
  var NAME_REFUSED = { handle_taken: "name_taken", handle_reserved: "name_reserved", handle_invalid: "name_invalid" };
  var isNameRefused = (error) => error instanceof Refusal && Object.values(NAME_REFUSED).includes(error.reason);
  var TERMS = { box: "terms", link: "policy-link", version: "policy-version" };
  var TERMS_AGAIN = { box: "terms-again", link: "policy-again-link", version: "policy-again-version" };
  async function showTerms(doc, env2, policy, ids) {
    const link2 = $(doc, ids.link);
    const box = $(doc, ids.box);
    link2.href = policy.url;
    $(doc, ids.version).textContent = `, version ${policy.version.replace(/(-[0-9a-f]{8})[0-9a-f]{56}$/, "$1")}`;
    box.hidden = true;
    try {
      const { title, markdown: text } = await readTerms(policy.url, env2.fetch);
      box.replaceChildren(...markdown(doc, text));
      box.hidden = false;
      link2.textContent = title;
      link2.removeAttribute("href");
    } catch (_error) {
    }
  }
  function readName(typed) {
    const name = typed.trim().toLowerCase();
    if (!name) refuse("name_empty");
    return isHandle(name) ? name : refuse("name_invalid");
  }
  var Creation = class _Creation {
    /** A creation at this page's directory. */
    static async open(env2) {
      return new _Creation(env2, await here(env2));
    }
    constructor(env2, { config, directory: directory2, registry: registry2 }) {
      this.env = env2;
      this.config = config;
      this.directory = directory2;
      this.registry = registry2;
      this.attempts = attempts(env2.storage, env2.now);
      this.unfinished = unfinished(env2);
      this.key = null;
      this.attempt = null;
      this.ends = () => {
      };
      this.isUnsaved = false;
    }
    /** The name `typed`, which can be claimed: throws as `readName` does, or `name_taken`. */
    async check(typed) {
      const name = readName(typed);
      const found = await this.registry.handle(name);
      if (found.answer) refuse("name_taken");
      if (found.error !== "handle_not_found") refuse(found.error);
      return name;
    }
    /**
     * "That's me": draw the recovery secret, sign the genesis with
     * its key, create the passkey and sign its `add_key` and the two registry
     * requests, all held in memory, and resolve to the code to show. A
     * passkey the browser cannot make, or hands over without its key, rejects
     * here, before the code exists on screen, and leaves nothing behind. One
     * that is made is noted at once.
     */
    async begin(name) {
      const { secret, key } = await drawRecovery(this.env.random);
      try {
        const first = await signWith(genesis({ directory: this.config.directory, recovery: [key.pubText], at: this.env.now(), signer: key.signer }), key);
        const identifier2 = await identifier(first);
        const accepted = this.config.policy?.version ?? null;
        this.ends = this.unfinished.begins(identifier2);
        const { credentialId, pub, aaguid } = await this.env.passkeys.create({ userId: userId(identifier2), name: `@${name}`, challenge: this.env.random(32) });
        this.attempts.note({ identifier: identifier2, credential_id: b64(credentialId), name });
        const { state } = await walk([first]);
        const entry = next(state, "add_key", await passkeyAdded({ pub, credentialId, aaguid }), { at: this.env.now(), signer: key.signer });
        this.key = key;
        this.attempt = { identifier: identifier2, name, accepted, genesis: first, created_at: this.env.now() };
        this.attempt = {
          ...this.attempt,
          add_key: await signWith(entry, key),
          accept: accepted === null ? null : await this.signed("policy.accept", { policy_version: accepted }),
          claim: await this.signed("handle.claim", { handle: name }),
          step: "register"
        };
        const code = await codeFor(identifier2, secret);
        this.isUnsaved = true;
        return code;
      } catch (error) {
        this.leave();
        throw error;
      } finally {
        secret.fill(0);
      }
    }
    /** "I saved it": keep the attempt in this browser; it is sent next. */
    savedCode() {
      this.isUnsaved = false;
      this.attempts.save(this.attempt);
      this.attempts.forget(this.attempt.identifier);
    }
    /** Nobody goes on with the account here: what it is made with is gone from this page. */
    leave() {
      Object.assign(this, { key: null, attempt: null, isUnsaved: false });
      this.ends();
    }
    /** Continue the first of the attempts `kept` in this browser whose code the person typed. */
    async resume(kept, text) {
      const { identifier: identifier2, key } = await readCode(text);
      const attempt2 = kept.find((one) => one.identifier === identifier2) ?? refuse("other_code");
      this.ends();
      this.ends = this.unfinished.begins(identifier2);
      this.key = key;
      this.attempt = attempt2;
    }
    /** A new name for an account whose name the registry refused; its claim is signed when sent. */
    rename(name) {
      this.keep({ name, claim: null });
    }
    /** The person accepted the policy this page's configuration names now, the registry having asked for it. */
    acceptPolicy() {
      this.keep({ accepted: this.config.policy.version, accept: null });
    }
    /** The account made and its passkey, as `sign` takes them: no other the browser holds may answer for it. */
    made() {
      const { identifier: identifier2, add_key: { key } } = this.attempt;
      return { identifier: identifier2, key };
    }
    keep(fields2) {
      this.attempt = { ...this.attempt, ...fields2 };
      this.attempts.save(this.attempt);
    }
    /** Submit from the step reached, saving each step as it completes; resolves once the name is the account's. */
    async submit() {
      while (this.attempt.step !== "done") {
        await this[this.attempt.step]();
        this.attempt = { ...this.attempt, step: STEPS[STEPS.indexOf(this.attempt.step) + 1] };
        if (this.attempt.step === "done") this.attempts.remove(this.attempt.identifier);
        else this.attempts.save(this.attempt);
      }
      this.key = null;
    }
    async register() {
      await this.asks("register", () => this.directory.register(this.attempt.genesis));
    }
    async append() {
      await this.asks("append", () => this.directory.append(this.attempt.identifier, this.attempt.add_key));
    }
    // Send the attempt's request `what`, unless the server said to wait and that
    // is not over: then what is left of it is refused here. A wait longer than
    // the page holds a button for is not kept, nor one a changed clock makes so.
    async asks(what, send) {
      const { identifier: identifier2, waits = {} } = this.attempt;
      const left = Math.max(waits[what] ?? 0, this.attempts.waits(identifier2)[what] ?? 0) - this.env.now();
      if (left > 0 && left <= LONGEST_HOLD_S * 1e3) refuse("rate_limited", { wait: Math.ceil(left / 1e3) });
      try {
        return await send();
      } catch (error) {
        const wait = error.reason === "rate_limited" ? error.detail.wait : void 0;
        if (wait <= LONGEST_HOLD_S) this.keep({ waits: { ...this.attempt.waits, [what]: this.env.now() + wait * 1e3 } });
        throw error;
      }
    }
    async name() {
      const { identifier: identifier2, name } = this.attempt;
      const found = await this.asks("lookup", () => this.registry.handle(name));
      if (found.answer) {
        if (found.answer.identifier === identifier2) return;
        return this.claimed("name_taken");
      }
      if (found.error !== "handle_not_found") refuse(found.error);
      const { accepted, accept } = this.attempt;
      try {
        if (accepted !== null && !accept?.done) {
          await this.asks("accept", () => this.send("accept", "policy.accept", { policy_version: accepted }));
          this.keep({ accept: { ...this.attempt.accept, done: true } });
        }
        await this.asks("claim", () => this.send("claim", "handle.claim", { handle: name }));
      } catch (error) {
        if (error instanceof Refusal && error.reason === "has_other_handle") return this.claimed(error.reason);
        if (error instanceof Refusal && Object.hasOwn(NAME_REFUSED, error.reason)) return this.claimed(NAME_REFUSED[error.reason]);
        if (error instanceof Refusal && error.reason === "policy_required") {
          this.config = { ...this.config, policy: (await readConfig(this.env.origin, this.env.fetch)).policy };
          refuse("policy_changed");
        }
        throw error;
      }
    }
    // The account goes on with the name it has: another tab finished this attempt
    // with another one. An account with none is refused for `reason`.
    async claimed(reason) {
      const { answer: answer2, error } = await this.asks("lookup", () => this.registry.nameOf(this.attempt.identifier));
      if (!answer2) refuse(error === "handle_not_found" ? reason : error);
      this.keep({ name: answer2.handle });
    }
    // Send the kept request `field` once: it is marked sent, and saved,
    // before it goes, and one sent before or past its expiry is signed again
    // with the same body.
    async send(field, operation, body) {
      let kept = this.attempt[field];
      if (!kept || kept.sent || this.env.now() >= kept.expires_at) kept = await this.signed(operation, body);
      this.keep({ [field]: { ...kept, sent: true } });
      return this.registry.send(operation, kept.bytes);
    }
    // A registry request signed by the recovery key: the bytes sent and when they expire.
    async signed(operation, body) {
      const request = compose({
        registry: this.registry.host,
        operation,
        identifier: this.attempt.identifier,
        signer: this.key.signer,
        nonce: this.env.random(16),
        now: this.env.now(),
        body
      });
      return { bytes: await signWith2(request, this.key), expires_at: request.expires_at };
    }
  };
  async function run4(doc, env2) {
    const params = new URLSearchParams(env2.location.hash.slice(1));
    const device = params.get("device");
    let app = null;
    let request = null;
    let creation;
    try {
      if (device !== null) app = await readDevice(device, env2.now());
      if (params.get("request")) request = readRequest(parseFragment(params.get("request")));
      if (request && request.purpose !== "sign_in") refuse("bad_link");
      creation = await Creation.open(env2);
    } catch (error) {
      tell(doc, "refused-text", error);
      only(doc, "refused");
      return;
    }
    const nameInput = $(doc, "name");
    nameInput.value = params.get("name") ?? "";
    const { policy } = creation.config;
    const accept = $(doc, "accept");
    if (policy) showTerms(doc, env2, policy, TERMS);
    else $(doc, "acceptance").hidden = true;
    const create = $(doc, "create");
    const ready = () => {
      const accepted = accept.checked || !policy;
      const missing = !nameInput.value.trim() ? "Type your @name to go on." : accepted ? "" : "Accept the terms to go on.";
      say(doc, "create-waits", missing);
      create.disabled = missing !== "";
    };
    nameInput.addEventListener("input", ready);
    accept.addEventListener("change", ready);
    ready();
    if (request) {
      showAsked(doc, "return-what", request);
      $(doc, "continue").textContent = `Open ${request.audience}`;
    }
    let isReturnOver = () => false;
    const finish = () => {
      const account = { ...creation.made(), called: `@${creation.attempt.name}` };
      remembered(env2.storage).keep(account);
      if (app && !isOver(app, env2.now())) return goToDevice(env2, device);
      env2.readdress(request ? `sign#${params.get("request")}` : "devices");
      const ends = (section) => {
        showAccount(doc, section, account);
        only(doc, section);
      };
      if (app) {
        showWayToApp(doc, app);
        return ends("done-late");
      }
      if (!request) return ends("done");
      isReturnOver = untilOver(doc, env2, request.expires_at, () => {
        showWayBack(doc, request);
        ends("done-late");
      });
      if (!isReturnOver()) ends("done-return");
    };
    const acceptAgain = $(doc, "accept-again");
    const again = $(doc, "policy-again-submit");
    const readyAgain = () => again.disabled = !acceptAgain.checked;
    const askAgain = () => {
      acceptAgain.checked = false;
      readyAgain();
    };
    acceptAgain.addEventListener("change", readyAgain);
    askAgain();
    const retry = $(doc, "retry");
    const proceed = async () => {
      only(doc, "working");
      say(doc, "working-error", "");
      retry.hidden = true;
      try {
        await creation.submit();
        finish();
      } catch (error) {
        if (isNameRefused(error)) {
          say(doc, "rename-why", words(error));
          $(doc, "rename-name").value = "";
          only(doc, "rename");
          return;
        }
        if (error instanceof Refusal && error.reason === "policy_changed" && creation.config.policy) {
          showTerms(doc, env2, creation.config.policy, TERMS_AGAIN);
          askAgain();
          only(doc, "policy-again");
          return;
        }
        say(doc, "working-error", words(error));
        retry.hidden = false;
        holdFor(doc, [retry], "working-error", error);
        focusOn($(doc, "working-error"));
      }
    };
    creation.unfinished.untold(creation.directory).then((names2) => {
      if (names2.length === 0) return;
      const called2 = [...new Set(names2)].map((name) => `@${name}`).join(" and ");
      say(doc, "unfinished-note", `You did not finish getting ${called2}, so the passkey made for it opens nothing. If your password manager still has it, delete it there first.`);
    });
    const kept = creation.attempts.list();
    if (kept.length > 0) {
      $(doc, "resume-name").textContent = kept.map(({ name }) => `@${name}`).join(" or ");
      only(doc, "resume");
    } else {
      only(doc, "choose");
    }
    const resume = $(doc, "resume-continue");
    resume.addEventListener(
      "click",
      () => attempt(doc, resume, "resume-error", async () => {
        await creation.resume([...creation.attempts.list(), ...kept], $(doc, "resume-code").value);
        $(doc, "resume-code").value = "";
        await proceed();
      })
    );
    $(doc, "resume-new").addEventListener("click", () => only(doc, "choose"));
    create.addEventListener(
      "click",
      () => attempt(doc, create, "choose-error", async () => {
        const name = await creation.check(nameInput.value);
        const code = await creation.begin(name);
        drawCode(doc, $(doc, "code"), code);
        copiesCode($(doc, "copy"), code);
        env2.asksToLeave(true);
        only(doc, "show-code");
      })
    );
    env2.leaving(() => {
      if (!creation.isUnsaved) return;
      creation.leave();
      $(doc, "code").replaceChildren();
      copiesCode($(doc, "copy"));
      env2.anewAfter();
    });
    $(doc, "print").addEventListener("click", () => env2.print());
    const saved = $(doc, "saved");
    saved.addEventListener(
      "click",
      () => attempt(doc, saved, "code-error", async () => {
        creation.savedCode();
        env2.asksToLeave(false);
        $(doc, "code").replaceChildren();
        await proceed();
      })
    );
    retry.addEventListener("click", () => stillWaits(doc, retry, "working-error") ? void 0 : proceed());
    const rename = $(doc, "rename-submit");
    rename.addEventListener(
      "click",
      () => attempt(doc, rename, "rename-error", async () => {
        creation.rename(await creation.asks("lookup", () => creation.check($(doc, "rename-name").value)));
        await proceed();
      })
    );
    again.addEventListener(
      "click",
      () => attempt(doc, again, "policy-again-error", async () => {
        if (!acceptAgain.checked) return;
        creation.acceptPolicy();
        await proceed();
      })
    );
    const go = $(doc, "continue");
    go.addEventListener(
      "click",
      () => attempt(doc, go, "return-error", async () => {
        try {
          await goBack(request, env2, () => sign(request, env2, creation.made()));
        } catch (error) {
          if (!isReturnOver()) throw error;
        }
      })
    );
  }

  // pages/publishing.js
  var publishing_exports = {};
  __export(publishing_exports, {
    Keys: () => Keys,
    keyLine: () => keyLine,
    names: () => names,
    run: () => run5
  });
  var called = (namespace) => namespace.includes(".") ? namespace : `@${namespace}`;
  var when = (time) => shownTime(Date.parse(time));
  var names = (tokens) => toldApart(tokens, ({ label }) => label, ({ id }) => id.slice(0, 8));
  var keyLine = (name, { namespace, created_at, last_used_at }) => `${name}, for ${called(namespace)}, made ${when(created_at)}, ${last_used_at ? `last used ${when(last_used_at)}` : "never used"}`;
  var Keys = class {
    constructor(env2, place) {
      Object.assign(this, { env: env2, place, session: null, namespaces: [], tokens: [], unsure: null });
    }
    /** The namespaces the account may publish under and its keys, asked of the registry, once the passkey has named the account. */
    async open() {
      this.session ?? (this.session = await namedByPasskey(this.env, this.place.directory));
      const { namespaces, tokens } = await this.ask("tokens.list", {});
      Object.assign(this, { namespaces, tokens, unsure: null });
    }
    /** A new key of `namespace`, named `label`: resolves to its text, which nothing here keeps. */
    async make(label, namespace) {
      const { token, ...listed3 } = await this.change("perhaps_made", "tokens.mint", { label, namespace });
      this.tokens = [listed3, ...this.tokens];
      return token;
    }
    /** End the key `id`; one the registry has not as the account's any more has ended. */
    async end(id) {
      try {
        await this.change("perhaps_ended", "tokens.revoke", { id });
      } catch (error) {
        if (error.reason !== "token_not_found") throw error;
      }
      this.tokens = this.tokens.filter((token) => token.id !== id);
    }
    /** `ask` for what changes the list: with no answer nobody knows it, which `unsure` says, the refusal `reason`, until it is read again. */
    async change(reason, operation, body) {
      try {
        return await this.ask(operation, body);
      } catch (error) {
        if (!(error instanceof Unreachable)) throw error;
        this.unsure = new Refusal(reason);
        throw this.unsure;
      }
    }
    async ask(operation, body) {
      const { registry: registry2 } = this.place;
      try {
        return await registry2.tokens(operation, await requestByPasskey(this.env, registry2, this.session, operation, body));
      } catch (error) {
        if (error instanceof Refusal && error.reason === "expired") refuse("timed_out");
        if (refusedPasskey(error) || error.reason === "bad_signature") {
          const removed = await stillListed(this.place, this.session).then(() => false, ({ reason }) => reason === "unknown_passkey");
          if (removed) refuse("unknown_passkey");
        }
        throw error;
      }
    }
  };
  async function run5(doc, env2) {
    let keys2;
    try {
      keys2 = new Keys(env2, await here(env2));
    } catch (error) {
      tell(doc, "refused-text", error);
      only(doc, "refused");
      return;
    }
    only(doc, "ask");
    const { registry: registry2 } = keys2.place;
    const placed = (said) => Object.entries(said).forEach(([id, text]) => $(doc, id).textContent = text);
    placed({ "for-host": `the registry of ${registry2.host}`, "to-host": "of that registry", "to-address": "of that registry" });
    registry2.publishes().then((host) => host && placed({ "for-host": host, "to-host": host, "to-address": `https://${host}` }));
    const label = $(doc, "label");
    const namespace = $(doc, "namespace");
    const look = $(doc, "look");
    const makeKey = $(doc, "make-key");
    const draw = () => {
      const shown = names(keys2.tokens);
      const rows = keys2.tokens.map(
        (token, at) => keyRow(doc, { kid: token.id, label: keyLine(shown[at], token) }, (button) => act(button, () => keys2.end(token.id).then(draw)), {
          press: "End",
          question: `End ${shown[at]}? Nothing can be published with it any more. What is published stays.`
        })
      );
      $(doc, "no-keys").hidden = rows.length > 0;
      showRows(doc, rows);
      $(doc, "make").hidden = keys2.namespaces.length === 0;
      $(doc, "no-name").hidden = keys2.namespaces.length > 0;
      const chosen = namespace.value;
      namespace.replaceChildren(
        ...keys2.namespaces.map((held) => {
          const option = doc.createElement("option");
          option.value = held.namespace;
          option.textContent = called(held.namespace);
          return option;
        })
      );
      namespace.value = (keys2.namespaces.find((held) => held.namespace === chosen) ?? keys2.namespaces[0])?.namespace ?? "";
      only(doc, "list");
    };
    const act = async (button, action) => {
      await attempt(doc, button, "list-error", () => action().catch(anew));
      look.hidden = !keys2.unsure;
      makeKey.disabled = Boolean(keys2.unsure);
      if (!keys2.unsure) return;
      if ($(doc, "list-error").hidden) tell(doc, "list-error", keys2.unsure);
      if (button === makeKey) look.focus();
    };
    const anew = (error) => {
      if (error.reason !== "unknown_passkey") throw error;
      keys2 = new Keys(env2, keys2.place);
      only(doc, "ask");
      tell(doc, "ask-error", error);
    };
    const open = $(doc, "open");
    open.addEventListener("click", () => attempt(doc, open, "ask-error", () => keys2.open().then(draw).catch(anew)));
    look.addEventListener("click", () => act(look, () => keys2.open().then(draw)));
    const forget = () => {
      $(doc, "key").textContent = "";
      copiesCode($(doc, "copy"));
    };
    let left = 0;
    const make = async () => {
      const name = label.value.trim();
      if (!name) refuse("label_empty");
      if (!isLabel(name)) refuse("label_invalid");
      const before = left;
      const key = await keys2.make(name, namespace.value);
      label.value = "";
      draw();
      if (left !== before) return say(doc, "list-error", `You left this page before your new key could be shown. Make another, and end this one: ${name}`);
      $(doc, "key").textContent = key;
      copiesCode($(doc, "copy"), key);
      only(doc, "made");
    };
    makeKey.addEventListener("click", () => act(makeKey, make));
    $(doc, "saved").addEventListener("click", () => {
      forget();
      say(doc, "list-error", "");
      draw();
    });
    env2.leaving(() => {
      left++;
      forget();
      if (!$(doc, "made").hidden) draw();
    });
  }

  // pages/recover.js
  var recover_exports = {};
  __export(recover_exports, {
    Recovery: () => Recovery,
    run: () => run6
  });
  var AGAIN = "Now sign in again on each computer, and confirm with it once for each CYFR. If you lost a computer and have not removed it in your CYFR, do that as soon as you are in.";
  var Recovery = class _Recovery {
    /** The account a typed code recovers; throws `not_a_code`, `typo`, `code_replaced` or, where there is none, as before its person finished getting their @name, `code_of_none`. */
    static async open(env2, place, text) {
      const { identifier: identifier2, key } = await readCode(text);
      const recovery2 = new _Recovery(env2, place, identifier2, key);
      await recovery2.reread({ mending: true }).catch((error) => {
        throw error.reason === "not_found" ? new Refusal("code_of_none") : error;
      });
      return recovery2;
    }
    constructor(env2, place, identifier2, key) {
      Object.assign(this, { env: env2, place, identifier: identifier2, key, state: null, entries: null, spoiled: false, pending: null, landed: null, called: null });
    }
    /** The log as it is now, which must still list this code's key: throws `code_replaced`, and `spoiled` unless it is read to be mended. */
    async reread(mending) {
      const read2 = await this.place.directory.read(this.identifier, mending);
      if (!read2.state.recovery.includes(this.key.pubText)) refuse("code_replaced");
      Object.assign(this, read2);
    }
    /** How many passkeys came to the account since everything was replaced last, or null where it never was. The log says it, so the page does too when it is loaded again in between. */
    passkeysSinceReplaced() {
      const last = this.entries.map(({ kind }) => kind).lastIndexOf("recover");
      if (last < 0) return null;
      const [{ keys: keys2 }, ...after] = this.entries.slice(last);
      return [...keys2, ...after.flatMap(({ kind, key }) => kind === "add_key" ? [key] : [])].filter(({ kind }) => kind === "passkey").length;
    }
    /** What a person calls the account (`shownName`), asked until the registry says it: it is its identifier meanwhile, which keeps nobody from their account. */
    async name() {
      this.called ?? (this.called = await shownName(this.place, this.identifier).catch(() => null));
      return this.called ?? this.identifier;
    }
    /**
     * A new passkey for the account, shown as its name. It replaces none that
     * the account lists: an authenticator that holds one refuses to make it
     * (`held_here`), since the old one would be gone there before the new one is
     * on the account, which it may never be. The log is
     * read before the passkey is made and again after its prompt, which a
     * person may leave waiting. One made and then refused is on no account:
     * `made_not_added` says so; one whose entry's outcome is unknown stays
     * pending.
     */
    async addPasskey() {
      await this.reread();
      const own = await newPasskey(this.env, this.identifier, await this.name(), listedPasskeys(this.state)).catch((error) => {
        throw error?.name === "InvalidStateError" ? new Refusal("held_here") : error;
      });
      try {
        await this.reread();
        await this.submit(await this.sign("add_key", own));
      } catch (error) {
        if (this.pending) throw error;
        refuse("made_not_added");
      }
    }
    /** A key removed, unless something else removed it meanwhile. */
    async removeKey(kid2) {
      await this.reread();
      if (this.state.keys.some((key) => key.kid === kid2)) await this.submit(await this.sign("remove_key", { kid: kid2 }));
    }
    /** A new code and its key: the code is shown and saved before `addCode` or `replace` is given the key. */
    async drawCode() {
      const { secret, key } = await drawRecovery(this.env.random);
      const code = await codeFor(this.identifier, secret);
      secret.fill(0);
      return { code, key };
    }
    /** The log read again, which must have room for one more code: throws `codes_full`. */
    async roomForCode() {
      await this.reread();
      if (this.state.recovery.length >= MAX_RECOVERY) refuse("codes_full");
    }
    async addCode(key) {
      await this.roomForCode();
      return this.submit(await this.sign("add_recovery", { recovery: [...this.state.recovery, key.pubText] }));
    }
    /** Every key removed and the new code's `key` the only one: the account starts again from that code. */
    async replace(key) {
      await this.reread({ mending: true });
      return this.submit(await this.sign("recover", { keys: [], recovery: [key.pubText] }), key);
    }
    sign(kind, own) {
      return signWith(next(this.state, kind, own, { at: this.env.now(), signer: this.key.signer }), this.key);
    }
    /**
     * Append `entry`, then read the log again; with no entry, retry the one
     * still pending. Once it lands, `key` signs what follows. An entry stays
     * pending until a read shows it: after a lost response, a read that
     * failed, or an append the directory did not look at (`appendOnce`).
     */
    async submit(entry, key = this.key) {
      const retry = entry === void 0;
      if (!retry) this.pending = { entry, key };
      const landing = this.pending;
      const read2 = await appendOnce(this.place.directory, this.identifier, landing.entry, retry, () => this.pending = null);
      this.pending = null;
      Object.assign(this, read2, { landed: landing.entry, key: landing.key });
    }
  };
  async function run6(doc, env2) {
    let place;
    let app = null;
    let request = null;
    let change = null;
    const params = new URLSearchParams(env2.location.hash.slice(1));
    const device = params.get("device");
    try {
      if (device !== null) {
        app = await readDevice(device, env2.now());
        if (isOver(app, env2.now())) {
          showWayToApp(doc, app);
          refuse("sign_in_over");
        }
      }
      if (params.has("request")) {
        request = readSigned(params.get("request"), env2.now());
        change = await named(request);
      }
      place = await here(env2);
    } catch (error) {
      tell(doc, "refused-text", error, request);
      only(doc, "refused");
      return;
    }
    only(doc, "enter");
    let isAdded = false;
    const addedLate = () => {
      say(doc, "over-note", "");
      only(doc, "added-late");
      $(doc, "start-again").className = "button primary";
    };
    const isLate = (app || request) && untilOver(doc, env2, app ? app.expiresAt : request.expires_at, () => {
      const isLeft = doc.activeElement === $(doc, "have-link");
      for (const id of ["make-for", "have-way"]) $(doc, id).hidden = true;
      if (app) showWayToApp(doc, app);
      else showWayBack(doc, request);
      if (change) $(doc, "late-says").textContent = "The request ran out of time meanwhile. Go back and ask for it again:";
      if (isAdded) return addedLate();
      const what = app ? "The sign-in in the CYFR app" : change ? "The request" : "The sign-in";
      say(doc, "over-note", `${what} ran out of time. You can still add a passkey here, and then ${change ? "go back and ask for it again" : "start it again there"}.`);
      $(doc, "start-again").className = "button";
      if (isLeft) focusOn($(doc, "over-note"));
    });
    let recovery2 = null;
    let afterSaved = null;
    let unfinished2 = null;
    const retry = $(doc, "retry");
    const asksToReplace = (is) => {
      $(doc, "replace").hidden = is;
      $(doc, "replacing").hidden = !is;
    };
    const draw = () => {
      const rows = listing(recovery2).map((key) => keyRow(doc, key, (button) => act(button, () => recovery2.removeKey(key.kid))));
      $(doc, "no-keys").hidden = rows.length > 0;
      showRows(doc, rows);
      const { kind } = recovery2.landed ?? {};
      say(doc, "removed-note", kind === "remove_key" ? "Removed. Was your recovery code with it, on paper or in a file? Then whoever has it can still open your account: press Replace everything." : "");
      const since = recovery2.passkeysSinceReplaced();
      const added = since === 1 ? `Your passkey is added. ${AGAIN}` : "Your passkey is added. Your recovery code still works.";
      say(doc, "added-note", since === 0 ? "Everything is replaced. Your old recovery code opens nothing any more: throw it away. Now add a passkey." : kind === "add_key" ? added : "");
      asksToReplace(false);
      for (const id of ["listed", "adding", "codes"]) $(doc, id).hidden = recovery2.spoiled;
      say(doc, "spoiled", recovery2.spoiled ? "This account was changed by a device alone, so it cannot be used as it is. Replace everything, and it can be used again." : "");
      only(doc, "account");
    };
    const goAhead = () => (request || device !== null) && !recovery2.spoiled ? welcome() : draw();
    const retryFirst = () => {
      if (retry.hidden) return false;
      if (!stillWaits(doc, retry, "account-error")) say(doc, "account-error", "Press Try again first.");
      return true;
    };
    const submits = (button, action) => attempt(
      doc,
      button,
      "account-error",
      async () => {
        retry.hidden = true;
        try {
          await action();
        } catch (error) {
          if (error.reason === "stale_head") await recovery2.reread({ mending: true }).then(draw, () => {
          });
          const unsent = unfinished2 && (error instanceof Unreachable || error.reason === "rate_limited");
          retry.hidden = !recovery2.pending && !unsent;
          if (unfinished2) {
            if (retry.hidden) unfinished2 = null;
            say(doc, "code-note", unfinished2 ? "Keep both recovery codes until this is done. The new one may not work yet." : `Your new recovery code does not work.${error.reason === "codes_full" ? "" : " Make another."}`);
          }
          throw error;
        }
        unfinished2 = null;
        say(doc, "code-note", "");
        await goAhead();
      },
      () => retry.hidden ? [button] : [retry, button]
    );
    const act = (button, action) => retryFirst() ? void 0 : submits(button, action);
    const forgetsOthers = () => {
      const memory = remembered(env2.storage);
      if (memory.account()?.identifier !== recovery2.identifier) memory.drop();
    };
    const enter = $(doc, "enter-code");
    enter.addEventListener(
      "click",
      () => attempt(doc, enter, "enter-error", async () => {
        const opened = await Recovery.open(env2, place, $(doc, "code-input").value);
        if (app?.account && opened.identifier !== app.account) refuse("code_of_another", { name: await shownName(place, app.account).catch(() => null) });
        recovery2 = opened;
        forgetsOthers();
        await goAhead();
        $(doc, "code-input").value = "";
      })
    );
    const welcome = async () => {
      $(doc, "make-name").textContent = await recovery2.name();
      if (device !== null) $(doc, "make-what").textContent = "Sign in to the CYFR app";
      else for (const id of ["make-what", "added-what"]) showAsked(doc, id, request, change);
      $(doc, "have-link").setAttribute("href", request ? `sign#${params.get("request")}` : `device#${device}`);
      only(doc, "make");
    };
    $(doc, "have-link").addEventListener("click", () => {
      forgetsOthers();
      const memory = remembered(env2.storage);
      const passkeys2 = recovery2.state.keys.filter(({ kind }) => kind === "passkey");
      if (app && passkeys2.length === 1 && memory.account() === null) memory.expects({ identifier: recovery2.identifier, key: passkeys2[0] });
    });
    const go = $(doc, "continue");
    const goOn = () => attempt(doc, go, "return-error", async () => {
      try {
        await goBack(request, env2, () => sign(request, env2, { identifier: recovery2.identifier, key: recovery2.landed.key }));
      } catch (error) {
        if (!isLate()) throw error;
      }
    });
    go.addEventListener("click", goOn);
    const make = $(doc, "make-passkey");
    make.addEventListener("click", async () => {
      await attempt(doc, make, "make-error", () => recovery2.pending ? recovery2.submit() : recovery2.addPasskey());
      if (recovery2.landed?.kind !== "add_key") return;
      remembered(env2.storage).keep({ identifier: recovery2.identifier, key: recovery2.landed.key });
      if (isLate()) return addedLate();
      if (app) return goToDevice(env2, device);
      isAdded = true;
      only(doc, "added");
      if (request.purpose === "sign_in") await goOn();
    });
    const addPasskey = $(doc, "add-passkey");
    addPasskey.addEventListener("click", () => act(addPasskey, () => recovery2.addPasskey()));
    const showCode = async (change2, old) => {
      const { code, key } = await recovery2.drawCode();
      drawCode(doc, $(doc, "code"), code);
      $(doc, "old-code").textContent = `${old} Both begin alike, since that part names your account. Tell them apart by how they end.`;
      copiesCode($(doc, "copy"), code);
      afterSaved = () => change2(key);
      only(doc, "show-code");
    };
    const addCode = $(doc, "add-code");
    addCode.addEventListener(
      "click",
      () => retryFirst() || attempt(doc, addCode, "account-error", async () => {
        await recovery2.roomForCode();
        await showCode((key) => recovery2.addCode(key), "Your old code keeps working.");
      })
    );
    const replace = $(doc, "replace");
    replace.addEventListener("click", () => {
      if (retryFirst()) return;
      asksToReplace(true);
      focusOn($(doc, "replacing-text"));
    });
    $(doc, "replace-no").addEventListener("click", () => {
      asksToReplace(false);
      replace.focus();
    });
    const yes = $(doc, "replace-yes");
    yes.addEventListener(
      "click",
      () => attempt(doc, yes, "account-error", () => showCode((key) => recovery2.replace(key), "Keep your old code until this page says that everything is replaced."))
    );
    $(doc, "print").addEventListener("click", () => env2.print());
    const saved = $(doc, "saved");
    saved.addEventListener("click", () => {
      $(doc, "code").replaceChildren();
      draw();
      unfinished2 = afterSaved;
      submits(saved, unfinished2);
    });
    retry.addEventListener("click", () => submits(retry, () => recovery2.pending ? recovery2.submit() : unfinished2()));
  }

  // main.js
  var PAGES = { new: new_exports, sign: sign_exports, device: device_exports, recover: recover_exports, devices: devices_exports, publishing: publishing_exports };
  function storage() {
    try {
      return window.localStorage;
    } catch (_error) {
      return null;
    }
  }
  var asks = false;
  var stays = (event) => event.preventDefault();
  var env = {
    origin: window.location.origin,
    location: window.location,
    passkeys: passkeys(navigator.credentials, window.location.hostname),
    locks: navigator.locks,
    fetch: (url, init) => window.fetch(url, init),
    storage: storage(),
    now: () => Date.now(),
    random: (size) => crypto.getRandomValues(new Uint8Array(size)),
    navigate: (url) => window.location.replace(url),
    // The address alone changes: the page goes on showing what it shows, and
    // loaded again it is the page of its new address.
    readdress: (address) => window.history.replaceState(null, "", address),
    print: () => window.print(),
    after: (ms, does) => window.setTimeout(does, ms),
    // The page is left, though a browser may show it again as it was.
    leaving: (does) => window.addEventListener("pagehide", does),
    // Whether the browser asks its person before it leaves the page.
    asksToLeave(does) {
      asks = does;
      window[does ? "addEventListener" : "removeEventListener"]("beforeunload", stays);
    },
    // A page that was left is loaded anew where the browser shows it again as it was.
    anewAfter: () => window.addEventListener("pageshow", ({ persisted }) => persisted && window.location.reload(), { once: true })
  };
  window.addEventListener("hashchange", () => {
    document.body.hidden = !asks;
    window.location.reload();
  });
  document.addEventListener("click", (event) => {
    const link2 = event.target.closest("a[data-in-place]");
    if (!link2 || event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    env.navigate(link2.href);
  });
  if (isOfThisBuild(document)) PAGES[document.body.dataset.page]?.run(document, env);
  else showChanged(document, () => window.location.reload());
  if ("serviceWorker" in navigator) navigator.serviceWorker.register("sw.js", { scope: "./" }).catch(() => {
  });
})();
