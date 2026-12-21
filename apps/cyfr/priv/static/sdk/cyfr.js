// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
// Built from apps/cyfr/assets/js/sdk by `mix esbuild sdk`.
(() => {
  var __defProp = Object.defineProperty;
  var __defProps = Object.defineProperties;
  var __getOwnPropDescs = Object.getOwnPropertyDescriptors;
  var __getOwnPropSymbols = Object.getOwnPropertySymbols;
  var __hasOwnProp = Object.prototype.hasOwnProperty;
  var __propIsEnum = Object.prototype.propertyIsEnumerable;
  var __defNormalProp = (obj, key, value) => key in obj ? __defProp(obj, key, { enumerable: true, configurable: true, writable: true, value }) : obj[key] = value;
  var __spreadValues = (a, b) => {
    for (var prop in b || (b = {}))
      if (__hasOwnProp.call(b, prop))
        __defNormalProp(a, prop, b[prop]);
    if (__getOwnPropSymbols)
      for (var prop of __getOwnPropSymbols(b)) {
        if (__propIsEnum.call(b, prop))
          __defNormalProp(a, prop, b[prop]);
      }
    return a;
  };
  var __spreadProps = (a, b) => __defProps(a, __getOwnPropDescs(b));

  // js/sdk/wire.js
  var VERSION = 1;
  var BEARER_HEADER = "authorization";
  var ROUTES = Object.freeze({
    invoke: "/_f/v1/invoke",
    action: "/_f/v1/action"
  });
  var VERBS = Object.freeze([
    "open",
    "close",
    "title",
    "ready",
    "credential",
    "failed",
    "prefs",
    "settings",
    "request",
    "show",
    "card",
    "key",
    "denied"
  ]);
  var CANVAS_VERBS = Object.freeze(["failed", "prefs", "settings", "show", "card", "denied"]);
  var KEY_DIRECTIONS = Object.freeze(["previous", "next"]);
  var SUBJECT_KINDS = Object.freeze(["run", "thread", "schedule", "entry", "file"]);
  var OPEN_OUTCOMES = Object.freeze(["opened", "refused", "cancelled"]);
  var PREFS_OUTCOMES = Object.freeze(["saved", "stale", "refused", "cancelled"]);
  var CARD_OUTCOMES = Object.freeze(["accepted", "refused", "cancelled"]);
  var CARD_SET_FIELDS = Object.freeze(["title", "text", "params"]);
  var THREAD_KINDS = Object.freeze(["daily", "workspace", "shared"]);
  var REQUEST_OUTCOMES = Object.freeze(["approved", "refused", "cancelled"]);
  var REQUEST_CANCEL_REASONS = Object.freeze(["busy", "expired", "dismissed"]);
  var STAGES = Object.freeze(["load", "runtime"]);
  var HANDSHAKE = "cyfr:handshake";
  var CREDENTIAL = "cyfr:credential";
  var CREDENTIAL_CLOSED = "cyfr:credential-closed";
  function decodeCredentialClosed(data, frame) {
    if (!isObject(data) || data.v !== VERSION || data.type !== CREDENTIAL_CLOSED) return { ok: false };
    if (!only(data, ["v", "type", "frame", "saved"]) || data.frame !== frame) return { ok: false };
    if (typeof data.saved !== "boolean") return { ok: false };
    return { ok: true, saved: data.saved };
  }
  var FRAME_ID = /^[A-Za-z0-9_-]{8,64}$/;
  var ENTRY_REF = /^(r|t):\S+$/;
  var MAX_TITLE = 120;
  var SUBJECT_ID = /^[A-Za-z0-9][A-Za-z0-9_.:@/-]{0,255}$/;
  var OPERATION = /^([a-z][a-z0-9]*(?:_[a-z0-9]+)*)\.([a-z][a-z0-9]*(?:_[a-z0-9]+)*)$/;
  var MAX_PART = 63;
  var isOperation = (name) => {
    const parts = typeof name === "string" && OPERATION.exec(name);
    return Boolean(parts) && parts[1].length <= MAX_PART && parts[2].length <= MAX_PART;
  };
  var REQUEST_ID = /^req_[A-Za-z0-9_-]{16,64}$/;
  var MAX_CALL = 2147483647;
  var ACCENT = /^#[0-9a-f]{6}$/;
  var LOCALE = /^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8}){0,7}$/;
  var TIME_ZONE = /^[A-Za-z][A-Za-z0-9_+-]{0,31}(\/[A-Za-z0-9][A-Za-z0-9_+-]{0,31}){0,2}$/;
  var APPEARANCE_MODES = ["light", "dark"];
  var MAX_SAFE_AREA = 512;
  var MAX_PERSON_NAME = 128;
  var REFUSAL_CLASS = /^[a-z][a-z_]{0,63}$/;
  var STREAM_NAME = /^[a-z][a-z0-9_]{0,62}(\.[a-z][a-z0-9_]{0,62})+$/;
  var LONE_SURROGATE = new RegExp("[\\uD800-\\uDBFF](?![\\uDC00-\\uDFFF])|(?<![\\uD800-\\uDBFF])[\\uDC00-\\uDFFF]");
  var isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
  var only = (object, keys) => Object.keys(object).every((key) => keys.includes(key));
  var sameKeys = (object, keys) => {
    const present = Object.keys(object).sort();
    const wanted = [...keys].sort();
    return present.length === wanted.length && present.every((key, i) => key === wanted[i]);
  };
  var isText = (value) => typeof value === "string" && !LONE_SURROGATE.test(value);
  var kindOf = (ref) => {
    const match = typeof ref === "string" && ENTRY_REF.exec(ref);
    return match ? match[1] : null;
  };
  var isTinctureRef = (ref) => kindOf(ref) === "t";
  var isReagentRef = (ref) => kindOf(ref) === "r";
  var WIT_LABEL = "(?:[a-z][a-z0-9]*|[A-Z][A-Z0-9]*)(?:-(?:[a-z][a-z0-9]*|[A-Z][A-Z0-9]*))*";
  var WIT_VERSION = "[0-9]+\\.[0-9]+\\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\\+[0-9A-Za-z.-]+)?";
  var FUNCTION_NAME = new RegExp(
    `^(?:(?:${WIT_LABEL}(?::${WIT_LABEL})+/${WIT_LABEL}(?:@${WIT_VERSION})?|${WIT_LABEL})#)?${WIT_LABEL}$`
  );
  var MAX_FUNCTION_NAME = 512;
  var isFunctionName = (name) => typeof name === "string" && name.length <= MAX_FUNCTION_NAME && FUNCTION_NAME.test(name);
  var codePointCount = (value) => Array.from(value).length;
  var isControl = (character) => {
    const code = character.codePointAt(0);
    return code <= 31 || code >= 127 && code <= 159;
  };
  var isBoundedText = (value, max) => isText(value) && value !== "" && codePointCount(value) <= max && !Array.from(value).some(isControl);
  var isCall = (call) => Number.isInteger(call) && call >= 1 && call <= MAX_CALL;
  var isItemId = (id) => typeof id === "string" && SUBJECT_ID.test(id);
  var MAX_PICKS = 8;
  var isPicked = (picked) => Array.isArray(picked) && picked.length <= MAX_PICKS && [...picked].every((place) => Number.isInteger(place) && place >= 0 && place < MAX_PICKS);
  var MAX_WORDS = 4096;
  var isWords = (words) => typeof words === "string" && [...words].length <= MAX_WORDS;
  var isAct = (entry) => {
    if (!isObject(entry) || !isItemId(entry.card)) return false;
    switch (entry.act) {
      case "answer":
        return typeof entry.question === "string" && only(entry, ["card", "act", "question", "picked", "words"]) && ("picked" in entry || "words" in entry) && (!("picked" in entry) || isPicked(entry.picked)) && (!("words" in entry) || isWords(entry.words));
      case "dismiss":
        return sameKeys(entry, ["card", "act"]);
      case "change":
        return sameKeys(entry, ["card", "act", "set", "base"]) && isObject(entry.set) && Object.keys(entry.set).length > 0 && only(entry.set, CARD_SET_FIELDS) && isRevision(entry.base);
      default:
        return false;
    }
  };
  var isActs = (acts) => Array.isArray(acts) && acts.length > 0 && [...acts].every(isAct) && new Set(acts.map(({ card }) => card)).size === acts.length;
  var isLinkOpen = (args) => isObject(args) && sameKeys(args, ["card", "revision", "url", "call"]) && isItemId(args.card) && isRevision(args.revision) && isText(args.url) && args.url !== "" && isCall(args.call);
  var isRequest = (operation, args) => isOperation(operation) && isObject(args);
  var isSubject = (subject) => isObject(subject) && sameKeys(subject, ["kind", "id"]) && SUBJECT_KINDS.includes(subject.kind) && typeof subject.id === "string" && SUBJECT_ID.test(subject.id);
  function isFrameId(id) {
    return typeof id === "string" && FRAME_ID.test(id);
  }
  function bearer(credential) {
    if (typeof credential !== "string" || credential === "" || /\s/.test(credential)) {
      throw new TypeError("a frame credential is a non-empty string without whitespace");
    }
    return "Bearer " + credential;
  }
  function request(kind, fields, publicIdentity2 = null) {
    let body;
    switch (kind) {
      case "invoke":
        body = { v: VERSION, ref: fields.ref, function: fields.function, args: fields.args };
        if (fields.ev !== void 0) body.ev = fields.ev;
        break;
      case "action":
        body = { v: VERSION, operation: fields.operation, args: fields.args };
        break;
      default:
        throw new TypeError("unknown request kind: " + kind);
    }
    if (publicIdentity2) body.public = publicIdentity2;
    return body;
  }
  var ATHANOR_SEGMENT = /^@[a-z0-9]+(-[a-z0-9]+)*$/;
  var PUBLISHER_SEGMENT = /^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$/;
  var NAME_SEGMENT = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/;
  function publicIdentity(pathname) {
    if (typeof pathname !== "string") return null;
    const [empty, prefix, ...rest] = pathname.split("/");
    if (empty !== "" || prefix !== "t" || rest.length < 3) return null;
    let athanor, publisher, name;
    try {
      ;
      [athanor, publisher, name] = rest.slice(0, 3).map(decodeURIComponent);
    } catch (_error) {
      return null;
    }
    return ATHANOR_SEGMENT.test(athanor) && PUBLISHER_SEGMENT.test(publisher) && NAME_SEGMENT.test(name) ? { athanor, publisher, name } : null;
  }
  var isRefusal = (error) => isObject(error) && sameKeys(error, ["class", "message", "stage"]) && typeof error.class === "string" && error.class !== "" && typeof error.message === "string" && (error.stage === "admission" || error.stage === "execution");
  function decodeAnswer(kind, body) {
    const invalid = { ok: false, invalid: true };
    if (!isObject(body) || body.v !== VERSION || !(kind in ROUTES)) return invalid;
    if (sameKeys(body, ["v", "ok", "result"]) && body.ok === true) return { ok: true, value: body.result };
    if (sameKeys(body, ["v", "ok", "error"]) && body.ok === false && isRefusal(body.error)) {
      const { class: cls, message, stage } = body.error;
      return { ok: false, refusal: { class: cls, message, stage } };
    }
    return invalid;
  }
  function answerLines(kind) {
    let rest = "";
    let answered = false;
    const invalid = { answer: { ok: false, invalid: true } };
    const take = (line) => {
      if (answered) return invalid;
      let object;
      try {
        object = JSON.parse(line);
      } catch (_error) {
        return invalid;
      }
      if (!isObject(object)) return invalid;
      if (!Object.prototype.hasOwnProperty.call(object, "ok")) return { event: object };
      answered = true;
      return { answer: decodeAnswer(kind, object) };
    };
    return {
      read(text) {
        const lines = (rest + text).split("\n");
        rest = lines.pop();
        return lines.map(take);
      },
      end() {
        const line = rest;
        rest = "";
        return line === "" ? [] : [take(line)];
      }
    };
  }
  var WORD = /[^\t\n\v\f\r \u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]+/g;
  var AFTER_BACKSLASH = /\\[\s\S]*$/;
  var LEADING = /^[([<"']+/;
  var TRAILING = /[.,;:!?)\]>"']+$/;
  var LINK = /^https?:\/\/((?:\[[^\]/]*\]|[^:[\]/?#@]+)(?::[0-9]*)?)(?:[/?#]|$)/i;
  function links(text) {
    var _a, _b;
    if (!isText(text)) return [];
    const found = [];
    const words = new RegExp(WORD);
    for (let match = words.exec(text); match !== null; match = words.exec(text)) {
      const [word] = match;
      const { index } = match;
      const lead = (_b = (_a = word.match(LEADING)) == null ? void 0 : _a[0].length) != null ? _b : 0;
      const url = word.slice(lead).replace(AFTER_BACKSLASH, "").replace(TRAILING, "");
      if (!LINK.test(url)) continue;
      const start = index + lead;
      found.push(Object.freeze({ url, start, end: start + url.length }));
    }
    return found;
  }
  var EVENT_TOKEN = /^[0-9a-f]{32}$/;
  var isEventToken = (token) => typeof token === "string" && EVENT_TOKEN.test(token);
  var PAGE_EVENT = "cyfr:event";
  function decodePageEvent(detail) {
    if (typeof detail !== "string") return null;
    let pushed;
    try {
      pushed = JSON.parse(detail);
    } catch (_error) {
      return null;
    }
    return isObject(pushed) && sameKeys(pushed, ["ev", "event"]) && isEventToken(pushed.ev) && isObject(pushed.event) ? pushed : null;
  }
  var SOCKET_PATH = "/_f/v1/socket";
  var CLOSE_CODES = Object.freeze({ unreadable: 4400, too_big: 1009, replaced: 4409, idle: 1e3, closing: 1001 });
  var FINAL_CLOSE_CODES = Object.freeze([CLOSE_CODES.unreadable, CLOSE_CODES.too_big, CLOSE_CODES.replaced]);
  var REFUSAL_EVENT = "refusal";
  var DELIVERY_EVENTS = Object.freeze(["snapshot", "resync", "unavailable", "stale", "denied"]);
  var STREAM_STATES = Object.freeze(["live", "unavailable", "suspended", "stale", "denied", "ended"]);
  var ENDED_REASONS = Object.freeze(["frame_suspended"]);
  var NO_ANSWER_CLASSES = Object.freeze([
    "cancelled",
    "corrupt",
    "internal",
    "setup_required",
    "timeout",
    "uncertain",
    "unavailable"
  ]);
  var PAUSE_CLASSES = Object.freeze(["rate_limited"]);
  function subscribeMessage(sub, credential, stream, subject) {
    return { v: VERSION, type: "subscribe", sub, credential, stream, subject };
  }
  function unsubscribeMessage(sub) {
    return { v: VERSION, type: "unsubscribe", sub };
  }
  function putMessage(call, key, value, base, send) {
    return { v: VERSION, type: "put", call, key, value, base, send };
  }
  function tellMessage(value) {
    return { v: VERSION, type: "tell", value };
  }
  var STATE_KEY = /^[A-Za-z0-9_.:/-]{1,128}$/;
  var MAX_STATE_VALUE_BYTES = 3072;
  var LONE_ESCAPE = /(?:^|[^\\])(?:\\\\)*\\ud[89a-f][0-9a-f]{2}/;
  var isPlain = (item) => {
    const prototype = Object.getPrototypeOf(item);
    return prototype === null || Object.getPrototypeOf(prototype) === null;
  };
  var isCarried = (item) => item === null || typeof item === "string" || typeof item === "boolean" || typeof item === "number" && Number.isFinite(item) || typeof item === "object" && (Array.isArray(item) || isPlain(item));
  function jsonText(value) {
    let carried = true;
    function written(key, item) {
      if (item !== this[key] || !isCarried(item)) carried = false;
      return item;
    }
    let text;
    try {
      text = JSON.stringify(value, written);
    } catch (_error) {
      return null;
    }
    return carried && !LONE_ESCAPE.test(text) ? text : null;
  }
  var PUT_REFUSALS = Object.freeze([
    "stale",
    "full",
    "too_big",
    "invalid_argument",
    "not_found",
    "archived",
    "rate_limited",
    "unavailable"
  ]);
  var isPutAnswer = (message) => {
    if (!isCall(message.call)) return false;
    if (message.type === "saved") {
      return sameKeys(message, ["v", "type", "call", "revision"]) && isRevision(message.revision);
    }
    if (message.reason === "stale") {
      const keys = "value" in message ? ["v", "type", "call", "reason", "revision", "value"] : ["v", "type", "call", "reason", "revision"];
      return sameKeys(message, keys) && isRevision(message.revision);
    }
    return sameKeys(message, ["v", "type", "call", "reason"]) && PUT_REFUSALS.includes(message.reason);
  };
  var isEvent = ({ stream, subject, id }) => typeof stream === "string" && (subject === null || typeof subject === "string") && (id === null || Number.isInteger(id) && id >= 0);
  var isTime = (at) => typeof at === "string" && at !== "" && !Number.isNaN(Date.parse(at));
  function decodeConnectionMessage(message) {
    if (!isObject(message) || message.v !== VERSION) return { ok: false };
    if (message.type === "saved" || message.type === "refused") {
      return isPutAnswer(message) ? { ok: true, message } : { ok: false };
    }
    if (!isCall(message.sub)) return { ok: false };
    const head = ["v", "type", "sub"];
    let read;
    switch (message.type) {
      case "subscribed":
        read = sameKeys(message, head);
        break;
      case "event":
        read = sameKeys(message, [...head, "stream", "subject", "id", "data"]) && isEvent(message);
        break;
      case "snapshot":
        read = isTime(message.at) && (sameKeys(message, [...head, "at"]) || sameKeys(message, [...head, "at", "revision"]) && isRevision(message.revision));
        break;
      case "stale":
        read = sameKeys(message, [...head, "at"]) && isTime(message.at);
        break;
      case "resync":
        read = sameKeys(message, head);
        break;
      case "ended":
        read = sameKeys(message, head) || sameKeys(message, [...head, "error"]) && isRefusal(message.error) || sameKeys(message, [...head, "error", "reason"]) && isRefusal(message.error) && ENDED_REASONS.includes(message.reason);
        break;
      default:
        read = false;
    }
    return read ? { ok: true, message } : { ok: false };
  }
  function shellMessage(verb, frame, args = {}) {
    if (!VERBS.includes(verb)) throw new TypeError("unknown shell verb: " + verb);
    return { v: VERSION, verb, frame, args };
  }
  var DATA_PREFIX = "/_f/v1/o/";
  var SOCKET_ROUTE = "socket";
  function dataPath(frame) {
    if (!isFrameId(frame)) throw new TypeError("a frame id is 8 to 64 URL-safe characters");
    return DATA_PREFIX + frame + "/";
  }
  function socketPath(frame) {
    return dataPath(frame) + SOCKET_ROUTE;
  }
  var MODES = Object.freeze(["live", "validation"]);
  var TO_FRAME_VERBS = Object.freeze([
    "canvas",
    "posture",
    "covered",
    "installed",
    "state",
    "opened",
    "prefs",
    "requested",
    "decided",
    "subject",
    "card"
  ]);
  var TOLD_VERBS = Object.freeze(["posture", "covered", "installed", "state"]);
  var ANSWER_OF = Object.freeze({
    open: Object.freeze(["opened"]),
    prefs: Object.freeze(["prefs"]),
    request: Object.freeze(["requested", "decided"]),
    card: Object.freeze(["card"])
  });
  var ANSWER_VERBS = Object.freeze([...new Set(Object.values(ANSWER_OF).flat())]);
  var APP_ANSWERS = Object.freeze([.../* @__PURE__ */ new Set([...ANSWER_OF.open, ...ANSWER_OF.request])]);
  var CANVAS_EVENTS = Object.freeze(["installed", "posture", "covered", "state", "canvas", "subject"]);
  var POSTURES = ["desk", "hand"];
  var SHELL_STATES = ["live", "frozen"];
  var MAX_STREAMS = 64;
  var MAX_RECTS = 64;
  var RECT_KEYS = ["x", "y", "width", "height"];
  var MAX_TINCTURES = 512;
  var MAX_NAME = 128;
  var MAX_ICON = 16;
  var pairKey = ({ name, subject }) => JSON.stringify([name, subject]);
  var bounded = (list, max, each) => Array.isArray(list) && list.length <= max && list.every(each);
  var isStream = (stream) => isObject(stream) && sameKeys(stream, ["name", "subject"]) && typeof stream.name === "string" && STREAM_NAME.test(stream.name) && (stream.subject === null || isText(stream.subject));
  var isStreams = (streams) => bounded(streams, MAX_STREAMS, isStream) && new Set(streams.map(pairKey)).size === streams.length;
  var isRect = (rect) => isObject(rect) && sameKeys(rect, RECT_KEYS) && RECT_KEYS.every((key) => typeof rect[key] === "number" && Number.isFinite(rect[key]) && rect[key] >= 0);
  var codePoints = (value) => Array.from(value).length;
  var isIcon = (icon) => icon === null || isText(icon) && codePoints(icon) >= 1 && codePoints(icon) <= MAX_ICON;
  var isInstalled = (tincture) => isObject(tincture) && sameKeys(tincture, ["ref", "name", "icon", "open"]) && isTinctureRef(tincture.ref) && isText(tincture.name) && codePoints(tincture.name) >= 1 && codePoints(tincture.name) <= MAX_NAME && isIcon(tincture.icon) && typeof tincture.open === "boolean";
  var isRevision = (revision) => Number.isInteger(revision) && revision >= 0;
  var isPrefs = (prefs) => isObject(prefs) && sameKeys(prefs, ["document", "revision"]) && isObject(prefs.document) && isRevision(prefs.revision);
  var SIDES = ["top", "right", "bottom", "left"];
  var isSafeAreas = (areas) => isObject(areas) && sameKeys(areas, SIDES) && SIDES.every((side) => Number.isInteger(areas[side]) && areas[side] >= 0 && areas[side] <= MAX_SAFE_AREA);
  var isAppearance = (appearance) => isObject(appearance) && sameKeys(appearance, ["mode", "accent", "locale", "time_zone", "safe_areas"]) && APPEARANCE_MODES.includes(appearance.mode) && typeof appearance.accent === "string" && ACCENT.test(appearance.accent) && typeof appearance.locale === "string" && appearance.locale.length <= 64 && LOCALE.test(appearance.locale) && typeof appearance.time_zone === "string" && TIME_ZONE.test(appearance.time_zone) && isSafeAreas(appearance.safe_areas);
  var isPerson = (person) => isObject(person) && sameKeys(person, ["name"]) && (person.name === null || isBoundedText(person.name, MAX_PERSON_NAME));
  var CANVAS_KEYS = ["mode", "data_path", "streams", "prefs", "appearance", "person"];
  var SHARED_CANVAS_KEYS = ["mode", "data_path", "streams", "appearance", "person", "thread"];
  var isThread = (thread) => isObject(thread) && sameKeys(thread, ["kind", "id", "title"]) && THREAD_KINDS.includes(thread.kind) && isItemId(thread.id) && isBoundedText(thread.title, MAX_TITLE);
  function canvasError(block, frame) {
    const shared = isObject(block) && isObject(block.thread) && block.thread.kind === "shared";
    const keys = shared ? SHARED_CANVAS_KEYS : isObject(block) && "thread" in block ? [...CANVAS_KEYS, "thread"] : CANVAS_KEYS;
    if (!isObject(block) || !sameKeys(block, keys)) {
      return "a canvas is exactly mode, data_path, streams, prefs, appearance and person, and perhaps a thread; a shared thread's has no prefs";
    }
    if ("thread" in block && !isThread(block.thread)) return "a canvas's thread is exactly a kind, an id and a title";
    if (!MODES.includes(block.mode)) return "a canvas's mode is live or validation";
    if (block.data_path !== dataPath(frame)) return "a canvas's data path is its frame's";
    if (!isStreams(block.streams)) {
      return `a canvas names at most ${MAX_STREAMS} distinct streams of name and subject`;
    }
    if (!shared && !isPrefs(block.prefs)) return "a canvas's prefs are exactly a document and its revision";
    if (!isAppearance(block.appearance)) {
      return "a canvas's appearance is exactly mode, accent, locale, time_zone and safe_areas";
    }
    if (!isPerson(block.person)) return "a canvas's person is exactly a name, or none";
    return null;
  }
  var isOutcome = (args, outcomes, cancelReasons = []) => {
    if (!outcomes.includes(args.outcome)) return false;
    if (args.outcome === "refused") return typeof args.reason === "string" && REFUSAL_CLASS.test(args.reason);
    if (args.outcome === "cancelled") return !("reason" in args) || cancelReasons.includes(args.reason);
    return !("reason" in args);
  };
  var withReason = (args, keys) => "reason" in args ? [...keys, "reason"] : keys;
  function prefsAnswerError(args) {
    const keys = withReason(args, ["call", "outcome", "document", "revision"]);
    return sameKeys(args, keys) && isCall(args.call) && isObject(args.document) && isRevision(args.revision) && isOutcome(args, PREFS_OUTCOMES) ? null : "prefs is exactly a call, an outcome, a document and its revision, with a reason exactly when refused";
  }
  function cardAnswerError(args) {
    const refused = args.outcome === "refused";
    const stale = refused && args.reason === "stale";
    const keys = stale ? ["call", "outcome", "reason", "at", "revision"] : refused ? ["call", "outcome", "reason", "at"] : ["call", "outcome"];
    return sameKeys(args, keys) && isCall(args.call) && CARD_OUTCOMES.includes(args.outcome) && (!refused || typeof args.reason === "string" && REFUSAL_CLASS.test(args.reason) && Number.isInteger(args.at) && args.at >= 0) && (!stale || isRevision(args.revision)) ? null : "card is exactly a call and its outcome, with a reason and the entry refused exactly when refused, and a stale one's revision";
  }
  function decidedError(args) {
    return sameKeys(args, withReason(args, ["call", "outcome"])) && isCall(args.call) && isOutcome(args, REQUEST_OUTCOMES, REQUEST_CANCEL_REASONS) ? null : "decided is exactly a call and its outcome, with a reason when refused and perhaps when cancelled";
  }
  function toFrameArgsError(verb, args, frame) {
    switch (verb) {
      case "canvas":
        return canvasError(args, frame);
      case "posture":
        return sameKeys(args, ["posture"]) && POSTURES.includes(args.posture) ? null : "posture is desk or hand";
      case "covered":
        return sameKeys(args, ["rects"]) && bounded(args.rects, MAX_RECTS, isRect) ? null : `covered names at most ${MAX_RECTS} rects of x, y, width and height`;
      case "installed":
        return sameKeys(args, ["tinctures"]) && bounded(args.tinctures, MAX_TINCTURES, isInstalled) ? null : `installed names at most ${MAX_TINCTURES} tinctures of ref, name, icon and open`;
      case "state":
        return sameKeys(args, ["state"]) && SHELL_STATES.includes(args.state) ? null : "state is live or frozen";
      case "opened":
        return sameKeys(args, withReason(args, ["call", "outcome"])) && isCall(args.call) && isOutcome(args, OPEN_OUTCOMES) ? null : "opened is exactly a call and its outcome, with a reason exactly when refused";
      case "prefs":
        return prefsAnswerError(args);
      case "requested":
        return sameKeys(args, ["call", "request"]) && isCall(args.call) && typeof args.request === "string" && REQUEST_ID.test(args.request) ? null : "requested is exactly a call and its request's id";
      case "decided":
        return decidedError(args);
      case "subject":
        return isSubject(args) ? null : "subject is exactly a kind and an id";
      case "card":
        return cardAnswerError(args);
      default:
        return "unknown verb";
    }
  }
  function decodeToFrame(message) {
    if (!isObject(message)) return { ok: false, error: "the message must be an object" };
    if (!sameKeys(message, ["v", "verb", "frame", "args"])) {
      return { ok: false, error: "the message is v, verb, frame and args" };
    }
    if (message.v !== VERSION) return { ok: false, error: "the message carries no wire version 1" };
    if (!TO_FRAME_VERBS.includes(message.verb)) return { ok: false, error: "unknown verb" };
    if (!isFrameId(message.frame)) return { ok: false, error: "frame must be a frame id" };
    if (!isObject(message.args)) return { ok: false, error: "args must be an object" };
    const error = toFrameArgsError(message.verb, message.args, message.frame);
    if (error) return { ok: false, error };
    return { ok: true, message: { v: VERSION, verb: message.verb, frame: message.frame, args: message.args } };
  }

  // js/sdk/client.js
  var HANDSHAKE_TIMEOUT_MS = 3e4;
  var MAX_QUEUED_VERBS = 32;
  var REOPEN_FIRST_MS = 1e3;
  var REOPEN_MOST_MS = 3e4;
  var ANSWER_TIMEOUT_MS = 3e4;
  var DECISION_TIMEOUT_MS = 10 * 60 * 1e3;
  var BENIGN_ERRORS = Object.freeze([
    "ResizeObserver loop completed with undelivered notifications.",
    "ResizeObserver loop limit exceeded"
  ]);
  var heard = (verb, args) => verb === "covered" ? args.rects : verb === "installed" ? args.tinctures : verb === "posture" ? args.posture : args.state;
  var UNCERTAIN = Object.freeze({ outcome: "refused", reason: "uncertain" });
  var CANCELLED = Object.freeze({ outcome: "cancelled" });
  var UNKNOWN = Object.freeze({ outcome: "unknown" });
  var PUT_OUTCOMES = Object.freeze(["saved", "refused"]);
  var putRefused = (reason) => Object.freeze({ outcome: "refused", reason });
  var NOT_JSON = "a value is JSON as it is given, null removing a key: NaN, an infinity, undefined, a function, a symbol, a bigint, a cycle, a toJSON and a lone surrogate are none";
  var bytesOf = (text) => new TextEncoder().encode(text).length;
  var STATE_STREAM = "frame.state";
  var TOLD_STREAM = "frame.told";
  var SCOPE_STREAMS = Object.freeze([STATE_STREAM, TOLD_STREAM]);
  var CARDS_STREAM = "cards.changes";
  var CyfrError = class extends Error {
    constructor(message, code, stage) {
      super(message);
      this.name = "CyfrError";
      this.code = code;
      if (stage) this.stage = stage;
    }
  };
  var isPlainObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
  var unreadable = () => new CyfrError("The endpoint's answer could not be read.", "invalid_answer");
  var unreachable = () => new CyfrError("The endpoint could not be reached.", "unavailable");
  var noFrame = () => new CyfrError("This page is not a frame the shell opened.", "no_frame");
  var refusedOpen = (error) => error === null ? unreachable() : NO_ANSWER_CLASSES.includes(error.class) || PAUSE_CLASSES.includes(error.class) ? new CyfrError(error.message, "unavailable") : new CyfrError(error.message, error.class, error.stage);
  var SOCKET_SCHEMES = Object.freeze({ "http:": "ws:", "https:": "wss:" });
  function createClient({
    win,
    fetchFn,
    socketFn = (url) => new win.WebSocket(url),
    base,
    handshakeTimeoutMs = HANDSHAKE_TIMEOUT_MS
  }) {
    const framed = win.parent !== win && win.parent !== null && win.parent !== void 0;
    const standalone = framed ? null : publicIdentity(win.location && win.location.pathname);
    let frame = null;
    let port = null;
    let credential = null;
    let kind = null;
    let canvas = null;
    let readyCalled = false;
    let failure = null;
    let prompt = null;
    let toldDenied = false;
    const pushed = /* @__PURE__ */ new Map();
    const queued = [];
    const latest = /* @__PURE__ */ new Map();
    const handlers = new Map(CANVAS_EVENTS.map((event) => [event, /* @__PURE__ */ new Set()]));
    const unshown = [];
    const withheld = /* @__PURE__ */ new Set();
    let connection = null;
    let nextSubscription = 1;
    let nextPut = 1;
    let desktop = null;
    let subject = null;
    let thread = null;
    let nextCall = 1;
    const calls = /* @__PURE__ */ new Map();
    let settle;
    const credentialArrived = new Promise((resolve) => {
      settle = resolve;
    });
    function onWindowMessage(event) {
      if (!framed || port !== null || event.source !== win.parent) return;
      const data = event.data;
      if (!isPlainObject(data) || data.v !== VERSION || data.type !== HANDSHAKE) return;
      if (!isFrameId(data.frame) || !event.ports || event.ports.length !== 1) return;
      frame = data.frame;
      port = event.ports[0];
      port.onmessage = onPortMessage;
    }
    function onPortMessage(event) {
      const data = event.data;
      if (!isPlainObject(data)) return;
      const closed = decodeCredentialClosed(data, frame);
      if (closed.ok) {
        const waiting = prompt;
        prompt = null;
        if (waiting) waiting({ saved: closed.saved });
        return;
      }
      const told2 = decodeToFrame(data);
      if (told2.ok) {
        if (told2.message.frame === frame) onTold(told2.message);
        return;
      }
      if (data.v !== VERSION || data.type !== CREDENTIAL || data.frame !== frame) return;
      if (typeof data.credential !== "string" || data.credential === "") return;
      const first = credential === null;
      credential = data.credential;
      if (kind === null) known("frame");
      if (first) settle();
    }
    function onTold({ verb: told2, args }) {
      if (told2 === "subject") {
        if (kind === "canvas") return;
        subject = Object.freeze({ kind: args.kind, id: args.id });
        if (kind === null) return;
        latest.set("subject", subject);
        for (const entry of handlers.get("subject")) deliver("subject", entry, subject);
        return;
      }
      if (told2 === "canvas") {
        if (kind === "canvas") {
          desktop = __spreadProps(__spreadValues({}, desktop), { appearance: args.appearance });
          return tellDesktop();
        }
        if (kind !== null) return;
        canvas = { streams: new Set(args.streams.map(pairKey)) };
        desktop = { prefs: args.prefs, appearance: args.appearance, person: args.person };
        if (args.thread) thread = Object.freeze({ kind: args.thread.kind, id: args.thread.id, title: args.thread.title });
        known("canvas");
        return tellDesktop();
      }
      if (told2 === "requested") return asked(args.call, args.request);
      if (told2 === "decided" || told2 === "opened") return answered(told2, args.call, answerOf(args));
      if (kind !== "canvas") return;
      if (told2 === "card") return answered(told2, args.call, answerOf(args));
      if (told2 === "prefs") {
        const settle2 = take(told2, args.call);
        if (!settle2) return;
        desktop = __spreadProps(__spreadValues({}, desktop), { prefs: { document: args.document, revision: args.revision } });
        tellDesktop();
        return settle2(answerOf(args));
      }
      const value = heard(told2, args);
      latest.set(told2, value);
      if (told2 === "state" && value === "live") {
        for (const resolve of unshown.splice(0)) resolve();
        thawed();
      }
      for (const entry of handlers.get(told2)) deliver(told2, entry, value);
    }
    let bothSchemes = null;
    let schemeWaits = false;
    function wearScheme() {
      const doc = win.document;
      const root = doc && doc.documentElement;
      const mode = desktop && desktop.appearance && desktop.appearance.mode;
      if (!root || typeof win.getComputedStyle !== "function") return;
      if (mode !== "light" && mode !== "dark") return;
      if (doc.readyState === "loading") {
        if (!schemeWaits) doc.addEventListener("DOMContentLoaded", wearScheme, { once: true });
        schemeWaits = true;
        return;
      }
      if (bothSchemes === null) {
        const declared = String(win.getComputedStyle(root).colorScheme || "").split(/\s+/);
        bothSchemes = declared.includes("light") && declared.includes("dark");
      }
      if (bothSchemes) root.style.colorScheme = mode;
    }
    function tellDesktop() {
      wearScheme();
      const value = desktopValue();
      latest.set("canvas", value);
      for (const entry of handlers.get("canvas")) deliver("canvas", entry, value);
    }
    function desktopValue() {
      return desktop === null ? null : Object.freeze(__spreadValues({}, desktop));
    }
    function answerOf(args) {
      const answer = { outcome: args.outcome };
      if ("reason" in args) answer.reason = args.reason;
      if ("at" in args) answer.at = args.at;
      if ("document" in args) Object.assign(answer, { document: args.document, revision: args.revision });
      else if ("revision" in args) answer.revision = args.revision;
      return Object.freeze(answer);
    }
    function answered(verb2, call2, answer) {
      const settle2 = take(verb2, call2);
      if (settle2) settle2(answer);
    }
    function take(verb2, call2) {
      const waiting = calls.get(call2);
      if (!waiting || !waiting.answers.includes(verb2)) return null;
      calls.delete(call2);
      return waiting.settle;
    }
    function asked(call2, request2) {
      const waiting = calls.get(call2);
      if (!waiting || !waiting.answers.includes("requested") || waiting.asked) return;
      waiting.asked = true;
      waiting.requested(request2);
    }
    function awaitAnswer(name, args, onRequested = () => {
    }) {
      const call2 = nextCall++;
      return new Promise((resolve) => {
        let timer = null;
        const settle2 = (answer) => {
          clearTimeout(timer);
          onRequested(null);
          resolve(answer);
        };
        const wait = (ms) => {
          clearTimeout(timer);
          timer = setTimeout(() => {
            calls.delete(call2);
            settle2(UNCERTAIN);
          }, ms);
        };
        wait(ANSWER_TIMEOUT_MS);
        calls.set(call2, {
          answers: ANSWER_OF[name],
          asked: false,
          requested: (request2) => {
            wait(DECISION_TIMEOUT_MS);
            onRequested(request2);
          },
          settle: settle2
        });
        verb(name, __spreadProps(__spreadValues({}, args), { call: call2 }));
      });
    }
    function requestHandle(decision, requested) {
      decision.requested = requested;
      return decision;
    }
    function shown() {
      return latest.get("state") === "live" ? Promise.resolve() : new Promise((resolve) => unshown.push(resolve));
    }
    function deliver(event, entry, value) {
      queueMicrotask(() => {
        if (handlers.get(event).has(entry)) entry.handler(value);
      });
    }
    function known(which) {
      kind = which;
      for (const [name, args] of queued.splice(0)) send(name, args);
    }
    function post(name, args) {
      port.postMessage(shellMessage(name, frame, args));
    }
    function send(name, args) {
      if (kind === "canvas" ? name === "request" || name === "ready" && failure === "load" : CANVAS_VERBS.includes(name)) {
        if (name === "request") answered("decided", args.call, CANCELLED);
        if (name === "prefs") answered("prefs", args.call, CANCELLED);
        if (name === "card") answered("card", args.call, CANCELLED);
        return;
      }
      post(name, args);
    }
    function verb(name, args = {}) {
      if (!framed) return;
      if (kind !== null) send(name, args);
      else if (queued.length < MAX_QUEUED_VERBS || name === "failed") queued.push([name, args]);
    }
    function onPageError(event) {
      if (failure !== null || readyCalled) return;
      if (event && BENIGN_ERRORS.includes(event.message)) return;
      failure = "load";
      verb("failed", { stage: failure });
    }
    function onKeydown(event) {
      if (!framed || kind === null || !event || event.isTrusted !== true) return;
      if (!event.ctrlKey || !event.altKey || event.metaKey || event.shiftKey) return;
      const direction = { ArrowLeft: "previous", ArrowRight: "next" }[event.key];
      if (!direction) return;
      event.preventDefault();
      send("key", { direction });
    }
    function identity() {
      if (standalone) return Promise.resolve({ public: standalone });
      if (credential !== null) return Promise.resolve({ credential });
      if (!framed) return Promise.reject(noFrame());
      return new Promise((resolve, reject) => {
        const timer = setTimeout(
          () => reject(new CyfrError("The shell did not hand this frame its credential.", "no_frame")),
          handshakeTimeoutMs
        );
        credentialArrived.then(() => {
          clearTimeout(timer);
          resolve({ credential });
        });
      });
    }
    async function call(requestKind, fields, onEvent = null) {
      const who = await identity();
      const headers = { "content-type": "application/json" };
      if (who.credential) headers[BEARER_HEADER] = bearer(who.credential);
      let response;
      try {
        response = await fetchFn(new URL(ROUTES[requestKind], base).toString(), {
          method: "POST",
          headers,
          body: JSON.stringify(request(requestKind, fields, who.public || null)),
          credentials: "omit",
          cache: "no-store",
          redirect: "error"
        });
      } catch (_error) {
        throw unreachable();
      }
      const lines = answerLines(requestKind);
      let decoded = null;
      const hear2 = (items) => {
        for (const item of items) {
          if (decoded !== null) return;
          if (!item.event) decoded = item.answer;
          else if (onEvent) {
            try {
              onEvent(item.event);
            } catch (_error) {
            }
          }
        }
      };
      try {
        const reader = response.body.getReader();
        const decoder = new TextDecoder();
        while (decoded === null) {
          const { done, value } = await reader.read();
          if (done) {
            hear2([...lines.read(decoder.decode()), ...lines.end()]);
            break;
          }
          hear2(lines.read(decoder.decode(value, { stream: true })));
        }
        if (decoded !== null) reader.cancel().catch(() => {
        });
      } catch (_error) {
        throw unreadable();
      }
      if (decoded == null ? void 0 : decoded.ok) return decoded.value;
      if (decoded == null ? void 0 : decoded.refusal) {
        const { message, class: code, stage } = decoded.refusal;
        throw new CyfrError(message, code, stage);
      }
      throw unreadable();
    }
    function subscribe(name, subject2, onEvent) {
      const subscription = {
        name,
        subject: subject2,
        onEvent,
        state: "waiting",
        held: null,
        number: null,
        sent: false,
        // The credential its last `subscribe` went under.
        under: null,
        delivery: "live",
        opened: false,
        tries: 0,
        timer: null,
        missed: false,
        last: null,
        // The revision of the picture the page holds, once its `snapshot`
        // named one, and the revision of each item it heard since, by item.
        picture: null,
        seen: /* @__PURE__ */ new Map()
      };
      const opened = new Promise((resolve, reject) => Object.assign(subscription, { resolve, reject }));
      const closed = new Promise((resolve, reject) => subscription.closed = { resolve, reject });
      closed.catch(() => {
      });
      const close = () => unsubscribe(subscription);
      subscription.handle = {
        /** Settles when the stream ends; rejects if the connection broke. */
        closed,
        /** End the stream: nothing more of it is delivered. */
        close,
        /**
         * On a canvas, the stream's state: `live`, `unavailable` (it opens
         * again at the time its last `unavailable` event named), `suspended`
         * (the canvas is hidden; it opens again once shown), `stale`,
         * `denied` or `ended`.
         */
        get state() {
          return subscription.delivery;
        }
      };
      sendable(subscription).then(
        () => attach(subscription),
        (error) => refuse(subscription, error)
      );
      opened.close = close;
      return opened;
    }
    async function sendable({ name, subject: subject2 }) {
      if (!framed) throw noFrame();
      await identity();
      if (canvas === null) return;
      if (!canvas.streams.has(pairKey({ name, subject: subject2 }))) {
        throw new CyfrError("This canvas may not read that stream here.", "forbidden", "admission");
      }
      await shown();
    }
    function refuse(subscription, error) {
      if (subscription.state !== "waiting") return;
      if (subscription.opened) return deny(subscription, { class: error.code, message: error.message, stage: error.stage || "admission" });
      subscription.state = "over";
      subscription.reject(error);
    }
    function attach(subscription) {
      if (subscription.state !== "waiting") return;
      subscription.missed = false;
      let held;
      try {
        held = connect();
      } catch (_error) {
        if (subscription.opened) return reopen(subscription);
        return refuse(subscription, unreachable());
      }
      subscription.state = "asked";
      subscription.held = held;
      subscription.number = nextSubscription++;
      held.subscriptions.set(subscription.number, subscription);
      if (held.open) ask(held, subscription);
    }
    function connect() {
      if (connection !== null) return connection;
      const url = new URL(canvas !== null ? socketPath(frame) : SOCKET_PATH, base);
      url.protocol = SOCKET_SCHEMES[url.protocol] || url.protocol;
      const held = { socket: socketFn(url.toString()), open: false, subscriptions: /* @__PURE__ */ new Map(), waiting: [], puts: /* @__PURE__ */ new Map() };
      held.socket.onopen = () => {
        held.open = true;
        for (const subscription of held.subscriptions.values()) ask(held, subscription);
        for (const message of held.waiting.splice(0)) held.socket.send(JSON.stringify(message));
      };
      held.socket.onmessage = (event) => onConnectionMessage(held, event.data);
      held.socket.onclose = (event) => lost(held, event && event.code);
      held.socket.onerror = () => lost(held);
      connection = held;
      return held;
    }
    function ask(held, subscription) {
      const { number, name, subject: subject2 } = subscription;
      subscription.sent = true;
      subscription.under = credential;
      held.socket.send(JSON.stringify(subscribeMessage(number, credential, name, subject2)));
    }
    function onConnectionMessage(held, data) {
      let message;
      try {
        message = JSON.parse(data);
      } catch (_error) {
        return;
      }
      const decoded = decodeConnectionMessage(message);
      if (decoded.ok && PUT_OUTCOMES.includes(message.type)) return putAnswered(held, message);
      const subscription = decoded.ok ? held.subscriptions.get(decoded.message.sub) : void 0;
      if (subscription === void 0) return;
      if (message.type === "subscribed") {
        if (subscription.state !== "asked") return;
        subscription.state = "open";
        subscription.delivery = "live";
        if (subscription.opened) return told(subscription, "resync");
        subscription.opened = true;
        subscription.resolve(subscription.handle);
      } else if (message.type === "event") {
        if (subscription.state === "open" && newer(subscription, message.data)) hear(subscription, heardEvent(subscription, message));
      } else if (message.type === "ended") {
        held.subscriptions.delete(subscription.number);
        if (message.reason === "frame_suspended" && canvas !== null && subscription.opened) return suspend(subscription);
        end(subscription, "error" in message ? message.error : null, null);
      } else if (subscription.state === "open" && delivered(subscription)) {
        if (message.type === "snapshot") Object.assign(subscription, { delivery: "live", tries: 0 });
        if (message.type === "snapshot" && "revision" in message) subscription.picture = message.revision;
        if (message.type === "stale") subscription.delivery = "stale";
        const revision = message.type === "snapshot" && "revision" in message ? message.revision : null;
        told(subscription, message.type, null, "at" in message ? message.at : null, revision);
      }
    }
    function delivered(subscription) {
      return canvas !== null || SCOPE_STREAMS.includes(subscription.name);
    }
    function itemOf(name, data) {
      if (!isPlainObject(data) || !Number.isInteger(data.revision)) return null;
      if (name === STATE_STREAM && typeof data.key === "string") return data.key;
      if (name === CARDS_STREAM && data.kind === "card" && typeof data.id === "string") return data.id;
      return null;
    }
    function newer(subscription, data) {
      const item = itemOf(subscription.name, data);
      if (item === null) return true;
      if (subscription.picture !== null && data.revision <= subscription.picture) return false;
      const last = subscription.seen.get(item);
      if (last !== void 0 && data.revision <= last) return false;
      subscription.seen.set(item, data.revision);
      return true;
    }
    function heardEvent(subscription, { id, stream, data }) {
      if (!delivered(subscription)) return { id, event: stream, data };
      const at = isPlainObject(data) && typeof data.at === "string" ? data.at : null;
      if (subscription.name === TOLD_STREAM && isPlainObject(data)) {
        return { id, event: "told", data: Object.freeze({ value: data.value, from: data.from, at }), revision: null, at };
      }
      const revision = isPlainObject(data) && Number.isInteger(data.revision) ? data.revision : null;
      return { id, event: stream, data, revision, at };
    }
    function told(subscription, name, data = null, at = null, revision = null) {
      if (name === "resync") Object.assign(subscription, { picture: null, seen: /* @__PURE__ */ new Map() });
      hear(subscription, { id: null, event: name, data, revision, at });
    }
    function putAnswered(held, message) {
      if (!PUT_OUTCOMES.includes(message.type) || !held.puts.has(message.call)) return;
      const settle2 = held.puts.get(message.call);
      if (typeof settle2 !== "function") return;
      held.puts.delete(message.call);
      const answer = { outcome: message.type };
      if (message.type === "saved") answer.revision = message.revision;
      else {
        answer.reason = message.reason;
        if ("revision" in message) answer.revision = message.revision;
        if ("value" in message) answer.value = message.value;
      }
      settle2(Object.freeze(answer));
    }
    async function onConnection(message) {
      await identity();
      let held;
      try {
        held = connect();
      } catch (_error) {
        return UNKNOWN;
      }
      const answer = message.type === "put" ? new Promise((resolve) => held.puts.set(message.call, resolve)) : null;
      if (held.open) held.socket.send(JSON.stringify(message));
      else held.waiting.push(message);
      return answer;
    }
    function lost(held, code) {
      if (connection === held) connection = null;
      for (const settle2 of held.puts.values()) settle2(UNKNOWN);
      held.puts.clear();
      held.waiting.length = 0;
      const carried = [...held.subscriptions.values()];
      held.subscriptions.clear();
      const final = FINAL_CLOSE_CODES.includes(code);
      for (const subscription of carried) {
        if (final && subscription.opened) {
          Object.assign(subscription, { state: "over", delivery: "ended" });
          subscription.closed.reject(unreachable());
        } else {
          end(subscription, null, unreachable());
        }
      }
    }
    function end(subscription, error, broke) {
      const was = subscription.state;
      subscription.state = "over";
      const kept = delivered(subscription) && subscription.opened;
      if (kept) {
        if (broke !== null) return reopen(subscription);
        if (error !== null && (NO_ANSWER_CLASSES.includes(error.class) || PAUSE_CLASSES.includes(error.class))) return reopen(subscription);
        if (error === null && was === "asked") return reopen(subscription);
      }
      if (error !== null && subscription.under !== credential && (kept || !subscription.opened)) return askAgain(subscription);
      if (kept) {
        if (error !== null) return deny(subscription, error);
        subscription.delivery = "ended";
        return subscription.closed.resolve();
      }
      if (was === "asked") return subscription.reject(broke || refusedOpen(error));
      subscription.delivery = "ended";
      if (error !== null) hear(subscription, { id: null, event: REFUSAL_EVENT, data: error });
      if (broke) subscription.closed.reject(broke);
      else subscription.closed.resolve();
    }
    function deny(subscription, error) {
      subscription.state = "over";
      subscription.delivery = "denied";
      told(subscription, "denied", error);
      subscription.closed.resolve();
    }
    function askAgain(subscription) {
      Object.assign(subscription, { state: "waiting", held: null, number: null, sent: false });
      sendable(subscription).then(
        () => attach(subscription),
        (error) => refuse(subscription, error)
      );
    }
    function reopen(subscription) {
      const wait = later(subscription, "unavailable");
      told(subscription, "unavailable", { retry_at: new Date(Date.now() + wait).toISOString() });
    }
    function suspend(subscription) {
      later(subscription, "suspended");
    }
    function later(subscription, delivery) {
      const wait = Math.min(REOPEN_FIRST_MS * 2 ** subscription.tries, REOPEN_MOST_MS);
      subscription.tries += 1;
      Object.assign(subscription, { state: "waiting", held: null, number: null, sent: false, delivery });
      subscription.timer = setTimeout(() => {
        subscription.timer = null;
        if (subscription.state !== "waiting") return;
        sendable(subscription).then(
          () => attach(subscription),
          (error) => refuse(subscription, error)
        );
      }, wait);
      return wait;
    }
    function hear(subscription, event) {
      if (canvas !== null && latest.get("state") === "frozen") {
        if (subscription.state === "over") subscription.last = event;
        else subscription.missed = true;
        withheld.add(subscription);
        return;
      }
      if (event.event === "denied" && canvas !== null && !toldDenied) {
        toldDenied = true;
        verb("denied");
      }
      try {
        subscription.onEvent(event);
      } catch (_error) {
      }
    }
    function thawed() {
      for (const subscription of [...withheld]) {
        withheld.delete(subscription);
        if (subscription.state === "over" && subscription.last) {
          const last = subscription.last;
          subscription.last = null;
          hear(subscription, last);
        } else if (subscription.state === "open" && subscription.missed) {
          const { held, number } = subscription;
          held.subscriptions.delete(number);
          held.socket.send(JSON.stringify(unsubscribeMessage(number)));
          Object.assign(subscription, { state: "waiting", held: null, number: null, sent: false });
          attach(subscription);
        }
      }
    }
    function unsubscribe(subscription) {
      const was = subscription.state;
      subscription.last = null;
      if (was === "over") return;
      subscription.state = "over";
      subscription.delivery = "ended";
      if (subscription.timer !== null) clearTimeout(subscription.timer);
      if (subscription.held !== null) {
        subscription.held.subscriptions.delete(subscription.number);
        if (subscription.sent) subscription.held.socket.send(JSON.stringify(unsubscribeMessage(subscription.number)));
      }
      if (was === "open" || subscription.opened) subscription.closed.resolve();
      else subscription.reject(new CyfrError("The stream was closed before it opened.", "cancelled"));
    }
    const invalid = (sentence) => Promise.reject(new CyfrError(sentence, "invalid_argument"));
    const api = {
      /** The frame id the shell handed this frame, or null before the handshake. */
      get frame() {
        return frame;
      },
      /** The tincture a page in Aqua's browser names itself as, from its `/t/…` address, or null. */
      get public() {
        return standalone;
      },
      /**
       * On a canvas, what the shell told it of itself: `prefs` (the person's
       * preferences document for this canvas and its `revision`),
       * `appearance` (`mode`, `accent`, `locale`, `time_zone`, `safe_areas`)
       * and `person` (`name`, their display name, or null). Null until the
       * canvas's open arrives; `cyfr.on("canvas", …)` hears it then,
       * after each write, and as the screen's appearance moves.
       */
      get canvas() {
        return desktopValue();
      },
      /**
       * On a canvas, the thread it draws: `{kind, id, title}`, `kind` being
       * `daily`, `workspace` or `shared` and `id` the thread's, or `daily`.
       * Null until the canvas's open arrives, and on a frame bound to no
       * thread.
       */
      get thread() {
        return thread;
      },
      /**
       * On a tincture opened on a subject, that subject, `{kind, id}`, or null;
       * a tincture opened again on another hears it through `cyfr.on("subject")`.
       */
      get subject() {
        return subject;
      },
      /**
       * Call a function of a reagent the tincture declares.
       * @param {string} ref - the reagent's reference, e.g. "r:local.weather:1.0.0"
       * @param {string} fn - the function's canonical name, e.g. "api#forecast",
       *   or "model:chat/chat@1.0.0#chat" for a qualified interface's
       * @param {object} [args] - its arguments by name, in their JSON form
       * @param {object} [options]
       * @param {function} [options.onEvent] - called with each event of the run
       *   the call starts, in order, as it happens, before the promise settles:
       *   `{type, execution_id, sequence, durable, delta, timestamp, data, origin}`,
       *   and `node`, the reagent, on an event it emitted; `sequence` is
       *   `<durable>` for a durable event and `<durable>.<n>` for a delta
       * @returns {Promise<any>} the reagent's result, whatever its type says,
       *   an `err` case included; CYFR's own refusal rejects with a CyfrError
       */
      invoke(ref, fn, args = {}, options = {}) {
        if (!isReagentRef(ref)) return invalid("ref must be a reagent's reference");
        if (!isFunctionName(fn)) return invalid("function must be a function's canonical name");
        if (!isPlainObject(args)) return invalid("args must be an object");
        if (!isPlainObject(options)) return invalid("options must be an object");
        const { onEvent = null } = options;
        if (onEvent !== null && typeof onEvent !== "function") return invalid("onEvent must be a function");
        if (onEvent === null) return call("invoke", { ref, function: fn, args });
        const ev = eventToken();
        pushed.set(ev, onEvent);
        return call("invoke", { ref, function: fn, args, ev }, onEvent).finally(() => pushed.delete(ev));
      },
      /**
       * Run a system action the tincture declares.
       * @param {string} name - the action, "tool.action"
       * @param {object} [args] - its arguments
       */
      action(name, args = {}) {
        if (typeof name !== "string" || name === "") return invalid("an action is tool.action");
        if (!isPlainObject(args)) return invalid("args must be an object");
        return call("action", { operation: name, args });
      },
      /**
       * Open a stream the tincture declares and deliver its events, over the
       * frame's one stream connection. On a canvas, a pair the canvas does
       * not declare is refused as `forbidden` before anything is sent; asked
       * for while the canvas is hidden, it sends nothing and opens once the
       * canvas is shown. A page that is not a frame, one in Aqua's browser
       * among them, opens no stream: it is refused as `no_frame`.
       * @param {string} name - the stream's name
       * @param {string|null} subject - a literal subject, or null for a stream that takes none
       * @param {function} onEvent - called with {id, event, data} per event; a stream the
       *   endpoint ends with a refusal delivers it last, as {id: null, event: "refusal", data}.
       *   On a canvas, a stream keeps the delivery contract (`Compendium.Canvas.catalog`):
       *   each event also carries the change's `revision` and `at`, and the handler hears
       *   `snapshot` (`at`, its picture is whole), `resync` (a fresh picture follows and
       *   replaces it), `stale` (`at`, the picture's time), `unavailable` (`data.retry_at`,
       *   when the SDK opens it again, after a lost connection, an end for want of an
       *   answer or a pause, a refusal of class `rate_limited`) and `denied` (`data`, the
       *   refusal under the frame's newest credential; the stream ended), each as
       *   {id: null, event, data, revision: null, at}. A stream open when the canvas is
       *   hidden hears nothing while it is hidden, its handle's state `suspended`, and
       *   opens again once the canvas is shown, its fresh picture announced by `resync`.
       *   `frame.state` and `frame.told`, the frame's scope's kept keys and tells, keep the
       *   same contract on every frame. `frame.state`'s items are `{kind: "set" | "removed",
       *   key, value, revision, by, by_kind, at}`, its `snapshot` heard with the picture's
       *   revision as `revision`, an empty picture's too: how fresh the picture is, and the
       *   revision at or below which later items are dropped. It is no key's revision: a put's
       *   `base` is its key's own item's `revision`, or 0 for a key the picture lacks; a tell
       *   is heard as `{id: null, event: "told", data: {value, from, at},
       *   revision: null, at}`. Of `frame.state`'s keys and `cards.changes`' cards the
       *   handler hears only the newer of two items, and nothing at or below the revision
       *   of the picture it holds
       * @returns {Promise<{close: function, closed: Promise, state: string}>} once the stream is open,
       *   carrying `close()` itself, the handle's: closed before it opened, the
       *   promise rejects `cancelled`. A refusal rejects with a CyfrError of
       *   its class. An open that got no answer (the connection could not
       *   open, or broke or closed before an answer, or the endpoint could not
       *   answer) or was paused (`rate_limited`) rejects `unavailable`, and may
       *   succeed if opened again later;
       *   opened again after any other refusal, it meets the same refusal
       *   until something changes.
       */
      stream(name, subject2, onEvent) {
        if (typeof name !== "string" || name === "") return invalid("stream must be a stream name");
        if (subject2 !== null && typeof subject2 !== "string") {
          return invalid("subject must be a literal subject or null");
        }
        if (typeof onEvent !== "function") return invalid("onEvent must be a function");
        return subscribe(name, subject2, onEvent);
      },
      /**
       * Keep a value under a key of the frame's scope, which every screen of
       * that scope reads through `frame.state`; a null value removes the key.
       * Sent over the frame's stream connection, which must carry its open
       * `frame.state` stream. `base` is the key's revision the edit began on,
       * as the page read it, 0 for a key never there: the SDK never fills it
       * in. `send: true` makes the put a canvas change Aqua is told about: the
       * person's own Aqua in their own thread, and in a shared thread each
       * member's whose "Tell my Aqua about state changes" is on, whoever
       * made the change.
       * Answers `{outcome: "saved", revision}`; `{outcome: "refused", reason}`,
       * a `stale` one with the key's `revision` and, when the key stands, its
       * `value`, to edit again from; or `{outcome: "unknown"}` when the
       * connection was lost before the answer: it may have been saved, and it
       * is never sent again. A key outside 1 to 128 bytes of
       * `[A-Za-z0-9_.:/-]` is refused `invalid_argument`, and a value over
       * 3,072 bytes of compact JSON `too_big`, without being sent. A value
       * that is not JSON as given (NaN, an infinity, undefined, a function, a
       * symbol, a bigint, a cycle, a `toJSON` or a lone surrogate, anywhere in
       * it) rejects `invalid_argument` and nothing is sent. The value is
       * written once, at the call: what is sent is the value as it stood then.
       * @param {string} key
       * @param {any} value - any JSON, null removing the key
       * @param {{base: number, send?: boolean}} options
       * @returns {Promise<{outcome: string, revision?: number, reason?: string, value?: any}>}
       */
      put(key, value, options) {
        if (typeof key !== "string") return invalid("a key is a string");
        const text = jsonText(value);
        if (text === null) return invalid(NOT_JSON);
        if (!isPlainObject(options)) return invalid("a put names its base");
        const { base: base2, send: send2 = false } = options;
        if (!Number.isInteger(base2) || base2 < 0) return invalid("base is the key's revision the edit began on, 0 for a key never there");
        if (typeof send2 !== "boolean") return invalid("send is a boolean");
        if (!framed) return Promise.reject(noFrame());
        if (!STATE_KEY.test(key)) return Promise.resolve(putRefused("invalid_argument"));
        if (bytesOf(text) > MAX_STATE_VALUE_BYTES) return Promise.resolve(putRefused("too_big"));
        return onConnection(putMessage(nextPut++, key, JSON.parse(text), base2, send2));
      },
      /**
       * Tell the other screens of the frame's scope that hear `frame.told`
       * a value, any JSON: never kept, never answered, and never heard by
       * the frame that told it. Sent over the frame's stream connection,
       * which must carry its open `frame.told` stream. A value that is not
       * JSON as given, as `put` says, rejects `invalid_argument`, and one over
       * 3,072 bytes of compact JSON `too_big`; neither is sent. What is sent
       * is the value as it stood at the call.
       * @param {any} value
       * @returns {Promise<void>} once it is on its way
       */
      tell(value) {
        const text = jsonText(value);
        if (text === null) return invalid(NOT_JSON);
        if (!framed) return Promise.reject(noFrame());
        if (bytesOf(text) > MAX_STATE_VALUE_BYTES) {
          return Promise.reject(new CyfrError(`A tell's value is at most ${MAX_STATE_VALUE_BYTES} bytes of compact JSON.`, "too_big"));
        }
        return onConnection(tellMessage(JSON.parse(text))).then(() => void 0);
      },
      /**
       * Ask the shell to open a tincture: a tincture reference, e.g.
       * "t:local.weather", and optionally what to open it on, `{kind, id}`,
       * a kind that tincture declares in `tincture.subjects` (run, thread,
       * schedule, entry or file). The tincture is handed the subject at its
       * open (`cyfr.subject`); opening it does nothing more. From a canvas
       * the shell acts on it while the canvas is shown. Answers what came of
       * it: `{outcome: "opened"}`,
       * `{outcome: "refused", reason}` with the refusal's class
       * (`invalid_argument`, on a canvas, for a subject the tincture does not
       * take when `installed` lists it; `not_found` for every other refusal,
       * so a tincture that is not a canvas learns nothing of what is
       * installed), or
       * `{outcome: "cancelled"}` when the shell did not act on it.
       * @returns {Promise<{outcome: string, reason?: string}>}
       */
      open(ref, on = null) {
        if (on !== null && !isSubject(on)) return invalid("a subject is exactly a kind and an id");
        if (!framed) return Promise.resolve(CANCELLED);
        return awaitAnswer("open", on === null ? { ref } : { ref, subject: on });
      },
      /**
       * The links of a text, e.g. a card's, for the page to draw, in order:
       * each `http` or `https` address standing as a word of its own, the
       * punctuation around it left out, as `{url, start, end}`, its place in
       * the text, so `text.slice(start, end)` is `url` and no two overlap:
       * the page draws each where it stands and searches nothing. A
       * `javascript:` address, a word that only resembles an address and one
       * that names a user stay text.
       * @param {string} text
       * @returns {{url: string, start: number, end: number}[]}
       */
      links(text) {
        return links(text);
      },
      /**
       * Ask the shell to open a link drawn from a card's text: the card's id,
       * the revision whose text the page read it from, and the link as
       * `url` of what `links` found. CYFR opens it only when it finds that link in the
       * card's stored text at that revision, on a card the canvas is shown;
       * while the person's press still counts it opens at once, and otherwise
       * CYFR draws the link for the person to press. Answers what came of it
       * as `open` does: `{outcome: "opened"}`, `{outcome: "refused", reason}`
       * (`not_found` for a link the card does not hold), or `{outcome:
       * "cancelled"}`.
       * @param {string} card - the card's id
       * @param {number} revision - the card's revision the link was read at
       * @param {string} url - the link
       * @returns {Promise<{outcome: string, reason?: string}>}
       */
      openLink(card, revision, url) {
        if (!isLinkOpen({ card, revision, url, call: 1 })) {
          return invalid("a link to open names a card by its id, its revision and the link");
        }
        if (!framed) return Promise.resolve(CANCELLED);
        return awaitAnswer("open", { card, revision, url });
      },
      /**
       * On a canvas, write the person's preferences for it: `document`,
       * `{widgets: {<id>: {on, rect, <field>…}}, canvas: {<field>…}}`, each
       * widget it names replacing that widget's whole entry, over the
       * revision the canvas holds. Answers `{outcome, document, revision}`:
       * `saved`, `stale` (another write came first; the document is the
       * current one, to write over), `refused` with its `reason`, or
       * `cancelled` when the shell did not act on it.
       * @returns {Promise<{outcome: string, document: object, revision: number, reason?: string}>}
       */
      prefs(document2) {
        if (document2 === null || typeof document2 !== "object" || Array.isArray(document2)) {
          return invalid("preferences are an object");
        }
        if (!framed) return Promise.resolve(CANCELLED);
        return awaitAnswer("prefs", { document: document2 });
      },
      /**
       * On a canvas, open one of CYFR's own pages by its key, e.g.
       * "schedules" or "vault", and optionally at one record on it, by its
       * id, e.g. a thread's.
       */
      settings(page, ref = null) {
        verb("settings", ref === null ? { page } : { page, ref });
      },
      /**
       * Ask the person for an act only they may do: an operation by its
       * name, "tool.action", with its arguments. The person decides in
       * CYFR's own prompt, never in the frame, and the frame performs
       * nothing: CYFR runs what they approve. Which operations a frame may
       * ask for, and what the person is shown, are CYFR's. Only from an
       * app's frame the person can see: a canvas asks for nothing, and its
       * request settles `{outcome: "cancelled"}` at once.
       * @param {string} operation - "tool.action"
       * @param {object} [args] - its arguments
       * @returns {Promise<{outcome: string, reason?: string}> & {requested: Promise<string|null>}}
       *   the decision: `{outcome: "approved"}` once it ran, `{outcome:
       *   "refused", reason}` (`declined` when the person refused it, or a
       *   refusal's class when CYFR did), or `{outcome: "cancelled"}`, as
       *   when the frame was hidden, with `reason` `busy`, `expired` or
       *   `dismissed` when CYFR says why.
       *   One that got no answer settles refused `uncertain`.
       *   `requested` resolves with the request's id once the person is
       *   asked, or with null when it was decided without asking them.
       *   Arguments outside the wire reject `invalid_argument`.
       */
      request(operation, args = {}) {
        if (!isRequest(operation, args)) {
          const refused = invalid("a request names tool.action with an object of arguments");
          return requestHandle(refused, Promise.resolve(null));
        }
        if (!framed) return requestHandle(Promise.resolve(CANCELLED), Promise.resolve(null));
        let heard2;
        const requested = new Promise((resolve) => heard2 = resolve);
        return requestHandle(awaitAnswer("request", { operation, args }, heard2), requested);
      },
      /**
       * On a canvas, show a file of a card of the thread it draws, by the
       * file item's id: CYFR opens it in its own large view, or downloads it.
       * It answers nothing.
       */
      show(file) {
        verb("show", { file });
      },
      /**
       * On a canvas, act on cards of the thread it draws: `acts`, a list of
       * one or more entries, each one act on one card, no card named twice:
       * `{card, act: "answer", question, picked, words}`, `question` the
       * card's question as its stream publishes it, with `picked`, at most
       * eight places of its choices counted from 0, `words`, a string, or
       * both; `{card, act: "dismiss"}`; or `{card, act: "change",
       * set, base}`, `set` holding one or more of `title`, `text` and `params`,
       * each the field's new value whole, and `base` the card's revision the
       * page read when the edit began, which the SDK never fills in. The list
       * has no count. It needs no input
       * of the person's: the canvas sends when it decides, while it is shown.
       * Every act is written, or none is. Answers `{outcome: "accepted"}`,
       * every act standing on its card; `{outcome: "refused", reason, at}`,
       * the refusal's class and the index of the entry refused, nothing
       * written, with `revision`, the card's revision that stands now, when
       * the reason is `stale`: another change landed after the one `base`
       * names, so read the card again and change it then; `{outcome: "cancelled"}`, not run since the canvas was not
       * shown live; or, when no answer came within half a minute,
       * `{outcome: "refused", reason: "uncertain"}`, with no `at`: the acts
       * may have been written, and the canvas's stream says what stands.
       * Nothing is tried again. A list outside these shapes rejects
       * `invalid_argument` and sends nothing.
       * @returns {Promise<{outcome: string, reason?: string, at?: number, revision?: number}>}
       */
      card(acts) {
        if (!isActs(acts)) {
          return invalid("acts are one or more answers with a question, dismissals or changes with a set, each card named once");
        }
        if (!framed) return Promise.resolve(CANCELLED);
        return awaitAnswer("card", { acts });
      },
      /**
       * On a canvas, hear what the shell tells it: `installed` (the installed
       * tinctures, `[{ref, name, icon, open}]`), `posture` (`desk` or
       * `hand`), `covered` (the rects of it, `{x, y, width, height}` in its
       * own pixels, that the shown tinctures cover), `state` (`live` or
       * `frozen`) or `canvas` (as `cyfr.canvas` reads it); on another tincture,
       * `subject`, what it was opened on again. The latest value, if one has
       * come, is handed to a new handler first.
       * @returns {function} stops the handler hearing more
       */
      on(event, handler) {
        if (!CANVAS_EVENTS.includes(event)) {
          throw new TypeError("cyfr.on takes installed, posture, covered, state, canvas or subject");
        }
        if (typeof handler !== "function") throw new TypeError("cyfr.on takes a function");
        const entry = { handler };
        handlers.get(event).add(entry);
        if (latest.has(event)) deliver(event, entry, latest.get(event));
        return () => {
          handlers.get(event).delete(entry);
        };
      },
      /** Close this frame. */
      close() {
        verb("close");
      },
      /** Set this frame's title. */
      title(title) {
        verb("title", { title });
      },
      /** Tell the shell the tincture is ready. */
      ready() {
        readyCalled = true;
        verb("ready");
      },
      /**
       * Ask the person for a secret through the shell's own prompt, stored in
       * the vault as the entry `name`. The frame never sees the value. Only
       * from a frame the person can see: one sent from a hidden or frozen
       * frame is dropped and resolves `{saved: false}` at once.
       * @param {string} name - the vault entry's name
       * @returns {Promise<{saved: boolean}>} once the prompt closes: whether an
       *   entry was saved, and nothing else. One prompt at a time: a second ask
       *   while one is open rejects as `pending`.
       */
      credential(name) {
        if (typeof name !== "string" || name === "") return invalid("a vault entry has a name");
        if (!framed) return Promise.reject(noFrame());
        if (prompt !== null) {
          return Promise.reject(new CyfrError("A credential prompt is already open.", "pending"));
        }
        return new Promise((resolve) => {
          prompt = resolve;
          verb("credential", { name });
        });
      }
    };
    function onPageEvent(event) {
      const heard2 = decodePageEvent(event && event.detail);
      const onEvent = heard2 && pushed.get(heard2.ev);
      if (!onEvent) return;
      try {
        onEvent(heard2.event);
      } catch (_error) {
      }
    }
    return { api: Object.freeze(api), onWindowMessage, onPageError, onKeydown, onPageEvent };
  }
  function eventToken() {
    const bytes = globalThis.crypto.getRandomValues(new Uint8Array(16));
    return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
  }

  // js/sdk/index.js
  var Socket = window.WebSocket;
  var client = createClient({
    win: window,
    fetchFn: window.fetch.bind(window),
    socketFn: (url) => new Socket(url),
    base: document.baseURI
  });
  window.addEventListener("message", client.onWindowMessage);
  window.addEventListener("error", client.onPageError);
  window.addEventListener("unhandledrejection", client.onPageError);
  window.addEventListener("keydown", client.onKeydown, true);
  window.addEventListener(PAGE_EVENT, client.onPageEvent);
  window.cyfr = client.api;
})();
