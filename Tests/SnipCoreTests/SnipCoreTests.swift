import CoreGraphics
import Foundation
import SnipCore
import Testing

@Suite("SnipCore Coordinate Math")
struct CoordinateTests {
    /// Primary 2x MacBook (1920x1243) + secondary 1x external (2560x1440) placed to the left & slightly higher.
    private func makeMixedLayout() -> DisplaySpaceLayout {
        let primaryHeight: CGFloat = 1243
        let primary = DisplaySpaceLayout.makeDisplayGeometry(
            displayID: 1,
            appKitFrame: CGRect(x: 0, y: 0, width: 1920, height: 1243),
            primaryDisplayHeight: primaryHeight,
            scaleFactor: 2.0,
            safeAreaTop: 37.5
        )
        // Secondary placed to the left (x = -2560) and extending 200pt above primary top (maxY = 1443 => y = 3)
        let secondary = DisplaySpaceLayout.makeDisplayGeometry(
            displayID: 2,
            appKitFrame: CGRect(x: -2560, y: 3, width: 2560, height: 1440),
            primaryDisplayHeight: primaryHeight,
            scaleFactor: 1.0,
            safeAreaTop: 0
        )
        // Tertiary stacked vertically below primary (y = -1080, height = 1080 => maxY = 0)
        let tertiary = DisplaySpaceLayout.makeDisplayGeometry(
            displayID: 3,
            appKitFrame: CGRect(x: 0, y: -1080, width: 1920, height: 1080),
            primaryDisplayHeight: primaryHeight,
            scaleFactor: 2.0,
            safeAreaTop: 0
        )
        return DisplaySpaceLayout(primaryDisplayHeight: primaryHeight, displays: [primary, secondary, tertiary])
    }

    @Test("AppKitGlobal <-> CGGlobal round-trip on primary, negative-origin, and stacked displays")
    func appKitCGRoundTrip() {
        let layout = makeMixedLayout()
        let primary = layout.display(forID: 1)!
        let secondary = layout.display(forID: 2)!
        let tertiary = layout.display(forID: 3)!

        // Primary: CG top-left is (0, 0), height 1243
        #expect(primary.cgBounds.rect == CGRect(x: 0, y: 0, width: 1920, height: 1243))
        #expect(primary.pixelWidth == 3840)
        #expect(primary.pixelHeight == 2486)

        // Secondary: AppKit maxY = 1443 => CG minY = 1243 - 1443 = -200
        #expect(secondary.cgBounds.rect == CGRect(x: -2560, y: -200, width: 2560, height: 1440))
        #expect(secondary.pixelWidth == 2560)
        #expect(secondary.pixelHeight == 1440)

        // Tertiary: AppKit maxY = 0 => CG minY = 1243 - 0 = 1243
        #expect(tertiary.cgBounds.rect == CGRect(x: 0, y: 1243, width: 1920, height: 1080))
        #expect(tertiary.pixelWidth == 3840)
        #expect(tertiary.pixelHeight == 2160)

        // Round-trip rectangles
        for display in layout.displays {
            let roundTripped = layout.appKitGlobal(from: display.cgBounds)
            #expect(roundTripped == display.appKitFrame)
        }
    }

    @Test("Display hit-testing and pixel coordinate conversion across mixed scales")
    func displayHitTestingAndPixels() {
        let layout = makeMixedLayout()
        let secondary = layout.display(forID: 2)!
        let primary = layout.display(forID: 1)!

        // Point near top-left of secondary: CG (-2550, -190) -> AppKit (-2550, 1433)
        let cgPt = CGGlobalPoint(x: -2550, y: -190)
        let akPt = layout.appKitGlobal(from: cgPt)
        #expect(akPt == AppKitGlobalPoint(x: -2550, y: 1433))
        #expect(layout.displayContaining(appKitPoint: akPt)?.displayID == 2)
        #expect(layout.displayPixelPoint(fromAppKitPoint: akPt, on: secondary) == DisplayPixelPoint(x: 10, y: 10))

        // Point 100pt from top-left on 2x primary: CG (100, 50) -> DisplayPixel (200, 100)
        let akPrimary = layout.appKitGlobal(from: CGGlobalPoint(x: 100, y: 50))
        #expect(layout.displayContaining(appKitPoint: akPrimary)?.displayID == 1)
        #expect(layout.displayPixelPoint(fromAppKitPoint: akPrimary, on: primary) == DisplayPixelPoint(x: 200, y: 100))
    }

