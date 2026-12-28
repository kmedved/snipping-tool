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
    case heic = "HEIC"
    case avif = "AVIF"
    case tiff = "TIFF"

    var hasQuality: Bool {
        switch self {
        case .jpeg, .heic, .avif: return true
        case .png, .tiff: return false
        }
    }

    func encode(_ image: CGImage, scaleFactor: CGFloat, quality: Double) -> Data? {
        switch self {
        case .png: return ImageEncoder.encodePNG(image, scaleFactor: scaleFactor)
        case .jpeg: return ImageEncoder.encodeJPEG(image, scaleFactor: scaleFactor, quality: quality)
        case .heic, .avif: return ImageEncoder.encodeModern(image, type: utType, scaleFactor: scaleFactor, quality: quality)
        case .tiff: return ImageEncoder.encodeTIFF(image, scaleFactor: scaleFactor)
        }
    }

    var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .heic: return "heic"
        case .avif: return "avif"
        case .tiff: return "tiff"
        }
    }

    var utType: UTType {
        switch self {
        case .png: return .png
        case .jpeg: return .jpeg
        case .heic: return .heic
        case .avif: return UTType("public.avif")!
        case .tiff: return .tiff
        }
    }
}

@Observable
final class AutoSaveStore {
    static let maxRecents = 120

    private let settings: SettingsStore
    private let files = SavedSnipFiles()
    /// Snips replaced since they were captured, so anything still holding the original picture knows it is out of date.
    private var revised: Set<String> = []
    /// Synchronously reserved destination paths so rapid back-to-back auto-saves in the same second never collide.
    private var reservedPaths: Set<String> = []
    private(set) var recents: [RecentSnipEntry] = []

    var onRecentsChanged: (() -> Void)?
    var onFileOverwritten: ((URL) -> Void)?
    /// Save As replaced this file, so an editor attached to it no longer matches what is on disk.
    var onFileReplaced: ((URL) -> Void)?

    init(settings: SettingsStore) {
        self.settings = settings
        reloadRecentsFromDisk()
    }

    /// Blocks until every queued write has landed. Used right before quitting and before handing out file paths.
    func waitForPendingWrites() {
        files.queue.sync {}
    }

    func pruneEditableSnips() {
        files.queue.async { EditableSnipStore.prune() }
    }

