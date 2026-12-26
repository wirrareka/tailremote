import Foundation

public enum SDP {
    /// Asks for stereo Opus; libwebrtc offers mono playback by default.
    public static func requestingStereo(_ sdp: String) -> String {
        var lines = sdp.components(separatedBy: "\r\n")
        let opus = lines.compactMap { line -> String? in
            guard line.hasPrefix("a=rtpmap:"), line.lowercased().contains(" opus/48000/2") else { return nil }
            return String(line.dropFirst("a=rtpmap:".count).prefix { $0 != " " })
        }
        for i in lines.indices {
            for pt in opus where lines[i].hasPrefix("a=fmtp:\(pt) ") && !lines[i].contains("stereo=") {
                lines[i] += ";stereo=1"
            }
        }
        return lines.joined(separator: "\r\n")
    }
}
