#if os(macOS)
import AppKit
#endif
import SwiftUI
import XCTest
@testable import GiroCrabUI

/// Privacy mode (Ansicht › Privatmodus ⇧⌘H, GitHub #530): hides amounts
/// (or all personal data) on screen.
final class PrivacyModeTests: XCTestCase {
    func testPersonalRedactionImpliesAmounts() {
        XCTAssertEqual(ReportRedaction.amounts.effective, .amounts)
        XCTAssertEqual(ReportRedaction.personal.effective, [.personal, .amounts])
        XCTAssertEqual(
            ReportRedaction([.personal, .labels]).effective,
            [.personal, .amounts, .labels]
        )
    }

    /// Tag names may name people (#228): hidden by default, without „Kategorien ausblenden“.
    func testTagNamesAreHiddenByDefault() {
        XCTAssertTrue(BugReport.Options().redaction(demo: false).contains(.tagNames))
        XCTAssertTrue(PrivacyMode.redaction(enabled: true, scope: PrivacyMode.defaultScope).contains(.tagNames))
        XCTAssertFalse(ReportRedaction.labels.contains(.tagNames))
        XCTAssertEqual(ReportRedaction.categoryNames, .labels)
        XCTAssertEqual(ReportRedaction.groupNames, .labels)
        XCTAssertEqual(ReportRedaction.securityNames, .labels)
    }

    func testPrivacyModeRedaction() {
        XCTAssertEqual(PrivacyMode.redaction(enabled: false, scope: .amounts), [])
        XCTAssertEqual(PrivacyMode.redaction(enabled: false, scope: .personal), [])
        XCTAssertEqual(PrivacyMode.redaction(enabled: true, scope: .amounts), .amounts)
        XCTAssertEqual(PrivacyMode.redaction(enabled: true, scope: .personal), [.personal, .amounts])
    }

    func testAmountsOnlyPrivacyAllowsVisibleTextButBlocksWholeBookingCopy() {
        let disabled = PrivacyMode.redaction(enabled: false, scope: .amounts)
        XCTAssertTrue(disabled.allowsBookingTextCopy)
        XCTAssertTrue(disabled.allowsWholeBookingCopy)

        let amounts = PrivacyMode.redaction(enabled: true, scope: .amounts)
        XCTAssertTrue(amounts.allowsBookingTextCopy)
        XCTAssertFalse(amounts.allowsWholeBookingCopy)
    }

    func testPersonalRedactionBlocksBothKindsOfBookingCopy() {
        let personal = PrivacyMode.redaction(enabled: true, scope: .personal)
        XCTAssertFalse(personal.allowsBookingTextCopy)
        XCTAssertFalse(personal.allowsWholeBookingCopy)
        XCTAssertFalse(ReportRedaction.labels.allowsWholeBookingCopy)
    }

    /// #1007: switching privacy mode on without picking a scope hides names and purposes too.
    func testDefaultScopeHidesPersonalData() {
        XCTAssertEqual(PrivacyMode.defaultScope, .personal)
        let redaction = PrivacyMode.redaction(enabled: true, scope: PrivacyMode.defaultScope)
        XCTAssertTrue(redaction.contains(.personal))
        XCTAssertTrue(redaction.contains(.amounts))
    }

    func testLaunchOptionsPrivacyFlags() {
        XCTAssertTrue(LaunchOptions(arguments: ["app"]).redaction.isEmpty)

        let amountsOnly = LaunchOptions(arguments: ["app", "--privacy"])
        XCTAssertEqual(amountsOnly.redaction, .amounts)

        let allPersonal = LaunchOptions(arguments: ["app", "--privacy=all"])
        XCTAssertEqual(allPersonal.redaction, [.personal, .amounts])
    }

    #if os(macOS)
    /// Hidden content is not drawn at all. Red stands for the content: the smudge has no colour,
    /// so any red left is a leak, and no two pictures have to match.
    @MainActor
    func testSensitiveContentIsNotDrawnWhileHidden() throws {
        func drawsContent(_ kind: ReportRedaction, _ redaction: ReportRedaction) throws -> Bool {
            let renderer = ImageRenderer(content: Color(red: 1, green: 0, blue: 0).frame(width: 40, height: 20)
                .sensitive(kind).environment(\.reportRedaction, redaction))
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            return (0..<image.pixelsWide).contains { x in
                (0..<image.pixelsHigh).contains { y in
                    guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return true }
                    return c.alphaComponent > 0.02 && c.redComponent - max(c.greenComponent, c.blueComponent) > 0.1
                }
            }
        }
        for kind: ReportRedaction in [.personal, .amounts, .labels] {
            XCTAssertTrue(try drawsContent(kind, []))
            XCTAssertFalse(try drawsContent(kind, kind))
        }
        XCTAssertFalse(try drawsContent(.amounts, .personal), "hiding names hides amounts too")
        XCTAssertTrue(try drawsContent(.amounts, .labels))
    }
    #endif
}
