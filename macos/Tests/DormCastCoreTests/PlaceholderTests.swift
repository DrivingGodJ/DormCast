import Foundation
import Testing
@testable import DormCastCore

@Suite("DormCastCore Scaffold Tests")
struct PlaceholderTests {
    @Test("Static Opus and OpenSSL libraries link and respond")
    func staticLibrariesLinkAndRespond() {
        #expect(!DormCastResources.opusVersionString.isEmpty)
        #expect(!DormCastResources.openSSLVersionString.isEmpty)
    }

    @Test("Bundled wwwroot assets are locatable")
    func wwwrootAssetsAvailable() {
        #expect(DormCastResources.wwwrootURL() != nil)
        let index = DormCastResources.loadStaticAsset(path: "/")
        #expect(index != nil)
        #expect(index?.contentType == "text/html; charset=utf-8")
        #expect(DormCastResources.loadStaticAsset(path: "/app.js") != nil)
        #expect(DormCastResources.loadStaticAsset(path: "/sync.js") != nil)
        #expect(DormCastResources.loadStaticAsset(path: "/theme.js") != nil)
        #expect(DormCastResources.loadStaticAsset(path: "/media.js") != nil)
        #expect(DormCastResources.loadStaticAsset(path: "/style.css") != nil)
    }
}
