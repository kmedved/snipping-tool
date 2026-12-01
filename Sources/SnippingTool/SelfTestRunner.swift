import AppKit
import CoreGraphics
import Foundation
import SnipCore

/// In-app Phase 0 verification harness launched via:
/// `open -n -W -g --stdout <log> --stderr <log> ~/Applications/Snipping\ Tool.app --args --self-test --out <dir>`
///
/// Security boundary: NEVER exports arbitrary desktop/full-screen pixels. Only captures and writes
/// crops of Snipping Tool's own synthetic test-pattern window.
struct SelfTestReport: Codable {
    let status: String
    let permissionGranted: Bool
    let bundlePath: String
    let bundleIdentifier: String
    let displayCount: Int
    let primaryScaleFactor: Double
    let primaryPixelWidth: Int
    let primaryPixelHeight: Int
    let frozenColorSpaceName: String
    let coldCaptureMs: Double
    let warmCaptureMs: Double
    let patternCaptureDimensionsMatch: Bool
    let patternCaptureMaxChannelDelta: Int
    let patternCaptureMeanDelta: Double
    let overlayFreezeDimensionsMatch: Bool
    let overlayFreezeMaxChannelDelta: Int
    let overlayFreezeMeanDelta: Double
    let pasteboardTypes: [String]
    let pasteboardChangeCountUnchangedAfterEarlyFulfill: Bool
    let pasteboardDPIWidth: Double
    let pasteboardDPIHeight: Double
    let pasteboardPixelMaxDelta: Int
    let pasteboardEncodeMs: Double
    let ocrTranscriptMatched: Bool
    let quickRedactDetectedCount: Int
    let redactedTextRemovedFromOCR: Bool
    let notes: [String]
}

final class SelfTestRunner {
    private let outDir: URL
    private let captureEngine = CaptureEngine()
    private let overlayController = OverlayController()
    private let clipboardService = ClipboardService()

    init(outDir: URL) {
        self.outDir = outDir
    }

