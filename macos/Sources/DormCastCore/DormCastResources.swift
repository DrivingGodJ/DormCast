import COpenSSL
import COpus
import Foundation

public enum DormCastResources {
    private static let assetMimeTypes: [String: String] = [
        "/": "text/html; charset=utf-8",
        "/index.html": "text/html; charset=utf-8",
        "/app.js": "text/javascript; charset=utf-8",
        "/sync.js": "text/javascript; charset=utf-8",
        "/theme.js": "text/javascript; charset=utf-8",
        "/media.js": "text/javascript; charset=utf-8",
        "/style.css": "text/css; charset=utf-8",
        "/apple-touch-icon.png": "image/png",
        "/favicon.png": "image/png",
        "/icon-192.png": "image/png",
        "/icon-512.png": "image/png",
        "/manifest.webmanifest": "application/manifest+json"
    ]

    static func hasAsset(_ path: String) -> Bool { assetMimeTypes[path] != nil }

    public static func wwwrootURL() -> URL? {
        if let appBundleURL = Bundle.main.resourceURL?.appendingPathComponent("wwwroot", isDirectory: true),
           FileManager.default.fileExists(atPath: appBundleURL.appendingPathComponent("index.html").path) {
            return appBundleURL
        }
        if let moduleURL = Bundle.module.url(forResource: "wwwroot", withExtension: nil),
           FileManager.default.fileExists(atPath: moduleURL.appendingPathComponent("index.html").path) {
            return moduleURL
        }
        let repoFallback = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/wwwroot", isDirectory: true)
        if FileManager.default.fileExists(atPath: repoFallback.appendingPathComponent("index.html").path) {
            return repoFallback
        }
        return nil
    }

    public static func loadStaticAsset(path: String) -> (data: Data, contentType: String)? {
        guard let mime = assetMimeTypes[path], let root = wwwrootURL() else {
            return nil
        }
        let filename = path == "/" ? "index.html" : String(path.dropFirst())
        let fileURL = root.appendingPathComponent(filename)
        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        return (data, mime)
    }

    public static var opusVersionString: String {
        String(cString: opus_get_version_string())
    }

    public static var openSSLVersionString: String {
        String(cString: OpenSSL_version(OPENSSL_VERSION))
    }
}
