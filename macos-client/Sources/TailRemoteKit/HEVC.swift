import Foundation

/// Splits Annex B HEVC access units and converts them to the length-prefixed form VideoToolbox needs.
public enum HEVC {
    public struct AccessUnit: Equatable {
        public var vps: Data?
        public var sps: Data?
        public var pps: Data?
        public var isKeyframe = false
        /// Slices and SEI, each prefixed by a 4-byte big-endian length.
        public var payload = Data()

        public var parameterSets: [Data]? {
            guard let vps, let sps, let pps else { return nil }
            return [vps, sps, pps]
        }
    }

    public static func parse(_ data: Data) -> AccessUnit {
        var unit = AccessUnit()
        unit.payload.reserveCapacity(data.count + 16)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            forEachNAL(raw) { nal in
                guard nal.count > 2 else { return }
                let type = (nal[nal.startIndex] >> 1) & 0x3F
                switch type {
                case 32: unit.vps = Data(nal)
                case 33: unit.sps = Data(nal)
                case 34: unit.pps = Data(nal)
                case 35: break // Access unit delimiter
                default:
                    if (16...21).contains(type) { unit.isKeyframe = true }
                    Swift.withUnsafeBytes(of: UInt32(nal.count).bigEndian) { unit.payload.append(contentsOf: $0) }
                    unit.payload.append(contentsOf: nal)
                }
            }
        }
        return unit
    }

    private static func forEachNAL(_ b: UnsafeRawBufferPointer, _ body: (Slice<UnsafeRawBufferPointer>) -> Void) {
        let n = b.count
        var start: Int?
        var i = 0
        while i + 2 < n {
            // A byte above 1 cannot be part of a start code ending here, so skip three at a time.
            if b[i + 2] > 1 { i += 3; continue }
            guard b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 else { i += 1; continue }
            if let start { body(b[start..<trimZeros(b, start, i)]) }
            start = i + 3
            i += 3
        }
        if let start, start < n { body(b[start..<n]) }
    }

    private static func trimZeros(_ b: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Int {
        var e = end
        while e > start, b[e - 1] == 0 { e -= 1 }
        return e
    }
}
