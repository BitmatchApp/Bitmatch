# BitMatchEngine

BitMatchEngine copies files to one or more destinations and verifies the results. It is a local Swift 6 package for macOS 15 and iOS or iPadOS 18 and later. You can use it in a commercial app with your own interface.

## Add it to a project

Keep this package directory together, including the C target and resource files. Add it as a local Swift package in Xcode and link the `BitMatchEngine` product to your target. In a Swift package, use `.package(path: "../BitMatchEngine")` with the path adjusted to your checkout. The top of the BitMatch app repository has no package manifest.

```swift
import BitMatchEngine
import Foundation

func copyAndCheck(source: URL, backups: [URL], access: any FileAccess) async throws -> FileOperation {
    let pipeline = TransferPipeline(fileSystem: access, checksum: ChecksumEngine.shared)
    return try await pipeline.performFileOperation(
        sourceURL: source,
        destinationURLs: backups,
        verificationMode: .standard,
        settings: CameraLabelSettings(),
        progressCallback: { _ in },
        onFileResult: nil
    )
}
```

Use `LocalFileAccess()` for folders the process already has permission to use. A sandboxed host must manage access to user-selected locations for the full operation. The [FileAccess protocol](Sources/BitMatchEngine/EngineProtocols.swift) defines the host services.

An operation can return with individual failures. Inspect the results for every destination. Use `TransferCompletion.rows(from:)` and `TransferCompletion.verdict` with the original manifest and actual handoff, report and project outcomes. Reaching the end of progress is insufficient evidence for erasing a card.

## Include the notices

The engine's own code uses the [MIT license](LICENSE). The bundled [xxHash notice](Sources/BitMatchEngine/xxHash-LICENSE.txt) covers the vendored C code. Keep both notices with your distribution. The package copies them into its resource bundle, so you can display the complete texts offline with `EngineLicenseNotices.bitMatch` and `EngineLicenseNotices.xxHash`. Both return optional strings. Check that the texts are present in your final build.

Sparkle belongs to the BitMatch Mac app and is outside this package. The [compatibility test fixtures](Tests/BitMatchEngineTests/Fixtures/EvidenceCompatibility/README.md) retain their own notices and are test resources only.
