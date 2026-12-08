import Foundation
import Testing
@testable import MioTermCore

@Suite("应用更新检查与设置")
struct AppUpdateCheckerTests {
    @Test("语义化版本比较正确")
    func semanticVersionComparison() {
        let v1 = SemanticVersion(parsing: "v0.1.160")!
        let v2 = SemanticVersion(parsing: "0.1.161")!
        let v3 = SemanticVersion(parsing: "v0.2.0-beta1")!
        let v4 = SemanticVersion(parsing: "v1.0.0")!

        #expect(v1 < v2)
        #expect(v2 < v3)
        #expect(v3 < v4)
        #expect(v1.stringValue == "0.1.160")
        #expect(SemanticVersion(parsing: "invalid") == nil)
    }

    @Test("Release JSON 解析并按架构精确匹配资产")
    func parseReleaseJSONMatchesArchAndChecksum() {
        let json = """
        {
          "tag_name": "v0.1.162",
          "body": "- 修复若干问题\\n- 新增自动更新",
          "html_url": "https://gitee.com/yg92/mio-term/releases/tag/v0.1.162",
          "assets": [
            {
              "name": "MioTerm-0.1.162-macOS-x86_64.zip",
              "browser_download_url": "https://gitee.com/yg92/mio-term/releases/download/v0.1.162/MioTerm-0.1.162-macOS-x86_64.zip"
            },
            {
              "name": "MioTerm-0.1.162-macOS-arm64.zip",
              "browser_download_url": "https://gitee.com/yg92/mio-term/releases/download/v0.1.162/MioTerm-0.1.162-macOS-arm64.zip"
            },
            {
              "name": "checksums.txt",
              "browser_download_url": "https://gitee.com/yg92/mio-term/releases/download/v0.1.162/checksums.txt"
            }
          ]
        }
        """.data(using: .utf8)!

        let armParsed = AppUpdateChecker.parseReleaseJSON(json, source: .gitee, arch: "arm64")
        #expect(armParsed?.semver.stringValue == "0.1.162")
        #expect(armParsed?.matchedAsset?.name == "MioTerm-0.1.162-macOS-arm64.zip")
        #expect(armParsed?.checksumAsset?.name == "checksums.txt")

        let x86Parsed = AppUpdateChecker.parseReleaseJSON(json, source: .github, arch: "x86_64")
        #expect(x86Parsed?.matchedAsset?.name == "MioTerm-0.1.162-macOS-x86_64.zip")
    }

    @Test("checksums.txt SHA-256 解析与文件哈希校验")
    func parseChecksumsAndVerifyFileHash() throws {
        let checksums = """
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  MioTerm-0.1.162-macOS-x86_64.zip
        bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb  MioTerm-0.1.162-macOS-arm64.zip
        """
        #expect(
            AppUpdateChecker.parseSHA256(forAsset: "MioTerm-0.1.162-macOS-arm64.zip", in: checksums)
                == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        )
        #expect(AppUpdateChecker.parseSHA256(forAsset: "missing.zip", in: checksums) == nil)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("hello mioterm".utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let hash = try AppUpdateChecker.sha256Hex(of: tmp)
        #expect(hash.count == 64)
    }

    @Test("AppSettings autoCheckUpdates 默认开启且兼容旧 JSON")
    func settingsAutoCheckUpdatesDefaultAndCompatibility() throws {
        #expect(AppSettings.default.autoCheckUpdates == true)
        let legacyJSON = #"{"terminalFontSize":14}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AppSettings.self, from: legacyJSON)
        #expect(decoded.autoCheckUpdates == true)
        #expect(decoded.terminalFontSize == 14)
    }
}
