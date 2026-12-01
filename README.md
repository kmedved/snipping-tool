# Snipping Tool (macOS)

A fast, native macOS Swift (AppKit + SwiftUI + ScreenCaptureKit + VisionKit) recreation of the **Windows 11 Snipping Tool UI** packed with Shottr's best power-user features — built with Swift Package Manager and Xcode Command Line Tools (no full Xcode install required).

## Features
- **Windows 11 Snipping Tool UI:** Single calm 48pt top command bar (`+ New`, Mode, Delay, icon-only markup tools with color-indicator underlines and flyout popovers, contextual Text Actions & Crop pills, subtle footer bar), styled keycap empty state with miniature recent thumbnails, translucent HUD capture pill, and frosted notification toast.
- **6 Capture Modes:** Rectangle (`1`, hold `⌥` for 4× pixel/HEX zoom loupe), Freeform lasso (`2`), Window (`3`, frozen crop with automatic rounded-corner alpha cleanup + `⌥`-click for live isolated window), Full Screen (`4`), **Manual Scrolling Capture** (`5`, zero Accessibility permissions needed), and **Instant OCR / QR Scan** (`6`).
- **Speed-First Post-Snip Loop:** Left-click the menu bar scissors icon (or press `⌘⇧2`) to snip immediately; right-click for the menu. Copies PNG instantly via an early-fulfilled `nonisolated` pasteboard provider (`pHYs` DPI + **"Copy at 1×"** / `⌥⌘C` for Slack/Web/Docs), auto-saves to `~/Pictures/Screenshots`, and shows a frosted thumbnail toast (click to edit, drag to drop PNG, quick Pin / 1× / OCR / Save).
- **Full Non-Destructive Markup & Power Tools:**
  - Ballpoint Pen (`B`/`P`), adaptive light/dark Highlighter (`H`), Whole-Stroke Eraser (`E`, protects redactions)
  - Arrow (`A`), Line (`L`), Rectangle (`R`), Ellipse (`O`), **Numbered Step Counter ①②③ (`N`)**, **Spotlight (`S`)**, **Pixelate/Blur (`M`)**, **Magnifier Bubble**, Solid Black Redact (`K`)
  - In-place Text (`T`), **Crop & Horizontal/Vertical Cut Out Strip (`C`)**, Click-Select/Move/Resize/Delete (`V`), Eyedropper (`I`, plus hover + `Tab` to copy HEX anywhere on canvas)
  - **Pin to Screen (`⌘P`):** Floating always-on-top borderless reference window with 50% semi-transparent toggle, scale presets (`50%`/`100%`/`200%`), drag-out PNG, and hover controls
  - **Pretty Backdrop Framing:** One-click gradient frames with rounded corners and soft drop shadow
  - **Quick Resize** (click dimensions pill in footer), **Add Capture / Paste Side-by-Side**, **Repeat Last Area**, **Open from Clipboard (`⇧⌘V`)**, **Open File (`⌘O`)**, **Visual Library Gallery (`⇧⌘L`)**, Share sheet, and native macOS window tabs (`⌘T`)
- **Windows 11 Text Actions:** Live Text interactive selection, Copy All Text (with optional "Remove line breaks"), QR code scanning, and **Quick Redact** (All / Emails / Phones / URLs).

## Shortcuts
- **Menu bar icon:** **Left-click** starts snipping · **Right-click** (`⌃`-click) opens menu
- **`⌘⇧2`** (customizable in Settings): Start snip / finish scrolling / cancel active overlay or delay timer
- **Overlay:** `1` Rect · `2` Freeform · `3` Window · `4` Full Screen · `5` Scrolling · `6` Instant OCR/QR · `Space` toggle Rect/Window (or hold while dragging to move) · Hold `⌥` for zoom loupe · `Esc` or right-click cancels
- **Editor:** `V` Select · `B`/`P` Pen · `H` Highlighter · `E` Eraser · `A` Arrow · `L` Line · `R` Rect · `O` Oval · `N` Counter · `S` Spotlight · `M` Pixelate · `K` Redact · `T` Text · `C` Crop · `I` Eyedropper · `Tab` copy hovered HEX · `⌘P` Pin · `⌘T` New Tab · `⌘O` Open File · `⇧⌘V` Open Clipboard · `⇧⌘L` Library · `⌘C` Copy · `⌥⌘C` Copy 1× · `⌘S` Save As · `⌘Z`/`⇧⌘Z` Undo/Redo

## Build, Install & Verify
```bash
# Run pure SnipCore unit tests (Swift Testing)
swift test

# Build release binary, bundle /Applications/Snipping Tool.app, sign with pinned local cert, and launch
./scripts/build-app.sh --release --launch

# Run automated in-app self-test
./scripts/run-selftest.sh
```
