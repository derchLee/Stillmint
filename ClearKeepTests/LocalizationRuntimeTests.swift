import Foundation
import XCTest
@testable import ClearKeep

final class LocalizationRuntimeTests: XCTestCase {
    func testMinimalUXActionPluralsUseNativeFormatsInSevenLanguages() throws {
        let keys = ["Review %lld selected items", "Mark these %lld items", "Mark these %lld copies",
                    "This operation may use %lld ordinary deletion credits", "Delete %lld items"]
        let one = ["en": "Delete 1 item", "zh-Hans": "删除 1 项", "ja": "1項目を削除",
                   "ko": "1개 삭제", "es": "Eliminar 1 elemento", "de": "1 Element löschen", "fr": "Supprimer 1 élément"]
        for (language, expected) in one {
            let bundle = try localizedBundle(language)
            XCTAssertEqual(L10n.count("Delete %lld items", 1, bundle: bundle), expected, language)
            for key in keys {
                for count in [0, 1, 2, 100, 10_000] {
                    let result = L10n.count(key, count, bundle: bundle)
                    XCTAssertFalse(result.contains("%"), "\(language): \(result)")
                    XCTAssertFalse(result.isEmpty)
                    if language != "en" { XCTAssertNotEqual(result, key.replacingOccurrences(of: "%lld", with: String(count)), language) }
                }
            }
        }
    }

    func testExactDeletionSummaryMixedPluralSafelyFormatsSevenLanguagesAndLargeSelection() throws {
        let key = "You selected %lld items, estimated %@. Nothing else will be changed."
        for language in ["en", "zh-Hans", "ja", "ko", "es", "de", "fr"] {
            let bundle = try localizedBundle(language)
            for count in [0, 1, 2, 100, 10_000] {
                let result = L10n.countAndSize(key, count: count, size: "123.4 MB", bundle: bundle)
                XCTAssertTrue(result.contains("123.4 MB"), "Summary must consume String argument safely: \(language)/\(count): \(result)")
                XCTAssertFalse(result.contains("%"), result)
                XCTAssertFalse(result.isEmpty)
                if language == "zh-Hans" {
                    let expectedCount = count == 10_000 ? "10,000" : String(count)
                    XCTAssertEqual(result, "你选择了 \(expectedCount) 项，估算 123.4 MB。不会更改其他内容。")
                }
            }
        }
    }

    private func localizedBundle(_ language: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
        return try XCTUnwrap(Bundle(path: path))
    }

    func testKnownTranslationsComeFromExplicitLanguageBundleNotAmbientRegion() throws {
        // Independent human-readable expectations, not values loaded from the resource under test.
        let expected = ["en": "Settings", "zh-Hans": "设置", "ja": "設定",
                        "es": "Ajustes", "de": "Einstellungen", "fr": "Réglages", "ko": "설정"]
        for (language, value) in expected {
            let bundle = try localizedBundle(language)
            XCTAssertEqual(L10n.text("Settings", bundle: bundle), value, language)
            XCTAssertEqual(L10n.format("Settings", locale: Locale(identifier: "en_US"), bundle: bundle),
                           value, "Region must not select a different resource language: \(language)")
        }
    }

    func testUnknownHistoricalOrUserProvidedMessageIsNotGuessedOrRewritten() throws {
        let unknown = "User album — 100% family %@ / 未知の名前"
        for language in ["en", "zh-Hans", "ja", "es", "de", "fr", "ko"] {
            let bundle = try localizedBundle(language)
            XCTAssertEqual(L10n.legacyMessage(unknown, bundle: bundle), unknown, language)
            XCTAssertEqual(L10n.text("Missing readable English key", bundle: bundle),
                           "Missing readable English key", language)
        }
    }

    func testRegionFormattingCanDifferWhileApplicationLanguageStaysGerman() throws {
        let german = try localizedBundle("de")
        // A readable unknown source key is the final fallback; still use Foundation format semantics.
        XCTAssertEqual(L10n.format("%.1f", 1.5, locale: Locale(identifier: "en_US"), bundle: german), "1.5")
        XCTAssertEqual(L10n.format("%.1f", 1.5, locale: Locale(identifier: "de_DE"), bundle: german), "1,5")
        XCTAssertEqual(L10n.text("Settings", bundle: german), "Einstellungen")
    }

