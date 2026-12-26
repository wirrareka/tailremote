import Foundation
import Network

public struct DiscoveredHost: Identifiable, Equatable, Sendable {
    public enum Source: Sendable { case tailscale, lan }
    public let name: String
    public let address: HostAddress
    public let source: Source
    public var id: String { address.origin }
}

public enum TailscaleDiscovery {
    struct Status: Decodable {
        struct Node: Decodable { let HostName: String?; let DNSName: String; let OS: String?; let Online: Bool? }
        let Peer: [String: Node]?
    }

    static let executables = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/Applications/Tailscale.localized/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ]

    /// Online desktops on the tailnet that answer as a TailRemote host.
    public static func hosts() async -> [DiscoveredHost] {
        guard let data = await statusJSON() else { return [] }
        return await withTaskGroup(of: DiscoveredHost?.self) { group in
            for host in candidates(from: data) { group.addTask { await probe(host) } }
            var found: [DiscoveredHost] = []
            for await host in group { if let host { found.append(host) } }
            return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    static func candidates(from json: Data) -> [DiscoveredHost] {
        guard let status = try? JSONDecoder().decode(Status.self, from: json) else { return [] }
        return (status.Peer ?? [:]).values.compactMap { node in
            guard node.Online == true, ["macOS", "windows", "linux"].contains(node.OS ?? ""),
                  let address = HostAddress("https://\(node.DNSName.trimmingCharacters(in: CharacterSet(charactersIn: "."))):\(HostAddress.tailscalePort)")
            else { return nil }
            let label = address.hostName.split(separator: ".").first.map(String.init) ?? address.hostName
            return DiscoveredHost(name: label, address: address, source: .tailscale)
        }
    }

    private static func probe(_ host: DiscoveredHost) async -> DiscoveredHost? {
        struct Device: Decodable { let service: String?; let name: String? }
        var request = URLRequest(url: host.address.url.appendingPathComponent("api/device"))
        request.timeoutInterval = 2.5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let device = try? JSONDecoder().decode(Device.self, from: data),
              device.service == "tailremote" else { return nil }
        return DiscoveredHost(name: device.name ?? host.name, address: host.address, source: .tailscale)
    }

    private static func statusJSON() async -> Data? {
        guard let path = executables.first(where: FileManager.default.isExecutableFile) else { return nil }
        return await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["status", "--json"]
            // The app bundle's binary only behaves as a CLI when told to.
            process.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let timeout = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeout.cancel()
            return process.terminationStatus == 0 ? data : nil
        }.value
    }
}

/// Watches Bonjour for hosts that advertise `_tailremote._tcp` on the local network.
public final class LANDiscovery {
    private var browser: NWBrowser?

    public init() {}

    public func start(_ onChange: @escaping @MainActor ([DiscoveredHost]) -> Void) {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_tailremote._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            let hosts = results.compactMap { result -> DiscoveredHost? in
                guard case .service(let service, _, _, _) = result.endpoint,
                      case .bonjour(let txt) = result.metadata else { return nil }
                return Self.host(service: service, txt: txt.dictionary)
            }
            Task { @MainActor in onChange(hosts.sorted { $0.name < $1.name }) }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    static func host(service: String, txt: [String: String]) -> DiscoveredHost? {
        let address: HostAddress?
        if let url = txt["url"], !url.isEmpty {
            address = HostAddress(url)
        } else if let host = txt["host"], let port = txt["port"] {
            address = HostAddress("\(txt["scheme"] ?? "http")://\(host):\(port)")
        } else {
            address = nil
        }
        guard let address else { return nil }
        let name = txt["name"].flatMap { $0.isEmpty ? nil : $0 } ?? service
        return DiscoveredHost(name: name, address: address, source: .lan)
    }
}
