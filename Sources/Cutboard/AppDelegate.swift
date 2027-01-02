import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var canvas: CanvasView!
    private let settingsAccessory = SettingsAccessory()
    private var mcpServer: MCPIPCServer?
    private var mcpActivity: NSObjectProtocol?

    @objc func showSettings(_ sender: Any?) {
        settingsAccessory.toggle(sender)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.build()

        canvas = CanvasView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        canvas.onTrimEditModeChange = { [weak self] active in
            self?.settingsAccessory.setTrimEditModeActive(active)
        }

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Cutboard"
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.minSize = NSSize(width: 480, height: 320)
        window.contentView = canvas
        window.addTitlebarAccessoryViewController(settingsAccessory)
        window.center()
        window.setFrameAutosaveName("CutboardMainWindow")
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)

        // Files passed as command-line arguments (convenient for development).
        let args = CommandLine.arguments.dropFirst()
            .filter { !$0.hasPrefix("-") }
            .map { URL(fileURLWithPath: $0) }
        if !args.isEmpty { openURLs(args) }

        let server = MCPIPCServer { [weak canvas] name, toolArgs in
            guard let canvas else {
                return .failure(.init(message: "Cutboard window is unavailable."))
            }
            return await canvas.handleMCPTool(name: name, args: toolArgs)
        }
        server.start()
        mcpServer = server
        mcpActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Cutboard MCP IPC Server"
        )

        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        canvas?.miniPlayer.invalidate()
        FilmstripScheduler.shared.cancelAll()
        if let act = mcpActivity {
            ProcessInfo.processInfo.endActivity(act)
            mcpActivity = nil
        }
        mcpServer?.stop()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        openURLs(urls)
    }

    private func openURLs(_ urls: [URL]) {
        guard let canvas else { return }
        let projects = urls.filter { $0.pathExtension.lowercased() == "cutboard" }
        let media = urls.filter { $0.pathExtension.lowercased() != "cutboard" }
        if let projectURL = projects.first {
            Task { @MainActor in
                _ = try? await canvas.loadProjectHeadless(from: projectURL)
                if !media.isEmpty {
                    canvas.importVideos(media)
                }
            }
        } else if !media.isEmpty {
            canvas.importVideos(media)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
