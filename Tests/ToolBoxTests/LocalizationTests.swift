import XCTest
@testable import ToolBoxCore

final class LocalizationTests: XCTestCase {
    func testEnglishIsSelectedAutomatically() {
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["en-US"]), .english)
    }

    func testChineseScriptAndRegionAreRecognized() {
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["zh-TW"]), .traditionalChinese)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["zh-CN"]), .simplifiedChinese)
    }

    func testUnsupportedLanguageFallsBackToEnglish() {
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["fr-FR", "de-DE"]), .english)
    }

    func testLaterSupportedPreferenceIsUsed() {
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["fr-FR", "zh-Hant"]), .traditionalChinese)
    }

    func testEverySourceKeyIsTranslatedWithMatchingPlaceholders() throws {
        let source = try strings(for: "zh-Hans")
        XCTAssertFalse(source.isEmpty)
        for language in ["en", "zh-Hant"] {
            let table = try strings(for: language)
            for (key, _) in source {
                guard let value = table[key] else {
                    XCTFail("\(language) is missing key: \(key)")
                    continue
                }
                XCTAssertEqual(placeholders(in: value), placeholders(in: key), "\(language) placeholders differ for key: \(key)")
            }
        }
    }

    private func strings(for localization: String) throws -> [String: String] {
        let url = try XCTUnwrap(
            Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: localization),
            "Missing \(localization) Localizable.strings"
        )
        let table = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
        return table
    }

    /// Format specifiers with positional indices stripped, so reordered
    /// translations (`%2$@`) still compare equal to the source.
    private func placeholders(in text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: "%(?:\\d+\\$)?[@dfs]|%%")
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range)
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } }
            .map { $0.replacingOccurrences(of: "\\d+\\$", with: "", options: .regularExpression) }
            .sorted()
    }
}
