import Foundation
import Testing
import XYZKit

@Suite("Bundle identifier")
struct BundleIdentifierTests {
    @Test func projectYmlUsesTheSameIdentifier() throws {
        let projectYml = URL(filePath: #filePath).appending(path: "../../../../project.yml").standardizedFileURL
        let text = try String(contentsOf: projectYml, encoding: .utf8)
        #expect(text.contains("PRODUCT_BUNDLE_IDENTIFIER: \(bundleIdentifier)\n"))
    }

    @Test func isAValidBundleIdentifier() {
        // Info.plist allows only letters, digits, hyphens and periods.
        #expect(bundleIdentifier.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/) != nil)
    }
}
