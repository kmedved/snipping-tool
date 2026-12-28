import AppKit
import CoreGraphics
import Foundation
import SnipCore

/// Nonisolated pasteboard data provider (AppKit marks `NSPasteboardItemDataProvider` methods
/// `NS_SWIFT_NONISOLATED`, so inheriting `@MainActor` under default isolation would crash).
/// Encodes PNG eagerly on a private serial GCD queue and fulfills synchronously via
/// `encodeQueue.sync` if a reader requests data before eager encoding finishes.
nonisolated final class PNGPasteboardProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let encodeQueue = DispatchQueue(label: "com.kmedved.SnippingTool.png-encode", qos: .userInitiated)
    private let lock = NSLock()
    private var sourceImage: CGImage?
    private let scaleFactor: CGFloat
    private let downscaleTo1x: Bool
    private var cachedPNG: Data?
    private var encodeDurationMs: Double = 0
    private var onFinish: (@Sendable () -> Void)?

    init(image: CGImage, scaleFactor: CGFloat, downscaleTo1x: Bool) {
        self.sourceImage = image
        self.scaleFactor = scaleFactor
        self.downscaleTo1x = downscaleTo1x
        super.init()
    }

    func setOnFinish(_ callback: @escaping @Sendable () -> Void) {
        lock.lock()
        onFinish = callback
        lock.unlock()
    }

    /// Starts eager background PNG encoding and invokes `completion` on completion with encoded bytes + timing.
    func startEagerEncode(completion: @escaping @Sendable (Data?, Double) -> Void) {
        encodeQueue.async { [weak self] in
            guard let self else {
                completion(nil, 0)
                return
            }
            let (data, ms) = self.encodeIfNeededLockedOnQueue()
            completion(data, ms)
        }
    }

    private func encodeIfNeededLockedOnQueue() -> (Data?, Double) {
        lock.lock()
        if let existing = cachedPNG {
            let ms = encodeDurationMs
            lock.unlock()
            return (existing, ms)
        }
        let img = sourceImage
        lock.unlock()

        guard let img else { return (nil, 0) }
        let start = CFAbsoluteTimeGetCurrent()
        let outputImage: CGImage
        let outputScale: CGFloat
        if downscaleTo1x, scaleFactor > 1.01, let scaled = ImageEncoder.downscaleTo1x(img, scaleFactor: scaleFactor) {
            outputImage = scaled
            outputScale = 1.0
        } else {
            outputImage = img
            outputScale = scaleFactor
        }
        let encoded = ImageEncoder.encodePNG(outputImage, scaleFactor: outputScale)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        lock.lock()
        cachedPNG = encoded
        encodeDurationMs = elapsedMs
        // Once encoded to PNG bytes, drop the uncompressed CGImage reference.
        sourceImage = nil
        lock.unlock()
        return (encoded, elapsedMs)
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .png else { return }
        let data: Data? = encodeQueue.sync {
            let (encoded, _) = self.encodeIfNeededLockedOnQueue()
            return encoded
        }
        if let data {
            item.setData(data, forType: .png)
        }
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        lock.lock()
        cachedPNG = nil
        sourceImage = nil
        let cb = onFinish
        onFinish = nil
        lock.unlock()
        cb?()
    }
}

struct ClipboardWriteReceipt: Sendable {
    let changeCount: Int
    let writeSucceeded: Bool
    let encodeCompletion: Task<Double, Never>
}

/// Manages clipboard writes using PNG-only early-fulfilled lazy promises.
final class ClipboardService {
    /// Strong retention table keyed by ObjectIdentifier until pasteboard finishes with the provider.
    private var activeProviders: [ObjectIdentifier: PNGPasteboardProvider] = [:]

    /// Puts several snips on the clipboard at once: as files for Finder, chat apps and agents, and as a list of
    /// paths for anything that only takes text, such as a terminal.
    @discardableResult
    func copyFiles(_ urls: [URL], to pasteboard: NSPasteboard = .general) -> Bool {
        let items = urls.enumerated().map { index, url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            if index == 0 { item.setString(urls.map(\.path).joined(separator: "\n"), forType: .string) }
            return item
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects(items)
    }

    @discardableResult
    func copyText(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    @discardableResult
    func copyImage(
        _ image: CGImage,
        scaleFactor: CGFloat,
        downscaleTo1x: Bool = false,
        to pasteboard: NSPasteboard = .general
    ) -> ClipboardWriteReceipt {
        let provider = PNGPasteboardProvider(
            image: image,
            scaleFactor: scaleFactor,
            downscaleTo1x: downscaleTo1x
        )
        let providerID = ObjectIdentifier(provider)
        activeProviders[providerID] = provider
        provider.setOnFinish { [weak self] in
            Task { @MainActor in
                self?.activeProviders.removeValue(forKey: providerID)
            }
        }

        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.png])

        pasteboard.clearContents()
        let wrote = pasteboard.writeObjects([item])
        let writtenChangeCount = pasteboard.changeCount

        let completionTask = Task<Double, Never> { @MainActor in
            guard wrote else { return 0 }
            let (data, elapsedMs): (Data?, Double) = await withCheckedContinuation { continuation in
                provider.startEagerEncode { data, elapsedMs in
                    continuation.resume(returning: (data, elapsedMs))
                }
            }
            // Fulfill promise early without bumping changeCount so clipboard data
            // survives crashes/reinstalls (verified on macOS 27.3).
            if let data, pasteboard.changeCount == writtenChangeCount {
                item.setData(data, forType: .png)
            }
            return elapsedMs
        }

        return ClipboardWriteReceipt(changeCount: writtenChangeCount, writeSucceeded: wrote, encodeCompletion: completionTask)
    }
}
