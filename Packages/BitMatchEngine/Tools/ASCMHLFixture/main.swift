import Foundation
import CryptoKit
import BitMatchEngine

/// A disposable interoperability sample for Scripts/ascmhl/validate_reference.sh.
@main
struct Main {
    static func main() async throws {
        #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--nested-transfer" {
            try await directTransfer(to: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true), nested: true)
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--inspect-handoff" {
            let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            do {
                let report = try ASCMHLGenerator.inspectHandoff(at: root)
                print(String(decoding: try JSONSerialization.data(withJSONObject: report), as: UTF8.self))
            } catch {
                // An invalid or interrupted handoff is an ordinary rejection.
                FileHandle.standardError.write(Data("Could not validate handoff metadata.\n".utf8))
                exit(1)
            }
            return
        }
        #endif
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--transfer" {
            try await directTransfer(to: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
            return
        }
        guard CommandLine.arguments.count == 2, !CommandLine.arguments[1].hasPrefix("--") else {
            throw NSError(domain: "ASCMHLFixture", code: 64,
                          userInfo: [NSLocalizedDescriptionKey: "Pass a new fixture directory."])
        }
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        guard !FileManager.default.fileExists(atPath: root.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Camera A"), withIntermediateDirectories: true)
        let data = Data("BitMatch interoperability test\n".utf8)
        let path = "Camera A/clip & café.txt"
        try data.write(to: root.appendingPathComponent(path), options: .withoutOverwriting)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let url = try ASCMHLGenerator.generateInitialHistory(
            destinationURL: root,
            files: [.init(relativePath: path, size: Int64(data.count), expectedSHA256: sha)],
            startTime: Date(), toolVersion: "compatibility-fixture")
        print(url.path)
    }

    /// Exercise the real publication marker alongside the ASC history. Run
    /// only in a *new* directory on a disposable image, never a real card.
    private static func directTransfer(to destination: URL, nested: Bool = false) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let source = fm.temporaryDirectory.appendingPathComponent("BMFixture-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: source) }
        try Data("Frame 1\n".utf8).write(to: source.appendingPathComponent("clip.bin"), options: .withoutOverwriting)
        if nested {
            let folder = source.appendingPathComponent("Day 1/Camera A")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("Second angle\n".utf8).write(to: folder.appendingPathComponent("clip & café.bin"),
                                                 options: .withoutOverwriting)
        }
        let settings = CameraLabelSettings()
        let operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: source, destinationURLs: [destination], verificationMode: .standard,
                                  settings: settings, progressCallback: { _ in }, onFileResult: nil)
        let plan = TransferCompletion.ascmhlPlan(results: operation.results, sourceFiles: operation.sourceManifest,
                                                destinations: [destination], source: source, settings: settings)
        guard plan.issues.isEmpty, plan.jobs.count == 1, let job = plan.jobs.first else {
            throw CocoaError(.fileWriteUnknown)
        }
        let issues = try TransferCompletion.writeASCMHL(plan.jobs, planIssues: plan.issues, startTime: operation.startTime,
            source: source, toolVersion: "compatibility-fixture", progress: { _ in })
        guard issues.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        // Only the test harness receives these exact, parser-confirmed
        // companions. Never add a blanket ignore rule to the production MHL.
        let companions = try AppleDoubleSelection.review(source: job.root)
        let report = try JSONSerialization.data(withJSONObject: ["root": job.root.path, "companions": companions])
        print(String(decoding: report, as: UTF8.self))
    }
}
