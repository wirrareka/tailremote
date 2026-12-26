import Foundation

public struct RemoteDisplay: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// Size in the host's scaled units, comparable to points.
    public let width: Double?
    public let height: Double?
    public let primary: Bool?
    public let isVirtual: Bool?
}

public struct HostStatus: Decodable, Equatable, Sendable {
    public let name: String
    public let platform: String?
    public let displays: [RemoteDisplay]
    public let codecs: [String]?
    public let screenRecording: Bool?
    public let accessibility: Bool?
    /// Accepts motion without a position, which games need.
    public let relativeMouse: Bool?
    /// Can be controlled without streaming its picture; positions then span the whole desktop.
    public let inputOnly: Bool?
    public let desktopPixelWidth: Double?
    public let desktopPixelHeight: Double?

    /// Size in points of the area that positions of an input-only session cover.
    public var controlSize: (width: Double, height: Double) {
        guard let display = display(preferring: nil) else { return (1920, 1080) }
        let pixels = (width: Double(max(1, display.pixelWidth)), height: Double(max(1, display.pixelHeight)))
        let scale = max(1, pixels.width / max(1, display.width ?? pixels.width))
        if inputOnly == true, let w = desktopPixelWidth, let h = desktopPixelHeight, w > 0, h > 0 { return (w / scale, h / scale) }
        return (pixels.width / scale, pixels.height / scale)
    }

    public func display(preferring id: String?) -> RemoteDisplay? {
        displays.first { $0.id == id } ?? displays.first { $0.primary == true } ?? displays.first
    }
}

public struct OfferRequest: Encodable, Sendable {
    public var sdp: String
    public var displayID: String
    public var fps: Int
    public var audio: Bool
    public var showCursor = false
    public var clientId: String
    public var maxBitrateMbps: Int?
    public var codec: String?
    public var preferredCodec: String?
    public var hevcLevel: Int?
    public var switchDirection: Bool?
    public var inputOnly: Bool?
    public var maxWidth: Int?
    public var maxHeight: Int?

    public init(sdp: String, displayID: String, fps: Int, audio: Bool, clientId: String) {
        self.sdp = sdp
        self.displayID = displayID
        self.fps = fps
        self.audio = audio
        self.clientId = clientId
    }
}

public struct OfferAnswer: Decodable, Sendable {
    public let sessionID: String
    public let sdp: String
}

public struct HostError: LocalizedError, Equatable, Sendable {
    public let status: Int
    public let code: String?
    public let message: String
    public let authRequired: Bool
    public var errorDescription: String? { message }
    public var isPermanent: Bool { (400..<500).contains(status) }

    public init(status: Int, code: String?, message: String, authRequired: Bool) {
        self.status = status
        self.code = code
        self.message = message
        self.authRequired = authRequired
    }
}

/// HTTP signaling and control API shared by the macOS, Windows and Linux hosts.
public final class HostClient: Sendable {
    public let address: HostAddress
    private let session: URLSession

    public init(address: HostAddress) {
        self.address = address
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    deinit { session.finishTasksAndInvalidate() }

    public func authenticate(passcode: String) async throws {
        // On success the host sets a session cookie, kept in this client's ephemeral session.
        try await send("POST", "/api/auth", body: ["token": passcode])
    }

    public func status() async throws -> HostStatus {
        try JSONDecoder().decode(HostStatus.self, from: try await send("GET", "/api/status"))
    }

    /// Whether the host answers at all, however it answers.
    public func isAlive(timeout: TimeInterval) async -> Bool {
        do { try await send("GET", "/api/device", timeout: timeout) } catch { return error is HostError }
        return true
    }

    public func offer(_ request: OfferRequest) async throws -> OfferAnswer {
        try JSONDecoder().decode(OfferAnswer.self, from: try await send("POST", "/api/offer", body: request))
    }

    public func endSession(_ id: String) async {
        _ = try? await send("DELETE", "/api/sessions/\(id)", timeout: 3)
    }

    public func switchDisplay(session id: String, to displayID: String) async throws {
        try await send("POST", "/api/sessions/\(id)/display", body: ["displayId": displayID])
    }

    public func clipboardText() async throws -> String {
        struct Reply: Decodable { let text: String? }
        return try JSONDecoder().decode(Reply.self, from: try await send("GET", "/api/clipboard")).text ?? ""
    }

    public func setClipboard(text: String) async throws {
        try await send("POST", "/api/clipboard", body: ["text": text], timeout: 3)
    }

    @discardableResult
    private func send(_ method: String, _ path: String, body: (any Encodable)? = nil, timeout: TimeInterval? = nil) async throws -> Data {
        var request = URLRequest(url: URL(string: address.origin + path)!)
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        // Mutating requests are rejected unless Origin matches the host.
        request.setValue(address.origin, forHTTPHeaderField: "Origin")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct Failure: Decodable { let error: String?; let code: String?; let authRequired: Bool? }
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw HostError(status: status, code: failure?.code, message: failure?.error ?? "HTTP \(status)",
                            authRequired: failure?.authRequired ?? (status == 401))
        }
        return data
    }
}
