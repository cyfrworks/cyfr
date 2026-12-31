// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import Network
import WebKit

// What a page could have WebKit put on the screen beside it, or tell to a
// network. A page's own dialogs, a window of its own and a print need a
// delegate that shows them, and this one shows none.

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

/// Where nothing of macOS' listens. All goes there but what names this very
/// computer by its number, which macOS sends by no proxy.
private let nowhere = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)

/// Has the web view in the program's window at the address `window` open
/// nothing beside its page, take its page out of that window for no fullscreen
/// and no picture in a picture, and reach no network. It is called on the main
/// thread.
@_cdecl("prism_window_refuse")
func windowRefuse(_ window: UInt) {
  MainActor.assumeIsolated {
    let its = NSApplication.shared.windows.first { address($0) == window }
    var views = [its?.contentView].compactMap { $0 }
    while let view = views.popLast() {
      views += view.subviews
      guard let view = view as? WKWebView else { continue }
      view.uiDelegate = refusing
      let preferences = view.configuration.preferences
      preferences.isElementFullscreenEnabled = false
      preferences.setValue(false, forKey: "allowsPictureInPictureMediaPlayback")
      view.configuration.websiteDataStore.proxyConfigurations = [
        ProxyConfiguration(httpCONNECTProxy: nowhere)
      ]
    }
  }
}
