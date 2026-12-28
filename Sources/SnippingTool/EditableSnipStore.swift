import Foundation
import SnipCore

/// Keeps the editable form of auto-saved snips in Application Support, one folder per snip. Nothing extra is
/// ever written into the screenshot itself or next to it, so sharing the PNG shares only what it shows.
nonisolated enum EditableSnipStore {
    private static let root = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Snipping Tool/Editable", isDirectory: true)

    static func folder(for url: URL) -> URL {
        root.appendingPathComponent(EditableSnip.sha256(Data(SavedSnipFiles.key(for: url).utf8)), isDirectory: true)
    }

    static func save(_ snip: EditableSnip, for url: URL) throws {
        let folder = folder(for: url)
        try ImageEncoder.writeAtomically(Data(SavedSnipFiles.key(for: url).utf8), to: folder.appendingPathComponent("path.txt"))
        try ImageEncoder.writeAtomically(snip.encoded(), to: folder.appendingPathComponent("snip.plist"))
    }

    /// The editable document for `url`, if its file still holds exactly the PNG it was saved with. If the file holds
    /// anything else, the editable copy can never be used again and is deleted.
    static func document(for url: URL, flattenedPNG: Data) -> SnipDocument? {
        guard let data = try? Data(contentsOf: folder(for: url).appendingPathComponent("snip.plist")),
              let snip = try? EditableSnip.decode(data)
        else { return nil }
        guard snip.flattenedSHA256 == EditableSnip.sha256(flattenedPNG) else {
            try? remove(for: url)
            return nil
        }
        return snip.makeDocument()
    }

    static func remove(for url: URL) throws {
        do {
            try FileManager.default.removeItem(at: folder(for: url))
        } catch CocoaError.fileNoSuchFile {
            // Nothing was kept for this snip.
        } catch {
            throw SavedSnipError.editableCopyNotRemoved(error.localizedDescription)
        }
    }

    /// Drops editable data whose screenshot has since been deleted, moved or replaced. A missing folder may just be
    /// an unplugged drive, so those are left alone.
    static func prune() {
        let fm = FileManager.default
        for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard let path = try? String(contentsOf: folder.appendingPathComponent("path.txt"), encoding: .utf8) else { continue }
            let isStale: Bool
            if let picture = fm.contents(atPath: path) {
                guard let data = fm.contents(atPath: folder.appendingPathComponent("snip.plist").path),
                      let snip = try? EditableSnip.decode(data)
                else { continue }
                isStale = snip.flattenedSHA256 != EditableSnip.sha256(picture)
            } else {
                isStale = !fm.fileExists(atPath: path) && fm.fileExists(atPath: (path as NSString).deletingLastPathComponent)
            }
            if isStale { try? fm.removeItem(at: folder) }
        }
    }
}
