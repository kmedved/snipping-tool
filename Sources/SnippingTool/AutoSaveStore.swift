import AppKit
import CoreGraphics
import Foundation
import Observation
import SnipCore
import UniformTypeIdentifiers

struct RecentSnipEntry: Identifiable, Equatable, Sendable {
    /// Stable path-based identity so SwiftUI grids don't tear down & rebuild on every refresh.
    var id: String { fileURL.path }
    let fileURL: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let scaleFactor: CGFloat
    let createdAt: Date

    var displayName: String {
        fileURL.deletingPathExtension().lastPathComponent
    }
}

enum ExportImageFormat: String, CaseIterable {
    case png = "PNG"
    case jpeg = "JPEG"
    case tiff = "TIFF"

    var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .tiff: return "tiff"
        }
    }

    var utType: UTType {
        switch self {
        case .png: return .png
        case .jpeg: return .jpeg
        case .tiff: return .tiff
        }
    }
}

@Observable
final class AutoSaveStore {
    static let maxRecents = 120

    private let settings: SettingsStore
    private let fileIOQueue = DispatchQueue(label: "com.kmedved.SnippingTool.autosave", qos: .utility)
    /// Synchronously reserved destination paths so rapid back-to-back auto-saves in the same second never collide.
    private var reservedPaths: Set<String> = []
    private(set) var recents: [RecentSnipEntry] = []

    var onRecentsChanged: (() -> Void)?
    var onFileOverwritten: ((URL) -> Void)?

    init(settings: SettingsStore) {
        self.settings = settings
        reloadRecentsFromDisk()
    }

    func reloadRecentsFromDisk() {
        let folder = settings.autoSaveFolderURL
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            recents = []
            onRecentsChanged?()
            return
        }

