// CameraLabelSettings.swift - Decides each backup's destination folder (a safety input).
import Foundation

// MARK: - Camera Label Settings
public struct CameraLabelSettings: Codable, Sendable {
    public var label: String = ""
    public var position: LabelPosition = .prefix
    public var separator: Separator = .underscore
    public var autoNumber: Bool = true
    public var groupByCamera: Bool = false
    public var generateUniqueName: Bool = true
    public var destinationPathComponents: [String]? = nil
    /// Reviewed selection carried by this legacy transfer-settings container.
    /// nil preserves all files and decodes older queued transfers safely.
    public var excludedAppleDoublePaths: [String]? = nil
    /// Skip a card's Finder view files (`.DS_Store`) when the classifier
    /// proves they hold only window and icon layout. On by default; settings
    /// saved before this existed decode as on.
    public var skipFinderViewFiles: Bool = true
    /// True when BitMatch took the label from this card's camera, so the next
    /// card needs its own. Nil when it was typed, and in older transfers.
    public var labelIsAutomatic: Bool? = nil

    /// Copies a CODEX HDE volume instead of refusing it. Never saved and never
    /// set by the app: it has not been tried with a real CODEX drive.
    var copiesHDE: HDECopying? = nil

    // Only the journal owns reservations. Never encode one in a preset or preference.
    var outputReservation: OffloadFolderReservation? = nil

    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    // Set by the device when starting a transfer. Never export or journal it.
    public var offloadBuffering: OffloadBuffering = .ordinary

    // Ephemeral, like the reservation. Never encode callbacks into settings.
    var savePrefix: (@Sendable (String, PartialCheckpoint?, String) throws -> Void)?
    var recoveryFingerprint: String?
    var readPrefix: (@Sendable (String) throws -> (PartialCheckpoint, PinnedDestinationDirectory)?)?
    var reviewSource: (@Sendable (CardSource.SourceEnumeration) throws -> String?)? = nil
    #endif

    private enum CodingKeys: String, CodingKey {
        case label, position, separator, autoNumber, groupByCamera, generateUniqueName
        case destinationPathComponents, excludedAppleDoublePaths, skipFinderViewFiles, labelIsAutomatic
    }

    /// Matches the synthesized decoding for every older key (required stay
    /// required, optionals stay optional); only the new toggle may be absent.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decode(String.self, forKey: .label)
        position = try c.decode(LabelPosition.self, forKey: .position)
        separator = try c.decode(Separator.self, forKey: .separator)
        autoNumber = try c.decode(Bool.self, forKey: .autoNumber)
        groupByCamera = try c.decode(Bool.self, forKey: .groupByCamera)
        generateUniqueName = try c.decode(Bool.self, forKey: .generateUniqueName)
        destinationPathComponents = try c.decodeIfPresent([String].self, forKey: .destinationPathComponents)
        excludedAppleDoublePaths = try c.decodeIfPresent([String].self, forKey: .excludedAppleDoublePaths)
        skipFinderViewFiles = try c.decodeIfPresent(Bool.self, forKey: .skipFinderViewFiles) ?? true
        labelIsAutomatic = try c.decodeIfPresent(Bool.self, forKey: .labelIsAutomatic)
    }

    /// Sanitizes a string for safe use as a folder/file name component.
    /// Prevents path traversal attacks and removes dangerous characters.
    /// Security considerations addressed:
    /// - URL-encoded traversal attempts (including double-encoding)
    /// - Path separators (/, \)
    /// - Traversal components (., ..)
    /// - Control characters (ASCII 0-31 and DEL 0x7F)
    /// - Length limits for filesystem compatibility
    public static func sanitizePathComponent(_ input: String) -> String {
        // Step 1: Loop-decode URL-encoded input to catch double-encoding attacks
        // e.g., %252e%252e → %2e%2e → ..
        var decoded = input
        var iterations = 0
        let maxIterations = 5  // Prevent infinite loops on malformed input
        while let newDecoded = decoded.removingPercentEncoding,
              newDecoded != decoded,
              iterations < maxIterations {
            decoded = newDecoded
            iterations += 1
        }

        // Step 2: Remove control characters (ASCII 0-31 and DEL 0x7F)
        let controlCharsRemoved = String(decoded.unicodeScalars.filter {
            $0.value >= 32 && $0.value != 0x7F
        })

        // Step 3: Replace separators even when a following mark joins them
        // into one Swift Character. Keep the mark and all other scalars intact.
        let separatorsReplaced = String(decoding: controlCharsRemoved.utf8.map {
            $0 == 0x2F || $0 == 0x5C ? 0x5F : $0
        }, as: UTF8.self)

        // Step 4: Split into components, filter out traversal attempts, rejoin
        let validComponents = separatorsReplaced
            .components(separatedBy: "_")
            .filter { component in
                let trimmed = component.trimmingCharacters(in: .whitespacesAndNewlines)
                // Reject empty, ".", and ".." components
                return !trimmed.isEmpty && trimmed != "." && trimmed != ".."
            }

        var result = validComponents.joined(separator: "_")

        // Step 5: Enforce maximum length (200 bytes UTF-8)
        let maxBytes = 200
        if result.utf8.count > maxBytes {
            var endIndex = result.endIndex
            while result[..<endIndex].utf8.count > maxBytes && endIndex > result.startIndex {
                endIndex = result.index(before: endIndex)
            }
            result = String(result[..<endIndex])
        }

        // Step 6: Return fallback if result is empty to prevent parent directory access
        if result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "untitled"
        }

        return result
    }

    public func formattedFolderName(for baseName: String) -> String {
        let rawBase = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBase = rawBase.isEmpty ? "" : Self.sanitizePathComponent(rawBase)
        let trimmedLabel = rawLabel.isEmpty ? "" : Self.sanitizePathComponent(rawLabel)
        
        switch (trimmedLabel.isEmpty, trimmedBase.isEmpty) {
        case (true, _):
            return trimmedBase
        case (false, true):
            return trimmedLabel
        case (false, false):
            let sep = separator.rawValue
            switch position {
            case .prefix:
                return sep.isEmpty ? trimmedLabel + trimmedBase : "\(trimmedLabel)\(sep)\(trimmedBase)"
            case .suffix:
                return sep.isEmpty ? trimmedBase + trimmedLabel : "\(trimmedBase)\(sep)\(trimmedLabel)"
            }
        }
    }
    
    public enum LabelPosition: String, CaseIterable, Codable, Sendable {
        case prefix = "Prefix"
        case suffix = "Suffix"
    }
    
    public enum Separator: String, CaseIterable, Codable, Sendable {
        case underscore = "_"
        case dash = "-"
        case dot = "."
        case space = " "
        
        public var displayName: String {
            switch self {
            case .underscore: return "Underscore (_)"
            case .dash: return "Dash (-)"
            case .dot: return "Dot (.)"
            case .space: return "Space ( )"
            }
        }
    }

    public init(label: String = "", position: LabelPosition = .prefix, separator: Separator = .underscore, autoNumber: Bool = true, groupByCamera: Bool = false, generateUniqueName: Bool = true, destinationPathComponents: [String]? = nil) {
        self.label = label
        self.position = position
        self.separator = separator
        self.autoNumber = autoNumber
        self.groupByCamera = groupByCamera
        self.generateUniqueName = generateUniqueName
        self.destinationPathComponents = destinationPathComponents
    }
}
