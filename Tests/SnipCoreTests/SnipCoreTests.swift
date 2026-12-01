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

@Suite("SnipCore Renderer & Annotations")
struct RendererAndAnnotationTests {
    private func makeSolidImage(width: Int, height: Int, color: SRGBColor) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func pixelRGB(in image: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8, UInt8) {
        let bytes = try #require(ImageEncoder.rgba8Bytes(for: image))
        let idx = (y * image.width + x) * 4
        return (bytes[idx], bytes[idx + 1], bytes[idx + 2], bytes[idx + 3])
    }

    @Test("Golden test: overlapping highlighter strokes match single stroke (Multiply on light & Screen on dark)")
    func highlighterOverlapConsistency() throws {
        // 1. Light mode (white background)
        let lightBg = makeSolidImage(width: 120, height: 120, color: .white)
        #expect(StrokeGeometry.recommendHighlighterBlendMode(in: lightBg, around: CGPoint(x: 60, y: 60)) == .multiplyOnLight)

        let h1 = Annotation.highlighter(
            id: UUID(),
            points: [CGPoint(x: 10, y: 60), CGPoint(x: 110, y: 60)],
            color: .yellow,
            lineWidthPx: 24,
            blendMode: .multiplyOnLight
        )
        let h2 = Annotation.highlighter(
            id: UUID(),
            points: [CGPoint(x: 60, y: 10), CGPoint(x: 60, y: 110)],
            color: .yellow,
            lineWidthPx: 24,
            blendMode: .multiplyOnLight
        )
        let lightDoc = SnipDocument(baseImage: lightBg, scaleFactor: 1.0, captureMode: .rectangle, annotations: [h1, h2])
        let lightRendered = try #require(lightDoc.renderedImage())
        let singleLight = try pixelRGB(in: lightRendered, x: 25, y: 60)
        let overlapLight = try pixelRGB(in: lightRendered, x: 60, y: 60)
        #expect(singleLight == overlapLight)

        // 2. Dark mode (#1E1E1E background)
        let darkBg = makeSolidImage(width: 120, height: 120, color: SRGBColor(r: 30.0 / 255.0, g: 30.0 / 255.0, b: 30.0 / 255.0))
        #expect(StrokeGeometry.recommendHighlighterBlendMode(in: darkBg, around: CGPoint(x: 60, y: 60)) == .screenOnDark)

        let dh1 = Annotation.highlighter(
            id: UUID(),
            points: [CGPoint(x: 10, y: 60), CGPoint(x: 110, y: 60)],
            color: .yellow,
            lineWidthPx: 24,
            blendMode: .screenOnDark
        )
        let dh2 = Annotation.highlighter(
            id: UUID(),
            points: [CGPoint(x: 60, y: 10), CGPoint(x: 60, y: 110)],
            color: .yellow,
            lineWidthPx: 24,
            blendMode: .screenOnDark
        )
        let darkDoc = SnipDocument(baseImage: darkBg, scaleFactor: 1.0, captureMode: .rectangle, annotations: [dh1, dh2])
        let darkRendered = try #require(darkDoc.renderedImage())
        let singleDark = try pixelRGB(in: darkRendered, x: 25, y: 60)
        let overlapDark = try pixelRGB(in: darkRendered, x: 60, y: 60)
        #expect(singleDark == overlapDark)
        // Screen-blended dark highlight must brighten the dark band noticeably
        #expect(Int(singleDark.0) > 80)
    }

    @Test("Solid redaction completely obscures base image and prior annotations")
    func redactionOpaqueGuarantee() throws {
        let base = try #require(ImageEncoder.makeTestPatternImage(width: 100, height: 100))
        let pen = Annotation.pen(
            id: UUID(),
            points: [CGPoint(x: 20, y: 20), CGPoint(x: 80, y: 80)],
            color: .white,
            lineWidthPx: 12
        )
        let redact = Annotation.redact(
            id: UUID(),
            rect: CGRect(x: 30, y: 30, width: 40, height: 40),
            color: .black
        )
        let doc = SnipDocument(baseImage: base, scaleFactor: 1.0, captureMode: .rectangle, annotations: [pen, redact])
        let rendered = try #require(doc.renderedImage())
        let center = try pixelRGB(in: rendered, x: 50, y: 50)
        #expect(center == (0, 0, 0, 255))
    }

