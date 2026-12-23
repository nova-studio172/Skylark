import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Recreate the background session early so pending download
        // completion events are delivered after a background relaunch.
        DownloadManager.shared.activate()
        return true
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadManager.sessionIdentifier else {
            completionHandler()
            return
        }
        DownloadManager.shared.backgroundCompletionHandler = completionHandler
        DownloadManager.shared.activate()
    }
}

@main
struct SkylarkApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = BrowserStore()

    var body: some Scene {
        WindowGroup {
            ContentView(store: store)
                .onOpenURL { url in
                    // Links handed to us as the (default) browser open
                    // in a fresh tab, like Safari.
                    guard let scheme = url.scheme?.lowercased(),
                          scheme == "http" || scheme == "https" else { return }
                    if UserscriptParser.isUserscriptURL(url) {
                        store.beginUserscriptInstall(url: url)
                    } else {
                        store.addTab(url: url)
                    }
                }
        }
    }
}