        let pngs = urls.filter { $0.pathExtension.lowercased() == "png" }
        let sorted = pngs.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }

        var loaded: [RecentSnipEntry] = []
        for url in sorted.prefix(Self.maxRecents) {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            var w = 0
            var h = 0
            var scale: CGFloat = 1.0
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            {
                w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
                h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
                if let dpi = props[kCGImagePropertyDPIWidth] as? Double, dpi > 100 {
                    scale = CGFloat((dpi / 72.0).rounded())
                }
            }
            loaded.append(RecentSnipEntry(
                fileURL: url,
                pixelWidth: w,
                pixelHeight: h,
                scaleFactor: scale,
                createdAt: date
            ))
        }
        recents = loaded
        onRecentsChanged?()
    }

    /// Synchronously reserves a unique PNG destination URL in the auto-save folder (if enabled)
    /// and writes the image asynchronously without blocking the UI.
    @discardableResult
    func reserveAndAutoSaveInBackground(
        image: CGImage,
        scaleFactor: CGFloat,
        createdAt: Date = Date()
    ) -> URL? {
        guard settings.autoSaveEnabled else { return nil }
        let folder = settings.autoSaveFolderURL
        let filename = Self.makeTimestampFilename(for: createdAt, ext: "png")
        let destURL = reserveUniqueURL(in: folder, preferredFilename: filename)

        fileIOQueue.async { [weak self] in
            let ok: Bool
            if let pngData = ImageEncoder.encodePNG(image, scaleFactor: scaleFactor) {
                do {
                    try ImageEncoder.writeAtomically(pngData, to: destURL)
                    ok = true
                } catch {
                    fputs("[SnippingTool] Auto-save failed: \(error.localizedDescription)\n", stderr)
                    ok = false
                }
            } else {
                ok = false
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reservedPaths.remove(destURL.path)
                guard ok else { return }
                self.upsertRecent(
                    RecentSnipEntry(
                        fileURL: destURL,
                        pixelWidth: image.width,
                        pixelHeight: image.height,
                        scaleFactor: scaleFactor,
                        createdAt: createdAt
                    )
                )
            }
        }
        return destURL
    }

    /// Atomically updates an existing auto-saved file with the latest edited/redacted composite
    /// so redacted secrets never survive on disk in ~/Pictures/Screenshots or the Library.
    func overwriteAutoSavedFile(
        at url: URL,
        with image: CGImage,
        scaleFactor: CGFloat
    ) {
        let width = image.width
        let height = image.height
        fileIOQueue.async { [weak self] in
            guard let pngData = ImageEncoder.encodePNG(image, scaleFactor: scaleFactor) else { return }
            do {
                try ImageEncoder.writeAtomically(pngData, to: url)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.upsertRecent(
                        RecentSnipEntry(
                            fileURL: url,
                            pixelWidth: width,
                            pixelHeight: height,
                            scaleFactor: scaleFactor,
                            createdAt: Date()
                        )
                    )
                    self.onFileOverwritten?(url)
                }
            } catch {
                fputs("[SnippingTool] Failed to update auto-saved file with edits: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    private func upsertRecent(_ entry: RecentSnipEntry) {
        recents.removeAll { $0.fileURL == entry.fileURL }
        recents.insert(entry, at: 0)
        if recents.count > Self.maxRecents {
            recents = Array(recents.prefix(Self.maxRecents))
        }
        onRecentsChanged?()
    }

    private func reserveUniqueURL(in directory: URL, preferredFilename: String) -> URL {
        let baseURL = directory.appendingPathComponent(preferredFilename)
        if !reservedPaths.contains(baseURL.path) && !FileManager.default.fileExists(atPath: baseURL.path) {
            reservedPaths.insert(baseURL.path)
            return baseURL
        }
        let stem = baseURL.deletingPathExtension().lastPathComponent
        let ext = baseURL.pathExtension
        for idx in 2...999 {
            let candidate = directory.appendingPathComponent("\(stem) (\(idx)).\(ext)")
            if !reservedPaths.contains(candidate.path) && !FileManager.default.fileExists(atPath: candidate.path) {
                reservedPaths.insert(candidate.path)
                return candidate
            }
        }
        let fallback = directory.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(6)).\(ext)")
        reservedPaths.insert(fallback.path)
        return fallback
    }

    /// Presents an NSSavePanel with PNG/JPEG/TIFF format picker and atomically saves the flattened image.
    @discardableResult
    func presentSaveAsPanel(
        for image: CGImage,
        scaleFactor: CGFloat,
        suggestedDate: Date = Date(),
        attachedTo window: NSWindow?
    ) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Save Snip"
        panel.canCreateDirectories = true
        panel.directoryURL = settings.autoSaveFolderURL
        panel.nameFieldStringValue = Self.makeTimestampFilename(for: suggestedDate, ext: "png")
        panel.allowedContentTypes = [.png]

        let accessory = NSStackView()
        accessory.orientation = .horizontal
        accessory.spacing = 8
        accessory.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)

        let label = NSTextField(labelWithString: "Format:")
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for fmt in ExportImageFormat.allCases {
            popup.addItem(withTitle: fmt.rawValue)
        }
        let formatBridge = SaveFormatAccessoryBridge(panel: panel, popup: popup)
        popup.target = formatBridge
        popup.action = #selector(SaveFormatAccessoryBridge.formatChanged)
        accessory.addArrangedSubview(label)
        accessory.addArrangedSubview(popup)
        accessory.frame = NSRect(x: 0, y: 0, width: 220, height: 38)
        panel.accessoryView = accessory

        // Ensure the app is active when Save As is opened from a non-activating toast panel.
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)

        // Keep bridge alive during modal run.
        let response: NSApplication.ModalResponse = withExtendedLifetime(formatBridge) {
            panel.runModal()
        }

        guard response == .OK, let url = panel.url else { return nil }
        let selectedIdx = max(0, min(ExportImageFormat.allCases.count - 1, popup.indexOfSelectedItem))
        let format = ExportImageFormat.allCases[selectedIdx]

        let encoded: Data?
        switch format {
        case .png:
            encoded = ImageEncoder.encodePNG(image, scaleFactor: scaleFactor)
        case .jpeg:
            encoded = ImageEncoder.encodeJPEG(image, scaleFactor: scaleFactor, quality: 0.92)
        case .tiff:
            encoded = ImageEncoder.encodeTIFF(image, scaleFactor: scaleFactor)
        }

        guard let data = encoded else { return nil }
        do {
            try ImageEncoder.writeAtomically(data, to: url)
            return url
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
            return nil
        }
    }

    static func makeTimestampFilename(for date: Date, ext: String) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "Snip \(fmt.string(from: date)).\(ext)"
    }
}

private final class SaveFormatAccessoryBridge: NSObject {
    weak var panel: NSSavePanel?
    weak var popup: NSPopUpButton?

    init(panel: NSSavePanel, popup: NSPopUpButton) {
        self.panel = panel
        self.popup = popup
    }

    @objc func formatChanged() {
        guard let panel, let popup else { return }
        let idx = max(0, min(ExportImageFormat.allCases.count - 1, popup.indexOfSelectedItem))
        let fmt = ExportImageFormat.allCases[idx]
        panel.allowedContentTypes = [fmt.utType]
        let current = panel.nameFieldStringValue
        let stem = (current as NSString).deletingPathExtension
        if !stem.isEmpty {
            panel.nameFieldStringValue = "\(stem).\(fmt.fileExtension)"
        }
    }
}