    func moveToTrash(_ url: URL) {
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        files.queue.async { try? EditableSnipStore.remove(for: url) }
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

    /// Synchronously reserves a unique PNG destination URL and writes the image in the background without
    /// blocking the UI. `inLibrary: false` writes a throwaway file for a command or collection to use.
    @discardableResult
    func saveInBackground(
        image: CGImage,
        scaleFactor: CGFloat,
        createdAt: Date = Date(),
        inLibrary: Bool = true,
        onFinished: (@MainActor (Bool) -> Void)? = nil
    ) -> URL {
        let folder = inLibrary
            ? settings.autoSaveFolderURL
            : FileManager.default.temporaryDirectory.appendingPathComponent("Snipping Tool", isDirectory: true)
        let filename = Self.makeTimestampFilename(for: createdAt, ext: "png")
        let destURL = reserveUniqueURL(in: folder, preferredFilename: filename)

        files.queue.async { [weak self, files] in
            var ok = true
            do {
                try files.create(image, scaleFactor: scaleFactor, at: destURL)
            } catch {
                fputs("[SnippingTool] Auto-save failed: \(error.localizedDescription)\n", stderr)
                ok = false
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reservedPaths.remove(destURL.path)
                onFinished?(ok)
                guard ok, inLibrary else { return }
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

    /// Opens a saved snip for editing: still editable when possible, otherwise as its flattened picture.
    func loadSavedSnip(_ url: URL, scaleFactor: CGFloat, createdAt: Date) -> SnipDocument? {
        files.load(url, scaleFactor: scaleFactor, createdAt: createdAt)
    }

    /// Whether the file still holds what this app last read or wrote, once pending writes have landed.
    func isUnchangedOnDisk(_ url: URL) -> Bool {
        files.queue.sync { files.isUnchanged(url) }
    }

    /// Whether edits replaced this snip since it was captured.
    func wasRevised(_ url: URL) -> Bool {
        revised.contains(SavedSnipFiles.key(for: url))
    }

    /// Updates a saved snip with its latest edits in the background, so redacted secrets never survive on disk in
    /// ~/Pictures/Screenshots or the Library, and keeps (or, once something is hidden, deletes) the editable copy.
    func overwriteAutoSavedFile(
        at url: URL,
        with image: CGImage,
        document: SnipDocument,
        completion: @escaping @MainActor (Result<Void, any Error>) -> Void
    ) {
        files.queue.async { [weak self, files] in
            let result = Result { try files.overwrite(url, with: image, document: document, evenIfChanged: false) }
            Task { @MainActor [weak self] in
                switch result {
                case .success:
                    self?.didOverwrite(url, image: image, scaleFactor: document.scaleFactor)
                case .failure(let error) where SavedSnipError.pictureWasWritten(before: error):
                    self?.didOverwrite(url, image: image, scaleFactor: document.scaleFactor)
                case .failure:
                    break
                }
                completion(result)
            }
        }
    }

    /// The same update, finished before returning, for closing and quitting. `evenIfChanged` is for a replacement
    /// the user confirmed in Save As.
    func overwriteAutoSavedFileNow(
        at url: URL,
        with image: CGImage,
        document: SnipDocument,
        evenIfChanged: Bool = false
    ) throws {
        do {
            try files.queue.sync { try files.overwrite(url, with: image, document: document, evenIfChanged: evenIfChanged) }
        } catch {
            if SavedSnipError.pictureWasWritten(before: error) { didOverwrite(url, image: image, scaleFactor: document.scaleFactor) }
            throw error
        }
        didOverwrite(url, image: image, scaleFactor: document.scaleFactor)
    }

    /// Writes a Save As file and drops everything still held about a snip it replaces.
    func export(_ image: CGImage, as format: ExportImageFormat, quality: Double, scaleFactor: CGFloat, to url: URL) throws {
        guard let data = format.encode(image, scaleFactor: scaleFactor, quality: quality) else { throw SavedSnipError.encodingFailed }
        func replaced() {
            let known = recents.first { SavedSnipFiles.isSame($0.fileURL, url) }?.fileURL
            didOverwrite(known ?? url, image: image, scaleFactor: scaleFactor, isInLibrary: known != nil)
            onFileReplaced?(url)
        }
        do {
            try files.queue.sync { try files.export(data, to: url) }
        } catch {
            if SavedSnipError.pictureWasWritten(before: error) { replaced() }
            throw error
        }
        replaced()
    }

    private func didOverwrite(_ url: URL, image: CGImage, scaleFactor: CGFloat, isInLibrary: Bool = true) {
        revised.insert(SavedSnipFiles.key(for: url))
        if isInLibrary {
            upsertRecent(
                RecentSnipEntry(
                    fileURL: url,
                    pixelWidth: image.width,
                    pixelHeight: image.height,
                    scaleFactor: scaleFactor,
                    createdAt: Date()
                )
            )
        }
        onFileOverwritten?(url)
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

    /// Presents an NSSavePanel with a format picker (and quality for lossy formats) and atomically saves the flattened image.
    /// `ownSnip` is the saved snip being edited, which stays editable when the user saves right over it.
    @discardableResult
    func presentSaveAsPanel(
        for image: CGImage,
        scaleFactor: CGFloat,
        suggestedDate: Date = Date(),
        originalFile: URL? = nil,
        ownSnip: (url: URL, document: SnipDocument)? = nil,
        attachedTo window: NSWindow?
    ) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Save Snip"
        panel.canCreateDirectories = true
        panel.directoryURL = originalFile?.deletingLastPathComponent() ?? settings.autoSaveFolderURL
        panel.nameFieldStringValue = originalFile.map { $0.deletingPathExtension().lastPathComponent + ".png" }
            ?? Self.makeTimestampFilename(for: suggestedDate, ext: "png")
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
        let qualityLabel = NSTextField(labelWithString: "Quality:")
        let quality = NSSlider(value: settings.exportQuality, minValue: 0.3, maxValue: 1.0, target: nil, action: nil)
        quality.widthAnchor.constraint(equalToConstant: 130).isActive = true
        let formatBridge = SaveFormatAccessoryBridge(panel: panel, popup: popup, qualityViews: [qualityLabel, quality])
        popup.target = formatBridge
        popup.action = #selector(SaveFormatAccessoryBridge.formatChanged)
        for view in [label, popup, qualityLabel, quality] { accessory.addArrangedSubview(view) }
        formatBridge.formatChanged()
        accessory.frame = NSRect(x: 0, y: 0, width: 400, height: 38)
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

        settings.exportQuality = quality.doubleValue
        do {
            if format == .png, let ownSnip, SavedSnipFiles.isSame(ownSnip.url, url) {
                try overwriteAutoSavedFileNow(at: ownSnip.url, with: image, document: ownSnip.document, evenIfChanged: true)
            } else {
                try export(image, as: format, quality: quality.doubleValue, scaleFactor: scaleFactor, to: url)
            }
            return url
        } catch {
            NSAlert(error: error).runModal()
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
    private let qualityViews: [NSView]

    init(panel: NSSavePanel, popup: NSPopUpButton, qualityViews: [NSView]) {
        self.panel = panel
        self.popup = popup
        self.qualityViews = qualityViews
    }

    @objc func formatChanged() {
        guard let panel, let popup else { return }
        let idx = max(0, min(ExportImageFormat.allCases.count - 1, popup.indexOfSelectedItem))
        let fmt = ExportImageFormat.allCases[idx]
        panel.allowedContentTypes = [fmt.utType]
        for view in qualityViews { view.isHidden = !fmt.hasQuality }
        let current = panel.nameFieldStringValue
        let stem = (current as NSString).deletingPathExtension
        if !stem.isEmpty {
            panel.nameFieldStringValue = "\(stem).\(fmt.fileExtension)"
        }
    }
}
