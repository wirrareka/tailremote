import Foundation

/// The origin of a host, plus a passcode when the user pasted a share link containing one.
public struct HostAddress: Equatable, Sendable {
    public let origin: String
    public let passcode: String?

    public static let tailscalePort = 7443
    public static let directPort = 7444

    public var url: URL { URL(string: origin)! }
    public var hostName: String { url.host ?? origin }

    /// Accepts full URLs, share links (`/t/<code>`, `?token=`), and bare names or IP addresses.
    /// Bare IPs and .local names mean Direct Network (HTTP); other names mean Tailscale (HTTPS).
    public init?(_ input: String) {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let hasScheme = raw.contains("://")
        guard var parts = URLComponents(string: hasScheme ? raw : "x://" + raw),
              let host = parts.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty, !host.contains(" ") else { return nil }

        let scheme: String
        if hasScheme {
            guard let s = parts.scheme?.lowercased(), s == "http" || s == "https" else { return nil }
            scheme = s
        } else if let port = parts.port, port == Self.tailscalePort {
            scheme = "https"
        } else {
            let isIP = host.hasPrefix("[") || host.split(separator: ".").allSatisfy { UInt8($0) != nil }
            scheme = isIP || host.hasSuffix(".local") || host == "localhost" || parts.port != nil ? "http" : "https"
        }
        let port = parts.port ?? (hasScheme ? nil : (scheme == "https" ? Self.tailscalePort : Self.directPort))

        var code = parts.queryItems?.first { $0.name == "token" }?.value
        let path = parts.path.split(separator: "/")
        if path.count == 2, path[0].lowercased() == "t" { code = String(path[1]) }
        passcode = code.flatMap { $0.isEmpty ? nil : $0 }

        parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        // The host compares Origin literally, and browsers omit default ports.
        parts.port = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) ? nil : port
        guard let origin = parts.string, URL(string: origin)?.host != nil else { return nil }
        self.origin = origin
    }
}
