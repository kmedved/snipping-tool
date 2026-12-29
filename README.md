# Snipping Tool (macOS)

A fast, native macOS Swift (AppKit + SwiftUI + ScreenCaptureKit + VisionKit) recreation of the **Windows 11 Snipping Tool UI** packed with Shottr's best power-user features — built with Swift Package Manager and Xcode Command Line Tools (no full Xcode install required).

## Features
- **Windows 11 Snipping Tool UI:** Single calm 48pt top command bar (`+ New`, Mode, Delay, icon-only markup tools with color-indicator underlines and flyout popovers, contextual Text Actions & Crop pills, subtle footer bar), styled keycap empty state with miniature recent thumbnails, translucent HUD capture pill, and frosted notification toast.
- **Instant overlay:** The screen dims the moment you press the shortcut and freezes as soon as macOS hands over the picture, one display at a time. Overlay panels are built once and reused.
- **6 Capture Modes:** Rectangle (`1`, drag an area or click a window; hold `⌥` for 4× pixel/HEX zoom loupe), Freeform lasso (`2`), Window (`3`, frozen crop with automatic rounded-corner alpha cleanup + `⌥`-click for live isolated window), Full Screen (`4`), **Manual Scrolling Capture** (`5`, zero Accessibility permissions needed), and **Instant OCR / QR Scan** (`6`).
- **Adjust before capturing:** Release with `⌃` held (or make it the default in Settings) to move and resize the selection, then Capture, Copy, Save, Edit, Pin or copy its Text.
- **Built for agents and scripts:** Copy a snip's file path, collect several snips and copy them all at once, run your own command on a snip (a link it prints is copied), and start captures with `snip://` links.
- **Snips stay editable:** Reopen one from the Library and its arrows and text can still be changed. The editable copy lives in `~/Library/Application Support/Snipping Tool`, never in the PNG, and is deleted as soon as a snip has a redaction, pixelation, blur or filled shape. Whatever a crop cut away isn't kept either.
- **Your files are safe:** Images opened with `⌘O` are only replaced through Save As, and closing asks about edits that aren't saved or copied anywhere, or couldn't be saved. Each saved snip has one editor at a time, and an older window can't overwrite a newer version.
- **Speed-First Post-Snip Loop:** Left-click the menu bar scissors icon (or press `⌘⇧2`) to snip immediately; right-click for the menu. Copies PNG instantly via an early-fulfilled `nonisolated` pasteboard provider (`pHYs` DPI + **"Copy at 1×"** / `⌥⌘C` for Slack/Web/Docs), auto-saves to `~/Pictures/Screenshots`, and shows a frosted thumbnail toast (click to edit, drag to drop PNG, quick Pin / 1× / OCR / Save).
- **Full Non-Destructive Markup & Power Tools:**
  - Ballpoint Pen (`B`/`P`), adaptive light/dark Highlighter (`H`), Whole-Stroke Eraser (`E`, protects redactions)
  - Arrow (`A`), Line (`L`), Rectangle (`R`), Ellipse (`O`), **Numbered Step Counter ①②③ (`N`)**, **Spotlight (`S`)**, **Pixelate (`M`)**, **Blur (`U`)**, **Magnifier Bubble (`Z`)**, Solid Black Redact (`K`), **Keep Only (`X`, blacks out everything else)**
  - Paste or drop pictures as movable, resizable layers; drag one past the edge to widen the canvas
  - Any color (palette, hex or the macOS color panel), separate fill and text background colors, and a style button for the selected item
  - In-place Text (`T`), **Crop (with ratios, and past the edge) & Horizontal/Vertical Cut Out Strip (`C`)**, rotate and flip, Click-Select/Move/Resize/Delete (`V`), Eyedropper (`I`, plus hover + `Tab` to copy HEX anywhere on canvas)
  - **Pin to Screen (`⌘P`):** Floating always-on-top borderless reference window with 50% semi-transparent toggle, scale presets (`50%`/`100%`/`200%`), drag-out PNG, and hover controls
  - **Pretty Backdrop Framing:** Gradient frames with your own colors, padding, corners and shadow
  - **Quick Resize** (click dimensions pill in footer), **Add Capture / Paste Side-by-Side**, **Repeat Last Area**, **Open from Clipboard (`⇧⌘V`)**, **Open File (`⌘O`)**, **Visual Library Gallery (`⇧⌘L`)**, Share sheet, PNG/JPEG/HEIC/AVIF/TIFF export with a quality slider, and native macOS window tabs (`⌘T`)
- **Windows 11 Text Actions:** Live Text interactive selection, Copy All Text (with optional "Remove line breaks"), QR code scanning, and **Quick Redact** (All / Emails / Phones / URLs).

