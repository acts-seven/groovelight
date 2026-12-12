import Foundation

/// One ID3v2 `RVA2` (relative volume adjustment) frame: a gain in dB per channel, with the
/// identification of what it adjusts ("track", "album", ...) and an optional peak per channel.
public struct RVA2Frame: Sendable, Equatable {
    /// One channel of a frame.
    public struct Channel: Sendable, Equatable {
        /// ID3v2 channel type: 0 master, 1 front right, 2 front left, 3 back right, ...
        public var type: UInt8
        /// Volume adjustment in dB (the frame stores it in 1/512 dB steps).
        public var volumeAdjustment: Double
        /// The channel's peak amplitude (0...1), when the frame carries one.
        public var peak: Double?

        public init(type: UInt8 = 0, volumeAdjustment: Double, peak: Double? = nil) {
            self.type = type
            self.volumeAdjustment = volumeAdjustment
            self.peak = peak
        }
    }

    public var identification: String
    public var channels: [Channel]

    public init(identification: String, channels: [Channel]) {
        self.identification = identification
        self.channels = channels
    }

    /// The master channel's gain (or the first channel's): the file's single ReplayGain value.
    public var volumeAdjustment: Double? {
        (channels.first { $0.type == 0 } ?? channels.first)?.volumeAdjustment
    }

    /// Decodes a frame's payload: the identification (terminated by 0), then channel entries of
    /// type (1 byte), volume adjustment (2 bytes), peak bits (1 byte) and peak (that many bytes).
    public init?(data: Data) {
        let bytes = [UInt8](data)
        guard let terminator = bytes.firstIndex(of: 0), terminator > 0 else { return nil }
        identification = String(decoding: bytes[..<terminator], as: UTF8.self)
        var channels: [Channel] = []
        var index = terminator + 1
        while index + 4 <= bytes.count {
            let type = bytes[index]
            let adjustment = Int16(bitPattern: UInt16(bytes[index + 1]) << 8 | UInt16(bytes[index + 2]))
            let peakBits = Int(bytes[index + 3])
            index += 4
            var peak: Double?
            if peakBits > 0 {
                guard index + peakBits <= bytes.count else { break }
                var raw: UInt64 = 0
                for byte in bytes[index..<index + peakBits] { raw = raw << 8 | UInt64(byte) }
                index += peakBits
                peak = Double(raw) / (pow(2, Double(8 * peakBits)) - 1)
            }
            channels.append(Channel(type: type, volumeAdjustment: Double(adjustment) / 512, peak: peak))
        }
        self.channels = channels
    }

    /// The frame's payload, as written into an ID3v2 tag.
    public var data: Data {
        var bytes = Array(identification.utf8) + [0]
        for channel in channels {
            bytes.append(channel.type)
            let adjustment = UInt16(bitPattern: Int16(clamping: Int((channel.volumeAdjustment * 512).rounded())))
            bytes.append(UInt8(adjustment >> 8))
            bytes.append(UInt8(adjustment & 0xFF))
            if let peak = channel.peak {
                // 16 bits of peak is plenty for a 0...1 amplitude.
                let raw = UInt16((min(max(peak, 0), 1) * 65_535).rounded())
                bytes += [2, UInt8(raw >> 8), UInt8(raw & 0xFF)]
            } else {
                bytes.append(0)
            }
        }
        return Data(bytes)
    }
}

/// Reads the `RVA2` frames out of a file's ID3v2 tag (MP3, AIFF and WAV carry one; other formats
/// keep ReplayGain in their own tag, which the metadata API already exposes).
public enum ID3RVA2 {
    /// The RVA2 frames of `url` (empty when it has no readable ID3v2 tag).
    public static func frames(in url: URL) -> [RVA2Frame] {
        guard let tag = id3Tag(in: url) else { return [] }
        return frames(inID3: tag)
    }

    /// The RVA2 frames of an ID3v2 tag's bytes (starting with "ID3").
    static func frames(inID3 tag: Data) -> [RVA2Frame] {
        let bytes = [UInt8](tag)
        guard bytes.count >= 10, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 else { return [] }
        let version = bytes[3]
        guard version == 3 || version == 4 else { return [] }
        let end = min(10 + synchsafe(bytes[6..<10]), bytes.count)
        var index = 10
        if bytes[5] & 0x40 != 0, index + 4 <= end {
            // An extended header sits before the frames.
            let size = version == 4 ? synchsafe(bytes[index..<index + 4]) : Int(bigEndian32(bytes[index..<index + 4]))
            index += version == 4 ? size : 4 + size
        }
        var frames: [RVA2Frame] = []
        while index + 10 <= end {
            // Padding: the rest of the tag is zeros.
            guard bytes[index] != 0 else { break }
            let identifier = String(decoding: bytes[index..<index + 4], as: UTF8.self)
            let size = version == 4 ? synchsafe(bytes[index + 4..<index + 8]) : Int(bigEndian32(bytes[index + 4..<index + 8]))
            index += 10
            guard size > 0, index + size <= end else { break }
            if identifier == "RVA2", let frame = RVA2Frame(data: Data(bytes[index..<index + size])) {
                frames.append(frame)
            }
            index += size
        }
        return frames
    }

    /// The ID3v2 tag of a file: at its start for MP3, in an "ID3 " chunk for AIFF and WAV.
    private static func id3Tag(in url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count == 12 else { return nil }
        if head.starts(with: Data("ID3".utf8)) {
            try? handle.seek(toOffset: 0)
            return readID3(handle)
        }
        let kind = String(decoding: [UInt8](head.prefix(4)), as: UTF8.self)
        guard kind == "FORM" || kind == "RIFF" else { return nil }
        // IFF chunks: id, size (big endian), payload padded to an even size.
        var offset: UInt64 = 12
        while (try? handle.seek(toOffset: offset)) != nil {
            guard let header = try? handle.read(upToCount: 8), header.count == 8 else { return nil }
            let chunk = [UInt8](header)
            let identifier = String(decoding: chunk[0..<4], as: UTF8.self)
            let size = Int(bigEndian32(chunk[4..<8]))
            if identifier == "ID3 " || identifier == "id3 " {
                return try? handle.read(upToCount: size)
            }
            offset += 8 + UInt64(size) + UInt64(size % 2)
        }
        return nil
    }

    private static func readID3(_ handle: FileHandle) -> Data? {
        guard let header = try? handle.read(upToCount: 10), header.count == 10 else { return nil }
        let bytes = [UInt8](header)
        guard bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 else { return nil }
        return try? handle.read(upToCount: 10 + synchsafe(bytes[6..<10]))
    }

    private static func synchsafe(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { ($0 << 7) | Int($1 & 0x7F) }
    }

    private static func bigEndian32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
