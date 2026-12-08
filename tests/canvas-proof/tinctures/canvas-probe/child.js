// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A script of the probe's own files that the `frame_rule` step names from
// a child frame the probe appends (probe.js `frameRule`). Run there, it
// says so to the frame's parent, then reports each policy violation the
// child's document saw after it, the child's inline script's among them.

const seen = []
document.addEventListener("securitypolicyviolation", (event) => {
  seen.push({ directive: event.effectiveDirective || event.violatedDirective, blocked: String(event.blockedURI || "").split(":")[0] })
})
parent.postMessage({ probe: "frame-rule", ran: "external", origin: String(self.origin) }, "*")
setTimeout(() => parent.postMessage({ probe: "frame-rule", violations: seen }, "*"), 1200)
