import AppKit

@MainActor
enum MainMenu {
    static func build() -> NSMenu {
        let main = NSMenu()

        // App
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Cutboard", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Cutboard", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Cutboard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addSubmenu(appMenu, title: "Cutboard")

        // File
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "New Project", action: #selector(CanvasView.newProject(_:)), keyEquivalent: "n")
        file.addItem(withTitle: "Open Project…", action: #selector(CanvasView.openProject(_:)), keyEquivalent: "o")
        file.addItem(withTitle: "Save Project…", action: #selector(CanvasView.saveProject(_:)), keyEquivalent: "s")
        file.addItem(.separator())
        file.addItem(withTitle: "Import Video or Audio…", action: #selector(CanvasView.importVideo(_:)), keyEquivalent: "i")
        file.addItem(withTitle: "Import XML File…", action: #selector(CanvasView.importXML(_:)), keyEquivalent: "i")
            .keyEquivalentModifierMask = [.command, .shift]
        file.addItem(.separator())
        file.addItem(withTitle: "Add Timeline", action: #selector(CanvasView.addTimeline(_:)), keyEquivalent: "t")
        file.addItem(withTitle: "Export Timeline…", action: #selector(CanvasView.exportTimeline(_:)), keyEquivalent: "e")
        file.addItem(withTitle: "Export FCPXML…", action: #selector(CanvasView.exportFCPXML(_:)), keyEquivalent: "e")
            .keyEquivalentModifierMask = [.command, .shift]
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addSubmenu(file, title: "File")

        // Edit
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: #selector(CanvasView.undo(_:)), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: #selector(CanvasView.redo(_:)), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Copy", action: #selector(CanvasView.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(CanvasView.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Clip Info", action: #selector(CanvasView.showClipInfo(_:)), keyEquivalent: "i")
            .keyEquivalentModifierMask = [.command, .option]
        edit.addItem(withTitle: "Delete", action: #selector(CanvasView.delete(_:)), keyEquivalent: String(UnicodeScalar(NSBackspaceCharacter)!))
            .keyEquivalentModifierMask = []
        edit.addItem(withTitle: "Select All", action: #selector(CanvasView.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Trim Edit Mode", action: #selector(CanvasView.toggleTrimEditMode(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Trim Start to Playhead", action: #selector(CanvasView.trimStartToPlayhead(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Trim End to Playhead", action: #selector(CanvasView.trimEndToPlayhead(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Detach Audio", action: #selector(CanvasView.detachAudio(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Merge Video and Audio", action: #selector(CanvasView.mergeAudio(_:)), keyEquivalent: "")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Group", action: #selector(CanvasView.groupSelection(_:)), keyEquivalent: "g")
        edit.addItem(withTitle: "Ungroup", action: #selector(CanvasView.ungroupSelection(_:)), keyEquivalent: "g")
            .keyEquivalentModifierMask = [.command, .shift]
        main.addSubmenu(edit, title: "Edit")

        // View
        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Zoom In", action: #selector(CanvasView.zoomIn(_:)), keyEquivalent: "=")
        view.addItem(withTitle: "Zoom Out", action: #selector(CanvasView.zoomOut(_:)), keyEquivalent: "-")
        view.addItem(withTitle: "Actual Size (100%)", action: #selector(CanvasView.zoomToActualSize(_:)), keyEquivalent: "0")
        view.addItem(withTitle: "Zoom to Fit", action: #selector(CanvasView.zoomToFit(_:)), keyEquivalent: "1")
        view.addItem(.separator())
        view.addItem(withTitle: "Floating Preview", action: #selector(CanvasView.togglePreview(_:)), keyEquivalent: "p")
            .keyEquivalentModifierMask = [.command, .shift]
        view.addItem(withTitle: "Fullscreen Preview", action: #selector(CanvasView.toggleFullscreenPreview(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .shift]
        view.addItem(withTitle: "Timeline Transcript", action: #selector(CanvasView.toggleTranscriptPanel(_:)), keyEquivalent: "t")
            .keyEquivalentModifierMask = [.command, .shift]
        view.addItem(.separator())
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]
        main.addSubmenu(view, title: "View")

        // Window
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        main.addSubmenu(window, title: "Window")
        NSApp.windowsMenu = window

        return main
    }
}

private extension NSMenu {
    func addSubmenu(_ submenu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        submenu.title = title
        item.submenu = submenu
        addItem(item)
    }
}
