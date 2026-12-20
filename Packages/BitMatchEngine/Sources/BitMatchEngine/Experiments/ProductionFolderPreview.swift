#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Foundation

/// A proposed folder below a backup root. Never creates or reserves a directory.
public struct ProductionFolderPreview: Sendable {
    /// The only portable value. A transferred layout never carries a project
    /// name, a card number, a device identity or a path.
    public enum Layout: String, Codable, CaseIterable, Sendable {
        case dayFirst = "production.v1.day-first"
        case unitFirst = "production.v1.unit-first"
    }

    public enum Department: Sendable {
        case camera(String)
        case sound
    }

    enum InvalidField: Error, Equatable {
        case production, day, camera, roll, existingPlan
    }

    struct Destination: Sendable {
        /// The selected root's opaque identity, never its display name.
        let id: UUID
        let plannedRoots: [[String]]
    }

    enum ReviewError: Error, Equatable {
        case missingDestinations
        case changedRetryPath
        case duplicateDestination(UUID)
        case invalidPlan(UUID)
        case collision(destination: UUID, existingIndex: Int)
    }

    let layout: Layout
    public let components: [String]
    var relativePath: String { components.joined(separator: "/") }

    public init(production: String, day: Int, department: Department, roll: String,
         layout: Layout = .dayFirst) throws {
        guard Self.accepts(production) else { throw InvalidField.production }
        guard (1...9999).contains(day) else { throw InvalidField.day }
        let shootingDay = String(format: "DAY_%02d", day)
        let unit: [String]
        switch department {
        case .camera(let camera):
            guard Self.accepts(camera) else { throw InvalidField.camera }
            unit = ["CAMERA", camera]
        case .sound:
            unit = ["SOUND"]
        }
        guard Self.accepts(roll) else { throw InvalidField.roll }
        self.layout = layout
        switch layout {
        case .dayFirst: components = [production, shootingDay] + unit + [roll]
        case .unitFirst: components = [production] + unit + [shootingDay, roll]
        }
    }

    /// Review the same path against each backup. Only project admission
    /// reserves an exact leaf. An ordinary transfer can select a suffix.
    func reviewedProjectComponents(for destinations: [Destination],
                                   retrying reservedComponents: [String]? = nil) throws -> [String] {
        guard !destinations.isEmpty else { throw ReviewError.missingDestinations }
        // Swift String equality considers composed and decomposed Unicode
        // equal. A retry must use the actual component bytes reviewed earlier.
        if let reservedComponents, !components.elementsEqual(reservedComponents, by: {
            $0.utf8.elementsEqual($1.utf8)
        }) { throw ReviewError.changedRetryPath }
        var seen = Set<UUID>()
        for destination in destinations {
            guard seen.insert(destination.id).inserted else {
                throw ReviewError.duplicateDestination(destination.id)
            }
            let index: Int?
            do { index = try firstConflict(in: destination.plannedRoots) }
            catch { throw ReviewError.invalidPlan(destination.id) }
            if let index {
                throw ReviewError.collision(destination: destination.id, existingIndex: index)
            }
        }
        return components
    }

    /// Compare with other planned card roots on *one* destination. Shared parent
    /// folders are fine, but placing one card inside another is not.
    public func firstConflict(in plannedRoots: [[String]]) throws -> Int? {
        let candidate = components.map(Self.key)
        for (index, root) in plannedRoots.enumerated() {
            guard !root.isEmpty, root.allSatisfy(Self.accepts) else { throw InvalidField.existingPlan }
            let other = root.map(Self.key)
            if candidate.starts(with: other) || other.starts(with: candidate) { return index }
        }
        return nil
    }

    private static func key(_ component: String) -> String {
        component.precomposedStringWithCanonicalMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|%∕⁄⧵⧸⧹∶꞉╱╲")
        .union(.controlCharacters).union(.newlines)
    private static let deviceNames = Set(["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]
        + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] })

    // Validate without normalizing the actual name. In particular, never silently
    // truncate a roll or turn an encoded path into a different folder name.
    private static func accepts(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 200,
              CameraLabelSettings.sanitizePathComponent(name).utf8.elementsEqual(name.utf8) else { return false }
        let folded = name.precomposedStringWithCompatibilityMapping
        guard !folded.hasPrefix("."), !folded.hasSuffix("."),
              folded == folded.trimmingCharacters(in: .whitespacesAndNewlines),
              !folded.unicodeScalars.contains(where: {
                  forbidden.contains($0) || $0.properties.isDefaultIgnorableCodePoint
              }) else { return false }
        let stem = folded.prefix { $0 != "." }.trimmingCharacters(in: .whitespaces)
        return !deviceNames.contains(stem.uppercased())
    }
}
#endif
