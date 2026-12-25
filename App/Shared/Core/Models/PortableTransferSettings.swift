import Foundation
import BitMatchEngine

/// A whitelist of reusable choices, separate from stored reports and jobs.
/// Names, paths, permissions, identities and transfer evidence never enter it.
struct PortableTransferSettings: Codable, Equatable, Sendable {
    static let format = "BitMatch transfer settings"
    /// 1: no folder recipes. 2: folder recipes. 3: may carry
    /// `skipFinderViewFiles`, written only when it is off, so a file with
    /// the default still reads in an older BitMatch.
    static let schemaVersion = 3

    /// True when every preference equals either the value an interrupted
    /// import started from or the value it meant to set. This compares
    /// states, not history: a preference changed away and back cannot be
    /// told from one never touched, but the value is then still one the
    /// person approved. Folder recipes are not compared; an import only
    /// ever adds presets.
    func liesBetween(_ from: PortableTransferSettings, and to: PortableTransferSettings) -> Bool {
        func between<T: Equatable>(_ value: T, _ a: T, _ b: T) -> Bool { value == a || value == b }
        return between(verificationMode, from.verificationMode, to.verificationMode)
            && between(generateASCMHL, from.generateASCMHL, to.generateASCMHL)
            && between(ignoreAppleDouble, from.ignoreAppleDouble, to.ignoreAppleDouble)
            && between(skipFinderViewFiles, from.skipFinderViewFiles, to.skipFinderViewFiles)
            && between(reports, from.reports, to.reports)
            && between(naming, from.naming, to.naming)
    }
    static let maximumBytes = 16 * 1_024

    let verificationMode: VerificationMode
    let generateASCMHL: Bool
    let ignoreAppleDouble: Bool
    /// Absent in a file means on, the default.
    let skipFinderViewFiles: Bool
    let reports: Reports
    let naming: Naming
    /// Recipe layers only. Preset names, IDs and project metadata stay local.
    let folderRecipes: [Recipe]?

    struct Recipe: Codable, Equatable, Sendable {
        struct Layer: Codable, Equatable, Sendable {
            let kind: FolderLayerKind
            let isEnabled: Bool

            private enum CodingKeys: String, CodingKey, CaseIterable { case kind, isEnabled }

            init(kind: FolderLayerKind, isEnabled: Bool) {
                self.kind = kind
                self.isEnabled = isEnabled
            }

            init(from decoder: Decoder) throws {
                try rejectUnknownSettingsKeys(decoder, allowed: CodingKeys.allCases.map(\.rawValue))
                let values = try decoder.container(keyedBy: CodingKeys.self)
                kind = try values.decode(FolderLayerKind.self, forKey: .kind)
                isEnabled = try values.decode(Bool.self, forKey: .isEnabled)
            }
        }

        let layers: [Layer]

        var isValid: Bool {
            !layers.isEmpty && layers.count <= FolderLayerKind.allCases.count
                && Set(layers.map(\.kind)).count == layers.count
        }

        init(layers: [Layer]) { self.layers = layers }

        private enum CodingKeys: String, CodingKey, CaseIterable { case layers }

        init(from decoder: Decoder) throws {
            try rejectUnknownSettingsKeys(decoder, allowed: CodingKeys.allCases.map(\.rawValue))
            let values = try decoder.container(keyedBy: CodingKeys.self)
            layers = try values.decode([Layer].self, forKey: .layers)
            guard isValid else { throw TransferSettingsImportError.invalidFile }
        }
    }

    struct Reports: Codable, Equatable, Sendable {
        let makeReport: Bool
        let includeThumbnails: Bool
        init(makeReport: Bool, includeThumbnails: Bool) {
            self.makeReport = makeReport
            self.includeThumbnails = includeThumbnails
        }
        private enum CodingKeys: String, CodingKey, CaseIterable { case makeReport, includeThumbnails }
        init(from decoder: Decoder) throws {
            try rejectUnknownSettingsKeys(decoder, allowed: CodingKeys.allCases.map(\.rawValue))
            let values = try decoder.container(keyedBy: CodingKeys.self)
            makeReport = try values.decode(Bool.self, forKey: .makeReport)
            includeThumbnails = try values.decode(Bool.self, forKey: .includeThumbnails)
        }
    }