## Shortcuts
- **Menu bar icon:** **Left-click** starts snipping · **Right-click** (`⌃`-click) opens menu
- **`⌘⇧2`** (customizable in Settings): Start snip / finish scrolling / cancel active overlay or delay timer
- **More global shortcuts** (none set by default; Settings → Shortcuts): repeat last area, capture this display, copy text/QR, scrolling capture, copy only, save only, collect snips
- **Overlay:** `1` Rect · `2` Freeform · `3` Window · `4` Full Screen · `5` Scrolling · `6` Instant OCR/QR · `Space` toggle Rect/Window (or hold while dragging to move) · Hold `⌥` for zoom loupe (`M` keeps it on) · `G` crosshair guides · `R` last area · `C` copy the color under the pointer · `Esc` or right-click cancels
- **Adjusting a selection:** arrows move by 1 px · `⌥`+arrows resize · add `⇧` for 10 px · `Return` capture · `⌘C` Copy · `⌘S` Save · `⌘E` Edit · `⌘P` Pin · `⌘T` Text
- **Editor:** `V` Select · `B`/`P` Pen · `H` Highlighter · `E` Eraser · `A` Arrow · `L` Line · `R` Rect · `O` Oval · `N` Counter · `S` Spotlight · `M` Pixelate · `U` Blur · `Z` Magnifier · `K` Solid Redact · `X` Keep Only · `T` Text (double-click to re-edit) · `C` Crop/Cut-Out · `I` Eyedropper · `Tab` copy hovered HEX · `←↑↓→` / `⇧`+Arrows nudge selected · `⌘V` paste a picture as a layer · `⌘D` Duplicate · `⌘]`/`⌘[` Forward/Back · `⌘P` Pin · `⌘T` New Tab · `⌘O` Open File · `⇧⌘V` Open Clipboard · `⇧⌘L` Library · `⌘C` Copy · `⌥⌘C` Copy 1× · `⌘S` Save As · `⌘=` / `⌘-` / `⌘0` / `⌘`-scroll Zoom · `⌘Z`/`⇧⌘Z` Undo/Redo

## Scripting
```bash
open "snip://capture?mode=window&then=copy"   # mode: rectangle, window, freeform, fullscreen, scrolling, text
                                              # then: copy, save, edit, pin (optional)
open "snip://repeat"                          # the last area again, no overlay
open "snip://display"                         # the display under the pointer, no overlay
open "snip://collect"                         # start collecting snips, or copy the ones collected
open "snip://open?path=$HOME/Desktop/a.png"
open "snip://library"
```
In Settings → After Snip, a command such as `~/bin/upload {file}` can run on a snip from its thumbnail, the editor's `•••` menu, or automatically.

## Build, Install & Verify
```bash
# Run pure SnipCore unit tests (Swift Testing)
swift test

# Build release binary, bundle /Applications/Snipping Tool.app, sign with pinned local cert, and launch
./scripts/build-app.sh --release --launch

# Run automated in-app self-test (capture, overlay alignment and speed, pasteboard DPI, OCR/Quick Redact, canvas and file-safety probes)
./scripts/run-selftest.sh
```

## Deploying to Other Macs

macOS ties **Screen Recording** permission to the certificate the app was signed with, and each Mac that builds the app signs it with its own certificate. So the right option depends on what the other Mac already has:

| The other Mac | Use | Screen Recording |
|---|---|---|
| Doesn't have Snipping Tool yet | Either option | Approve it once on that Mac |
| Has a copy signed with the same certificate as this Mac's | Option 1 | Kept |
| Has a copy it built itself | Option 2 | Kept |

To see which case applies, run this on both Macs and compare the `certificate leaf` values:

```bash
codesign -dr - "/Applications/Snipping Tool.app"
```

If they match, use Option 1. If they differ, don't use `deploy.sh`: macOS wouldn't recognize the copied app as the one you approved, and you'd have to approve Screen Recording there again. Update from the Mac that built the other Mac's copy instead, which is usually that Mac itself (Option 2).

### Option 1 — Push the signed `.app` over SSH (fastest, ~3 seconds)
From the Mac where you built `/Applications/Snipping Tool.app`, push directly to any other Apple Silicon Mac (macOS 26+) reachable via SSH:

```bash
# Deploy the already-built app to one or more Macs
./scripts/deploy.sh mac-mini
./scripts/deploy.sh mac-mini user@other-mac.local

# Rebuild locally first, then deploy
./scripts/deploy.sh --build mac-mini

# Install without launching
./scripts/deploy.sh --no-launch user@other-mac.local
```

`deploy.sh` quits any running instance on the target Mac, streams `/Applications/Snipping Tool.app` without quarantine flags, verifies `codesign --verify --strict`, atomically swaps it into `/Applications`, and relaunches it. The copy keeps this Mac's signing certificate, so the target Mac keeps its **Screen Recording** permission only if the app already there was signed with that same certificate. `deploy.sh` doesn't check this, so compare the certificates first.

### Option 2 — Clone & build on another Mac
On any Apple Silicon Mac (macOS 26+) with Xcode Command Line Tools (`xcode-select --install`):

```bash
git clone https://github.com/kmedved/snipping-tool.git
cd snipping-tool
./scripts/build-app.sh --release --launch
```

`build-app.sh` generates a local signing certificate the first time it runs on a Mac, compiles the release binary, installs `/Applications/Snipping Tool.app`, and launches it. The certificate is stored outside the clone and reused, so later builds on that Mac keep its **Screen Recording** permission. To update, run `git pull` in the clone and build again.
