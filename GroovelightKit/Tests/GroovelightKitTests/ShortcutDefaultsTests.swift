import Foundation
import Testing

/// The shortcut table lives in the app's Shortcuts.swift, which this package cannot import, so the test reads the
/// source the app builds (App/Sources/Support/Shortcuts.swift) and checks it: every default shortcut is unique, and
/// none takes a shortcut macOS or a standard menu command already uses.
struct ShortcutDefaultsTests {
    struct Entry {
        var name: String
        var key: String
        var modifiers: Set<String>

        var identifier: String { key + "+" + modifiers.sorted().joined(separator: "+") }
        var displayed: String {
            var text = ""
            if modifiers.contains("control") { text += "⌃" }
            if modifiers.contains("option") { text += "⌥" }
            if modifiers.contains("shift") { text += "⇧" }
            if modifiers.contains("command") { text += "⌘" }
            return text + key
        }
    }

    @Test func everyDefaultShortcutIsUnique() throws {
        let defaults = Self.defaults(in: try Self.source)
        #expect(defaults.count > 25, "Read \(defaults.count) default shortcuts")
        var seen: [String: String] = [:]
        for entry in defaults {
            if let other = seen[entry.identifier] {
                Issue.record("\(entry.name) and \(other) both use \(entry.displayed)")
            }
            seen[entry.identifier] = entry.name
        }
    }

    @Test func noDefaultTakesAMenuShortcut() throws {
        let reserved = Self.reserved(in: try Self.source)
        #expect(!reserved.isEmpty)
        for entry in Self.defaults(in: try Self.source) {
            if let clash = reserved.first(where: { $0.identifier == entry.identifier }) {
                Issue.record("\(entry.name) takes \(clash.name)'s \(entry.displayed)")
            }
        }
    }

    // MARK: - Reading the table

    static var source: String {
        get throws {
            let file = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // GroovelightKitTests
                .deletingLastPathComponent() // Tests
                .deletingLastPathComponent() // GroovelightKit
                .deletingLastPathComponent() // the repository
                .appendingPathComponent("App/Sources/Support/Shortcuts.swift")
            return try String(contentsOf: file, encoding: .utf8)
        }
    }

    static func defaults(in source: String) -> [Entry] {
        matches(#"case \.([A-Za-z]+): KeyboardShortcut\((.*)\)"#, in: source).map { fields in
            Entry(name: fields[0], key: key(in: fields[1]), modifiers: modifiers(in: fields[1]))
        }
    }

    static func reserved(in source: String) -> [Entry] {
        matches(#"reserve\("([^"]*)", (\[[^\]]*\]|\.\w+), "([^"]*)"\)"#, in: source).map { fields in
            let modifiers = matches(#"\.(\w+)"#, in: fields[1]).compactMap { $0.first }
            return Entry(name: fields[2], key: fields[0], modifiers: Set(modifiers.isEmpty ? ["command"] : modifiers))
        }
    }

    static func key(in shortcut: String) -> String {
        let found = matches(#"^(\.\w+|"[^"]*")"#, in: shortcut).first?.first ?? ""
        if found.hasPrefix("\"") { return String(found.dropFirst().dropLast()) }
        return String(found.dropFirst())
    }

    static func modifiers(in shortcut: String) -> Set<String> {
        guard let list = matches(#"modifiers: \[([^\]]*)\]"#, in: shortcut).first?.first else { return ["command"] }
        return Set(matches(#"\.(\w+)"#, in: list).compactMap { $0.first })
    }

    /// The first group of every match of a regular expression, in order.
    static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { match in
            (1..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }
}
