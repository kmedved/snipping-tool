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
    let canvasInteractiveProbesPassed: Bool
    var overlayAndEditorProbesPassed = false
    var overlayRevealMsQuick: [Double] = []
    var overlayRevealMsAfterIdle: [Double] = []
    var overlayDimMs: [Double] = []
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
                canvasInteractiveProbesPassed: false,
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
            // Raise test pattern panel to `.screenSaver` level so no desktop window can occlude it.
            patternWindow.level = .screenSaver
            patternWindow.isOpaque = true
            patternWindow.hasShadow = false
            patternWindow.backgroundColor = .clear
            patternWindow.animationBehavior = .none
            patternWindow.isReleasedWhenClosed = false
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

            // Save synthetic pattern artifacts ONLY after verifying they match our generated ground truth
            // (so an unexpected occlusion can never write real desktop pixels to disk).
            if let gtPNG = ImageEncoder.encodePNG(groundTruth, scaleFactor: primary.scaleFactor) {
                try? ImageEncoder.writeAtomically(gtPNG, to: outDir.appendingPathComponent("ground_truth.png"))
            }
            if patternDiff.dimensionsMatch && patternDiff.maxChannelDelta <= 3,
               let capPNG = ImageEncoder.encodePNG(capturedPatternSRGB, scaleFactor: primary.scaleFactor)
            {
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
            let overlayDiff = ImageEncoder.compareImages(capturedPatternSRGB, overlayCropSRGB, tolerance: 1)
            if patternDiff.dimensionsMatch && patternDiff.maxChannelDelta <= 3 &&
               overlayDiff.dimensionsMatch && overlayDiff.maxChannelDelta <= 1,
               let ovPNG = ImageEncoder.encodePNG(overlayCropSRGB, scaleFactor: primary.scaleFactor)
            {
                try? ImageEncoder.writeAtomically(ovPNG, to: outDir.appendingPathComponent("overlay_pattern.png"))
            }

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
                                background: .none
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

            // 6b. Interactive synthetic mouse/keyboard probes on the real `EditorCanvasDocumentView`
            //     (catches Swift exclusivity traps, crop-cancel stale exports, Option-drag runaway,
            //      render-order hit-testing, and eraser privacy protection in the actual release binary).
            let (canvasProbesOK, probeNotes) = runInteractiveCanvasProbes()
            notes.append(contentsOf: probeNotes)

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
                        .shape(id: UUID(), kind: .arrow, start: CGPoint(x: 120, y: 120), end: CGPoint(x: 340, y: 240), color: .white, lineWidthPx: 8, fill: nil),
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

            // 8. Overlay behaviour, file safety, hotkey-to-overlay latency, and pictures of the new UI.
            let probes = SelfTestProbes(outDir: outDir, captureEngine: captureEngine, clipboardService: clipboardService)
            probes.probeOverlay()
            probes.probeEditorFiles()
            probes.probeSavedSnipSafety()
            await probes.probeLibraryThumbnail()
            probes.probeHotkeys()
            probes.probeMultiFileClipboard()
            await probes.probeSnipCommand()
            let latency = await probes.measureOverlayLatency(layout: layout)
            await probes.renderPreviews(scaleFactor: primary.scaleFactor)
            probes.cleanUp()
            notes.append(contentsOf: probes.failures)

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
                redactedRemoved &&
                canvasProbesOK &&
                probes.failures.isEmpty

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

            var report = SelfTestReport(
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
                canvasInteractiveProbesPassed: canvasProbesOK,
                notes: notes
            )
            report.overlayAndEditorProbesPassed = probes.failures.isEmpty
            report.overlayRevealMsQuick = latency.quick
            report.overlayRevealMsAfterIdle = latency.idle
            report.overlayDimMs = latency.dim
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
                canvasInteractiveProbesPassed: false,
                notes: notes
            )
            writeReport(report)
        }

        NSApp.terminate(nil)
    }

    /// Drives the real `EditorCanvasDocumentView` with synthetic `NSEvent`s (no visible window needed)
    /// to verify every interactive markup tool, Crop cancel/export, Option-drag center mirroring,
    /// render-order hit-testing, and eraser privacy protection in the signed release binary.
    private func runInteractiveCanvasProbes() -> (Bool, [String]) {
        var failures: [String] = []
        guard let base = ImageEncoder.makeTestPatternImage(width: 800, height: 600) else {
            return (false, ["Canvas probe: failed to allocate synthetic base image"])
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        win.isReleasedWhenClosed = false
        let canvas = EditorCanvasDocumentView(frame: .zero)
        win.contentView?.addSubview(canvas)
        canvas.loadDocument(SnipDocument(baseImage: base, scaleFactor: 2.0, captureMode: .rectangle))

        func mouseEv(_ type: NSEvent.EventType, _ pt: CGPoint, mods: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.mouseEvent(
                with: type,
                location: canvas.convert(pt, to: nil),
                modifierFlags: mods,
                timestamp: 0,
                windowNumber: win.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )!
        }

        // 1. Commit EVERY markup tool via real mouseDown/Dragged/Up (verifies zero exclusivity traps).
        let dragTools: [EditorTool] = [.pen, .highlighter, .arrow, .line, .rectangle, .ellipse, .pixelate, .spotlight, .redact, .magnifier]
        for (idx, tool) in dragTools.enumerated() {
            canvas.activeTool = tool
            let y = CGFloat(30 + idx * 20)
            canvas.mouseDown(with: mouseEv(.leftMouseDown, CGPoint(x: 40, y: y)))
            canvas.mouseDragged(with: mouseEv(.leftMouseDragged, CGPoint(x: 120, y: y + 25)))
            canvas.mouseUp(with: mouseEv(.leftMouseUp, CGPoint(x: 120, y: y + 25)))
        }
        // Step counter click
        canvas.activeTool = .counter
        canvas.mouseDown(with: mouseEv(.leftMouseDown, CGPoint(x: 200, y: 50)))
        canvas.mouseUp(with: mouseEv(.leftMouseUp, CGPoint(x: 200, y: 50)))
        // Text commit
        canvas.activeTool = .text
        canvas.mouseDown(with: mouseEv(.leftMouseDown, CGPoint(x: 220, y: 80)))
        if let tv = canvas.subviews.compactMap({ $0 as? NSTextView }).first {
            tv.string = "Hello Probe"
        }
        canvas.commitActiveTextIfNeeded()

        let committedCount = canvas.document?.annotations.count ?? 0
        if committedCount != dragTools.count + 2 {
            failures.append("Canvas probe: expected \(dragTools.count + 2) committed annotations, got \(committedCount)")
        }

        // 2. Erase All Ink must protect BOTH `.redact` and `.pixelate`.
        canvas.eraseAllInkAndShapes()
        let remainingAfterErase = canvas.document?.annotations ?? []
        let hasRedact = remainingAfterErase.contains { if case .redact = $0 { return true }; return false }
        let hasPixelate = remainingAfterErase.contains { if case .pixelate = $0 { return true }; return false }
        if remainingAfterErase.count != 2 || !hasRedact || !hasPixelate {
            failures.append("Canvas probe: eraseAllInk did not preserve exactly redact+pixelate (remaining=\(remainingAfterErase.count))")
        }

        // 3. Crop cancel with active crop + backdrop must NEVER export uncropped or backdrop-less image.
        let croppedDoc = SnipDocument(
            baseImage: base,
            scaleFactor: 2.0,
            captureMode: .rectangle,
            cropRect: SnipPixelRect(x: 100, y: 50, width: 200, height: 100),
            backdrop: .ocean
        )
        canvas.loadDocument(croppedDoc)
        let expectedCroppedW = Int(croppedDoc.pixelSize.width.rounded())
        let expectedCroppedH = Int(croppedDoc.pixelSize.height.rounded())
        canvas.activeTool = .crop
        canvas.cancelCropSession()
        if let exported = canvas.renderExportImage() {
            if exported.width != expectedCroppedW || exported.height != expectedCroppedH {
                failures.append("Canvas probe: crop cancel exported \(exported.width)x\(exported.height), want \(expectedCroppedW)x\(expectedCroppedH)")
            }
        } else {
            failures.append("Canvas probe: renderExportImage returned nil after crop cancel")
        }

        // 4. Option-drag (draw from center) over 8 steps must NOT run away exponentially.
        canvas.loadDocument(SnipDocument(baseImage: base, scaleFactor: 2.0, captureMode: .rectangle))
        canvas.activeTool = .rectangle
        let anchorPt = CGPoint(x: 200, y: 150) // 400, 300 px at 2x
        canvas.mouseDown(with: mouseEv(.leftMouseDown, anchorPt, mods: [.option]))
        for step in 1...8 {
            let cur = CGPoint(x: anchorPt.x + CGFloat(step * 5), y: anchorPt.y + CGFloat(step * 3))
            canvas.mouseDragged(with: mouseEv(.leftMouseDragged, cur, mods: [.option]))
        }
        let endPt = CGPoint(x: anchorPt.x + 40, y: anchorPt.y + 24) // +80, +48 px
        canvas.mouseUp(with: mouseEv(.leftMouseUp, endPt, mods: [.option]))
        if case .shape(_, .rectangle, let s, let e, _, _, _)? = canvas.document?.annotations.last {
            if abs(s.x - 320) > 1 || abs(s.y - 252) > 1 || abs(e.x - 480) > 1 || abs(e.y - 348) > 1 {
                failures.append("Canvas probe: Option-drag runaway start=\(s) end=\(e), expected (320,252)->(480,348)")
            }
        } else {
            failures.append("Canvas probe: Option-drag did not commit rectangle")
        }

        // 5. Render-order hit-testing: arrow drawn BEFORE overlapping spotlight must still be selected on click.
        let arrowID = UUID()
        let spotlightID = UUID()
        let layerDoc = SnipDocument(
            baseImage: base,
            scaleFactor: 2.0,
            captureMode: .rectangle,
            annotations: [
                .shape(id: arrowID, kind: .arrow, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 300, y: 100), color: .red, lineWidthPx: 8, fill: nil),
                .spotlight(id: spotlightID, rect: CGRect(x: 80, y: 60, width: 260, height: 100)),
            ]
        )
        canvas.loadDocument(layerDoc)
        canvas.activeTool = .select
        canvas.mouseDown(with: mouseEv(.leftMouseDown, CGPoint(x: 100, y: 50))) // (200, 100) px = midpoint of arrow
        canvas.mouseUp(with: mouseEv(.leftMouseUp, CGPoint(x: 100, y: 50)))
        if canvas.selectedAnnotationID != arrowID {
            failures.append("Canvas probe: hit-test selected \(String(describing: canvas.selectedAnnotationID)) instead of arrow \(arrowID)")
        }

        win.close()
        return (failures.isEmpty, failures)
    }

    private func writeReport(_ report: SelfTestReport) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) {
            try? ImageEncoder.writeAtomically(data, to: outDir.appendingPathComponent("result.json"))
        }
    }
}
