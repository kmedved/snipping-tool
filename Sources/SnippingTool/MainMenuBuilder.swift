import AppKit

enum MainMenuBuilder {
    static func installMainMenu(
        appName: String = "Snipping Tool",
        onNewSnip: Selector,
        onNewTab: Selector,
        onOpenFile: Selector,
        onOpenClipboard: Selector,
        onSaveAs: Selector,
        onPin: Selector,
        onCopy: Selector,
        onCopy1x: Selector,
        onZoomIn: Selector,
        onZoomOut: Selector,
        onZoomFit: Selector,
        onZoomActual: Selector,
        onOpenLibrary: Selector,
        onOpenSettings: Selector,
        onDuplicate: Selector,
        onBringForward: Selector,
        onSendBackward: Selector,
        onRotateLeft: Selector,
        onRotateRight: Selector,
        onFlipHorizontal: Selector,
        onFlipVertical: Selector,
        target: AnyObject
    ) {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About \(appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: "Settings…", action: onOpenSettings, keyEquivalent: ",")
        settingsItem.target = target
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let newItem = fileMenu.addItem(withTitle: "New Snip", action: onNewSnip, keyEquivalent: "n")
        newItem.target = target
        let newTabItem = fileMenu.addItem(withTitle: "New Tab", action: onNewTab, keyEquivalent: "t")
        newTabItem.target = target
        fileMenu.addItem(.separator())
        let openFileItem = fileMenu.addItem(withTitle: "Open File…", action: onOpenFile, keyEquivalent: "o")
        openFileItem.target = target
        let openClipItem = fileMenu.addItem(withTitle: "Open from Clipboard", action: onOpenClipboard, keyEquivalent: "v")
        openClipItem.keyEquivalentModifierMask = [.command, .shift]
        openClipItem.target = target
        let libItem = fileMenu.addItem(withTitle: "Library Gallery…", action: onOpenLibrary, keyEquivalent: "l")
        libItem.keyEquivalentModifierMask = [.command, .shift]
        libItem.target = target
        fileMenu.addItem(.separator())
        let pinItem = fileMenu.addItem(withTitle: "Pin to Screen", action: onPin, keyEquivalent: "p")
        pinItem.target = target
        let saveItem = fileMenu.addItem(withTitle: "Save As…", action: onSaveAs, keyEquivalent: "s")
        saveItem.target = target
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        let copyItem = editMenu.addItem(withTitle: "Copy", action: onCopy, keyEquivalent: "c")
        copyItem.target = target
        let copy1xItem = editMenu.addItem(withTitle: "Copy at 1× Scale", action: onCopy1x, keyEquivalent: "c")
        copy1xItem.keyEquivalentModifierMask = [.command, .option]
        copy1xItem.target = target
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        for (title, action, key) in [
            ("Duplicate", onDuplicate, "d"),
            ("Bring Forward", onBringForward, "]"),
            ("Send Backward", onSendBackward, "["),
        ] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key).target = target
        }
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Image menu
        let imageMenuItem = NSMenuItem()
        let imageMenu = NSMenu(title: "Image")
        for (title, action) in [
            ("Rotate Left", onRotateLeft),
            ("Rotate Right", onRotateRight),
            ("Flip Horizontal", onFlipHorizontal),
            ("Flip Vertical", onFlipVertical),
        ] {
            imageMenu.addItem(withTitle: title, action: action, keyEquivalent: "").target = target
        }
        imageMenuItem.submenu = imageMenu
        mainMenu.addItem(imageMenuItem)

        // View menu
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let zoomIn = viewMenu.addItem(withTitle: "Zoom In", action: onZoomIn, keyEquivalent: "=")
        zoomIn.target = target
        let zoomOut = viewMenu.addItem(withTitle: "Zoom Out", action: onZoomOut, keyEquivalent: "-")
        zoomOut.target = target
        let zoomFit = viewMenu.addItem(withTitle: "Fit to Window", action: onZoomFit, keyEquivalent: "0")
        zoomFit.target = target
        let zoom100 = viewMenu.addItem(withTitle: "Actual Size (100%)", action: onZoomActual, keyEquivalent: "1")
        zoom100.target = target
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }
}
