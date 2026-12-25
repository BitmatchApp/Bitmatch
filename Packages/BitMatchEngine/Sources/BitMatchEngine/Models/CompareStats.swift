// CompareStats.swift - What a folder comparison found.
import Foundation

public struct CompareStats: Equatable, Sendable {
    public let onlyInLeftCount: Int
    public let onlyInRightCount: Int
    public let commonCount: Int
    public let mismatchedCount: Int
    /// Relative paths behind the counts, sorted for stable display and export.
    /// Retained so a reported difference (e.g. one destination-only item from a
    /// camera-card offload) names the file instead of ending at a count.
    public let onlyInLeftPaths: [String]
    /// Files behind `commonCount`. In Quick mode these are only the same size.
    public let matchingPaths: [String]
    public let onlyInRightPaths: [String]
    public let mismatchedPaths: [String]
    /// Links, pipes and other entries that are not regular files, on either
    /// side. Their contents are never read, so they can never count as a
    /// match.
    public let notComparedPaths: [String]
    /// Hidden macOS files and BitMatch's own checksum records that only one
    /// folder has. Not a difference, but never left unsaid.
    public let hiddenOnlyInLeftPaths: [String]
    public let hiddenOnlyInRightPaths: [String]
    /// macOS's own `._` files that both folders have with different contents.
    public let hiddenDifferPaths: [String]
    /// Files both folders have, where at least one copy could not be read.
    public let unreadablePaths: [String]

    public init(
        onlyInLeftCount: Int,
        onlyInRightCount: Int,
        commonCount: Int,
        mismatchedCount: Int,
        onlyInLeftPaths: [String] = [],
        onlyInRightPaths: [String] = [],
        mismatchedPaths: [String] = [],
        notComparedPaths: [String] = [],
        matchingPaths: [String] = [],
        hiddenOnlyInLeftPaths: [String] = [],
        hiddenOnlyInRightPaths: [String] = [],
        hiddenDifferPaths: [String] = [],
        unreadablePaths: [String] = []
    ) {
        self.onlyInLeftCount = onlyInLeftCount
        self.onlyInRightCount = onlyInRightCount
        self.commonCount = commonCount
        self.mismatchedCount = mismatchedCount
        self.onlyInLeftPaths = onlyInLeftPaths
        self.onlyInRightPaths = onlyInRightPaths
        self.mismatchedPaths = mismatchedPaths
        self.notComparedPaths = notComparedPaths
        self.matchingPaths = matchingPaths
        self.hiddenOnlyInLeftPaths = hiddenOnlyInLeftPaths
        self.hiddenOnlyInRightPaths = hiddenOnlyInRightPaths
        self.hiddenDifferPaths = hiddenDifferPaths
        self.unreadablePaths = unreadablePaths
    }

    /// True only when both folders contain the same files with matching content,
    /// apart from the `hidden` ones.
    public var isClean: Bool {
        onlyInLeftCount == 0 && onlyInRightCount == 0 && mismatchedCount == 0 && notComparedPaths.isEmpty
            && unreadablePaths.isEmpty
    }

    /// True when the folders show no difference but no file was compared
    /// either: two empty folders are not evidence of a match.
    public var comparedNothing: Bool { isClean && commonCount == 0 }
}
