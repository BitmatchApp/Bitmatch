import Foundation

/// Offline notices supplied by this package. Hosts can display these strings
/// directly without knowing the resource bundle's name or directory layout.
public enum EngineLicenseNotices {
    public static let bitMatch = load("BitMatch-LICENSE")
    public static let xxHash = load("xxHash-LICENSE")

    private static func load(_ filename: String) -> String? {
        guard let url = Bundle.module.url(forResource: filename, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              !text.isEmpty else { return nil }
        return text
    }
}
