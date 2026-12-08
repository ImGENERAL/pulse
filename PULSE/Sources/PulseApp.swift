import SwiftUI
import UIKit
import WebKit

@main
struct PulseApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            PulseWebView()
                .background(Color(red: 0.04, green: 0.05, blue: 0.07).ignoresSafeArea())
        }
        .onChange(of: phase) { p in
            if p == .active { Core.shared.strap.syncNow(manual: false); Core.shared.health.fetch() }
            if p == .background { Core.shared.scheduleRefresh() }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Core.shared.registerBackground()
        Core.shared.start()
        return true
    }
}

struct PulseWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let ucc = WKUserContentController()
        ucc.add(Core.shared, name: "pulse")
        ucc.addUserScript(WKUserScript(source: Core.shared.injectedStateScript(), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let cfg = WKWebViewConfiguration()
        cfg.userContentController = ucc
        cfg.websiteDataStore = .default()
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        if #available(iOS 16.4, *) { web.isInspectable = true }
        Core.shared.web = web
        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