    struct Naming: Codable, Equatable, Sendable {
        let position: CameraLabelSettings.LabelPosition
        let separator: CameraLabelSettings.Separator
        let autoNumber: Bool
        let groupByCamera: Bool
        var folderNameStyle: FolderNameStyle { .init(position: position, groupByCamera: groupByCamera) }
        init(position: CameraLabelSettings.LabelPosition, separator: CameraLabelSettings.Separator,
             autoNumber: Bool, groupByCamera: Bool) {
            self.position = position
            self.separator = separator
            self.autoNumber = autoNumber
            self.groupByCamera = groupByCamera
        }
        private enum CodingKeys: String, CodingKey, CaseIterable { case position, separator, autoNumber, groupByCamera }
        init(from decoder: Decoder) throws {
            try rejectUnknownSettingsKeys(decoder, allowed: CodingKeys.allCases.map(\.rawValue))
            let values = try decoder.container(keyedBy: CodingKeys.self)
            position = try values.decode(CameraLabelSettings.LabelPosition.self, forKey: .position)
            separator = try values.decode(CameraLabelSettings.Separator.self, forKey: .separator)
            autoNumber = try values.decode(Bool.self, forKey: .autoNumber)
            groupByCamera = try values.decode(Bool.self, forKey: .groupByCamera)
        }
    }

    init(verificationMode: VerificationMode, generateASCMHL: Bool, ignoreAppleDouble: Bool,
         reports: Reports, naming: Naming, folderRecipes: [Recipe]? = nil, skipFinderViewFiles: Bool = true) {
        self.verificationMode = verificationMode
        self.generateASCMHL = generateASCMHL
        self.ignoreAppleDouble = ignoreAppleDouble
        self.skipFinderViewFiles = skipFinderViewFiles
        self.reports = reports
        self.naming = naming
        self.folderRecipes = folderRecipes
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case format, schemaVersion, verificationMode, generateASCMHL, ignoreAppleDouble, skipFinderViewFiles
        case reports, naming, folderRecipes
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(String.self, forKey: .format) == Self.format else {
            throw TransferSettingsImportError.invalidFile
        }
        let version = try values.decode(Int.self, forKey: .schemaVersion)
        guard (1...Self.schemaVersion).contains(version) else {
            throw TransferSettingsImportError.unsupportedVersion
        }
        try rejectUnknownSettingsKeys(decoder, allowed: CodingKeys.allCases.map(\.rawValue))
        if version == 1, values.contains(.folderRecipes) { throw TransferSettingsImportError.invalidFile }
        if version < 3, values.contains(.skipFinderViewFiles) { throw TransferSettingsImportError.invalidFile }
        verificationMode = try values.decode(VerificationMode.self, forKey: .verificationMode)
        generateASCMHL = try values.decode(Bool.self, forKey: .generateASCMHL)
        ignoreAppleDouble = try values.decode(Bool.self, forKey: .ignoreAppleDouble)
        skipFinderViewFiles = try values.decodeIfPresent(Bool.self, forKey: .skipFinderViewFiles) ?? true
        reports = try values.decode(Reports.self, forKey: .reports)
        naming = try values.decode(Naming.self, forKey: .naming)
        switch version {
        case 1:
            folderRecipes = nil
        case 2:
            let recipes = try values.decode([Recipe].self, forKey: .folderRecipes)
            guard recipes.count <= 32 else { throw TransferSettingsImportError.invalidFile }
            folderRecipes = recipes
        default:
            let recipes = try values.decodeIfPresent([Recipe].self, forKey: .folderRecipes)
            guard (recipes?.count ?? 0) <= 32 else { throw TransferSettingsImportError.invalidFile }
            folderRecipes = recipes
        }
    }

    /// The oldest version that can carry this file, so a file another
    /// BitMatch can read is never stamped newer than it must be.
    private var encodedSchemaVersion: Int {
        if !skipFinderViewFiles { return Self.schemaVersion }
        return folderRecipes == nil ? 1 : 2
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(Self.format, forKey: .format)
        try values.encode(encodedSchemaVersion, forKey: .schemaVersion)
        try values.encode(verificationMode, forKey: .verificationMode)
        try values.encode(generateASCMHL, forKey: .generateASCMHL)
        try values.encode(ignoreAppleDouble, forKey: .ignoreAppleDouble)
        if !skipFinderViewFiles { try values.encode(skipFinderViewFiles, forKey: .skipFinderViewFiles) }
        try values.encode(reports, forKey: .reports)
        try values.encode(naming, forKey: .naming)
        try values.encodeIfPresent(folderRecipes, forKey: .folderRecipes)
    }

