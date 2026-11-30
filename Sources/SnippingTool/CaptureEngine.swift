import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
import SnipCore

struct WindowSnapshotInfo: Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    let title: String
    let layer: Int
    let cgBounds: CGGlobalRect
}

struct FrozenDisplayFrame: Sendable {
    let geometry: DisplayGeometry
    let image: CGImage
    let colorSpaceName: String
}

struct FrozenScreenSnapshot: Sendable {
    let layout: DisplaySpaceLayout
    let framesByDisplayID: [UInt32: FrozenDisplayFrame]
    let windowsFrontToBack: [WindowSnapshotInfo]
    let captureDurationMs: Double
}

enum CaptureEngineError: Error, LocalizedError {
    case permissionDenied
    case noDisplaysFound
    case missingSDRImage(displayID: UInt32)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is not granted."
        case .noDisplaysFound:
            return "No active displays were found."
        case .missingSDRImage(let id):
            return "ScreenCaptureKit returned no SDR image for display \(id)."
        }
    }
}

/// Immutable handoff wrapper for a single-use `SCContentFilter` passed directly into
/// `SCScreenshotManager.captureScreenshot` (never mutated after construction).
private nonisolated struct SendableFilter: @unchecked Sendable {
    let filter: SCContentFilter
}

/// Nonisolated ScreenCaptureKit helper so `SCScreenshotOutput` (non-Sendable) never crosses actors.
private nonisolated func captureDisplaySDRImage(
    _ box: SendableFilter,
    displayID: UInt32
) async throws -> CGImage {
    let config = SCScreenshotConfiguration()
    config.showsCursor = false
    config.dynamicRange = .sdr
    config.displayIntent = .local
    let output = try await SCScreenshotManager.captureScreenshot(
        contentFilter: box.filter,
        configuration: config
    )
    guard let image = output.sdrImage else {
        throw CaptureEngineError.missingSDRImage(displayID: displayID)
    }
    return image
}

final class CaptureEngine {
    private var cachedDisplaysByID: [CGDirectDisplayID: SCDisplay] = [:]
    private var cachedOwnApplication: SCRunningApplication?
    private var screenObserver: NSObjectProtocol?
    private var didWarmUp = false

    private static let excludedSystemOwners: Set<String> = [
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
            _ = try await captureDisplaySDRImage(filterBox, displayID: firstDisplay.displayID)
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
            var map: [CGDirectDisplayID: SCDisplay] = [:]
            for display in content.displays {
                map[display.displayID] = display
            }
            cachedDisplaysByID = map
            let myPID = ProcessInfo.processInfo.processIdentifier
            cachedOwnApplication = content.applications.first { $0.processID == myPID }
        } catch {
            fputs("[SnippingTool] Failed to refresh SCShareableContent cache: \(error)\n", stderr)
        }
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

    /// Captures all connected displays concurrently at full Retina pixel resolution.
    func captureAllDisplays(excludingOwnApp: Bool = true) async throws -> FrozenScreenSnapshot {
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

        let excludedApps: [SCRunningApplication]
        if excludingOwnApp, let ownApp = cachedOwnApplication {
            excludedApps = [ownApp]
        } else {
            excludedApps = []
        }

        // Pair each geometry with its cached SCDisplay via displayID (never index).
        var pairs: [(DisplayGeometry, SendableFilter)] = []
        for geom in layout.displays {
            guard let scDisplay = cachedDisplaysByID[geom.displayID] else { continue }
            let box = SendableFilter(
                filter: SCContentFilter(
                    display: scDisplay,
                    excludingApplications: excludedApps,
                    exceptingWindows: []
                )
            )
            pairs.append((geom, box))
        }
        if pairs.isEmpty {
            await refreshCache()
            for geom in layout.displays {
                guard let scDisplay = cachedDisplaysByID[geom.displayID] else { continue }
                let box = SendableFilter(
                    filter: SCContentFilter(
                        display: scDisplay,
                        excludingApplications: excludedApps,
                        exceptingWindows: []
                    )
                )
                pairs.append((geom, box))
            }
        }
        guard !pairs.isEmpty else { throw CaptureEngineError.noDisplaysFound }

        let framesByID: [UInt32: FrozenDisplayFrame] = try await withThrowingTaskGroup(
            of: (UInt32, FrozenDisplayFrame).self
        ) { group in
            for (geom, filterBox) in pairs {
                group.addTask {
                    let image = try await captureDisplaySDRImage(filterBox, displayID: geom.displayID)
                    let csName = (image.colorSpace?.name as String?) ?? "unknown"
                    let frame = FrozenDisplayFrame(
                        geometry: geom,
                        image: image,
                        colorSpaceName: csName
                    )
                    return (geom.displayID, frame)
                }
            }

            var collected: [UInt32: FrozenDisplayFrame] = [:]
            for try await (id, frame) in group {
                collected[id] = frame
            }
            return collected
        }

        // Snapshot front-to-back z-ordered window list right after frame capture returns.
        let windows = snapshotOnScreenWindows(excludingOwnPID: excludingOwnApp)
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
    func snapshotOnScreenWindows(excludingOwnPID: Bool) -> [WindowSnapshotInfo] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let popupMenuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        var result: [WindowSnapshotInfo] = []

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

            if excludingOwnPID && pid == myPID { continue }
            guard alpha > 0.01 else { continue }
            guard cgRect.width >= 40, cgRect.height >= 40 else { continue }
            // Keep normal application windows (layer 0) plus popup menus.
            guard layer == 0 || layer == popupMenuLayer else { continue }

            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            if Self.excludedSystemOwners.contains(ownerName) { continue }
            let title = (entry[kCGWindowName as String] as? String) ?? ""

            result.append(WindowSnapshotInfo(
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
