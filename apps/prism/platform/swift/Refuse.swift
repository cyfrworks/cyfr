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
/// computer by its number, which macOS sends by no proxy: a page's early
/// connection there is among `refused`.
private let nowhere = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)

/// WebKit's own names for what no page of the program's gets of it. A name that
/// is taken away by a script is there again in a frame whose document has not
/// come, or is kept out: WebKit runs none in what stands there until then.
private let refused: Set<String> = [
  "ApplePayEnabled", "AsyncClipboardAPIEnabled", "ContactPickerAPIEnabled",
  "DOMPasteAccessRequestsEnabled", "DigitalCredentialsEnabled",
  "LinkDNSPrefetchEnabled", "LinkPreconnect", "MediaDevicesEnabled", peers,
  "PictureInPictureAPIEnabled", "PointerLockEnabled",
  "RemotePlaybackEnabled", "ScreenCaptureEnabled", "SelectShowPickerEnabled", "SpeechRecognitionEnabled",
  "WebAuthenticationEnabled", "WebShareEnabled", "WirelessPlaybackTargetAPIEnabled",
]

/// The one that goes round the content policy and the proxy both.
private let peers = "PeerConnectionEnabled"

/// Turns each of them off, and says whether `peers` was among them. An older
/// WebKit has not all of the others.
@MainActor private func turnOff(in preferences: WKPreferences) -> Bool {
  let lists = NSSelectorFromString("_features")
  let sets = NSSelectorFromString("_setEnabled:forFeature:")
  let kind = WKPreferences.self as AnyObject
  guard kind.responds(to: lists), preferences.responds(to: sets) else { return false }
  let features = kind.perform(lists)?.takeUnretainedValue() as? [NSObject] ?? []
  typealias Sets = @convention(c) (WKPreferences, Selector, ObjCBool, NSObject) -> Void
  let set = unsafeBitCast(preferences.method(for: sets), to: Sets.self)
  var isRefused = false
  for feature in features {
    guard let name = feature.value(forKey: "key") as? String, refused.contains(name) else { continue }
    set(preferences, sets, false, feature)
    isRefused = isRefused || name == peers
  }
  return isRefused
}

/// Has the web view in the program's window at the address `window` open
/// nothing beside its page, take its page out of that window for no fullscreen
/// and no picture in a picture, and reach no network. Says whether it does. It is
/// called on the main thread.
@_cdecl("prism_window_refuse")
func windowRefuse(_ window: UInt) -> Bool {
  MainActor.assumeIsolated {
    let its = NSApplication.shared.windows.first { address($0) == window }
    var isTold = false
    var views = [its?.contentView].compactMap { $0 }
    while let view = views.popLast() {
      views += view.subviews
      guard let view = view as? WKWebView else { continue }
      view.uiDelegate = refusing
      let preferences = view.configuration.preferences
      isTold = turnOff(in: preferences)
      preferences.isElementFullscreenEnabled = false
      preferences.setValue(false, forKey: "allowsPictureInPictureMediaPlayback")
      view.configuration.websiteDataStore.proxyConfigurations = [
        ProxyConfiguration(httpCONNECTProxy: nowhere)
      ]
    }
    return isTold
  }
}