    @Test("Local flipped rect to DisplayPixel clamps and rounds cleanly")
    func localFlippedCropClamping() {
        let layout = makeMixedLayout()
        let primary = layout.display(forID: 1)!

        // Unstandardized drag (right-to-left, bottom-to-top) + slight overshoot beyond display bounds
        let drag = CGRect(x: 200, y: 150, width: -220, height: -100) // x: -20..200, y: 50..150
        let px = primary.displayPixelRect(fromLocalFlippedRect: drag)
        #expect(px.rect == CGRect(x: 0, y: 100, width: 400, height: 200))

        // CGGlobal window straddling left edge of primary clips cleanly to primary
        let windowCG = CGGlobalRect(x: -100, y: 20, width: 300, height: 200)
        let windowPx = primary.displayPixelRect(fromCGGlobal: windowCG)
        #expect(windowPx.rect == CGRect(x: 0, y: 40, width: 400, height: 400))
    }
}

@Suite("SnipCore Image Encoding & Diff")
struct ImageEncoderTests {
    @Test("PNG pHYs DPI metadata round-trips at 1x and 2x")
    func pngDPIRoundTrip() throws {
        let img = try #require(ImageEncoder.makeTestPatternImage(width: 120, height: 80))

        let data2x = try #require(ImageEncoder.encodePNG(img, scaleFactor: 2.0))
        let dpi2x = try #require(ImageEncoder.readImageDPI(data2x))
        #expect(abs(dpi2x.dpiWidth - 144.0) < 0.5)
        #expect(abs(dpi2x.dpiHeight - 144.0) < 0.5)

        let data1x = try #require(ImageEncoder.encodePNG(img, scaleFactor: 1.0))
        let dpi1x = try #require(ImageEncoder.readImageDPI(data1x))
        #expect(abs(dpi1x.dpiWidth - 72.0) < 0.5)
        #expect(abs(dpi1x.dpiHeight - 72.0) < 0.5)

        let decoded = try #require(ImageEncoder.decodeImage(data2x))
        let diff = ImageEncoder.compareImages(img, decoded, tolerance: 0)
        #expect(diff.dimensionsMatch)
        #expect(diff.maxChannelDelta == 0)
        #expect(diff.mismatchPixelCount == 0)
    }

    @Test("Crop converts Display P3 input to standalone sRGB image")
    func cropConvertsP3ToSRGB() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try #require(CGContext(
            data: nil,
            width: 100,
            height: 100,
            bitsPerComponent: 8,
            bytesPerRow: 400,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(colorSpace: p3, components: [0.2, 0.7, 0.4, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        let p3Image = try #require(ctx.makeImage())

        let cropped = try #require(
            ImageEncoder.cropAndConvertToSRGB(
                p3Image,
                pixelRect: DisplayPixelRect(x: 10, y: 20, width: 40, height: 30)
            )
        )
        #expect(cropped.width == 40)
        #expect(cropped.height == 30)
        #expect(cropped.colorSpace?.name == CGColorSpace.sRGB)
    }

    @Test("1x downscale halves Retina image dimensions")
    func downscaleRetina() throws {
        let img = try #require(ImageEncoder.makeTestPatternImage(width: 200, height: 100))
        let scaled = try #require(ImageEncoder.downscaleTo1x(img, scaleFactor: 2.0))
        #expect(scaled.width == 100)
        #expect(scaled.height == 50)
    }

