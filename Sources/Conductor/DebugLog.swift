import Foundation

/// Appends timestamped lines to ~/Library/Logs/Conductor.log — the unified
/// log redacts NSLog contents as <private>, which makes scripted debugging
/// impossible.
func dlog(_ message: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Conductor.log")
    let stamp = ISO8601DateFormatter.dlogFormatter.string(from: Date())
    let line = "\(stamp) \(message)\n"
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(line.data(using: .utf8)!)
        try? handle.close()
    } else {
        try? line.data(using: .utf8)!.write(to: url)
    }
}

private extension ISO8601DateFormatter {
    static let dlogFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withFullTime, .withFractionalSeconds]
        return formatter
    }()
}
