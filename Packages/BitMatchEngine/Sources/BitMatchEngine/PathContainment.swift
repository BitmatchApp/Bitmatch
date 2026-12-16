// PathContainment.swift - The one rule for "is this path inside that folder".
import Foundation

/// Every containment and same-folder check in the engine uses this rule:
/// compare path components (never raw prefixes, so "/Volumes/T7" does not
/// contain "/Volumes/T70"), with "/private/var", "/private/etc" and
/// "/private/tmp" treated as the "/var", "/etc" and "/tmp" macOS aliases
/// them to. This normalizes path text only and never checks whether any
/// component exists. Callers resolve symlinks first when they need to.
public enum PathContainment: Sendable {
    /// Returns absolute, lexically normalized components. Relative paths are
    /// anchored to the process working directory; no URL standardization or
    /// filesystem lookup occurs here. `..` is reduced lexically, so callers
    /// must resolve symlinks before calling when filesystem identity matters.
    public static func comparableComponents(_ path: String) -> [String] {
        var components: [String] = []

        if path.utf8.first != 0x2F {
            appendLexicalComponents(FileManager.default.currentDirectoryPath, to: &components)
        }
        appendLexicalComponents(path, to: &components)

        // These are fixed macOS aliases. Apply after resolving dot segments,
        // and regardless of whether the path currently exists.
        if components.count >= 2,
           components[0] == "private",
           ["var", "etc", "tmp"].contains(components[1]) {
            components.removeFirst()
        }

        return ["/"] + components
    }

    // A filename may begin with a combining mark. Swift then treats the
    // slash and the mark as a single Character, but the filesystem doesn't.
    static func splitComponents(_ path: String) -> [String] {
        path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    /// Split on filesystem separators without changing the spelling of any folder.
    /// Reject absolute paths, empty components, dot segments and embedded NULs.
    /// This is a lexical check only. It does not resolve filesystem links.
    public static func validatedRelativeComponents(_ path: String) -> [String]? {
        guard !path.isEmpty, !path.utf8.contains(0) else { return nil }
        let parts = splitComponents(path)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return parts
    }

    /// Match an already validated relative name after a directory separator.
    /// Evidence must identify the recorded spelling, even across grapheme boundaries.
    static func hasRelativeSuffix(_ path: String, relative: String) -> Bool {
        let tail = path.utf8.suffix(relative.utf8.count + 1)
        return tail.first == 0x2F && tail.dropFirst().elementsEqual(relative.utf8)
    }

    /// Inputs already have comparable directory spellings and no trailing
    /// slash except at the filesystem root. Preserve the child's exact bytes.
    static func relativePath(_ path: String, under root: String) -> String? {
        guard !root.isEmpty else { return nil }
        let parent = root == "/" ? "" : root
        let suffix: Substring.UTF8View
        if path.utf8.starts(with: parent.utf8) {
            suffix = path.utf8.dropFirst(parent.utf8.count)
        } else {
            // The filesystem may return a canonically equivalent spelling
            // with a different byte count. Match that parent before slicing.
            let prefix = path.prefix(parent.count)
            guard prefix == parent else { return nil }
            suffix = path[prefix.endIndex...].utf8
        }
        guard suffix.first == 0x2F else { return nil }
        let name = suffix.dropFirst()
        guard !name.isEmpty, name.first != 0x2F else { return nil }
        return String(decoding: name, as: UTF8.self)
    }

    private static func appendLexicalComponents(_ path: String, to components: inout [String]) {
        for component in path.utf8.split(separator: 0x2F) {
            if component.elementsEqual(".".utf8) { continue }
            if component.elementsEqual("..".utf8) {
                if !components.isEmpty { components.removeLast() }
                continue
            }
            components.append(String(decoding: component, as: UTF8.self))
        }
    }

    /// The path as the rule compares it.
    public static func comparablePath(_ path: String) -> String {
        let components = comparableComponents(path)
        guard components.first == "/" else { return components.joined(separator: "/") }
        return "/" + components.dropFirst().joined(separator: "/")
    }

    public static func isSamePath(_ first: String, _ second: String) -> Bool {
        comparableComponents(first) == comparableComponents(second)
    }

    /// `candidate` is `root` or inside it.
    public static func isWithin(_ candidate: String, root: String) -> Bool {
        let candidateComponents = comparableComponents(candidate)
        let rootComponents = comparableComponents(root)
        guard candidateComponents.count >= rootComponents.count else { return false }
        return zip(rootComponents, candidateComponents).allSatisfy(==)
    }

    /// `candidate` is inside `root` and is not `root` itself.
    public static func isStrictlyWithin(_ candidate: String, root: String) -> Bool {
        comparableComponents(candidate).count > comparableComponents(root).count
            && isWithin(candidate, root: root)
    }
}
