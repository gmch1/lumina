import SwiftUI
import AppKit
import Darwin

extension Notification.Name {
    static let luminaOpenSettings = Notification.Name("com.lumina.openSettings")
    static let luminaLibraryWindowClosing = Notification.Name("com.lumina.libraryWindowClosing")
}

@main
struct LuminaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var library = LibraryManager()
    @AppStorage("lumina.keepServing") private var keepServing = true
    @AppStorage("lumina.remote.enabled") private var webEnabled = false
    @AppStorage("dlna.enabled") private var dlnaEnabled = false

    init() {
        // Prevent SIGPIPE from killing the app when remote HTTP/SMB clients or ffmpeg pipes close early
        signal(SIGPIPE, SIG_IGN)
    }

    var body: some Scene {
        Window("Lumina", id: "library") {
            MainContentView()
                .environmentObject(library)
                .onAppear { appDelegate.library = library }
                .preferredColorScheme(.dark)
                .frame(minWidth: 1020, minHeight: 680)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    NotificationCenter.default.post(name: .luminaOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
        MenuBarExtra("Lumina", systemImage: "play.tv", isInserted: .constant(keepServing && (webEnabled || dlnaEnabled))) {
            ServiceStatus()
            Divider()
            Button("退出 Lumina 并停止服务") { NSApp.terminate(nil) }
        }
    }
}

@MainActor
private struct ServiceStatus: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var web = RemoteWebServer.shared
    @ObservedObject var dlna = DLNAHost.shared

    var body: some View {
        Button("显示 Lumina") {
            openWindow(id: "library")
            NSApp.activate(ignoringOtherApps: true)
        }
        if web.isEnabledPreference {
            Text(web.isRunning ? "网页服务 · 端口 \(web.activePort)" : web.lastError ?? "网页服务正在启动")
            ForEach(web.isRunning ? web.lanAddresses : []) { address in
                let url = address.urlString(port: web.activePort)
                Button("复制 \(url)") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                }
            }
        }
        if dlna.enabled { Text("DLNA · \(dlna.status)") }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var library: LibraryManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        let keepServing = UserDefaults.standard.object(forKey: "lumina.keepServing") as? Bool ?? true
        guard keepServing && (RemoteWebServer.shared.isEnabledPreference || DLNAHost.shared.enabled) else { return true }
        // Synchronously flush progress & tear down active MPV playback BEFORE hiding or locking Private Space
        ActivePlayerRegistry.shared.shutdownAllForTermination()
        NotificationCenter.default.post(name: .luminaLibraryWindowClosing, object: nil)
        if library?.isPrivateMode == true { library?.exitPrivateMode() }
        return false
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