    @Test("Atomic file write replaces existing file cleanly without stray temps")
    func atomicFileWrite() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snip-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let target = tmpDir.appendingPathComponent("test.png")
        try ImageEncoder.writeAtomically(Data("first-longer-payload".utf8), to: target)
        try ImageEncoder.writeAtomically(Data("short".utf8), to: target)

        let readBack = try Data(contentsOf: target)
        #expect(readBack == Data("short".utf8))
        let entries = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
        #expect(entries == ["test.png"])
    }
}

@Suite("SnipCore Freeform & Window Hit Testing")
struct FreeformAndWindowTests {
    @Test("Freeform lasso clips to transparent bounding box using nonzero winding")
    func freeformLassoClip() throws {
        let source = try #require(ImageEncoder.makeTestPatternImage(width: 200, height: 200))
        let display = DisplayGeometry(
            displayID: 1,
            cgBounds: CGGlobalRect(x: 0, y: 0, width: 100, height: 100),
            appKitFrame: AppKitGlobalRect(x: 0, y: 0, width: 100, height: 100),
            scaleFactor: 2.0
        )
        // Diamond centered at (50, 50) in local points -> pixels (100, 100), radius 25pt (50px)
        let diamond: [CGPoint] = [
            CGPoint(x: 50, y: 25),
            CGPoint(x: 75, y: 50),
            CGPoint(x: 50, y: 75),
            CGPoint(x: 25, y: 50),
        ]
        let clipped = try #require(
            FreeformMask.extractFreeformSnip(from: source, localFlippedPoints: diamond, display: display)
        )
        #expect(clipped.width == 100)
        #expect(clipped.height == 100)
        let bytes = try #require(ImageEncoder.rgba8Bytes(for: clipped))

        // Corner pixel (0, 0) outside the diamond must be transparent (alpha == 0)
        #expect(bytes[3] == 0)
        // Center pixel (50, 50) inside the diamond must be opaque (alpha == 255)
        let centerIdx = (50 * clipped.width + 50) * 4
        #expect(bytes[centerIdx + 3] == 255)
    }

    @Test("Window hit-testing picks topmost window and flags cross-app overlap")
    func windowHitTesting() {
        let topOtherApp = WindowCandidate(
            windowID: 10,
            ownerPID: 200,
            ownerName: "Slack",
            title: "Slack",
            layer: 0,
            cgBounds: CGGlobalRect(x: 100, y: 100, width: 300, height: 300)
        )
        let bottomTarget = WindowCandidate(
            windowID: 20,
            ownerPID: 300,
            ownerName: "Safari",
            title: "Docs",
            layer: 0,
            cgBounds: CGGlobalRect(x: 0, y: 0, width: 500, height: 500)
        )
        let nonOverlapping = WindowCandidate(
            windowID: 30,
            ownerPID: 400,
            ownerName: "Notes",
            title: "Notes",
            layer: 0,
            cgBounds: CGGlobalRect(x: 600, y: 0, width: 300, height: 300)
        )

        let windows = [topOtherApp, bottomTarget, nonOverlapping]

        // Clicking inside overlap hits top window (not overlapped itself)
        let hitTop = WindowHitTester.hitTest(at: CGGlobalPoint(x: 150, y: 150), in: windows)
        #expect(hitTop?.window.windowID == 10)
        #expect(hitTop?.isOverlappedByHigherWindow == false)

        // Clicking exposed corner of bottomTarget hits bottomTarget and flags overlap by Slack
        let hitBottom = WindowHitTester.hitTest(at: CGGlobalPoint(x: 20, y: 20), in: windows)
        #expect(hitBottom?.window.windowID == 20)
        #expect(hitBottom?.isOverlappedByHigherWindow == true)

        // Clicking non-overlapping window is clean
        let hitRight = WindowHitTester.hitTest(at: CGGlobalPoint(x: 650, y: 50), in: windows)
        #expect(hitRight?.window.windowID == 30)
        #expect(hitRight?.isOverlappedByHigherWindow == false)
    }
}
