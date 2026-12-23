#if os(macOS)
import Foundation
import Testing
@testable import BitMatch

/// The pinned host key lives under "Application Support", so ssh must read a
/// path with a space as one file.
struct SFTPKnownHostsPathTests {
    private func arguments(for path: String) -> [String] {
        SFTPRemoteBackupProvider.fixedArguments(
            knownHostsURL: URL(fileURLWithPath: path), port: 22, username: "archive", portFlag: "-p"
        )
    }

    @Test func aPathWithASpaceIsQuoted() {
        #expect(arguments(for: "/Users/me/Library/Application Support/BitMatch/known_hosts")
            .contains("UserKnownHostsFile=\"/Users/me/Library/Application Support/BitMatch/known_hosts\""))
    }

    /// Asks the system ssh how it reads the option. `-G` prints the settings
    /// and exits without connecting. It joins several files with one space,
    /// so two spaces in the path show whether it was split.
    @Test func sshReadsThePathAsOneFile() throws {
        let path = "/tmp/Application  Support/known_hosts"
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-F", "/dev/null", "-G"] + arguments(for: path) + ["backup.example"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        #expect(text.split(separator: "\n").contains("userknownhostsfile \(path)"))
    }
}
#endif
