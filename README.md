# Snipping Tool (macOS)

A fast, native macOS Swift (AppKit + SwiftUI + ScreenCaptureKit + VisionKit) implementation of the Windows 11 Snipping Tool — built with Swift Package Manager and Xcode Command Line Tools (no full Xcode install required).

## Highlights
- **Instant Freeze-Frame Capture (~25–30 ms warm):** Captures all connected displays via `SCScreenshotManager.captureScreenshot` in display color space with a pixel-identical borderless overlay (`0` channel delta verified).
- **4 Capture Modes:** Rectangle (dimensions badge, `Space`-drag to reposition, `Shift` square lock, precision zoom loupe), Freeform lasso (transparent nonzero-winding PNG), Window (instant frozen crop with automatic rounded-corner cleanup + `⌥`-click for live isolated window), and Full Screen.
- **Delay Timer:** `0s`, `3s`, `5s`, or `10s` countdown with a non-activating HUD and menu bar ticker (cancel anytime by pressing the snip hotkey again or clicking `✕`).
- **Speed-First Post-Snip Flow:** Copies PNG immediately via an early-fulfilled `nonisolated` pasteboard provider (`pHYs` DPI metadata + **"Copy at 1×"** toggle/`⌥⌘C` for Slack, Chrome & Docs), auto-saves to `~/Pictures/Screenshots`, keeps a 20-item **Recents** menu, and shows a non-activating floating thumbnail toast (click to edit, drag to drop PNG directly into any app).
- **Non-Destructive Single-Renderer Markup & Crop Editor:** Ballpoint Pen, adaptive light/dark Highlighter (Multiply on light, Screen ×0.38 on dark, single transparency layer so overlaps never double-darken), Whole-Stroke Eraser (never deletes redactions), Arrow / Line / Rectangle / Ellipse, in-place Text, Solid Black Redact, Crop, Click-Select / Move / Resize / Delete, Zoom/Pan, Undo/Redo, Share sheet, Drag-out PNG, and native macOS window tabs (`⌘T`).
- **Windows 11 Smart Features:** One-click **Copy Text** (`VisionKit.ImageAnalyzer`), interactive **Live Text** overlay (`ImageAnalysisOverlayView`), one-click **Quick Redact** (auto-detects & blacks out emails, phone numbers, and URLs via `Vision` + `NSDataDetector`), and **Eyedropper** (in-snip pixel sampler + system-wide `NSColorSampler`).

## Shortcuts
- **Menu bar icon:** **Left-click** starts snipping immediately · **Right-click** (or `⌃`-click) opens the menu (Mode, Delay, Recents, Window, Settings, Quit)
- **`⌘⇧2`** (default, customizable in Settings): Start snip / cancel active overlay or delay timer
- **Inside Overlay:** `1` Rectangle · `2` Freeform · `3` Window · `4` Full Screen · `Space` toggle Rect/Window (or hold while dragging to move marquee) · `⌥`-click in Window mode for isolated window · `Esc` or right-click to cancel
- **Editor:** `⌘N` New Snip · `⌘T` New Tab · `⌘C` Copy · `⌥⌘C` Copy at 1× · `⌘S` Save As (PNG/JPEG/TIFF) · `⌘Z` / `⇧⌘Z` Undo/Redo · `⌘+`/`⌘-`/`⌘0`/`⌘1` Zoom

## Build, Install & Verify
```bash
# Run pure SnipCore unit tests (Swift Testing)
swift build && swift test

# Build release binary, bundle /Applications/Snipping Tool.app, sign with pinned local cert, and verify
./scripts/build-app.sh --release --launch

# Run automated in-app self-test (synthetic pattern window, 0-delta overlay check, DPI pasteboard, OCR + Quick Redact)
./scripts/run-selftest.sh
```
