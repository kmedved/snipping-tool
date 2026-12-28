import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
import SnipCore

struct FrozenDisplayFrame: Sendable {
    let geometry: DisplayGeometry
    let image: CGImage
    let colorSpaceName: String
}

struct FrozenScreenSnapshot: Sendable {
    let layout: DisplaySpaceLayout
    let framesByDisplayID: [UInt32: FrozenDisplayFrame]
    let windowsFrontToBack: [WindowCandidate]
    let captureDurationMs: Double
}

enum CaptureEngineError: Error, LocalizedError {
    case permissionDenied
    case noDisplaysFound
    case missingSDRImage(displayID: UInt32)
    case windowNotFound(windowID: CGWindowID)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is not granted."
        case .noDisplaysFound:
            return "No active displays were found."
        case .missingSDRImage(let id):
            return "ScreenCaptureKit returned no SDR image for display \(id)."
        case .windowNotFound(let id):
            return "Window \(id) is no longer available for isolated capture."
        }
    }
}

/// Immutable handoff wrapper for a single-use `SCContentFilter` passed directly into
/// `SCScreenshotManager.captureScreenshot` (never mutated after construction).
private nonisolated struct SendableFilter: @unchecked Sendable {
    let filter: SCContentFilter
}

private nonisolated final class OnceResumeBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resumeOnce(returning value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}

/// Races an uncancellable ScreenCaptureKit capture against a true wall-clock deadline so
/// the caller returns immediately on timeout without waiting for the underlying SC call.
private nonisolated func captureSDRImageWithTimeout(
    _ box: SendableFilter,
    ignoreShadows: Bool = false,
    includeChildWindows: Bool = true,
    timeoutMs: Int
) async -> CGImage? {
    await withCheckedContinuation { continuation in
        let gate = OnceResumeBox<CGImage?>(continuation)
        Task.detached(priority: .userInitiated) {
            let img = try? await captureSDRImage(
                box,
                ignoreShadows: ignoreShadows,
                includeChildWindows: includeChildWindows
            )
            gate.resumeOnce(returning: img)
        }
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            gate.resumeOnce(returning: nil)
        }
    }
}
/// Nonisolated ScreenCaptureKit helper so `SCScreenshotOutput` (non-Sendable) never crosses actors.
private nonisolated func captureSDRImage(
    _ box: SendableFilter,
    ignoreShadows: Bool = false,
    includeChildWindows: Bool = true,
    showsCursor: Bool = false
) async throws -> CGImage {
    let config = SCScreenshotConfiguration()
    config.showsCursor = showsCursor
    config.ignoreShadows = ignoreShadows
    config.includeChildWindows = includeChildWindows
    config.dynamicRange = .sdr
    config.displayIntent = .local
    let output = try await SCScreenshotManager.captureScreenshot(
        contentFilter: box.filter,
        configuration: config
    )
    guard let image = output.sdrImage else {
        throw CaptureEngineError.missingSDRImage(displayID: 0)
    }
    return image
}

final class CaptureEngine {
    private var cachedDisplaysByID: [CGDirectDisplayID: SCDisplay] = [:]
    private var cachedWindowsByID: [CGWindowID: SCWindow] = [:]
    private var cachedOwnApplication: SCRunningApplication?
    private var screenObserver: NSObjectProtocol?
    private var didWarmUp = false

    /// Fires after the display list was refreshed for a screen configuration change.
    var onDisplaysChanged: (() -> Void)?

