import SwiftUI
import TailRemoteKit

@MainActor
final class LauncherModel: ObservableObject {
    @Published var tailnet: [DiscoveredHost] = []
    @Published var lan: [DiscoveredHost] = []
    @Published var recents = Settings.recents
    @Published var searching = false
    private let browser = LANDiscovery()

    init() { browser.start { [weak self] in self?.lan = $0 } }

    func refresh() {
        recents = Settings.recents
        guard !searching else { return }
        searching = true
        Task {
            tailnet = await TailscaleDiscovery.hosts()
            searching = false
        }
    }

    /// Each host once: a tailnet route is preferred over LAN because it is encrypted end to end.
    var hosts: [DiscoveredHost] {
        var seen = Set<String>()
        return (tailnet + lan).filter { seen.insert($0.id).inserted }
    }

    var offlineRecents: [(origin: String, name: String)] {
        let online = Set(hosts.map(\.id))
        return recents.filter { !online.contains($0.origin) }
    }
}

struct LauncherView: View {
    @ObservedObject var model: LauncherModel
    let open: (HostAddress) -> Void
    @State private var text = ""
    @State private var invalid = false

    var body: some View {
        VStack(spacing: 0) {
            List {
                Section("Available") {
                    if model.hosts.isEmpty {
                        Text(model.searching ? "Looking for computers…" : "No computers found").foregroundStyle(.secondary)
                    }
                    ForEach(model.hosts) { host in
                        row(host.name, detail: host.source == .tailscale ? "Tailscale" : "Local network", address: host.address)
                    }
                }
                if !model.offlineRecents.isEmpty {
                    Section("Recent") {
                        ForEach(model.offlineRecents, id: \.origin) { recent in
                            if let address = HostAddress(recent.origin) {
                                row(recent.name, detail: address.hostName, address: address)
                                    .contextMenu {
                                        Button("Forget") {
                                            Settings.forget(origin: recent.origin)
                                            model.refresh()
                                        }
                                    }
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                TextField("Address, IP or share link", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(connect)
                    .onChange(of: text) { invalid = false }
                Button("Connect", action: connect).disabled(text.isEmpty)
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }.help("Search again")
            }
            .padding(12)
            if invalid { Text("That address isn’t valid.").foregroundStyle(.red).padding(.bottom, 10) }
        }
        .frame(minWidth: 380, minHeight: 320)
    }

    private func row(_ name: String, detail: String, address: HostAddress) -> some View {
        Button { open(address) } label: {
            HStack {
                Image(systemName: "display")
                VStack(alignment: .leading) {
                    Text(name)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }

    private func connect() {
        guard let address = HostAddress(text) else { invalid = true; return }
        text = ""
        open(address)
    }
}
