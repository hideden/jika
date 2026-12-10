import SwiftUI
import XCTest
@testable import JIKA

final class PhoneAboutSettingsTests: XCTestCase {
    func testSiteLinksFollowTheLanguage() {
        let japanese = Locale(identifier: "ja_JP"), english = Locale(identifier: "en_GB")
        XCTAssertEqual(JIKALinks.site(for: japanese).absoluteString, "https://jika.hideden.dev/")
        XCTAssertEqual(JIKALinks.site(for: english).absoluteString, "https://jika.hideden.dev/en/")
        XCTAssertEqual(JIKALinks.privacy(for: japanese).absoluteString, "https://jika.hideden.dev/privacy/")
        XCTAssertEqual(JIKALinks.privacy(for: english).absoluteString, "https://jika.hideden.dev/en/privacy/")
        XCTAssertEqual(JIKALinks.docs(for: japanese).absoluteString, "https://jika.hideden.dev/docs/")
        XCTAssertEqual(JIKALinks.docs(for: english).absoluteString, "https://jika.hideden.dev/en/docs/")
    }

    func testEveryBundledLicenseIsListedWithItsText() throws {
        let assets = try XCTUnwrap(Bundle.main.url(forResource: "TerminalAssets", withExtension: "bundle"))
        let shipped = try FileManager.default.contentsOfDirectory(atPath: assets.path)
            .filter { $0.hasSuffix(OpenSourceLicense.fileSuffix) }
        let licenses = OpenSourceLicense.bundled()
        XCTAssertFalse(licenses.isEmpty)
        XCTAssertEqual(Set(licenses.map { $0.name + OpenSourceLicense.fileSuffix }), Set(shipped))
        XCTAssertEqual(licenses.map(\.name), licenses.map(\.name).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        })
        XCTAssertTrue(licenses.contains { $0.name == "xterm" })
        for license in licenses {
            XCTAssertTrue(license.text.contains("Copyright"), license.name)
        }
        let xterm = try XCTUnwrap(licenses.first { $0.name == "xterm" }).readableText
        let paragraphs = xterm.components(separatedBy: "\n\n")
        // Three copyright holders on their own lines, then the permission notice as one paragraph.
        XCTAssertEqual(paragraphs.first?.components(separatedBy: "\n").count, 3)
        XCTAssertTrue(paragraphs[1].hasPrefix("Permission is hereby granted"), paragraphs[1])
        XCTAssertFalse(paragraphs[1].contains("\n"))
        XCTAssertTrue(paragraphs[1].contains("obtaining a copy of this software"))
        XCTAssertEqual(OpenSourceLicense.reflowed("A\r\nB\r\n\r\n  C  \n"), "A B\n\nC")
    }

    #if os(iOS)

    @MainActor
    func testSettingsEndWithSupportAndAboutSections() async throws {
        let sections = NavigationStack { Form { PhoneAboutSettings() } }
        let rows = try await renderedRows(sections, height: 560, named: "Support and About settings")
        try assertOrder(["Support", "Debug Log", "Version", "Privacy Policy", "Open Source Licenses"], in: rows)
        // The source code is one link away on the official site.
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Source Code") }, rows.description)
        XCTAssertTrue(rows.joined(separator: " ").contains(JIKABrand.version), rows.description)
        XCTAssertTrue(PhoneAboutSettings.versionForClipboard.hasSuffix("\(JIKABrand.version) (\(JIKABrand.build))"))
    }
    #endif
}
