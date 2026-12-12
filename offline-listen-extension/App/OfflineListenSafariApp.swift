import AppKit
import SwiftUI

/// The app the Safari extension ships in. It has two jobs, both things the
/// extension can't do from inside Safari: send you to Safari's settings to turn
/// the extension on, and ask where the Shared Download List should be saved.
@main
struct OfflineListenSafariApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Offline Listen for Safari") {
            ContentView()
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// One window, opened to set things up — closing it is done.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
