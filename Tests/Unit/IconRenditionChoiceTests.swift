import AppKit
import XCTest

/// Which stored rendition feeds a chip's exact-pixel bitmap, and the stand-in used mid-drag.
final class IconRenditionChoiceTests: XCTestCase {
    private typealias Rendition = IconRenditionChoice.Rendition

    /// The system app-icon set after `AppIconResolver` drops the plated small @1x renditions.
    private let appIcon: [Rendition] = [
        .init(points: 16, pixels: 32), .init(points: 18, pixels: 36), .init(points: 24, pixels: 48),
        .init(points: 32, pixels: 64),
        .init(points: 128, pixels: 128), .init(points: 128, pixels: 256),
        .init(points: 256, pixels: 256), .init(points: 256, pixels: 512),
        .init(points: 512, pixels: 512), .init(points: 512, pixels: 1024),
        .init(points: 1024, pixels: 1024), .init(points: 1024, pixels: 2048),
    ]

    private func chosen(points: CGFloat, scale: CGFloat, in set: [Rendition]? = nil) -> Rendition? {
        let set = set ?? appIcon
        return IconRenditionChoice.sourceIndex(in: set, points: points, displayScale: scale).map { set[$0] }
    }

    func testPixelsRoundsTheTargetEdge() {
        XCTAssertEqual(IconRenditionChoice.pixels(points: 40 * 120 / 54, displayScale: 2), 178)
        XCTAssertEqual(IconRenditionChoice.pixels(points: 40 * 71 / 54, displayScale: 1), 53)
        XCTAssertEqual(IconRenditionChoice.pixels(points: 0, displayScale: 2), 1)
    }

    func testRetinaNativeSlotUsesThe128ptArtworkAt2x() {
        XCTAssertEqual(chosen(points: 40, scale: 2), Rendition(points: 128, pixels: 256))
    }

    func testRetinaTallestBarStillCoversInPixels() {
        // 88.89pt → 178px: 128pt@2x (256px) covers; 128pt@1x would be an upscale.
        XCTAssertEqual(chosen(points: 40 * 120 / 54, scale: 2), Rendition(points: 128, pixels: 256))
    }

    func testOneXDisplayUsesThe128ptArtworkAt1xNotTheSmallArtworkAt2x() {
        // The 发糊 case: 53px used to come from the 64px 32pt@2x rendition.
        XCTAssertEqual(chosen(points: 40 * 71 / 54, scale: 1), Rendition(points: 128, pixels: 128))
        XCTAssertEqual(chosen(points: 40 * 110 / 54, scale: 1), Rendition(points: 128, pixels: 128))
    }

    func testSmallTargetTakesTheSmallestCoveringArtworkEvenAtAnotherScale() {
        // Drawer capsule preview: the small @1x renditions are gone (plated), so the 18pt artwork
        // comes from its @2x rendition on a 1x display too.
        XCTAssertEqual(chosen(points: 18, scale: 1), Rendition(points: 18, pixels: 36))
        XCTAssertEqual(chosen(points: 18, scale: 2), Rendition(points: 18, pixels: 36))
        // 24pt on 1x: the 24pt@2x rendition, not the 32pt one.
        XCTAssertEqual(chosen(points: 24, scale: 1), Rendition(points: 24, pixels: 48))
    }

    func testAppIconsPreferDetailedArtworkAtCompactSizesWithoutUpscaling() {
        for scale: CGFloat in [1, 2] {
            let expected = Rendition(points: 128, pixels: Int(128 * scale))
            let index = IconRenditionChoice.sourceIndex(in: appIcon, points: 28, displayScale: scale,
                                                        minimumArtworkPoints: 128)
            XCTAssertEqual(index.map { appIcon[$0] }, expected)
        }
    }

    func testDetailedArtworkPolicyFallsBackToBestAvailableCustomIcon() {
        let small = [Rendition(points: 24, pixels: 48), Rendition(points: 32, pixels: 64)]
        let index = IconRenditionChoice.sourceIndex(in: small, points: 28, displayScale: 2,
                                                    minimumArtworkPoints: 128)
        XCTAssertEqual(index.map { small[$0] }, small[1])
    }

    @MainActor
    func testCacheSeparatesOneXAndTwoXEvenWhenPhysicalPixelCountMatches() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 256, height: 256,
                                               bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let source = NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: NSSize(width: 128, height: 128))
        let cache = IconBitmapCache(minimumArtworkPoints: 128)
        let one = cache.image(name: "test", points: 56, displayScale: 1, appearance: nil,
                              allowsRendering: true) { source }
        let two = cache.image(name: "test", points: 28, displayScale: 2, appearance: nil,
                              allowsRendering: false) { source }
        XCTAssertFalse(one === two)
        XCTAssertEqual(one.size.width, 56)
        XCTAssertEqual(two.size.width, 28)
        XCTAssertEqual(one.representations.first?.pixelsWide, 56)
        XCTAssertEqual(two.representations.first?.pixelsWide, 56)
        let warm = cache.image(name: "test", points: 28, displayScale: 2, appearance: nil,
                               allowsRendering: false) { XCTFail("Unexpected cache miss"); return source }
        XCTAssertTrue(warm === two)
    }

    func testNothingCoversFallsBackToTheLargestRendition() {
        XCTAssertEqual(chosen(points: 2000, scale: 2), Rendition(points: 1024, pixels: 2048))
        XCTAssertEqual(chosen(points: 40, scale: 2, in: [.init(points: 32, pixels: 32)]), Rendition(points: 32, pixels: 32))
    }

    func testEmptyListHasNoSource() {
        XCTAssertNil(IconRenditionChoice.sourceIndex(in: [], points: 40, displayScale: 2))
    }

    func testStandInPrefersTheSmallestRenderedSizeThatCovers() {
        XCTAssertEqual(IconRenditionChoice.standInPixels(rendered: [80, 105, 178], target: 150), 178)
        XCTAssertEqual(IconRenditionChoice.standInPixels(rendered: [80, 105, 178], target: 90), 105)
        XCTAssertEqual(IconRenditionChoice.standInPixels(rendered: [80, 105, 178], target: 200), 178)
        XCTAssertNil(IconRenditionChoice.standInPixels(rendered: [], target: 90))
    }
}