    @Test("Non-destructive crop translates annotations without modifying model coordinates")
    func nonDestructiveCropTranslatesAnnotations() throws {
        let base = makeSolidImage(width: 200, height: 200, color: .white)
        let redact = Annotation.redact(id: UUID(), rect: CGRect(x: 110, y: 120, width: 30, height: 20), color: .black)
        let doc = SnipDocument(
            baseImage: base,
            scaleFactor: 1.0,
            captureMode: .rectangle,
            annotations: [redact],
            cropRect: SnipPixelRect(x: 100, y: 100, width: 60, height: 60)
        )
        let rendered = try #require(doc.renderedImage())
        #expect(rendered.width == 60)
        #expect(rendered.height == 60)
        // Redaction at (110..140, 120..140) lands at (10..40, 20..40) in cropped output.
        #expect(try pixelRGB(in: rendered, x: 25, y: 30) == (0, 0, 0, 255))
        #expect(try pixelRGB(in: rendered, x: 5, y: 5) == (255, 255, 255, 255))
    }

    @Test("Swept-segment eraser hit-testing, resize handles, and RDP simplification")
    func hitTestingAndSimplification() {
        let stroke = Annotation.pen(
            id: UUID(),
            points: [CGPoint(x: 10, y: 50), CGPoint(x: 100, y: 50)],
            color: .red,
            lineWidthPx: 4
        )
        // Fast vertical swipe straight across horizontal stroke hits even though endpoints are far away
        #expect(stroke.intersectsSegment(from: CGPoint(x: 50, y: 0), to: CGPoint(x: 50, y: 100), radiusPx: 2) == true)
        #expect(stroke.intersectsSegment(from: CGPoint(x: 50, y: 0), to: CGPoint(x: 50, y: 30), radiusPx: 2) == false)

        // Resize handle moves arrow end cleanly
        let arrow = Annotation.shape(
            id: UUID(),
            kind: .arrow,
            start: CGPoint(x: 10, y: 10),
            end: CGPoint(x: 50, y: 50),
            color: .red,
            lineWidthPx: 4,
            filled: false
        )
        let resized = arrow.updatingHandle(.end, to: CGPoint(x: 120, y: 80))
        if case .shape(_, _, let s, let e, _, _, _) = resized {
            #expect(s == CGPoint(x: 10, y: 10))
            #expect(e == CGPoint(x: 120, y: 80))
        } else {
            Issue.record("Expected shape after resize")
        }

        // RDP collapses nearly collinear points
        let dense = (0...20).map { CGPoint(x: CGFloat($0) * 5, y: 10 + (Double($0 % 2) * 0.1)) }
        let simplified = StrokeGeometry.simplifyRDP(dense, epsilon: 0.5)
        #expect(simplified.count == 2)
    }

