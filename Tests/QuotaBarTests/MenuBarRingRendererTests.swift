import AppKit
import XCTest
@testable import QuotaBarCore

final class MenuBarRingRendererTests: XCTestCase {
    func testRenderProducesNonEmptyRetinaImageWithTemplateDisabled() {
        let claude = RingItem(
            letter: "C",
            usedPercent: 25,
            severity: .normal,
            hasError: false
        )
        let antigravity = RingItem(
            letter: "A",
            usedPercent: 60,
            severity: .normal,
            hasError: false
        )

        let image = MenuBarRingRenderer.render(
            claude: claude,
            antigravity: antigravity,
            showPercentage: false,
            isDarkAppearance: true,
            scale: 2.0
        )

        XCTAssertFalse(image.isTemplate)
        XCTAssertEqual(image.size.height, 22, accuracy: 0.01)
        XCTAssertGreaterThan(image.size.width, 36)

        let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        XCTAssertNotNil(cgImage)
        XCTAssertEqual(cgImage?.height, 44)
        XCTAssertGreaterThan(cgImage?.width ?? 0, 72)
    }

    func testShowPercentageIncreasesRenderedWidth() {
        let claude = RingItem(
            letter: "C",
            usedPercent: 37,
            severity: .normal,
            hasError: false
        )
        let antigravity = RingItem(
            letter: "A",
            usedPercent: 13,
            severity: .normal,
            hasError: false
        )

        let compact = MenuBarRingRenderer.render(
            claude: claude,
            antigravity: antigravity,
            showPercentage: false,
            isDarkAppearance: true
        )
        let withPct = MenuBarRingRenderer.render(
            claude: claude,
            antigravity: antigravity,
            showPercentage: true,
            isDarkAppearance: true
        )

        XCTAssertGreaterThan(withPct.size.width, compact.size.width + 30)
    }

    func testRendersDistinctImagesForDifferentPercentagesAndStates() throws {
        let emptyImage = MenuBarRingRenderer.render(
            claude: RingItem(letter: "C", usedPercent: 0, severity: .normal, hasError: false),
            antigravity: RingItem(letter: "A", usedPercent: 0, severity: .normal, hasError: false),
            showPercentage: false,
            isDarkAppearance: true
        )
        let midWarnImage = MenuBarRingRenderer.render(
            claude: RingItem(letter: "C", usedPercent: 50, severity: .normal, hasError: false),
            antigravity: RingItem(letter: "A", usedPercent: 85, severity: .warning, hasError: false),
            showPercentage: false,
            isDarkAppearance: true
        )
        let errorCriticalImage = MenuBarRingRenderer.render(
            claude: RingItem(letter: "C", usedPercent: nil, severity: nil, hasError: true),
            antigravity: RingItem(letter: "A", usedPercent: 100, severity: .critical, hasError: false),
            showPercentage: false,
            isDarkAppearance: true
        )

        let emptyPNG = try pngData(for: emptyImage)
        let midWarnPNG = try pngData(for: midWarnImage)
        let errorCriticalPNG = try pngData(for: errorCriticalImage)

        XCTAssertFalse(emptyPNG.isEmpty)
        XCTAssertNotEqual(emptyPNG, midWarnPNG)
        XCTAssertNotEqual(midWarnPNG, errorCriticalPNG)
        XCTAssertNotEqual(emptyPNG, errorCriticalPNG)
    }

    func testLightAndDarkAppearanceRenderDistinctTrackAndLabelPixels() throws {
        let claude = RingItem(
            letter: "C",
            usedPercent: 40,
            severity: .normal,
            hasError: false
        )
        let antigravity = RingItem(
            letter: "A",
            usedPercent: 75,
            severity: .warning,
            hasError: false
        )

        let lightImage = MenuBarRingRenderer.render(
            claude: claude,
            antigravity: antigravity,
            showPercentage: true,
            isDarkAppearance: false
        )
        let darkImage = MenuBarRingRenderer.render(
            claude: claude,
            antigravity: antigravity,
            showPercentage: true,
            isDarkAppearance: true
        )

        let lightPNG = try pngData(for: lightImage)
        let darkPNG = try pngData(for: darkImage)

        XCTAssertNotEqual(lightPNG, darkPNG)
    }

    private func pngData(for image: NSImage) throws -> Data {
        let rep = try XCTUnwrap(
            image.representations.compactMap { $0 as? NSBitmapImageRep }.first
        )
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}
