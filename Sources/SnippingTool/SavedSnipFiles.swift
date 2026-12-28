import CoreGraphics
import Foundation
import SnipCore

nonisolated enum SavedSnipError: LocalizedError {
    case encodingFailed
    case changedElsewhere
    case editableCopyNotRemoved(String)

    /// Whether the picture itself was written before this went wrong.
    static func pictureWasWritten(before error: any Error) -> Bool {
        if case SavedSnipError.editableCopyNotRemoved = error { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .encodingFailed: return "The picture couldn’t be encoded."
        case .changedElsewhere: return "The file was changed in another window or app."
        case .editableCopyNotRemoved(let reason): return "The older editable copy couldn’t be deleted. \(reason)"
        }
    }
}

/// Every read and write of saved snips, one at a time on a single queue.
///
/// Remembers what each file held when this app last read or wrote it. An editor's automatic save refuses to replace
/// anything else, so a window holding an older version can never undo a redaction made somewhere else.
nonisolated final class SavedSnipFiles: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.kmedved.SnippingTool.autosave", qos: .utility)
    /// Hash of each file's last known contents. Only touched on `queue`.
    private var versions: [String: String] = [:]

    /// One identity per file, however its path was spelled (symlinks, letter case).
    static func key(for url: URL) -> String {
        func canonical(_ path: String) -> String? {
            try? URL(fileURLWithPath: path).resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
        }
        if let path = canonical(url.path) { return path }
        let parent = url.deletingLastPathComponent()
        return (canonical(parent.path) ?? parent.standardizedFileURL.path) + "/" + url.lastPathComponent
    }

    static func isSame(_ a: URL, _ b: URL) -> Bool { key(for: a) == key(for: b) }

    /// Writes a brand-new snip. Call on `queue`.
    func create(_ image: CGImage, scaleFactor: CGFloat, at url: URL) throws {
        guard let png = ImageEncoder.encodePNG(image, scaleFactor: scaleFactor) else { throw SavedSnipError.encodingFailed }
        try ImageEncoder.writeAtomically(png, to: url)
        versions[Self.key(for: url)] = EditableSnip.sha256(png)
    }

    /// The still-editable snip when one was kept, otherwise its flattened picture.
    func load(_ url: URL, scaleFactor: CGFloat, createdAt: Date) -> SnipDocument? {
        let (data, editable): (Data?, SnipDocument?) = queue.sync {
            guard let data = try? Data(contentsOf: url) else { return (nil, nil) }
            versions[Self.key(for: url)] = EditableSnip.sha256(data)
            return (data, EditableSnipStore.document(for: url, flattenedPNG: data))
        }
        if let editable { return editable }
        guard let data else { return nil }
        guard let raw = ImageEncoder.decodeImage(data), let srgb = ImageEncoder.convertToSRGB(raw) else { return nil }
        return SnipDocument(baseImage: srgb, scaleFactor: scaleFactor, captureMode: .rectangle, createdAt: createdAt)
    }

    /// False once something other than this app's own saves changed the file. Call on `queue`.
    func isUnchanged(_ url: URL) -> Bool {
        guard let known = versions[Self.key(for: url)], let current = try? Data(contentsOf: url) else { return true }
        return EditableSnip.sha256(current) == known
    }

    /// Replaces a saved snip with its edited version. If the write fails, both the old picture and its editable copy
    /// are left exactly as they were. Call on `queue`.
    func overwrite(_ url: URL, with image: CGImage, document: SnipDocument, evenIfChanged: Bool) throws {
        guard evenIfChanged || isUnchanged(url) else { throw SavedSnipError.changedElsewhere }
        guard let png = ImageEncoder.encodePNG(image, scaleFactor: document.scaleFactor) else { throw SavedSnipError.encodingFailed }
        try ImageEncoder.writeAtomically(png, to: url)
        let key = Self.key(for: url)
        let version = EditableSnip.sha256(png)
        versions[key] = version
        try EditableSnipStore.remove(for: url)
        // Rebuilding the editable copy encodes a second picture, so nobody waits for it.
        queue.async { [self] in
            guard versions[key] == version, let editable = EditableSnip(document: document, flattenedPNG: png) else { return }
            do {
                try EditableSnipStore.save(editable, for: url)
            } catch {
                fputs("[SnippingTool] Couldn't keep an editable copy: \(error.localizedDescription)\n", stderr)
                try? EditableSnipStore.remove(for: url)
            }
        }
    }

    /// Writes a file the user chose in Save As. Whatever was editable about a snip it replaces goes with it.
    /// Leaves `versions` alone, so an editor still holding the replaced snip can't write over it. Call on `queue`.
    func export(_ data: Data, to url: URL) throws {
        try ImageEncoder.writeAtomically(data, to: url)
        try EditableSnipStore.remove(for: url)
    }
}
