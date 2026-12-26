import SwiftUI
import AppKit
import Darwin

@main
struct LuminaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var library = LibraryManager()

    init() {
        // Prevent SIGPIPE from killing the app when remote HTTP/SMB clients or ffmpeg pipes close early
        signal(SIGPIPE, SIG_IGN)
    }

    var body: some Scene {
        WindowGroup {
            MainContentView()
                .environmentObject(library)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1020, minHeight: 680)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Flush playback progress synchronously & tear down active player BEFORE locking Private Space
        ActivePlayerRegistry.shared.shutdownAllForTermination()
        SeekThumbnailService.shared.suspendAllActivity()
        DLNAHost.shared.stop()
        RemoteWebServer.shared.stop()
        SMBStreamingServer.shared.suspendForSystemSleep()
        SMBStreamingServer.shared.purgePrivateTargets()
        PrivateSpaceManager.shared.lock()
    }
}
