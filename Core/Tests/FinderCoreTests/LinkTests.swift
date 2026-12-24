import Foundation
import Testing
@testable import FinderCore

@Suite struct LinkTests {
    @Test(arguments: [AppLink.location("lab cloud/č"), .place(connection: "c1", bucket: nil, key: ""),
                      .place(connection: "c1", bucket: "b", key: "a & b/č=1?#+%2F.txt"), .place(connection: "c1", bucket: "b", key: "folder/")])
    func linksComeBackTheSame(_ link: AppLink) throws { #expect(AppLink(try #require(URL(string: link.url.absoluteString))) == link) }

    @Test(arguments: ["odf-s3://delete?connection=c", "https://show?connection=c", "odf-s3://show", "odf-s3://show?key=a"])
    func otherLinksDoNothing(_ text: String) { #expect(AppLink(URL(string: text)!) == nil) }

    /// The rules in Info.plist that choose the menu items. A mistake in one only shows as a missing item.
    @Test func menuRules() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../..").standardized
        let rules = try String(contentsOf: root.appending(path: "project.yml"), encoding: .utf8).split(separator: "\n")
            .compactMap { $0.split(separator: "NSExtensionFileProviderActionActivationRule: ").dropFirst().first }.map { NSPredicate(format: String($0)) }
        #expect(rules.count == 3)
        func shown(_ items: [(isFolder: Int, hasURI: Int)]) -> [Bool] {
            let items = items.map { ["userInfo": ["isFolder": $0.isFolder, "hasURI": $0.hasURI]] }
            return rules.map { $0.evaluate(with: ["fileproviderItems": items]) }
        }
        #expect(shown([(0, 1)]) == [true, true, false])
        #expect(shown([(1, 1)]) == [true, true, true])
        #expect(shown([(1, 0)]) == [true, false, true])
        #expect(shown([(0, 1), (1, 1)]) == [false, true, false])
    }
}
