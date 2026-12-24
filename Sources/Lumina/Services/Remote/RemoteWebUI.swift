import Foundation

/// Loads the standalone LAN Web UI assets (`Resources/Web/{index.html, app.css, app.js}`).
/// Resolves cleanly from both `Lumina.app/Contents/Resources/Web` and SwiftPM `Bundle.module` (`swift test` / `swift run`).
enum RemoteWebUI {
    static let indexHTMLData: Data = loadAsset(name: "index", ext: "html")
    static let appCSSData: Data = loadAsset(name: "app", ext: "css")
    static let appJSData: Data = loadAsset(name: "app", ext: "js")

    static var indexHTML: String {
        String(data: indexHTMLData, encoding: .utf8) ?? ""
    }

    private static func loadAsset(name: String, ext: String) -> Data {
        // 1. Standalone macOS .app bundle (`Contents/Resources/Web/...`)
        if let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Web"),
           let data = try? Data(contentsOf: url) {
            return data
        }
        // 2. SwiftPM resource bundle (`Bundle.module` for `swift test` / `swift run`)
        if let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Web"),
           let data = try? Data(contentsOf: url) {
            return data
        }
        // 3. Fallback directly next to Bundle.main executable (dev runs)
        if let url = Bundle.main.url(forResource: name, withExtension: ext),
           let data = try? Data(contentsOf: url) {
            return data
        }
        return Data()
    }
}