    func testLiteralEscapedPercentAndPositionalReorderAreHandledByFoundation() throws {
        let german = try localizedBundle("de")
        XCTAssertEqual(L10n.format("%2$lld · %1$@ · 100%%", "video", Int64(2), bundle: german),
                       "2 · video · 100%")
    }

    func testMissingTranslationUsesEnglishResourceBeforeReadableSourceKey() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("L10nFallback-\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let info: [String: Any] = ["CFBundleIdentifier": "test.stillmint.localization.fallback", "CFBundleDevelopmentRegion": "en"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: root.appendingPathComponent("Info.plist"))
        let english = root.appendingPathComponent("en.lproj")
        try FileManager.default.createDirectory(at: english, withIntermediateDirectories: true)
        try "\"Readable source key\" = \"English fallback value\";".write(to: english.appendingPathComponent("Localizable.strings"), atomically: true, encoding: .utf8)
        let fixture = try XCTUnwrap(Bundle(path: root.path))
        XCTAssertEqual(L10n.text("Readable source key", bundle: fixture), "English fallback value")
        XCTAssertEqual(L10n.text("Unknown readable source", bundle: fixture), "Unknown readable source")
    }

    func testStableCategoryRawValuesAreNotReplacedByLocalizedTitles() throws {
        XCTAssertEqual(MediaCategory.screenshots.rawValue, "Screenshots")
        XCTAssertEqual(MediaCategory.similar.rawValue, "Similar photos")
        XCTAssertEqual(MediaCategory.largeVideos.rawValue, "Large videos")
        let encoded = try JSONEncoder().encode(MediaCategory.screenshots)
        XCTAssertEqual(String(data: encoded, encoding: .utf8), "\"Screenshots\"")
    }

    func testNativePluralRulesForZeroOneTwoAndHundredInAllSevenLanguages() throws {
        // Fixed linguistic expectations reviewed separately from the resources being tested.
        // Focused runner uses en/en_US: French zero must still select its native singular branch.
        print("L10N_RUNTIME_DIAGNOSTIC preferred=\(Bundle.main.preferredLocalizations) region=\(Locale.current.identifier)")
        let expected = [
            "en": ["0 items", "1 item", "2 items", "100 items"],
            "zh-Hans": ["0 项", "1 项", "2 项", "100 项"],
            "ja": ["0件", "1件", "2件", "100件"],
            "es": ["0 elementos", "1 elemento", "2 elementos", "100 elementos"],
            "de": ["0 Objekte", "1 Objekt", "2 Objekte", "100 Objekte"],
            "fr": ["0 élément", "1 élément", "2 éléments", "100 éléments"],
            "ko": ["0개", "1개", "2개", "100개"]
        ]
        for (language, values) in expected {
            let bundle = try localizedBundle(language)
            for (index, count) in [0, 1, 2, 100].enumerated() {
                XCTAssertEqual(L10n.count("%lld items", count, bundle: bundle), values[index], "\(language) count=\(count)")
            }
        }
    }

    func testMixedPluralCountAndSizeConsumesBothArgumentsWithoutLeakingMacros() throws {
        let stems = ["en": "estimated", "zh-Hans": "估算", "ja": "推定", "es": "estimad", "de": "geschätzt", "fr": "estim", "ko": "예상"]
        for (language, stem) in stems {
            let bundle = try localizedBundle(language)
            for count in [0, 1, 2, 100] {
                let result = L10n.countAndSize("%lld selected · estimated %@", count: count, size: "SIZE-SENTINEL", bundle: bundle)
                XCTAssertTrue(result.contains(String(count)), result)
                XCTAssertTrue(result.contains("SIZE-SENTINEL"), result)
                XCTAssertTrue(result.localizedCaseInsensitiveContains(stem), result)
                XCTAssertFalse(result.contains("%"), result)
            }
        }
    }
}
