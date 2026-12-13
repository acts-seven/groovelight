import Foundation

/// One track entry from a Music / iTunes \`Library.xml\` export.
public struct AppleMusicXMLTrack: Sendable, Equatable {
    /// The raw \`Location\` value: a \`file://\` URL, percent-encoded.
    public var location: String?
    public var name: String?
    public var artist: String?
    public var album: String?
    public var size: Int64?
    public var persistentID: String?
    /// Length in seconds (the XML's "Total Time" is milliseconds).
    public var duration: Double?
    public var favorited: Bool

    public init(location: String? = nil, name: String? = nil, artist: String? = nil, album: String? = nil,
                size: Int64? = nil, persistentID: String? = nil, duration: Double? = nil, favorited: Bool = false) {
        self.location = location
        self.name = name
        self.artist = artist
        self.album = album
        self.size = size
        self.persistentID = persistentID
        self.duration = duration
        self.favorited = favorited
    }

    /// The file path the \`Location\` URL points at, percent-decoded.
    public var filePath: String? { location.map(AppleMusicXML.filePath(from:)) }
}

public enum AppleMusicXMLError: Error, LocalizedError, Equatable {
    case cannotOpen(String)
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .cannotOpen(let name): return "Could not open \(name)."
        case .malformed(let reason): return "The XML is not a readable library export: \(reason)"
        }
    }
}

/// Reads Music / iTunes \`Library.xml\` exports.
///
/// The XML's file URLs point at where the music used to live, so they are only a hint: match the
/// returned tracks to the local library by file name and size (see \`TrackMatcher\`).
/// Parsing streams the document; a favourites-only pass never keeps the 80,000-track table in memory.
public enum AppleMusicXML {
    /// Every track in the export.
    public static func tracks(from url: URL) throws -> [AppleMusicXMLTrack] {
        try parse(url, favoritesOnly: false)
    }

    /// Music writes Favorited. Older iTunes exports use Loved instead.
    public static func favorites(from url: URL) throws -> [AppleMusicXMLTrack] {
        try parse(url, favoritesOnly: true)
    }

    private static func parse(_ url: URL, favoritesOnly: Bool) throws -> [AppleMusicXMLTrack] {
        guard let parser = XMLParser(contentsOf: url) else { throw AppleMusicXMLError.cannotOpen(url.lastPathComponent) }
        let delegate = LibraryXMLDelegate(favoritesOnly: favoritesOnly)
        parser.delegate = delegate
        guard parser.parse() else {
            throw AppleMusicXMLError.malformed(delegate.error?.localizedDescription ?? "unknown parse error")
        }
        return delegate.tracks
    }

    /// Turns a \`Location\` URL into a POSIX path, decoding percent escapes byte-wise.
    public static func filePath(from location: String) -> String {
        var text = location
        if text.hasPrefix("file://localhost/") {
            text = String(text.dropFirst("file://localhost".count))
        } else if text.hasPrefix("file:///") {
            text = String(text.dropFirst("file://".count))
        }
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 55
            case 97...102: return byte - 87
            default: return nil
            }
        }
        while index < bytes.count {
            if bytes[index] == 0x25, index + 2 < bytes.count,
               let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) {
                out.append(high << 4 | low)
                index += 3
            } else {
                out.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Streams the plist. A track is a \`<dict>\` directly inside the \`Tracks\` dictionary's own \`<dict>\`;
/// playlist entries later in the file are dicts too, so depth — not the element name — decides what is a track.
private final class LibraryXMLDelegate: NSObject, XMLParserDelegate {
    var tracks: [AppleMusicXMLTrack] { collected }
    var error: Error?

    private var collected: [AppleMusicXMLTrack] = []
    private var current: AppleMusicXMLTrack?
    private var hasModernFlag = false
    private var currentKey: String?
    private var text = ""
    /// Depth of the \`<dict>\` that holds the track entries (the one after \`<key>Tracks</key>\`).
    private var tracksDictDepth = 0
    private var isInTracks = false
    private var expectsTracksDict = false
    private var depth = 0
    private let favoritesOnly: Bool

    init(favoritesOnly: Bool) {
        self.favoritesOnly = favoritesOnly
        super.init()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        if elementName == "dict" {
            depth += 1
            if expectsTracksDict, depth == 2 {
                expectsTracksDict = false
                isInTracks = true
                tracksDictDepth = depth
            } else if isInTracks, depth == tracksDictDepth + 1 {
                current = AppleMusicXMLTrack()
                hasModernFlag = false
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        // Reset at each element start and read at its end, so this is exactly that element's text.
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let value = text
        text = ""
        switch elementName {
        case "key":
            currentKey = value
            expectsTracksDict = value == "Tracks" && depth == 1
        case "string":
            apply(value)
        case "integer":
            if currentKey == "Size" {
                apply(Int64(value))
            } else if currentKey == "Total Time", let milliseconds = Int64(value) {
                apply(Double(milliseconds) / 1000)
            }
        case "true", "false":
            guard current != nil, depth == tracksDictDepth + 1 else { return }
            if currentKey == "Favorited" {
                hasModernFlag = true
                current?.favorited = elementName == "true"
            } else if currentKey == "Loved", !hasModernFlag {
                current?.favorited = elementName == "true"
            }
        case "dict":
            if let track = current, depth == tracksDictDepth + 1 {
                if !favoritesOnly || track.favorited { collected.append(track) }
                current = nil
            }
            if depth == tracksDictDepth { isInTracks = false }
            depth -= 1
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        error = parseError
    }

    private func apply<T>(_ value: T) {
        guard var track = current, depth == tracksDictDepth + 1 else { return }
        switch value {
        case let string as String:
            switch currentKey {
            case "Location": track.location = string
            case "Name": track.name = string
            case "Artist": track.artist = string
            case "Album": track.album = string
            case "Persistent ID": track.persistentID = string
            default: break
            }
        case let size as Int64:
            track.size = size
        case let seconds as Double:
            track.duration = seconds
        default:
            break
        }
        current = track
    }
}
