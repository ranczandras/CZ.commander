import Foundation

/// A program that has a file open (or works in a folder).
public struct FileUser: Identifiable, Hashable, Sendable {
    public let pid: Int32
    public let name: String
    public let user: String
    public var files: [String]
    public var id: Int32 { pid }
}

/// "Which program uses it?": why a file cannot be deleted or a drive not ejected.
public enum FileUsersEngine {
    /// Programs with something open at or below one of `paths`. Without administrator rights
    /// macOS only shows the user's own programs.
    public static func users(of paths: [String]) throws -> [FileUser] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        // All open files, filtered here: asking lsof for a folder makes it walk the whole tree.
        process.arguments = ["-n", "-P", "-w", "-F", "pcLn"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let wanted = Set(paths.flatMap { path -> [String] in
            guard let real = realpath(path, nil) else { return [path] }
            defer { free(real) }
            return [path, String(cString: real)]
        })
        return parse(String(decoding: data, as: UTF8.self), below: Array(wanted))
    }

    /// `-F` output: one field per line, its first letter says which (p pid, c command, L user, n name).
    static func parse(_ output: String, below paths: [String]) -> [FileUser] {
        var result: [FileUser] = []
        var pid: Int32 = 0, command = "", user = "", files: [String] = []
        func finish() {
            if !files.isEmpty { result.append(FileUser(pid: pid, name: command, user: user, files: files)) }
            files = []
        }
        for line in output.split(separator: "\n") {
            let value = String(line.dropFirst())
            switch line.first {
            case "p": finish(); pid = Int32(value) ?? 0; command = ""; user = ""
            // lsof writes special characters as \x20.
            case "c": command = value.replacingOccurrences(of: "\\x20", with: " ")
            case "L": user = value
            case "n":
                if paths.contains(where: { value == $0 || value.hasPrefix($0 == "/" ? "/" : $0 + "/") }), !files.contains(value) { files.append(value) }
            default: break
            }
        }
        finish()
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
