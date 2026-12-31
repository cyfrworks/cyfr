// A program that asks to sign in at a page, as the app does.
import AppKit
import AuthenticationServices
setbuf(stdout, nil)
final class A: NSObject, NSApplicationDelegate, ASWebAuthenticationPresentationContextProviding {
  var s: ASWebAuthenticationSession?
  let w = NSWindow(contentRect: .init(x: 200, y: 200, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
  func presentationAnchor(for: ASWebAuthenticationSession) -> ASPresentationAnchor { w }
  func applicationDidFinishLaunching(_: Notification) {
    w.title = "Asks"; w.makeKeyAndOrderFront(nil); NSApp.activate()
    s = ASWebAuthenticationSession(url: URL(string: CommandLine.arguments[1])!, callbackURLScheme: "run.cyfr.app") { back, why in print("came back:", back as Any, why as Any); exit(0) }
    s!.presentationContextProvider = self
    print("started:", s!.start())
  }
}
let app = NSApplication.shared; let d = A(); app.delegate = d; app.setActivationPolicy(.regular); app.run()
