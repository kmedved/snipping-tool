import AppKit
import Foundation
import Observation
import SnipCore
import SwiftUI

@Observable
final class LibraryViewState {
    var searchQuery: String = ""
    var thumbnails: [URL: NSImage] = [:]
}

private struct LibraryContentView: View {
    let autoSaveStore: AutoSaveStore
    let state: LibraryViewState
    let onOpen: (RecentSnipEntry) -> Void
    let onCopy: (RecentSnipEntry) -> Void
    let onPin: (RecentSnipEntry) -> Void
    let onCopyPath: (RecentSnipEntry) -> Void
    let onCollect: (RecentSnipEntry) -> Void
    let onReveal: (RecentSnipEntry) -> Void
    let onDelete: (RecentSnipEntry) -> Void
    let onOpenFolder: () -> Void
    let onRefresh: () -> Void

    private var filteredEntries: [RecentSnipEntry] {
        let q = state.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return autoSaveStore.recents }
        return autoSaveStore.recents.filter { $0.displayName.lowercased().contains(q) }
    }

    private let columns = [GridItem(.adaptive(minimum: 180, maximum: 230), spacing: 14)]

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search snips by date or name…", text: Binding(
                        get: { state.searchQuery },
                        set: { state.searchQuery = $0 }
                    ))
                    .textFieldStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

                Text("\(filteredEntries.count) snips")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh Library")

                Button(action: onOpenFolder) {
                    Label("Open Folder", systemImage: "folder")
                        .font(.system(size: 12))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            if filteredEntries.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(autoSaveStore.recents.isEmpty ? "No saved snips yet" : "No matching snips")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(filteredEntries) { entry in
                            VStack(alignment: .leading, spacing: 6) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.primary.opacity(0.05))
                                    if let thumb = state.thumbnails[entry.fileURL] {
                                        Image(nsImage: thumb)
                                            .resizable()
                                            .scaledToFit()
                                            .padding(6)
                                    } else {
                                        Image(systemName: "photo")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(height: 124)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                                )
                                .onTapGesture {
                                    onOpen(entry)
                                }

                                HStack(spacing: 6) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.displayName)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if entry.pixelWidth > 0 {
                                            Text("\(entry.pixelWidth) × \(entry.pixelHeight) px")
                                                .font(.system(size: 10).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Menu {
                                        Button("Open in Editor") { onOpen(entry) }
                                        Button("Copy PNG") { onCopy(entry) }
                                        Button("Copy File Path") { onCopyPath(entry) }
                                        Button("Add to Collection") { onCollect(entry) }
                                        Button("Pin to Screen") { onPin(entry) }
                                        Button("Reveal in Finder") { onReveal(entry) }
                                        Divider()
                                        Button("Move to Trash", role: .destructive) { onDelete(entry) }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                            .foregroundStyle(.secondary)
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                }
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(minWidth: 620, minHeight: 440)
    }
}

/// Visual thumbnail gallery for recent auto-saved screenshots (Shottr Library replacement).
final class LibraryWindowController: NSObject, NSWindowDelegate {
    private let autoSaveStore: AutoSaveStore
    let state = LibraryViewState()
    private(set) var window: NSWindow?

    var onOpenRecent: ((RecentSnipEntry) -> Void)?
    var onCopyRecent: ((RecentSnipEntry) -> Void)?
    var onPinRecent: ((RecentSnipEntry) -> Void)?
    var onCopyPath: ((RecentSnipEntry) -> Void)?
    var onCollect: ((RecentSnipEntry) -> Void)?
    var onOpenFolder: (() -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    var isVisible: Bool { window?.isVisible == true }

    init(autoSaveStore: AutoSaveStore) {
        self.autoSaveStore = autoSaveStore
        super.init()
    }

    func show() {
        autoSaveStore.reloadRecentsFromDisk()
        loadThumbnails()

        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            onVisibilityChanged?(true)
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                existing.makeKeyAndOrderFront(nil)
            }
            return
        }

        let content = LibraryContentView(
            autoSaveStore: autoSaveStore,
            state: state,
            onOpen: { [weak self] entry in
                self?.onOpenRecent?(entry)
            },
            onCopy: { [weak self] entry in
                self?.onCopyRecent?(entry)
            },
            onPin: { [weak self] entry in
                self?.onPinRecent?(entry)
            },
            onCopyPath: { [weak self] entry in
                self?.onCopyPath?(entry)
            },
            onCollect: { [weak self] entry in
                self?.onCollect?(entry)
            },
            onReveal: { entry in
                NSWorkspace.shared.activateFileViewerSelecting([entry.fileURL])
            },
            onDelete: { [weak self] entry in
                self?.autoSaveStore.moveToTrash(entry.fileURL)
                self?.loadThumbnails()
            },
            onOpenFolder: { [weak self] in
                self?.onOpenFolder?()
            },
            onRefresh: { [weak self] in
                self?.autoSaveStore.reloadRecentsFromDisk()
                self?.loadThumbnails()
            }
        )

        let hosting = NSHostingView(rootView: content)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Snipping Tool — Library"
        win.contentView = hosting
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        self.window = win

        win.makeKeyAndOrderFront(nil)
        onVisibilityChanged?(true)
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        onVisibilityChanged?(false)
    }

    /// Invalidates and reloads a thumbnail when an auto-saved file is overwritten with edits/redactions.
    func invalidateThumbnail(for url: URL) {
        for cached in Array(state.thumbnails.keys) where SavedSnipFiles.isSame(cached, url) {
            state.thumbnails.removeValue(forKey: cached)
        }
        if isVisible {
            loadThumbnails()
        }
    }

    private func loadThumbnails() {
        let entries = autoSaveStore.recents
        // Evict cached thumbnails for files that are no longer in recents to keep memory bounded.
        let activeURLs = Set(entries.map(\.fileURL))
        for cachedURL in Array(state.thumbnails.keys) where !activeURLs.contains(cachedURL) {
            state.thumbnails.removeValue(forKey: cachedURL)
        }
        for entry in entries where state.thumbnails[entry.fileURL] == nil {
            let url = entry.fileURL
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 380,
                ]
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
                else { return }
                Task { @MainActor [weak self] in
                    self?.state.thumbnails[url] = NSImage(
                        cgImage: cgThumb,
                        size: NSSize(width: cgThumb.width, height: cgThumb.height)
                    )
                }
            }
        }
    }
}