    func run() async {
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let bundlePath = Bundle.main.bundlePath
        var notes: [String] = []

        guard CGPreflightScreenCaptureAccess() else {
            let report = SelfTestReport(
                status: "needs_permission",
                permissionGranted: false,
                bundlePath: bundlePath,
                bundleIdentifier: bundleID,
                displayCount: NSScreen.screens.count,
                primaryScaleFactor: Double(NSScreen.screens.first?.backingScaleFactor ?? 1.0),
                primaryPixelWidth: 0,
                primaryPixelHeight: 0,
                frozenColorSpaceName: "none",
                coldCaptureMs: 0,
                warmCaptureMs: 0,
                patternCaptureDimensionsMatch: false,
                patternCaptureMaxChannelDelta: 255,
                patternCaptureMeanDelta: 255,
                overlayFreezeDimensionsMatch: false,
                overlayFreezeMaxChannelDelta: 255,
                overlayFreezeMeanDelta: 255,
                pasteboardTypes: [],
                pasteboardChangeCountUnchangedAfterEarlyFulfill: false,
                pasteboardDPIWidth: 0,
                pasteboardDPIHeight: 0,
                pasteboardPixelMaxDelta: 255,
                pasteboardEncodeMs: 0,
                ocrTranscriptMatched: false,
                quickRedactDetectedCount: 0,
                redactedTextRemovedFromOCR: false,
                notes: ["CGPreflightScreenCaptureAccess() returned false. Grant Screen Recording to Snipping Tool in System Settings and re-run."]
            )
            writeReport(report)
            NSApp.terminate(nil)
            return
        }

        do {
            guard let layout = captureEngine.currentDisplayLayout(),
                  let primary = layout.displays.first
            else {
                throw CaptureEngineError.noDisplaysFound
            }

            // 1. Create Snip's own synthetic ground-truth pattern window at exact integer points on primary display.
            let logicalW: CGFloat = 240
            let logicalH: CGFloat = 160
            let patternPxW = Int((logicalW * primary.scaleFactor).rounded())
            let patternPxH = Int((logicalH * primary.scaleFactor).rounded())
            guard let groundTruth = ImageEncoder.makeTestPatternImage(width: patternPxW, height: patternPxH) else {
                throw NSError(domain: "SelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to build ground-truth pattern"])
            }

            let patternOriginX = primary.appKitFrame.rect.minX + 120
            let patternOriginY = primary.appKitFrame.rect.minY + 120
            let patternAppKitRect = CGRect(x: patternOriginX, y: patternOriginY, width: logicalW, height: logicalH)
            let patternCGRect = layout.cgGlobal(from: AppKitGlobalRect(patternAppKitRect))
            let patternPixelRect = primary.displayPixelRect(fromCGGlobal: patternCGRect)

            let patternWindow = NSPanel(
                contentRect: patternAppKitRect,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            patternWindow.level = .floating
            patternWindow.isOpaque = true
            patternWindow.hasShadow = false
            patternWindow.backgroundColor = .clear
            patternWindow.animationBehavior = .none
            patternWindow.setFrame(patternAppKitRect, display: false)

            let patternView = NSView(frame: CGRect(origin: .zero, size: patternAppKitRect.size))
            patternView.wantsLayer = true
            let layer = CALayer()
            layer.frame = patternView.bounds
            layer.contents = groundTruth
            layer.contentsScale = primary.scaleFactor
            layer.contentsGravity = .resize
            layer.magnificationFilter = .nearest
            layer.minificationFilter = .nearest
            patternView.layer = layer
            patternWindow.contentView = patternView
            patternWindow.orderFrontRegardless()

            // Give WindowServer two frames to composite the pattern window.
            try await Task.sleep(for: .milliseconds(150))

            // 2. Cold capture including our own pattern window.
            let coldSnapshot = try await captureEngine.captureAllDisplays(excludingOwnApp: false)
            guard coldSnapshot.framesByDisplayID[primary.displayID] != nil else {
                throw CaptureEngineError.missingSDRImage(displayID: primary.displayID)
            }

            // 3. Warm capture (measures hot-path capture speed).
            let warmSnapshot = try await captureEngine.captureAllDisplays(excludingOwnApp: false)
            guard let warmFrame = warmSnapshot.framesByDisplayID[primary.displayID] else {
                throw CaptureEngineError.missingSDRImage(displayID: primary.displayID)
            }

            guard let capturedPatternSRGB = ImageEncoder.cropAndConvertToSRGB(
                warmFrame.image,
                pixelRect: patternPixelRect
            ) else {
                throw NSError(domain: "SelfTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to crop pattern from capture"])
            }
            let patternDiff = ImageEncoder.compareImages(groundTruth, capturedPatternSRGB, tolerance: 2)

            // Save ONLY our own synthetic pattern images (never desktop content).
            if let gtPNG = ImageEncoder.encodePNG(groundTruth, scaleFactor: primary.scaleFactor) {
                try? ImageEncoder.writeAtomically(gtPNG, to: outDir.appendingPathComponent("ground_truth.png"))
            }
            if let capPNG = ImageEncoder.encodePNG(capturedPatternSRGB, scaleFactor: primary.scaleFactor) {
                try? ImageEncoder.writeAtomically(capPNG, to: outDir.appendingPathComponent("captured_pattern.png"))
            }

            // 4. Overlay freeze-alignment test: show overlay displaying `warmSnapshot` with scrim hidden,
            //    capture the exact pattern region through the live overlay, and diff against the frozen crop!
            overlayController.present(snapshot: warmSnapshot, hideScrimForAlignmentTest: true) { _ in }
            try await Task.sleep(for: .milliseconds(150))

            let throughOverlaySnapshot = try await captureEngine.captureAllDisplays(excludingOwnApp: false)
            overlayController.dismiss(outcome: nil)
            patternWindow.orderOut(nil)
            patternWindow.close()

            guard let overlayFrame = throughOverlaySnapshot.framesByDisplayID[primary.displayID],
                  let overlayCropSRGB = ImageEncoder.cropAndConvertToSRGB(
                      overlayFrame.image,
                      pixelRect: patternPixelRect
                  )
            else {
                throw NSError(domain: "SelfTest", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to crop pattern through overlay"])
            }
            if let ovPNG = ImageEncoder.encodePNG(overlayCropSRGB, scaleFactor: primary.scaleFactor) {
                try? ImageEncoder.writeAtomically(ovPNG, to: outDir.appendingPathComponent("overlay_pattern.png"))
            }
            let overlayDiff = ImageEncoder.compareImages(capturedPatternSRGB, overlayCropSRGB, tolerance: 1)

            // 5. Private named pasteboard round-trip test (never touches user clipboard or triggers prompt).
            let pbName = NSPasteboard.Name("com.kmedved.SnippingTool.selftest.\(UUID().uuidString)")
            let testPB = NSPasteboard(name: pbName)
            defer { testPB.releaseGlobally() }

            let receipt = clipboardService.copyImage(
                groundTruth,
                scaleFactor: primary.scaleFactor,
                downscaleTo1x: false,
                to: testPB
            )
            let encodeMs = await receipt.encodeCompletion.value
            let changeCountUnchanged = (testPB.changeCount == receipt.changeCount)
            let pbTypes = (testPB.types ?? []).map { $0.rawValue }
            let pbData = testPB.data(forType: .png)
            let pbDPI = pbData.flatMap { ImageEncoder.readImageDPI($0) }
            let pbDecoded = pbData.flatMap { ImageEncoder.decodeImage($0) }
            let pbDiff = pbDecoded.map { ImageEncoder.compareImages(groundTruth, $0, tolerance: 0) }

            // 6. Synthetic OCR + Quick Redact + Redaction-Leak-Prevention test (purely on generated synthetic image).
            var ocrMatched = false
            var quickRedactCount = 0
            var redactedRemoved = false
            let ocrService = TextRecognitionService()

            if let whiteCtx = CGContext(
                data: nil,
                width: 680,
                height: 120,
                bitsPerComponent: 8,
                bytesPerRow: 680 * 4,
                space: ImageEncoder.sRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                whiteCtx.setFillColor(SRGBColor.white.cgColor)
                whiteCtx.fill(CGRect(x: 0, y: 0, width: 680, height: 120))
                if let whiteBg = whiteCtx.makeImage() {
                    let sampleText = "Hello alice@example.com world"
                    var synthDoc = SnipDocument(
                        baseImage: whiteBg,
                        scaleFactor: 2.0,
                        captureMode: .rectangle,
                        annotations: [
                            .text(
                                id: UUID(),
                                origin: CGPoint(x: 24, y: 36),
                                text: sampleText,
                                color: .black,
                                fontSizePx: 36,
                                hasBackdrop: false
                            ),
                        ]
                    )
                    if let renderedBefore = synthDoc.renderedImage() {
                        if let transcript = try? await ocrService.extractTranscript(from: renderedBefore) {
                            ocrMatched = transcript.localizedCaseInsensitiveContains("alice@example.com")
                        }
                        if let rects = try? await ocrService.detectQuickRedactRects(in: renderedBefore) {
                            quickRedactCount = rects.count
                            if !rects.isEmpty {
                                synthDoc.annotations.append(contentsOf: rects.map { Annotation.redact(id: UUID(), rect: $0, color: .black) })
                                if let renderedAfter = synthDoc.renderedImage() {
                                    let afterTranscript = (try? await ocrService.extractTranscript(from: renderedAfter)) ?? ""
                                    redactedRemoved = !afterTranscript.localizedCaseInsensitiveContains("alice@example.com")
                                }
                            }
                        }
                    }
                }
            }

            // 7. Capture Snipping Tool's own redesigned Editor window (synthetic content only) for visual QA.
            let previewSettings = SettingsStore()
            let previewAutoSave = AutoSaveStore(settings: previewSettings)
            let previewEditor = EditorWindowController(
                settings: previewSettings,
                autoSaveStore: previewAutoSave,
                clipboardService: clipboardService
            )
            if let synthImg = ImageEncoder.makeTestPatternImage(width: 960, height: 600) {
                let sampleDoc = SnipDocument(
                    baseImage: synthImg,
                    scaleFactor: 2.0,
                    captureMode: .rectangle,
                    annotations: [
                        .shape(id: UUID(), kind: .arrow, start: CGPoint(x: 120, y: 120), end: CGPoint(x: 340, y: 240), color: .white, lineWidthPx: 8, filled: false),
                        .counter(id: UUID(), center: CGPoint(x: 110, y: 110), number: 1, color: .blue, radiusPx: 26),
                        .counter(id: UUID(), center: CGPoint(x: 560, y: 200), number: 2, color: .orange, radiusPx: 26),
                        .magnifier(id: UUID(), center: CGPoint(x: 720, y: 420), radiusPx: 80, zoom: 2.2),
                    ]
                )
                previewEditor.openDocument(sampleDoc, autoSavedURL: nil, copiedChangeCount: 1)
                try? await Task.sleep(for: .milliseconds(300))
                if let win = previewEditor.nsWindow {
                    await captureEngine.refreshWindowsForIsolatedCapture()
                    if let uiShot = try? await captureEngine.captureIsolatedWindow(windowID: CGWindowID(win.windowNumber)),
                       let png = ImageEncoder.encodePNG(uiShot, scaleFactor: primary.scaleFactor)
                    {
                        try? ImageEncoder.writeAtomically(png, to: outDir.appendingPathComponent("editor_ui_preview.png"))
                    }
                    win.orderOut(nil)
                    win.close()
                }
            }

            let expectedDPI = Double(72.0 * primary.scaleFactor)
            let dpiOK = pbDPI.map { abs($0.dpiWidth - expectedDPI) < 0.5 && abs($0.dpiHeight - expectedDPI) < 0.5 } ?? false
            // macOS Pasteboard automatically synthesizes legacy compatibility aliases (e.g. Apple PNG / TIFF)
            // when `public.png` is declared; verify `public.png` is the primary declared type.
            let pngDeclaredPrimary = (pbTypes.first == NSPasteboard.PasteboardType.png.rawValue)
            let allPassed =
                patternDiff.dimensionsMatch &&
                patternDiff.maxChannelDelta <= 3 &&
                overlayDiff.dimensionsMatch &&
                overlayDiff.maxChannelDelta <= 1 &&
                changeCountUnchanged &&
                pngDeclaredPrimary &&
                dpiOK &&
                (pbDiff?.maxChannelDelta == 0) &&
                ocrMatched &&
                quickRedactCount >= 1 &&
                redactedRemoved

            if !pngDeclaredPrimary {
                notes.append("Primary pasteboard type was not public.png: \(pbTypes)")
            }
            if !ocrMatched {
                notes.append("Synthetic OCR failed to recognize alice@example.com")
            }
            if quickRedactCount < 1 || !redactedRemoved {
                notes.append("Quick Redact check failed: detected=\(quickRedactCount), removed=\(redactedRemoved)")
            }

            if !patternDiff.dimensionsMatch || patternDiff.maxChannelDelta > 3 {
                notes.append("Pattern capture delta exceeded threshold: maxDelta=\(patternDiff.maxChannelDelta)")
            }
            if !overlayDiff.dimensionsMatch || overlayDiff.maxChannelDelta > 1 {
                notes.append("Overlay freeze alignment delta exceeded 1: maxDelta=\(overlayDiff.maxChannelDelta)")
            }
            if !changeCountUnchanged {
                notes.append("Early fulfillment unexpectedly bumped pasteboard changeCount!")
            }
            if !dpiOK {
                notes.append("Pasteboard PNG DPI mismatch: got \(String(describing: pbDPI)), expected \(expectedDPI)")
            }

            let report = SelfTestReport(
                status: allPassed ? "passed" : "failed",
                permissionGranted: true,
                bundlePath: bundlePath,
                bundleIdentifier: bundleID,
                displayCount: layout.displays.count,
                primaryScaleFactor: Double(primary.scaleFactor),
                primaryPixelWidth: warmFrame.image.width,
                primaryPixelHeight: warmFrame.image.height,
                frozenColorSpaceName: warmFrame.colorSpaceName,
                coldCaptureMs: coldSnapshot.captureDurationMs,
                warmCaptureMs: warmSnapshot.captureDurationMs,
                patternCaptureDimensionsMatch: patternDiff.dimensionsMatch,
                patternCaptureMaxChannelDelta: patternDiff.maxChannelDelta,
                patternCaptureMeanDelta: patternDiff.meanChannelDelta,
                overlayFreezeDimensionsMatch: overlayDiff.dimensionsMatch,
                overlayFreezeMaxChannelDelta: overlayDiff.maxChannelDelta,
                overlayFreezeMeanDelta: overlayDiff.meanChannelDelta,
                pasteboardTypes: pbTypes,
                pasteboardChangeCountUnchangedAfterEarlyFulfill: changeCountUnchanged,
                pasteboardDPIWidth: pbDPI?.dpiWidth ?? 0,
                pasteboardDPIHeight: pbDPI?.dpiHeight ?? 0,
                pasteboardPixelMaxDelta: pbDiff?.maxChannelDelta ?? 255,
                pasteboardEncodeMs: encodeMs,
                ocrTranscriptMatched: ocrMatched,
                quickRedactDetectedCount: quickRedactCount,
                redactedTextRemovedFromOCR: redactedRemoved,
                notes: notes
            )
            writeReport(report)
        } catch {
            notes.append("Error: \(error.localizedDescription)")
            let report = SelfTestReport(
                status: "error",
                permissionGranted: true,
                bundlePath: bundlePath,
                bundleIdentifier: bundleID,
                displayCount: NSScreen.screens.count,
                primaryScaleFactor: Double(NSScreen.screens.first?.backingScaleFactor ?? 1.0),
                primaryPixelWidth: 0,
                primaryPixelHeight: 0,
                frozenColorSpaceName: "error",
                coldCaptureMs: 0,
                warmCaptureMs: 0,
                patternCaptureDimensionsMatch: false,
                patternCaptureMaxChannelDelta: 255,
                patternCaptureMeanDelta: 255,
                overlayFreezeDimensionsMatch: false,
                overlayFreezeMaxChannelDelta: 255,
                overlayFreezeMeanDelta: 255,
                pasteboardTypes: [],
                pasteboardChangeCountUnchangedAfterEarlyFulfill: false,
                pasteboardDPIWidth: 0,
                pasteboardDPIHeight: 0,
                pasteboardPixelMaxDelta: 255,
                pasteboardEncodeMs: 0,
                ocrTranscriptMatched: false,
                quickRedactDetectedCount: 0,
                redactedTextRemovedFromOCR: false,
                notes: notes
            )
            writeReport(report)
        }

        NSApp.terminate(nil)
    }

    private func writeReport(_ report: SelfTestReport) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) {
            try? ImageEncoder.writeAtomically(data, to: outDir.appendingPathComponent("result.json"))
        }
    }
}
