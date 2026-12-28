import Foundation

/// Runs the user's own shell command on a snip's file, for uploads and other automation.
nonisolated enum SnipCommand {
    struct Result: Sendable {
        let exitCode: Int32
        let output: String
        let errorOutput: String

        /// The last web link the command printed.
        var link: String? {
            output.matches(of: /https?:\/\/[^\s"'<>]+/).last.map { String($0.output) }
        }
    }

    /// `{file}` becomes the shell-quoted path; a command without it gets the path as its last argument.
    static func commandLine(_ template: String, file: URL) -> String {
        let quoted = "'" + file.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return template.contains("{file}")
            ? template.replacingOccurrences(of: "{file}", with: quoted)
            : template + " " + quoted
    }

    static func run(_ template: String, file: URL) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-lc", commandLine(template, file: file)]
                process.standardInput = FileHandle.nullDevice
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: Result(exitCode: -1, output: "", errorOutput: error.localizedDescription))
                    return
                }
                // Drain both pipes at once so a chatty command can't block on a full one.
                nonisolated(unsafe) var errorData = Data()
                let group = DispatchGroup()
                DispatchQueue.global(qos: .userInitiated).async(group: group) {
                    errorData = err.fileHandleForReading.readDataToEndOfFile()
                }
                let outputData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                continuation.resume(returning: Result(
                    exitCode: process.terminationStatus,
                    output: String(decoding: outputData, as: UTF8.self),
                    errorOutput: String(decoding: errorData, as: UTF8.self)
                ))
            }
        }
    }
}