    func encoded() throws -> Data {
        if let folderRecipes {
            guard folderRecipes.count <= 32 else { throw TransferSettingsImportError.tooManyRecipes }
            guard folderRecipes.allSatisfy(\.isValid) else { throw TransferSettingsImportError.invalidRecipe }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw TransferSettingsImportError.tooLarge }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw TransferSettingsImportError.tooLarge }
        do { return try JSONDecoder().decode(Self.self, from: data) }
        catch let error as TransferSettingsImportError { throw error }
        catch { throw TransferSettingsImportError.invalidFile }
    }

    struct Change: Identifiable, Equatable, Sendable {
        let title: String
        let before: String
        let after: String
        var id: String { title }
    }

    func changes(from current: Self) -> [Change] {
        var result: [Change] = []
        func add(_ title: String, _ before: String, _ after: String) {
            if before != after { result.append(Change(title: title, before: before, after: after)) }
        }
        func onOff(_ value: Bool) -> String { value ? "On" : "Off" }
        add("Verification", current.verificationMode.rawValue, verificationMode.rawValue)
        add("ASC MHL handoff record", onOff(current.generateASCMHL), onOff(generateASCMHL))
        add(SettingsText.companionFiles, onOff(current.ignoreAppleDouble), onOff(ignoreAppleDouble))
        add(SettingsText.finderFiles, onOff(current.skipFinderViewFiles), onOff(skipFinderViewFiles))
        add("Reports", onOff(current.reports.makeReport), onOff(reports.makeReport))
        add("Clip pictures in PDFs", onOff(current.reports.includeThumbnails), onOff(reports.includeThumbnails))
        let style = current.naming.folderNameStyle, newStyle = naming.folderNameStyle
        // Only the saved order changes while each label keeps its own folder.
        // It has no effect now, but Apply still writes it.
        let namesOrder = style == .ownFolder && newStyle == .ownFolder && current.naming.position != naming.position
        func folderName(_ naming: Naming) -> String {
            let style = naming.folderNameStyle
            guard namesOrder else { return style.title }
            return "\(style.title) (saved order: \(naming.position == .prefix ? "label first" : "label last"))"
        }
        add(SettingsText.folderName, folderName(current.naming), folderName(naming))
        add(SettingsText.joinWith, current.naming.separator.displayName, naming.separator.displayName)
        let additions = newRecipes(to: current).count
        if additions > 0 {
            let existing = current.folderRecipes?.count ?? 0
            add(SettingsText.folderPresets, "\(existing) saved", "\(existing + additions) saved")
        }
        return result
    }

    /// The folder presets that an import really adds.
    func newRecipes(to current: Self) -> [Recipe] {
        let existing = current.folderRecipes ?? []
        return (folderRecipes ?? []).reduce(into: []) { result, recipe in
            if !existing.contains(recipe) && !result.contains(recipe) { result.append(recipe) }
        }
    }
}

enum TransferSettingsImportError: LocalizedError, Equatable {
    case invalidFile, unsupportedVersion, tooLarge, busy, settingsChanged, tooManyRecipes, invalidRecipe, presetsUnreadable
    var errorDescription: String? {
        switch self {
        case .invalidFile: "Choose a transfer settings JSON file exported by BitMatch."
        case .unsupportedVersion: "This settings file needs a different version of BitMatch."
        case .tooLarge: "This file is too large to be a transfer settings file."
        case .busy: "Finish current or queued work before importing settings."
        case .settingsChanged: "Settings changed while this preview was open. Import the file again to review the changes."
        case .tooManyRecipes: "This settings file supports up to 32 saved folder presets."
        case .invalidRecipe: "A saved folder preset has unsupported or duplicate layers."
        case .presetsUnreadable: SettingsText.presetsUnreadable
        }
    }
}

private struct SettingsCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private func rejectUnknownSettingsKeys(_ decoder: Decoder, allowed: [String]) throws {
    let values = try decoder.container(keyedBy: SettingsCodingKey.self)
    guard Set(values.allKeys.map(\.stringValue)).isSubset(of: Set(allowed)) else {
        throw TransferSettingsImportError.invalidFile
    }
}