    @Test("Window corner mask removes alpha=0 wedges while keeping partial vibrancy opaque")
    func windowCornerMasking() throws {
        // 4x4 opaque red frozen crop
        let frozen = makeSolidImage(width: 4, height: 4, color: .red)

        // 4x4 live alpha mask: (0,0) has alpha=0 (corner wedge), (1,1) has alpha=128 (vibrancy), (2,2) alpha=255
        var maskBytes = [UInt8](repeating: 255, count: 4 * 4 * 4)
        maskBytes[3] = 0 // pixel (0,0) transparent corner wedge
        maskBytes[(1 * 4 + 1) * 4 + 3] = 128 // pixel (1,1) translucent glass vibrancy
        let provider = try #require(CGDataProvider(data: Data(maskBytes) as CFData))
        let liveMask = try #require(CGImage(
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 16,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))

        let masked = try #require(WindowCornerMask.applyCornerAlphaMask(frozenRGB: frozen, liveAlphaSource: liveMask))
        let corner = try pixelRGB(in: masked, x: 0, y: 0)
        let vibrancy = try pixelRGB(in: masked, x: 1, y: 1)
        let interior = try pixelRGB(in: masked, x: 2, y: 2)

        #expect(corner == (0, 0, 0, 0))
        #expect(vibrancy.3 == 255)
        #expect(vibrancy == interior)

        // Dimension mismatch must return nil (safe fallback to raw crop)
        let differentSize = makeSolidImage(width: 5, height: 4, color: .white)
        #expect(WindowCornerMask.applyCornerAlphaMask(frozenRGB: frozen, liveAlphaSource: differentSize) == nil)
    }

    @Test("Counter, Spotlight, Pixelate, Magnifier (post-redaction safe), and Backdrop render cleanly")
    func extendedAnnotationsAndBackdrop() throws {
        let base = try #require(ImageEncoder.makeTestPatternImage(width: 200, height: 200))
        let doc = SnipDocument(
            baseImage: base,
            scaleFactor: 2.0,
            captureMode: .rectangle,
            annotations: [
                .pixelate(id: UUID(), rect: CGRect(x: 10, y: 10, width: 60, height: 60), blockSizePx: 12),
                .spotlight(id: UUID(), rect: CGRect(x: 80, y: 80, width: 80, height: 80)),
                .counter(id: UUID(), center: CGPoint(x: 40, y: 140), number: 1, color: .blue, radiusPx: 18),
                .redact(id: UUID(), rect: CGRect(x: 100, y: 100, width: 40, height: 40), color: .black),
                .magnifier(id: UUID(), center: CGPoint(x: 120, y: 120), radiusPx: 26, zoom: 2.0),
            ],
            backdrop: .ocean
        )
        #expect(doc.nextCounterNumber == 2)
        let content = try #require(DocumentRenderer.renderContent(doc))
        #expect(content.width == 200)
        #expect(content.height == 200)
        // Center of redaction inside magnifier must stay solid black (no secret bleed!)
        let redactedCenter = try pixelRGB(in: content, x: 120, y: 120)
        #expect(redactedCenter == (0, 0, 0, 255))

        let framed = try #require(DocumentRenderer.render(doc))
        #expect(framed.width > 200)
        #expect(framed.height > 200)
        #expect(CGSize(width: framed.width, height: framed.height) == doc.pixelSize)
    }

    @Test("Cut Out horizontal & vertical strips and Composite side-by-side")
    func cutOutAndComposite() throws {
        let base = try #require(ImageEncoder.makeTestPatternImage(width: 100, height: 100))
        let cutH = try #require(ImageTransforms.cutOutHorizontalStrip(from: base, minY: 30, maxY: 60))
        #expect(cutH.width == 100)
        #expect(cutH.height == 70)

        let cutV = try #require(ImageTransforms.cutOutVerticalStrip(from: base, minX: 20, maxX: 50))
        #expect(cutV.width == 70)
        #expect(cutV.height == 100)

        let combined = try #require(ImageTransforms.composite(primary: base, addition: cutH, direction: .right, gapPx: 10))
        #expect(combined.width == 210)
        #expect(combined.height == 100)
    }

    @Test("ScrollStitcher detects exact vertical overlap and stitches seamless tall image")
    func scrollStitcherAccuracy() throws {
        // Generate a tall textured synthetic 120x360 image with unique horizontal stripes
        let w = 120, fullH = 360
        var bytes = [UInt8](repeating: 255, count: w * fullH * 4)
        for y in 0..<fullH {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                bytes[idx] = UInt8((y * 3 + x) % 256)
                bytes[idx + 1] = UInt8(((y / 7) * 53 + x * 2) % 256)
                bytes[idx + 2] = UInt8(((y * 11 + x * 5) ^ 0x5A) % 256)
                bytes[idx + 3] = 255
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let tall = try #require(CGImage(
            width: w, height: fullH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))

        // Slice 3 overlapping 120x180 viewport windows scrolled down by 90px each (0..180, 90..270, 180..360)
        let f1 = try #require(tall.cropping(to: CGRect(x: 0, y: 0, width: w, height: 180)))
        let f2 = try #require(tall.cropping(to: CGRect(x: 0, y: 90, width: w, height: 180)))
        let f3 = try #require(tall.cropping(to: CGRect(x: 0, y: 180, width: w, height: 180)))

        let stitcher = ScrollStitcher()
        #expect(stitcher.appendFrame(f1).appendedNewRows == 180)
        #expect(stitcher.appendFrame(f1).appendedNewRows == 0) // duplicate ignored
        #expect(stitcher.appendFrame(f2).appendedNewRows == 90)
        #expect(stitcher.appendFrame(f3).appendedNewRows == 90)

        let stitched = try #require(stitcher.makeStitchedImage())
        #expect(stitched.width == w)
        #expect(stitched.height == fullH)
        let diff = ImageEncoder.compareImages(tall, stitched, tolerance: 0)
        #expect(diff.maxChannelDelta == 0)
    }
}
