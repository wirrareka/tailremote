import AppKit
import SwiftUI
import TailRemoteKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var launcher: NSWindow?
    private var model: LauncherModel?
    private var viewers: [ViewerWindowController] = []
    private var edgeSettings: NSWindow?
    private var edgeStatusItem: EdgeStatusItem?
    private let displayMenu = NSMenu(title: "Display")
    private let audioMenu = NSMenu(title: "Audio Output")

    private var current: ViewerWindowController? { NSApp.keyWindow?.windowController as? ViewerWindowController }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Settings.registerDefaults()
        NSApp.mainMenu = makeMenu()
        edgeStatusItem = EdgeStatusItem(openSettings: { [weak self] in self?.showEdgeSettings(nil) },
                                        openLauncher: { [weak self] in
                                            self?.showLauncher(nil)
                                            NSApp.activate(ignoringOtherApps: true)
                                        })
        // `--connect <address> [--stats]` opens a host directly; --stats also logs statistics.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--connect"), i + 1 < args.count, let address = HostAddress(args[i + 1]) {
            open(address)
            if args.contains("--stats") { viewers.last?.toggleStatistics(log: true) }
        } else {
            EdgeControl.shared.update()
            // Started at login only to share the mouse: stay out of the way.
            let event = NSAppleEventManager.shared().currentAppleEvent
            if Settings.edgeEnabled, event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem { return }
            showLauncher(nil)
        }
        // Statistics runs are for scripts and should not take focus from the user.
        if !args.contains("--stats") { NSApp.activate(ignoringOtherApps: true) }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Accessibility may have just been granted in System Settings.
        SystemKeyTap.shared.update()
        if Settings.edgeEnabled, EdgeControl.shared.status == .needsPermission { EdgeControl.shared.update() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showLauncher(nil) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let controlling = EdgeControl.shared.session != nil
        EdgeControl.shared.drop()
        guard !viewers.isEmpty || controlling else { return .terminateNow }
        viewers.forEach { $0.close() }
        // Let the session DELETE requests reach the hosts.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    // MARK: Windows

    @objc private func showLauncher(_ sender: Any?) {
        if launcher == nil {
            let model = self.model ?? LauncherModel()
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 440),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "TailRemote Viewer"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: LauncherView(model: model) { [weak self] in self?.open($0) })
            window.center()
            self.model = model
            launcher = window
        }
        model?.refresh()
        launcher?.makeKeyAndOrderFront(nil)
    }

    @objc private func showEdgeSettings(_ sender: Any?) {
        if edgeSettings == nil {
            let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Screen Edge Control"
            window.isReleasedWhenClosed = false
            edgeSettings = window
        }
        if model == nil { model = LauncherModel() }
        model?.refresh()
        edgeSettings?.contentView = NSHostingView(rootView: EdgeSettingsView(model: model!))
        edgeSettings?.setContentSize(NSSize(width: 460, height: 400))
        if edgeSettings?.isVisible != true { edgeSettings?.center() }
        edgeSettings?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func open(_ address: HostAddress) {
        if let existing = viewers.first(where: { $0.session.address.origin == address.origin }) {
            existing.window?.makeKeyAndOrderFront(nil)
            if let code = address.passcode, existing.session.state != .streaming { existing.session.submit(passcode: code) }
            return
        }
        let viewer = ViewerWindowController(address: address)
        viewer.onClose = { [weak self, weak viewer] in
            self?.viewers.removeAll { $0 === viewer }
            if self?.viewers.isEmpty == true { self?.showLauncher(nil) }
        }
        viewers.append(viewer)
        viewer.showWindow(nil)
        launcher?.orderOut(nil)
    }

    // MARK: Menu

    /// Shortcuts use ⌃⌥⌘ because every other chord is sent to the remote desktop.
    private func makeMenu() -> NSMenu {
        let local: NSEvent.ModifierFlags = [.control, .option, .command]
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mask: NSEvent.ModifierFlags = .command,
                  value: Any? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mask
            item.representedObject = value
            return item
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            parent.submenu = menu
            return parent
        }
        displayMenu.delegate = self
        let display = NSMenuItem(title: "Display", action: nil, keyEquivalent: "")
        display.submenu = displayMenu
        audioMenu.delegate = self
        let audioOutput = NSMenuItem(title: "Audio Output", action: nil, keyEquivalent: "")
        audioOutput.submenu = audioMenu

        let main = NSMenu()
        main.addItem(submenu("TailRemote Viewer", [
            item("About TailRemote Viewer", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Screen Edge Control…", #selector(showEdgeSettings(_:))),
            .separator(),
            item("Hide", #selector(NSApplication.hide(_:)), "h"),
            item("Quit TailRemote Viewer", #selector(NSApplication.terminate(_:)), "q"),
        ]))
        main.addItem(submenu("Edit", [
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]))
        main.addItem(submenu("Connection", [
            item("Computers…", #selector(showLauncher(_:)), "n", local),
            item("Reconnect", #selector(reconnect(_:)), "r", local),
            item("Disconnect", #selector(NSWindow.performClose(_:)), "w", local),
            .separator(),
            display,
            submenu("Frame Rate", [30, 60, 120].map { (fps: Int) in item("\(fps) fps", #selector(setFrameRate(_:)), value: fps) }),
            submenu("Codec", Codec.allCases.map {
                item($0 == .auto ? "Automatic" : $0.rawValue, #selector(setCodec(_:)), value: $0.rawValue)
            }),
            item("Data Saver", #selector(toggleDataSaver(_:))),
            item("Remote Audio", #selector(toggleAudio(_:))),
            audioOutput,
            .separator(),
            item("Game Mouse", #selector(toggleGameMouse(_:)), "g", local),
            item("Capture System Shortcuts", #selector(toggleCapture(_:)), "k", local),
            item("Swap Control and Command (Windows, Linux)", #selector(toggleSwap(_:))),
        ]))
        main.addItem(submenu("View", [
            item("Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", local),
            item("Statistics", #selector(toggleStatistics(_:)), "i", local),
        ]))
        return main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === audioMenu {
            fillAudioMenu()
            return
        }
        for display in current?.session.host?.displays ?? [] {
            let item = NSMenuItem(title: "\(display.name) (\(display.pixelWidth) × \(display.pixelHeight))",
                                  action: #selector(selectDisplay(_:)), keyEquivalent: "")
            item.representedObject = display.id
            menu.addItem(item)
        }
    }

    private func fillAudioMenu() {
        let selected = Settings.audioOutput
        func add(_ title: String, _ value: [String]?) {
            let item = NSMenuItem(title: title, action: #selector(selectAudioOutput(_:)), keyEquivalent: "")
            item.representedObject = value
            item.state = value?.first == selected?.uid ? .on : .off
            audioMenu.addItem(item)
        }
        add("System Default", nil)
        audioMenu.addItem(.separator())
        let devices = AudioOutputDevice.all()
        for device in devices { add(device.name, [device.uid, device.name]) }
        if let selected, !devices.contains(where: { $0.uid == selected.uid }) {
            add("\(selected.name) (not connected)", [selected.uid, selected.name])
        }
    }

    @objc private func selectAudioOutput(_ sender: NSMenuItem) {
        Settings.audioOutput = (sender.representedObject as? [String]).map { ($0[0], $0[1]) }
        AudioOutput.shared.applySelection()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(setFrameRate(_:)): item.state = item.representedObject as? Int == Settings.fps ? .on : .off
        case #selector(setCodec(_:)): item.state = item.representedObject as? String == Settings.codec.rawValue ? .on : .off
        case #selector(toggleDataSaver(_:)): item.state = Settings.dataSaver ? .on : .off
        case #selector(toggleAudio(_:)): item.state = Settings.audio ? .on : .off
        case #selector(toggleSwap(_:)): item.state = Settings.swapControlCommand ? .on : .off
        case #selector(toggleCapture(_:)):
            item.state = !Settings.captureSystemKeys ? .off : SystemKeyTap.isPermitted ? .on : .mixed
        case #selector(selectDisplay(_:)): item.state = item.representedObject as? String == current?.session.displayID ? .on : .off
        case #selector(toggleStatistics(_:)):
            item.state = current?.showsStatistics == true ? .on : .off
            return current != nil
        case #selector(toggleGameMouse(_:)):
            item.state = current?.video.isGameMouse == true ? .on : .off
            return current != nil
        case #selector(reconnect(_:)): return current != nil
        default: break
        }
        return true
    }

    @objc private func reconnect(_ sender: Any?) { current?.session.connect() }
    @objc private func toggleGameMouse(_ sender: Any?) { current?.toggleGameMouse() }
    @objc private func toggleStatistics(_ sender: Any?) { current?.toggleStatistics() }
    @objc private func selectDisplay(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { current?.session.select(display: id) }
    }

    // Stream settings are negotiated in the offer, so changing one reconnects the focused window.
    @objc private func setFrameRate(_ sender: NSMenuItem) {
        if let fps = sender.representedObject as? Int { Settings.fps = fps; reconnect(nil) }
    }
    @objc private func setCodec(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let codec = Codec(rawValue: raw) { Settings.codec = codec; reconnect(nil) }
    }
    @objc private func toggleDataSaver(_ sender: Any?) { Settings.dataSaver.toggle(); reconnect(nil) }
    @objc private func toggleAudio(_ sender: Any?) { Settings.audio.toggle(); reconnect(nil) }
    @objc private func toggleSwap(_ sender: Any?) {
        current?.video.releaseAll()
        Settings.swapControlCommand.toggle()
    }

    @objc private func toggleCapture(_ sender: Any?) {
        if Settings.captureSystemKeys, !SystemKeyTap.isPermitted {
            SystemKeyTap.requestPermission()
        } else {
            Settings.captureSystemKeys.toggle()
            if Settings.captureSystemKeys, !SystemKeyTap.isPermitted { SystemKeyTap.requestPermission() }
        }
        current?.video.releaseAll()
        SystemKeyTap.shared.update()
    }
}
