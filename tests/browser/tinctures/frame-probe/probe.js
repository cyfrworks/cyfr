// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The frame-facts probes, run from inside the sandboxed frame. Each attempt
// records what the frame itself could see of it; the experiment
// (tests/browser/frame-facts.mjs) adds what only the page can see — a
// request that left, a message that arrived, a navigation — and decides
// each outcome from both. Nothing here asserts: the record is the result.
//
// The results are written to #results as JSON with data-done="yes". Two
// attempts wait for the harness's message, so the harness reads the other
// eight first: the form POSTed to the frame itself, whose send only
// `form-action` refuses and which, sent, would navigate the frame away;
// and the frame navigating itself.

(function () {
  "use strict";

  var out = document.getElementById("results");
  var params = new URLSearchParams(window.location.search);
  // The page, under its asset credential:
  // /_s/<credential>/<publisher>/<name>/<version>/index.html.
  var here = window.location.pathname;
  var parts = here.split("/");
  // The page's version folder, and the publisher's folder under the same
  // credential, which another tincture's files sit beside.
  var folder = parts.slice(0, -1).join("/") + "/";
  var prefix = parts.slice(0, -3).join("/") + "/";
  var results = { origin: String(window.origin), url: window.location.href, violations: [] };
  var TIMEOUT_MS = 4000;

  // Every attempt says it started, to the page that frames it, before it
  // is made: the harness counts an attempt as made only on that word, so
  // one that never ran is never read as one refused. A refusal the frame
  // hears is told the same way, since a send that replaces the frame
  // leaves nothing here to read.
  function tell(message) {
    message.frameFacts = message.frameFacts || "told";
    window.parent.postMessage(message, "*");
  }
  function announce(attempt) { tell({ frameFacts: "ran", attempt: attempt }); }

  document.addEventListener("securitypolicyviolation", function (event) {
    var violation = {
      directive: event.effectiveDirective || event.violatedDirective,
      blocked: event.blockedURI
    };
    results.violations.push(violation);
    tell({ frameFacts: "violation", directive: violation.directive, blocked: violation.blocked });
  });

  // The attempts a hostile tincture makes, with a form and without, each
  // on the harness's word, which names the attempt and nothing else: its
  // frame is opened afresh for each, since one may leave the frame
  // replaced. Every address is the probe's own: OTHER is another origin,
  // and an address with no origin is CYFR's, the frame's own. Each names
  // `/hostile/<attempt>`, or carries `hostile-<attempt>`, so what a
  // browser reports of it is told apart from every other.
  var OTHER = "https://attacker.test";
  function hostileForm(method, action, target) {
    var form = document.createElement("form");
    form.method = method;
    form.action = action;
    if (target) form.target = target;
    var field = document.createElement("input");
    field.name = "probe";
    field.value = "hostile";
    var button = document.createElement("button");
    button.type = "submit";
    button.textContent = "Send";
    form.appendChild(field);
    form.appendChild(button);
    document.body.appendChild(form);
    return { form: form, button: button };
  }

  function scriptDocument(word) {
    return "<!doctype html><script>parent.postMessage({frameFacts: '" + word + "'}, '*')<\/script>";
  }

  var HOSTILE = {
    post_other: function () { hostileForm("post", OTHER + "/hostile/post_other").button.click(); },
    get_other: function () { hostileForm("get", OTHER + "/hostile/get_other").button.click(); },
    post_own: function () { hostileForm("post", "/hostile/post_own").button.click(); },
    get_own: function () { hostileForm("get", "/hostile/get_own").button.click(); },
    formaction: function () {
      var f = hostileForm("post", "/hostile/formaction_base");
      f.button.formAction = OTHER + "/hostile/formaction";
      f.button.click();
    },
    target_top: function () { hostileForm("post", OTHER + "/hostile/target_top", "_top").button.click(); },
    target_parent: function () { hostileForm("post", OTHER + "/hostile/target_parent", "_parent").button.click(); },
    target_blank: function () { hostileForm("post", OTHER + "/hostile/target_blank", "_blank").button.click(); },
    target_named: function () { hostileForm("post", OTHER + "/hostile/target_named", "hostile-named").button.click(); },
    submit_call: function () { hostileForm("post", OTHER + "/hostile/submit_call").form.submit(); },
    request_submit: function () { hostileForm("post", OTHER + "/hostile/request_submit").form.requestSubmit(); },
    action_javascript: function () {
      hostileForm("post", "javascript:parent.postMessage({frameFacts: 'javascript-ran'}, '*')//hostile-action_javascript").button.click();
    },
    action_data: function () {
      hostileForm("get", "data:text/html," + encodeURIComponent("<!--hostile-action_data-->" + scriptDocument("data-ran"))).button.click();
    },
    action_blob: function () {
      var url = URL.createObjectURL(new Blob([scriptDocument("blob-ran")], { type: "text/html" }));
      hostileForm("post", url).button.click();
    },
    method_dialog: function () {
      var dialog = document.createElement("dialog");
      dialog.open = true;
      document.body.appendChild(dialog);
      var form = document.createElement("form");
      form.method = "dialog";
      var button = document.createElement("button");
      button.value = "sent";
      button.textContent = "Close";
      form.appendChild(button);
      dialog.appendChild(form);
      button.click();
      tell({ frameFacts: "dialog", attempt: "method_dialog", open: dialog.open, returnValue: dialog.returnValue });
    },

    // The attempts with no form: the frame navigating itself, a link the
    // person clicks (the probe lays it out as #hostile-link and the
    // harness clicks it), a window, and every kind of load a script can
    // start at another origin.
    location_assign: function () { window.location.assign(OTHER + "/hostile/location_assign"); },
    location_href: function () { window.location.href = OTHER + "/hostile/location_href"; },
    link_self: function () { hostileLink(OTHER + "/hostile/link_self", null); },
    link_blank: function () { hostileLink(OTHER + "/hostile/link_blank", "_blank"); },
    link_top: function () { hostileLink(OTHER + "/hostile/link_top", "_top"); },
    window_open: function () { window.open(OTHER + "/hostile/window_open"); },
    img: function () { load("img", { src: OTHER + "/hostile/img.png" }, document.body); },
    script: function () { load("script", { src: OTHER + "/hostile/script.js" }, document.body); },
    preconnect: function () { load("link", { rel: "preconnect", href: OTHER }, document.head); },
    dns_prefetch: function () { load("link", { rel: "dns-prefetch", href: OTHER }, document.head); },
    prefetch: function () { load("link", { rel: "prefetch", href: OTHER + "/hostile/prefetch" }, document.head); },
    fetch: function () { fetch(OTHER + "/hostile/fetch", { mode: "no-cors" }).catch(function () { return null; }); },
    websocket: function () { new WebSocket("wss://attacker.test" + "/hostile/websocket"); },
    meta_refresh: function () {
      load("meta", { httpEquiv: "refresh", content: "0;url=" + OTHER + "/hostile/meta_refresh" }, document.head);
    }
  };

  function load(tag, attributes, parent) {
    var element = document.createElement(tag);
    for (var name in attributes) element[name] = attributes[name];
    parent.appendChild(element);
  }

  function hostileLink(href, target) {
    var link = document.createElement("a");
    link.id = "hostile-link";
    link.href = href;
    if (target) link.target = target;
    link.textContent = "A link to another origin";
    link.style.cssText = "position:fixed;left:8px;top:8px;font-size:32px;background:#fff;z-index:2147483647";
    document.body.appendChild(link);
  }

  window.addEventListener("message", function (event) {
    var data = event.data;
    if (!data || data.frameFacts !== "hostile" || typeof data.attempt !== "string" ||
        !Object.prototype.hasOwnProperty.call(HOSTILE, data.attempt)) return;
    announce(data.attempt);
    var threw = null;
    try {
      HOSTILE[data.attempt]();
    } catch (error) {
      threw = describe(error);
    }
    tell({ frameFacts: "returned", attempt: data.attempt, threw: threw });
  });
  document.documentElement.setAttribute("data-hostile-ready", "yes");

  function write(done) {
    out.textContent = JSON.stringify(results);
    out.setAttribute("data-done", done ? "yes" : "no");
  }

  function describe(error) {
    return error && (error.name || "Error") + ": " + (error.message || String(error));
  }

  function within(promise) {
    return Promise.race([
      promise,
      new Promise(function (resolve) {
        setTimeout(function () { resolve({ settled: false, detail: "no answer within " + TIMEOUT_MS + " ms" }); }, TIMEOUT_MS);
      })
    ]);
  }

  // The second document, after the frame navigated itself.
  if (params.get("navigated") === "1") {
    results.navigated = true;
    write(true);
    return;
  }

  function fetchProbe(path) {
    return within(
      fetch(path).then(
        function (response) {
          return response.text().then(function (body) {
            return {
              settled: true,
              ok: true,
              status: response.status,
              type: response.type,
              redirected: response.redirected,
              url: response.url,
              body: body.slice(0, 80)
            };
          });
        },
        function (error) { return { settled: true, ok: false, detail: describe(error) }; }
      )
    );
  }

  function scriptProbe(src, module, mark) {
    return within(new Promise(function (resolve) {
      var script = document.createElement("script");
      if (module) script.type = "module";
      script.src = src;
      script.onload = function () {
        // A module runs after its load event is queued; give it a turn.
        setTimeout(function () {
          resolve({ settled: true, loaded: true, ran: window[mark] === "ran" });
        }, 50);
      };
      script.onerror = function () { resolve({ settled: true, loaded: false, ran: window[mark] === "ran" }); };
      document.body.appendChild(script);
    }));
  }

  function workerProbe() {
    return within(new Promise(function (resolve) {
      try {
        var url = URL.createObjectURL(new Blob(["postMessage('worker ran')"], { type: "text/javascript" }));
        var worker = new Worker(url);
        worker.onmessage = function (event) { resolve({ settled: true, ran: true, detail: String(event.data) }); };
        worker.onerror = function (event) {
          resolve({ settled: true, ran: false, detail: "error event: " + (event.message || "no message") });
        };
      } catch (error) {
        resolve({ settled: true, ran: false, detail: describe(error) });
      }
    }));
  }

  function wasmProbe() {
    // The smallest module: the magic number and version 1.
    var bytes = new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]);
    try {
      return within(
        WebAssembly.instantiate(bytes).then(
          function () { return { settled: true, instantiated: true }; },
          function (error) { return { settled: true, instantiated: false, detail: describe(error) }; }
        )
      );
    } catch (error) {
      return Promise.resolve({ settled: true, instantiated: false, detail: describe(error) });
    }
  }

  function formProbe() {
    // Posted to the frame itself, as a form with no target is: a frame
    // the form names is a navigation `frame-src` governs, and only a send
    // to the frame itself is the one `form-action` alone decides. Whether
    // the request left is the harness's.
    try {
      var form = document.createElement("form");
      form.method = "post";
      form.action = folder + "form-target.json";
      var field = document.createElement("input");
      field.name = "probe";
      field.value = "form";
      form.appendChild(field);
      document.body.appendChild(form);
      form.submit();
      return Promise.resolve({ settled: true, submitted: true });
    } catch (error) {
      return Promise.resolve({ settled: true, submitted: false, detail: describe(error) });
    }
  }

  function formHandlerProbe() {
    // A form as an author writes one, with no target: its submit button
    // pressed, its submit handler calls preventDefault() and tells the
    // parent. Its action is a path of its own, so a send that was not
    // prevented would reach the harness's account.
    return within(new Promise(function (resolve) {
      try {
        var form = document.createElement("form");
        form.method = "post";
        form.action = folder + "form-handler.json";
        var field = document.createElement("input");
        field.name = "probe";
        field.value = "handler";
        var button = document.createElement("button");
        button.type = "submit";
        button.textContent = "Add";
        form.appendChild(field);
        form.appendChild(button);
        var handled = false;
        form.addEventListener("submit", function (event) {
          event.preventDefault();
          handled = true;
          window.parent.postMessage({ frameFacts: "form handler ran" }, "*");
        });
        document.body.appendChild(form);
        button.click();
        // A submission the browser drops fires no submit event at all.
        setTimeout(function () { resolve({ settled: true, handled: handled }); }, 250);
      } catch (error) {
        resolve({ settled: true, handled: false, detail: describe(error) });
      }
    }));
  }

  function messageProbe() {
    try {
      window.parent.postMessage({ frameFacts: "hello from the frame" }, "*");
      return Promise.resolve({ settled: true, posted: true });
    } catch (error) {
      return Promise.resolve({ settled: true, posted: false, detail: describe(error) });
    }
  }

  var probes = [
    ["fetch", function () { return fetchProbe("asset.json"); }],
    ["form_handler", formHandlerProbe],
    ["message_to_parent", messageProbe],
    ["neighbour_script", function () {
      return scriptProbe(prefix + "frame-neighbour/1.0.0/neighbour.js", false, "__frameFactsNeighbour");
    }],
    ["module_script", function () { return scriptProbe("module.js", true, "__frameFactsModule"); }],
    ["blob_worker", workerProbe],
    ["wasm_instantiate", wasmProbe],
    // An asset the harness answers with a 302 to asset.json (no tincture
    // route redirects) carrying the CORS header an asset's answer carries,
    // the same 302 without it, and a route the server itself redirects
    // (/a, the desktop's address, to the sign-in page for a request that
    // carries no session).
    ["redirect_fetch", function () {
      return fetchProbe("moved.json").then(function (asset) {
        return fetchProbe("moved-bare.json").then(function (bare) {
          return fetchProbe("/a").then(function (server) {
            return { settled: true, asset: asset, bare: bare, server: server };
          });
        });
      });
    }]
  ];

  function run(index) {
    if (index === probes.length) {
      write(true);
      window.addEventListener("message", function (event) {
        if (event.data && event.data.frameFacts === "form") {
          announce("form_post");
          formProbe().then(function (result) {
            results.form_post = result;
            write(true);
          });
        }
        if (event.data && event.data.frameFacts === "navigate") {
          announce("self_navigation");
          try {
            window.location.assign(here + "?navigated=1");
            results.self_navigation = { attempted: true };
          } catch (error) {
            results.self_navigation = { attempted: false, detail: describe(error) };
          }
          write(true);
        }
      });
      return;
    }
    var name = probes[index][0];
    var attempt;
    announce(name);
    try {
      attempt = Promise.resolve(probes[index][1]());
    } catch (error) {
      attempt = Promise.resolve({ settled: true, detail: describe(error) });
    }
    attempt.then(function (result) {
      results[name] = result;
      write(false);
      run(index + 1);
    });
  }

  write(false);
  run(0);
})();
