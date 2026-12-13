import Foundation
import LibraryKit

@main
struct GridPilot {
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "batch" {
            guard let batch = LibraryBatch(arguments: Array(args.dropFirst())) else {
                FileHandle.standardError.write(Data("Usage: nu-grid-pilot batch LIBRARY.sqlite (--plan | --limit N | --all) [--workers 1...6]\n".utf8))
                exit(64)
            }
            do {
                let failed = try await Task.detached(priority: .utility) { try await batch.run() }.value
                if failed > 0 { exit(1) }
            } catch {
                FileHandle.standardError.write(Data("Batch stopped. \(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        guard (1...3).contains(args.count),
              args.dropFirst().allSatisfy({ Double($0)?.isFinite == true }),
              (args.count < 2 || Double(args[1])! >= 0),
              (args.count < 3 || Double(args[2])! > Double(args[1])!) else {
            FileHandle.standardError.write(Data("Usage: nu-grid-pilot FILE [start [end]]\n".utf8))
            exit(64)
        }
        let result = try TempoAnalyzer.analyzeDetailed(url: URL(fileURLWithPath: args[0]),
                                                        start: args.count > 1 ? Double(args[1]) : nil,
                                                        end: args.count > 2 ? Double(args[2]) : nil)
        FileHandle.standardOutput.write(try JSONEncoder().encode(result))
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
