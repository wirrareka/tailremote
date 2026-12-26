import AppKit
import Combine
import ServiceManagement
import SwiftUI
import TailRemoteKit

struct EdgeSettingsView: View {
    @ObservedObject var control = EdgeControl.shared
    @ObservedObject var model: LauncherModel
    @State private var enabled = Settings.edgeEnabled
    @State private var host = Settings.edgeHost ?? ""
    @State private var side = Settings.edgeSide
    @State private var swap = Settings.swapControlCommand
    @State private var atLogin = SMAppService.mainApp.status == .enabled

    private var computers: [(origin: String, name: String)] {
        var seen = Set<String>()
        var all = (Settings.recents + model.hosts.map { ($0.address.origin, $0.name) }).filter { seen.insert($0.origin).inserted }
        if !host.isEmpty, !seen.contains(host) { all.append((host, HostAddress(host)?.hostName ?? host)) }
        return all
    }

    var body: some View {
        Form {
            Section {
                Toggle("Control another computer through the screen edge", isOn: $enabled).disabled(host.isEmpty)
                Picker("Computer", selection: $host) {
                    if host.isEmpty { Text("Choose…").tag("") }
                    ForEach(computers, id: \.origin) { Text("\($0.name) (\(HostAddress($0.origin)?.hostName ?? $0.origin))").tag($0.origin) }
                }
                Picker("Its screen is", selection: $side) {
                    Text("Left of this Mac").tag(ScreenSide.left)
                    Text("Right of this Mac").tag(ScreenSide.right)
                    Text("Above this Mac").tag(ScreenSide.above)
                    Text("Below this Mac").tag(ScreenSide.below)
                }
                Toggle("Swap Control and Command (Windows, Linux)", isOn: $swap)
                Toggle("Open at login", isOn: $atLogin)
            } footer: {
                Text("Push the pointer against that edge to move over, and back to return. "
                    + "\(EdgeControl.chord(side)) and \(EdgeControl.chord(side.opposite)) do the same.")
                    .foregroundStyle(.secondary)
            }
            Section("Status") {
                Text(statusText)
                if control.status == .needsPermission {
                    Button("Allow in System Settings…") { SystemKeyTap.requestPermission() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 400)
        .onChange(of: enabled) { apply() }
        .onChange(of: host) { apply() }
        .onChange(of: side) { apply() }
        .onChange(of: swap) { Settings.swapControlCommand = swap }
        .onChange(of: atLogin) {
            do {
                if atLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                Log.write("open at login: \(error.localizedDescription)")
                atLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    private func apply() {
        control.drop()
        Settings.edgeHost = host.isEmpty ? nil : host
        Settings.edgeSide = side
        Settings.edgeEnabled = enabled
        control.update()
    }

    private var statusText: String {
        switch control.status {
        case .off: "Off"
        case .needsPermission: "Needs the Accessibility permission to read the mouse and keyboard."
        case .ready: "Ready"
        case .connecting: "Connecting…"
        case .remote: "Controlling \(control.hostName)"
        case .problem(let reason): reason
        }
    }
}

/// Menu bar icon, shown while screen edge control is on.
@MainActor
final class EdgeStatusItem: NSObject, NSMenuDelegate {
    private var item: NSStatusItem?
    private var watching: AnyCancellable?
    private let openSettings: () -> Void
    private let openLauncher: () -> Void

    init(openSettings: @escaping () -> Void, openLauncher: @escaping () -> Void) {
        self.openSettings = openSettings
        self.openLauncher = openLauncher
        super.init()
        watching = EdgeControl.shared.$status.receive(on: RunLoop.main).sink { [weak self] in self?.show($0) }
    }

    private func show(_ status: EdgeControl.Status) {
        guard status != .off else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil {
            let created = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let menu = NSMenu()
            menu.delegate = self
            created.menu = menu
            item = created
        }
        let symbol = switch status {
        case .remote: "rectangle.2.swap"
        case .needsPermission, .problem: "exclamationmark.triangle"
        default: "rectangle.on.rectangle"
        }
        item?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "TailRemote screen edge control")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if case .problem(let reason) = EdgeControl.shared.status { add(reason, nil); menu.addItem(.separator()) }
        add("Switch to \(EdgeControl.shared.hostName)   \(EdgeControl.chord(Settings.edgeSide))", #selector(enter))
        add("Disconnect", EdgeControl.shared.session == nil ? nil : #selector(disconnect))
        menu.addItem(.separator())
        add("Screen Edge Control…", #selector(settings))
        add("Computers…", #selector(launcher))
        add("Turn Off", #selector(turnOff))
    }

    @objc private func enter() { EdgeControl.shared.enterFromMenu() }
    @objc private func disconnect() { EdgeControl.shared.drop() }
    @objc private func settings() { openSettings() }
    @objc private func launcher() { openLauncher() }
    @objc private func turnOff() {
        Settings.edgeEnabled = false
        EdgeControl.shared.update()
    }
}
