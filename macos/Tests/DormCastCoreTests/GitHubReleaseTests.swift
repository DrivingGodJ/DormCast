import CryptoKit
import Foundation
import Testing
@testable import DormCastCore

@Suite("GitHubRelease Tests")
struct GitHubReleaseTests {
    @Test("SemanticVersion comparison and validation")
    func semanticVersionComparisonAndParsing() throws {
        let v092 = try #require(SemanticVersion(string: "v0.9.2"))
        let v0910 = try #require(SemanticVersion(string: "0.9.10"))
        #expect(v092 < v0910)
        #expect(SemanticVersion(string: "1.0") == nil)
        #expect(SemanticVersion(string: "v1.2.beta") == nil)
    }

    @Test("Importance tier parsing, draft/prerelease ignore, and foreign URL rejection")
    func importanceTierParsingAndForeignUrlRejection() throws {
        let payload = Data("verified macos release fixture".utf8)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        func makeReleaseJSON(
            tag: String = "v0.9.3",
            draft: Bool = false,
            prerelease: Bool = false,
            body: String = "Fixture",
            importance: String? = nil,
            macUrl: String? = nil
        ) -> Data {
            let ver = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            let url = macUrl ?? "https://github.com/DrivingGodJ/DormCast/releases/download/\(tag)/DormCast-\(ver)-macOS-arm64.dmg"
            var dict: [String: Any] = [
                "draft": draft,
                "prerelease": prerelease,
                "tag_name": tag,
                "body": body,
                "assets": [
                    [
                        "name": "DormCast-\(ver)-macOS-arm64.dmg",
                        "size": payload.count,
                        "browser_download_url": url,
                        "digest": "sha256:\(digest)"
                    ]
                ]
            ]
            if let importance { dict["importance"] = importance }
            return try! JSONSerialization.data(withJSONObject: dict)
        }

        let update = try GitHubReleaseClient.parse(makeReleaseJSON(), currentVersion: "0.9.2")
        #expect(update?.version == "0.9.3")
        #expect(update?.importance == .normal)
        #expect(update?.isImportant == false)
        #expect(update?.sha256 == digest)

        #expect(try GitHubReleaseClient.parse(makeReleaseJSON(), currentVersion: "0.9.3") == nil)
        #expect(try GitHubReleaseClient.parse(makeReleaseJSON(), currentVersion: "1.0.0") == nil)
        #expect(try GitHubReleaseClient.parse(makeReleaseJSON(draft: true), currentVersion: "0.9.2") == nil)
        #expect(try GitHubReleaseClient.parse(makeReleaseJSON(prerelease: true), currentVersion: "0.9.2") == nil)

        let impField = try GitHubReleaseClient.parse(makeReleaseJSON(importance: "important"), currentVersion: "0.9.2")
        #expect(impField?.importance == .important)
        #expect(impField?.isImportant == true)

        let normOverride = try GitHubReleaseClient.parse(makeReleaseJSON(body: "[重要更新] override", importance: "normal"), currentVersion: "0.9.2")
        #expect(normOverride?.importance == .normal)

        let impComment = try GitHubReleaseClient.parse(makeReleaseJSON(body: "Fixes\n<!-- dormcast-importance:important -->"), currentVersion: "0.9.2")
        let impBracket = try GitHubReleaseClient.parse(makeReleaseJSON(body: "[重要更新] 关键修复"), currentVersion: "0.9.2")
        let impCnBracket = try GitHubReleaseClient.parse(makeReleaseJSON(body: "【重要更新】安全修复"), currentVersion: "0.9.2")
        #expect(impComment?.isImportant == true)
        #expect(impBracket?.isImportant == true)
        #expect(impCnBracket?.isImportant == true)

        #expect(throws: (any Error).self) {
            try GitHubReleaseClient.parse(makeReleaseJSON(macUrl: "https://evil.example/DormCast-0.9.3-macOS-arm64.dmg"), currentVersion: "0.9.2")
        }
    }

    @Test("macOS, Windows, and Android asset parsers")
    func apkAndInstallerParsers() throws {
        let fixture = Data("asset fixture".utf8)
        let sha = SHA256.hash(data: fixture).map { String(format: "%02x", $0) }.joined()
        let json: [String: Any] = [
            "draft": false,
            "prerelease": false,
            "tag_name": "v0.9.5",
            "assets": [
                [
                    "name": "DormCast-0.9.5-macOS-arm64.zip",
                    "size": fixture.count,
                    "browser_download_url": "https://github.com/DrivingGodJ/DormCast/releases/download/v0.9.5/DormCast-0.9.5-macOS-arm64.zip",
                    "digest": "sha256:\(sha)"
                ],
                [
                    "name": "DormCast-0.9.5-Setup-x64.exe",
                    "size": fixture.count,
                    "browser_download_url": "https://github.com/DrivingGodJ/DormCast/releases/download/v0.9.5/DormCast-0.9.5-Setup-x64.exe",
                    "digest": "sha256:\(sha)"
                ],
                [
                    "name": "DormCast-Receiver-0.9.5.apk",
                    "size": fixture.count,
                    "browser_download_url": "https://github.com/DrivingGodJ/DormCast/releases/download/v0.9.5/DormCast-Receiver-0.9.5.apk",
                    "digest": "sha256:\(sha)"
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        #expect(try GitHubReleaseClient.parseMacOSInstaller(data)?.sha256 == sha)
        #expect(try GitHubReleaseClient.parseWindowsInstaller(data)?.sha256 == sha)
        #expect(try GitHubReleaseClient.parseApk(data)?.sha256 == sha)
    }

    @Test("API rate-limit fallback and streaming SHA-256 download verification")
    func rateLimitFallbackAndSha256DownloadVerification() async throws {
        let payload = Data("verified update fixture, never executed".utf8)
        let sha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let releaseJSON = try JSONSerialization.data(withJSONObject: [
            "draft": false,
            "prerelease": false,
            "tag_name": "v0.9.4",
            "body": "[重要更新] Test",
            "assets": [
                [
                    "name": "DormCast-0.9.4-macOS-arm64.dmg",
                    "size": payload.count,
                    "browser_download_url": "https://github.com/DrivingGodJ/DormCast/releases/download/v0.9.4/DormCast-0.9.4-macOS-arm64.dmg",
                    "digest": "sha256:\(sha)"
                ]
            ]
        ])

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseMockURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = GitHubReleaseClient(session: session)

        ReleaseMockURLProtocol.handler = { req in
            if req.url?.host == "api.github.com" {
                return (403, Data("rate limited".utf8))
            }
            if req.url?.lastPathComponent == "update.json" {
                return (200, releaseJSON)
            }
            return (200, payload)
        }

        let found = try #require(try await client.check(currentVersion: "0.9.2"))
        #expect(found.version == "0.9.4")
        #expect(found.isImportant)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dormcast-update-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let downloaded = try await client.download(update: found, toDirectory: tempDir)
        #expect(try Data(contentsOf: downloaded) == payload)
        try FileManager.default.removeItem(at: downloaded)

        var badUpdate = found
        badUpdate.sha256 = String(repeating: "0", count: 64)
        do {
            _ = try await client.download(update: badUpdate, toDirectory: tempDir)
            Issue.record("Expected sha256Mismatch")
        } catch let err as GitHubReleaseError {
            if case .sha256Mismatch = err { } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
        let leftover = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(leftover.isEmpty)

        ReleaseMockURLProtocol.handler = { _ in
            (200, Data("not-json".utf8))
        }
        let silent = await client.checkSilently(currentVersion: "0.9.2")
        #expect(silent == nil)
    }
}

private final class ReleaseMockURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, body) = Self.handler?(request) ?? (404, Data())
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(body.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
