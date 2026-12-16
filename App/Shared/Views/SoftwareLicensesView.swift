import BitMatchEngine
import SwiftUI

/// Loaded only when the list is first opened. Each product includes the
/// components it ships, even when the user has no connection on set.
struct SoftwareLicenseNotice: Identifiable, Sendable {
    let id: String
    let purpose: String
    let text: String?

    static let bundled: [Self] = {
        let app = Self(id: "BitMatch", purpose: "Copying and verifying backups",
                       text: EngineLicenseNotices.bitMatch)
        let hashes = Self(id: "xxHash", purpose: "Checking ASC MHL records",
                          text: EngineLicenseNotices.xxHash)
        #if os(macOS)
        let sparkle = Bundle.main.url(forResource: "Sparkle-LICENSE", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return [app, hashes, Self(id: "Sparkle", purpose: "Mac app updates", text: sparkle)]
        #else
        return [app, hashes]
        #endif
    }()
}

struct SoftwareLicensesView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(SoftwareLicenseNotice.bundled) { notice in
                    if notice.id != SoftwareLicenseNotice.bundled.first?.id { Divider() }
                    DisclosureGroup {
                        if let text = notice.text, !text.isEmpty {
                            Text(verbatim: text)
                                .font(.callout)
                                .foregroundStyle(Color.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 8)
                        } else {
                            Label("License text unavailable in this build.", systemImage: "exclamationmark.triangle")
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            // A disclosure label can inherit the button tint on iOS.
                            // Use the system text color so the description stays readable.
                            Text(verbatim: notice.id)
                                .font(.headline)
                                .foregroundStyle(Color.primary)
                            Text(verbatim: notice.purpose)
                                .font(.subheadline)
                                .foregroundStyle(Color.primary.opacity(0.75))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Software Licenses")
    }
}
