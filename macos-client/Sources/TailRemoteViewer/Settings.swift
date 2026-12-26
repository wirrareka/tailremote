import Foundation
import Security
import TailRemoteKit

enum Codec: String, CaseIterable { case auto, H265, H264 }

/// Preferences shared by all viewer windows.
enum Settings {
    private static let store = UserDefaults.standard

    static func registerDefaults() {
        store.register(defaults: ["fps": 60, "audio": true, "codec": "auto", "captureSystemKeys": true])
    }

    static var fps: Int { get { store.integer(forKey: "fps") } set { store.set(newValue, forKey: "fps") } }
    static var audio: Bool { get { store.bool(forKey: "audio") } set { store.set(newValue, forKey: "audio") } }
    static var dataSaver: Bool { get { store.bool(forKey: "dataSaver") } set { store.set(newValue, forKey: "dataSaver") } }
    static var swapControlCommand: Bool { get { store.bool(forKey: "swapCtrlCmd") } set { store.set(newValue, forKey: "swapCtrlCmd") } }
    static var captureSystemKeys: Bool { get { store.bool(forKey: "captureSystemKeys") } set { store.set(newValue, forKey: "captureSystemKeys") } }
    static var codec: Codec {
        get { Codec(rawValue: store.string(forKey: "codec") ?? "") ?? .auto }
        set { store.set(newValue.rawValue, forKey: "codec") }
    }

    /// The chosen audio output, or nil to follow the system. The name is kept for when it is unplugged.
    static var audioOutput: (uid: String, name: String)? {
        get {
            guard let saved = store.stringArray(forKey: "audioOutput"), saved.count == 2 else { return nil }
            return (saved[0], saved[1])
        }
        set { store.set(newValue.map { [$0.uid, $0.name] }, forKey: "audioOutput") }
    }

    /// Moving the pointer to another computer through a screen edge.
    static var edgeEnabled: Bool { get { store.bool(forKey: "edgeEnabled") } set { store.set(newValue, forKey: "edgeEnabled") } }
    static var edgeHost: String? { get { store.string(forKey: "edgeHost") } set { store.set(newValue, forKey: "edgeHost") } }
    static var edgeSide: ScreenSide {
        get { ScreenSide(rawValue: store.string(forKey: "edgeSide") ?? "") ?? .left }
        set { store.set(newValue.rawValue, forKey: "edgeSide") }
    }

    static var clientID: String {
        if let id = store.string(forKey: "clientId") { return id }
        let id = UUID().uuidString
        store.set(id, forKey: "clientId")
        return id
    }

    static func displayID(for origin: String) -> String? { store.dictionary(forKey: "displays")?[origin] as? String }
    static func setDisplayID(_ id: String, for origin: String) {
        store.set((store.dictionary(forKey: "displays") ?? [:]).merging([origin: id]) { $1 }, forKey: "displays")
    }

    /// Previously opened hosts as origin -> display name, most recent first.
    static var recents: [(origin: String, name: String)] {
        (store.array(forKey: "recents") as? [[String]] ?? []).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
    }
    static func remember(origin: String, name: String) {
        saveRecents([(origin, name)] + recents.filter { $0.origin != origin }.prefix(9))
    }
    static func forget(origin: String) {
        saveRecents(recents.filter { $0.origin != origin })
        Passcodes.delete(origin)
    }
    private static func saveRecents(_ list: [(origin: String, name: String)]) {
        store.set(list.map { [$0.origin, $0.name] }, forKey: "recents")
    }
}

/// Direct Network passcodes, kept in the login keychain per host origin.
enum Passcodes {
    private static func query(_ origin: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "TailRemote Viewer", kSecAttrAccount: origin]
    }

    static func load(_ origin: String) -> String? {
        var out: CFTypeRef?
        let q = query(origin).merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ code: String, for origin: String) {
        delete(origin)
        SecItemAdd(query(origin).merging([kSecValueData: Data(code.utf8)]) { $1 } as CFDictionary, nil)
    }

    static func delete(_ origin: String) { SecItemDelete(query(origin) as CFDictionary) }
}