    private nonisolated static let excludedSystemOwners: Set<String> = [
        "Dock",
        "Window Server",
        "WindowManager",
        "Control Center",
        "Notification Center",
    ]

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshCache()
                self?.onDisplaysChanged?()
            }
        }
    }

    isolated deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Whether captures can leave this app's own windows out, which lets the overlay appear before the shot is taken.
    var canExcludeOwnWindows: Bool { cachedOwnApplication != nil }

    /// Pre-warms `SCDisplay` / `SCRunningApplication` cache and runs a single throwaway capture
    /// at launch (when permission is already granted) so the first user hotkey is fast.
    func warmUpIfAuthorized() async {
        guard hasScreenRecordingPermission else { return }
        await refreshCache()
        guard !didWarmUp, let firstDisplay = cachedDisplaysByID.values.first else { return }
        let start = CFAbsoluteTimeGetCurrent()
        let excludedApps = cachedOwnApplication.map { [$0] } ?? []
        let filterBox = SendableFilter(
            filter: SCContentFilter(
                display: firstDisplay,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
        )
        do {
            _ = try await captureSDRImage(filterBox)
            didWarmUp = true
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            fputs(String(format: "[SnippingTool] Warmup capture completed in %.1f ms\n", ms), stderr)
        } catch {
            fputs("[SnippingTool] Warmup capture failed: \(error)\n", stderr)
        }
    }

    func refreshCache() async {
        guard hasScreenRecordingPermission else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            var displayMap: [CGDirectDisplayID: SCDisplay] = [:]
            for display in content.displays {
                displayMap[display.displayID] = display
            }
            cachedDisplaysByID = displayMap

            var windowMap: [CGWindowID: SCWindow] = [:]
            for window in content.windows {
                windowMap[window.windowID] = window
            }
            cachedWindowsByID = windowMap

            let myPID = ProcessInfo.processInfo.processIdentifier
            cachedOwnApplication = content.applications.first { $0.processID == myPID }
        } catch {
            fputs("[SnippingTool] Failed to refresh SCShareableContent cache: \(error)\n", stderr)
        }
    }

    /// Pre-fetches fresh `SCWindow` entries when entering Window mode so `⌥`-click is ready immediately.
    func refreshWindowsForIsolatedCapture() async {
        guard hasScreenRecordingPermission else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            var windowMap: [CGWindowID: SCWindow] = [:]
            for window in content.windows {
                windowMap[window.windowID] = window
            }
            cachedWindowsByID = windowMap
        } catch {
            fputs("[SnippingTool] Failed to refresh SCWindow list: \(error)\n", stderr)
        }
    }

    /// Captures a single window independently (transparent rounded corners, no shadows, no occluding windows)
    /// with a bounded deadline so a hung window server never locks capture forever.
    func captureIsolatedWindow(windowID: CGWindowID, timeoutMs: Int = 3000) async throws -> CGImage {
        if cachedWindowsByID[windowID] == nil {
            await refreshWindowsForIsolatedCapture()
        }
        guard let scWindow = cachedWindowsByID[windowID] else {
            throw CaptureEngineError.windowNotFound(windowID: windowID)
        }
        let filterBox = SendableFilter(filter: SCContentFilter(desktopIndependentWindow: scWindow))
        guard let raw = await captureSDRImageWithTimeout(
            filterBox,
            ignoreShadows: true,
            includeChildWindows: true,
            timeoutMs: timeoutMs
        ) else {
            throw CaptureEngineError.missingSDRImage(displayID: 0)
        }
        guard let srgb = ImageEncoder.convertToSRGB(raw) else {
            throw CaptureEngineError.missingSDRImage(displayID: 0)
        }
        return srgb
    }

    /// Refines a frozen-frame window crop by masking out transparent rounded-corner wedges
    /// (`min(1, 8 * alpha_live)`) if an isolated capture returns within `timeoutMs` with matching dimensions.
    /// Truly returns within `timeoutMs` even if ScreenCaptureKit stalls.
    func refineWindowCropCorners(
        windowID: CGWindowID,
        frozenCrop: CGImage,
        timeoutMs: Int = 250
    ) async -> CGImage {
        guard let scWindow = cachedWindowsByID[windowID] else {
            return frozenCrop
        }
        let filterBox = SendableFilter(filter: SCContentFilter(desktopIndependentWindow: scWindow))
        let liveImage = await captureSDRImageWithTimeout(
            filterBox,
            ignoreShadows: true,
            includeChildWindows: true,
            timeoutMs: timeoutMs
        )

        guard let liveImage,
              let masked = WindowCornerMask.applyCornerAlphaMask(frozenRGB: frozenCrop, liveAlphaSource: liveImage)
        else {
            return frozenCrop
        }
        return masked
    }

    /// Lightweight single-display capture for Scrolling Capture polling (skips window-list snapshot and log spam).
    func captureSingleDisplay(
        displayID: CGDirectDisplayID,
        excludingOwnApp: Bool = true,
        showsCursor: Bool = false
    ) async throws -> CGImage {
        guard hasScreenRecordingPermission else {
            throw CaptureEngineError.permissionDenied
        }
        if cachedDisplaysByID[displayID] == nil || (excludingOwnApp && cachedOwnApplication == nil) {
            await refreshCache()
        }
        guard let scDisplay = cachedDisplaysByID[displayID] else {
            throw CaptureEngineError.noDisplaysFound
        }
        let excludedApps = (excludingOwnApp ? cachedOwnApplication.map { [$0] } : nil) ?? []
        let filterBox = SendableFilter(
            filter: SCContentFilter(
                display: scDisplay,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
        )
        return try await captureSDRImage(filterBox, showsCursor: showsCursor)
    }

    func currentDisplayLayout() -> DisplaySpaceLayout? {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return nil }
        let primaryHeight = primary.frame.height

        var geometries: [DisplayGeometry] = []
        for screen in screens {
            guard let idNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = idNumber.uint32Value
            let geom = DisplaySpaceLayout.makeDisplayGeometry(
                displayID: displayID,
                appKitFrame: screen.frame,
                primaryDisplayHeight: primaryHeight,
                scaleFactor: screen.backingScaleFactor,
                safeAreaTop: screen.safeAreaInsets.top
            )
            geometries.append(geom)
        }
        return DisplaySpaceLayout(primaryDisplayHeight: primaryHeight, displays: geometries)
    }

    /// Captures the single display currently containing the mouse cursor (used when Full Screen mode is preselected).
    func captureCursorDisplay(excludingOwnApp: Bool = true, showsCursor: Bool = false) async throws -> (image: CGImage, geometry: DisplayGeometry) {
        guard hasScreenRecordingPermission else {
            throw CaptureEngineError.permissionDenied
        }
        if cachedDisplaysByID.isEmpty || (excludingOwnApp && cachedOwnApplication == nil) {
            await refreshCache()
        }
        guard let layout = currentDisplayLayout(), !layout.displays.isEmpty else {
            throw CaptureEngineError.noDisplaysFound
        }

        let mouse = AppKitGlobalPoint(NSEvent.mouseLocation)
        let targetGeom = layout.displayContaining(appKitPoint: mouse) ?? layout.displays[0]
        if cachedDisplaysByID[targetGeom.displayID] == nil {
            await refreshCache()
        }
        guard let scDisplay = cachedDisplaysByID[targetGeom.displayID] else {
            throw CaptureEngineError.noDisplaysFound
        }

        let excludedApps = (excludingOwnApp ? cachedOwnApplication.map { [$0] } : nil) ?? []
        let filterBox = SendableFilter(
            filter: SCContentFilter(
                display: scDisplay,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
        )
        let raw = try await captureSDRImage(filterBox, showsCursor: showsCursor)
        guard let srgb = ImageEncoder.convertToSRGB(raw) else {
            throw CaptureEngineError.missingSDRImage(displayID: targetGeom.displayID)
        }
        return (srgb, targetGeom)
    }

    /// Captures all connected displays concurrently at full Retina pixel resolution.
    /// `onWindows` and `onFrame` fire as each piece becomes ready, so the overlay never waits for the slowest display.
    func captureAllDisplays(
        excludingOwnApp: Bool = true,
        showsCursor: Bool = false,
        onWindows: (([WindowCandidate]) -> Void)? = nil,
        onFrame: ((FrozenDisplayFrame) -> Void)? = nil
    ) async throws -> FrozenScreenSnapshot {
        guard hasScreenRecordingPermission else {
            throw CaptureEngineError.permissionDenied
        }
        let start = CFAbsoluteTimeGetCurrent()

        if cachedDisplaysByID.isEmpty || (excludingOwnApp && cachedOwnApplication == nil) {
            await refreshCache()
        }
        guard let layout = currentDisplayLayout(), !layout.displays.isEmpty else {
            throw CaptureEngineError.noDisplaysFound
        }

        // Pair each geometry with its cached SCDisplay via displayID (never index).
        // Refresh cache if ANY newly connected display is absent from `cachedDisplaysByID`.
        let missingAnyDisplay = layout.displays.contains { cachedDisplaysByID[$0.displayID] == nil }
        if missingAnyDisplay {
            await refreshCache()
        }
        let effectiveExcludedApps: [SCRunningApplication] = (excludingOwnApp ? cachedOwnApplication.map { [$0] } : nil) ?? []

        var pairs: [(DisplayGeometry, SendableFilter)] = []
        for geom in layout.displays {
            guard let scDisplay = cachedDisplaysByID[geom.displayID] else { continue }
            let box = SendableFilter(
                filter: SCContentFilter(
                    display: scDisplay,
                    excludingApplications: effectiveExcludedApps,
                    exceptingWindows: []
                )
            )
            pairs.append((geom, box))
        }
        guard !pairs.isEmpty else { throw CaptureEngineError.noDisplaysFound }

        // Snapshot the front-to-back window list alongside the frames, off the main thread.
        let excludedPID: pid_t? = excludingOwnApp ? ProcessInfo.processInfo.processIdentifier : nil
        let windowsTask = Task.detached(priority: .userInitiated) { Self.snapshotOnScreenWindows(excludingPID: excludedPID) }
        if let onWindows {
            Task { onWindows(await windowsTask.value) }
        }

        let framesByID: [UInt32: FrozenDisplayFrame] = await withTaskGroup(
            of: (UInt32, FrozenDisplayFrame)?.self
        ) { group in
            for (geom, filterBox) in pairs {
                group.addTask {
                    do {
                        let image = try await captureSDRImage(filterBox, showsCursor: showsCursor)
                        let csName = (image.colorSpace?.name as String?) ?? "unknown"
                        let frame = FrozenDisplayFrame(
                            geometry: geom,
                            image: image,
                            colorSpaceName: csName
                        )
                        return (geom.displayID, frame)
                    } catch {
                        fputs("[SnippingTool] Display \(geom.displayID) capture failed: \(error)\n", stderr)
                        return nil
                    }
                }
            }

            var collected: [UInt32: FrozenDisplayFrame] = [:]
            for await item in group {
                if let (id, frame) = item {
                    collected[id] = frame
                    onFrame?(frame)
                }
            }
            return collected
        }
        guard !framesByID.isEmpty else {
            throw CaptureEngineError.noDisplaysFound
        }

        let windows = await windowsTask.value
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        for frame in framesByID.values {
            let expectedW = frame.geometry.pixelWidth
            let expectedH = frame.geometry.pixelHeight
            if frame.image.width != expectedW || frame.image.height != expectedH {
                fputs(
                    "[SnippingTool] WARNING: Display \(frame.geometry.displayID) size mismatch: got \(frame.image.width)x\(frame.image.height), expected \(expectedW)x\(expectedH)\n",
                    stderr
                )
            }
            fputs(
                String(
                    format: "[SnippingTool] Display %u captured %dx%d (scale %.1fx, cs=%@) in %.1f ms\n",
                    frame.geometry.displayID,
                    frame.image.width,
                    frame.image.height,
                    frame.geometry.scaleFactor,
                    frame.colorSpaceName,
                    elapsedMs
                ),
                stderr
            )
        }

        return FrozenScreenSnapshot(
            layout: layout,
            framesByDisplayID: framesByID,
            windowsFrontToBack: windows,
            captureDurationMs: elapsedMs
        )
    }

    /// Synchronous front-to-back window list via CGWindowListCopyWindowInfo.
    private nonisolated static func snapshotOnScreenWindows(excludingPID: pid_t?) -> [WindowCandidate] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let popupMenuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        var result: [WindowCandidate] = []

        for entry in rawList {
            guard let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let alpha = entry[kCGWindowAlpha as String] as? Double,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else {
                continue
            }

            if pid == excludingPID { continue }
            guard alpha > 0.01 else { continue }
            guard cgRect.width >= 40, cgRect.height >= 40 else { continue }
            // Keep normal application windows (layer 0) plus popup menus.
            guard layer == 0 || layer == popupMenuLayer else { continue }

            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            if excludedSystemOwners.contains(ownerName) { continue }
            let title = (entry[kCGWindowName as String] as? String) ?? ""

            result.append(WindowCandidate(
                windowID: windowID,
                ownerPID: pid,
                ownerName: ownerName,
                title: title,
                layer: layer,
                cgBounds: CGGlobalRect(cgRect)
            ))
        }
        return result
    }
}
