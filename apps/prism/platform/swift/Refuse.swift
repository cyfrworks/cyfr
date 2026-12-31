// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import WebKit

// What a page could have WebKit put on the screen beside it. A page's own
// dialogs, a window of its own and a print need a delegate that shows them,
// and this one shows none.

@MainActor private final class Refusing: NSObject, WKUIDelegate {
  func webView(
    _: WKWebView, runOpenPanelWith _: WKOpenPanelParameters, initiatedByFrame _: WKFrameInfo,
    completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
  ) {
    completionHandler(nil)
  }

  func webView(
    _: WKWebView, requestMediaCapturePermissionFor _: WKSecurityOrigin,
    initiatedByFrame _: WKFrameInfo, type _: WKMediaCaptureType,
    decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
  ) {
    decisionHandler(.deny)
  }
}

/// A web view does not keep the delegate it has.
@MainActor private let refusing = Refusing()

/// Has the web view in the program's window at the address `window` open
/// nothing beside its page. It is called on the main thread.
@_cdecl("prism_window_refuse")
func windowRefuse(_ window: UInt) {
  MainActor.assumeIsolated {
    var views = [own(window)?.contentView].compactMap { $0 }
    while let view = views.popLast() {
      (view as? WKWebView)?.uiDelegate = refusing
      views += view.subviews
    }
  }
}
