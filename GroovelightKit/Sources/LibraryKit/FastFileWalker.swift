import Foundation

#if os(macOS)

/// Fast recursive directory walk built on getattrlistbulk: one syscall per directory chunk returns each entry's
/// name, type, size and modification date, instead of a separate stat for every file. On a slow USB drive this is
/// the difference between a first scan that takes tens of minutes and one that takes a few.
public enum FastFileWalker {
    public struct Entry: Sendable {
        public var url: URL
        public var size: Int64
        public var modifiedAt: Date
        public var isDirectory: Bool
    }

    /// fsobj_type_t values from sys/stat.h.
    private static let directoryType: UInt32 = 2 // VDIR
    private static let regularType: UInt32 = 1 // VREG

    /// Every non-hidden entry under `root`, descending into directories but not into packages or symlinks.
    /// `progress` is called every 500 files with the running count, for a scan that shows movement on slow drives.
    public static func walk(_ root: URL, extensions: Set<String>? = nil,
                            progress: (@Sendable (Int) -> Void)? = nil) -> [Entry] {
        var entries: [Entry] = []
        let bufferSize = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }

        let wantsName = attrgroup_t(UInt32(bitPattern: ATTR_CMN_NAME))
        let wantsType = attrgroup_t(UInt32(bitPattern: ATTR_CMN_OBJTYPE))
        let wantsTime = attrgroup_t(UInt32(bitPattern: ATTR_CMN_MODTIME))
        let wantsSize = attrgroup_t(UInt32(bitPattern: ATTR_FILE_DATALENGTH))
        let wantsReturned = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)

        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = wantsReturned | wantsName | wantsType | wantsTime
        list.fileattr = wantsSize

        var stack: [URL] = [root]
        while let directory = stack.popLast() {
            let flags = Int32(bitPattern: UInt32(bitPattern: O_RDONLY) | UInt32(bitPattern: O_DIRECTORY) | UInt32(bitPattern: O_CLOEXEC))
            let fd = open(directory.path, flags)
            guard fd >= 0 else { continue }
            defer { close(fd) }

            while true {
                let count = getattrlistbulk(fd, &list, buffer, bufferSize, 0)
                guard count > 0 else { break }
                var offset = 0
                for _ in 0..<count {
                    let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                    guard length >= 4 else { break }
                    var cursor = offset + 4
                    let recordEnd = offset + length
                    // Wire order, verified against the kernel: returned-attrs first, then name, object type,
                    // modification time, and last the file attributes (the size).
                    let returned = buffer.loadUnaligned(fromByteOffset: cursor, as: attribute_set_t.self)
                    cursor += MemoryLayout<attribute_set_t>.size
                    let reference = buffer.loadUnaligned(fromByteOffset: cursor, as: attrreference_t.self)
                    let nameStart = cursor + Int(reference.attr_dataoffset)
                    let name = String(cString: (buffer + nameStart).assumingMemoryBound(to: CChar.self))
                    cursor += MemoryLayout<attrreference_t>.size
                    let type = buffer.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                    cursor += MemoryLayout<UInt32>.size
                    let clock = buffer.loadUnaligned(fromByteOffset: cursor, as: timespec.self)
                    let modified = Date(timeIntervalSince1970: TimeInterval(clock.tv_sec))
                    cursor += MemoryLayout<timespec>.size
                    var size: Int64 = 0
                    if returned.fileattr & wantsSize != 0 {
                        size = Int64(buffer.loadUnaligned(fromByteOffset: cursor, as: off_t.self))
                        cursor += MemoryLayout<off_t>.size
                    }
                    offset = recordEnd
                    guard !name.hasPrefix(".") else { continue }
                    if type == Self.directoryType {
                        let url = directory.appendingPathComponent(name, isDirectory: true)
                        if !isPackage(url) { stack.append(url) }
                    } else if type == Self.regularType {
                        let url = directory.appendingPathComponent(name)
                        if let extensions, !extensions.contains(url.pathExtension.lowercased()) { continue }
                        entries.append(Entry(url: url, size: size, modifiedAt: modified, isDirectory: false))
                        if let progress, entries.count % 500 == 0 { progress(entries.count) }
                    }
                }
            }
        }
        return entries
    }

    private static func isPackage(_ url: URL) -> Bool {
        // Packages almost always carry an extension (.app, .musiclibrary, .plugin): skip the stat for plain folders,
        // which on a slow drive is one extra round trip per directory.
        guard !url.pathExtension.isEmpty else { return false }
        return (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
    }
}

#endif