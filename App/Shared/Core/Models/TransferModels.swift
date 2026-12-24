// TransferModels.swift - Transfer and reporting models
import Foundation
import BitMatchEngine

// MARK: - Transfer Metadata
struct TransferMetadata: Codable {
    let sourceURL: URL
    let destinationURLs: [URL]
    let startTime: Date
    let endTime: Date?
    let totalFiles: Int
    let totalSize: Int64
    /// Nil for older generic checksum reports that did not record a mode.
    let verificationMode: VerificationMode?
    let cameraSettings: CameraLabelSettings?
    
    var duration: TimeInterval? {
        guard let endTime = endTime else { return nil }
        return endTime.timeIntervalSince(startTime)
    }
}

// MARK: - Transfer Card
struct TransferCard: Identifiable {
    let id = UUID()
    let source: FolderInfo
    let destinations: [FolderInfo]
    let cameraCard: CameraCard?
    let metadata: TransferMetadata?
    let progress: Double
    var state: OperationState
    /// The transfer's id in this device's History, when its report has one.
    var jobID: UUID? = nil

    static let changedMessage = "Keep the card"

    /// The same transfer after the card or a backup was found changed.
    func withheld() -> TransferCard {
        var card = self
        card.state = .completed(OperationCompletionInfo(success: false, message: Self.changedMessage))
        return card
    }

    var cameraName: String {
        return cameraCard?.name ?? "Unknown Camera"
    }
    
    var totalSize: Int64 {
        return source.totalSize
    }
    
    var fileCount: Int {
        return source.fileCount
    }
    
    var timestamp: Date {
        return metadata?.startTime ?? Date()
    }
    
    var verified: Bool {
        switch state {
        case .completed(let info):
            return info.success
        default:
            return false
        }
    }
    
    var sourcePath: String {
        return source.url.path
    }
    
    var destinationPaths: [String] {
        return destinations.map { $0.url.path }
    }
    
    var formattedSize: String {
        return ByteCountPresentation.fileSize(totalSize)
    }
}

// MARK: - Result Outcome

enum AutomaticSourceSelectionPolicy {
    static func shouldSelect(
        automaticSelectionEnabled: Bool,
        hasExistingSource: Bool,
        isReadable: Bool
    ) -> Bool {
        automaticSelectionEnabled && !hasExistingSource && isReadable
    }
}

// MARK: - ResultRow Codable Extension
