import Foundation
import XCTest
@testable import ClearKeep

/// Bundle tests intentionally inspect shipping resources, not the source-tree copies.
final class LocalizationResourceTests: XCTestCase {
    private let languages = ["en", "zh-Hans", "ja", "es", "de", "fr", "ko"]
    private let permissions = Set(["NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription"])

    private func table(_ name: String, extension suffix: String, language: String,
                       file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let path = try XCTUnwrap(Bundle.main.path(forResource: name, ofType: suffix, inDirectory: nil,
                                                 forLocalization: language),
                                "Missing compiled \(language)/\(name).\(suffix)", file: file, line: line)
        XCTAssertTrue(path.contains("/\(language).lproj/"),
                      "Fallback must not masquerade as translated resources: \(path)", file: file, line: line)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                             file: file, line: line)
    }

    func testShippingBundleContainsAllSevenCompleteNativeResourceSets() throws {
        let englishStrings = try table("Localizable", extension: "strings", language: "en")
        let englishPlurals = try table("Localizable", extension: "stringsdict", language: "en")
        XCTAssertFalse(englishStrings.isEmpty)
        XCTAssertFalse(englishPlurals.isEmpty)
        for language in languages {
            XCTAssertTrue(Bundle.main.localizations.contains(language), "Missing declared bundle locale \(language)")
            let strings = try table("Localizable", extension: "strings", language: language)
            let plurals = try table("Localizable", extension: "stringsdict", language: language)
            XCTAssertEqual(Set(strings.keys), Set(englishStrings.keys), language)
            XCTAssertEqual(Set(plurals.keys), Set(englishPlurals.keys), language)
            for (key, value) in strings {
                XCTAssertFalse((value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               "\(language): \(key)")
            }
        }
    }

    func testPlainScanReasonsAreNativeAndChinesePolicyCountIsClear() throws {
        let keys = ["Photos that cannot be checked for identical original files: %d",
                    "Similar-photo checks are complete. Your original photos are unchanged.",
                    "Some checks did not finish. The saved results do not include a reason. You can try again.",
                    "Could not read these items. Check whether they open in Photos, then try again.",
                    "Your iPhone is warm. Paused; continue after it cools.",
                    "We cannot currently confirm whether these photos have identical original files."]
        for language in languages {
            let strings = try table("Localizable", extension: "strings", language: language)
            for key in keys {
                let value = try XCTUnwrap(strings[key] as? String)
                if language != "en" { XCTAssertNotEqual(value, key, language) }
            }
            let count = try XCTUnwrap(strings[keys[0]] as? String)
            XCTAssertTrue(count.contains("%d"), language)
            if language == "zh-Hans" {
                XCTAssertEqual(String(format: count, 32), "32张照片暂不支持原文件查重")
                XCTAssertEqual(strings[keys[1]] as? String, "画面相似检查已完成，原照片没有改动。")
                XCTAssertEqual(strings[keys[5]] as? String, "暂时不能确认这些照片的原文件是否完全相同。")
                for key in keys {
                    let value = try XCTUnwrap(strings[key] as? String)
                    for jargon in ["技术限制", "资源", "特征", "Vision", "codec", "phase"] { XCTAssertFalse(value.contains(jargon), value) }
                }
            }
        }
    }

    func testBothExistingPhotosPurposesAreActuallyLocalizedInEveryLanguage() throws {
        let english = try table("InfoPlist", extension: "strings", language: "en")
        for language in languages {
            let localized = try table("InfoPlist", extension: "strings", language: language)
            XCTAssertEqual(Set(localized.keys), permissions, "No new permissions/configuration values may be translated")
            for key in permissions {
                let value = try XCTUnwrap(localized[key] as? String)
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if language != "en" {
                    XCTAssertNotEqual(value, english[key] as? String, "English fallback is not a localized permission")
                }
            }
        }
    }

    func testLocalizationDoesNotChangeShippingIdentityOrPolicyURLConfiguration() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.example.clearkeep.replace-before-release")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CKLifetimeProductID") as? String,
                       "com.clearkeep.lifetime")
        for (key, page) in [("CKPrivacyPolicyURL", "privacy"), ("CKTermsOfUseURL", "terms"), ("CKSupportURL", "support")] {
            XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: key) as? String,
                           "https://stillmint-photo-care.chinalidq6.chatgpt.site/\(page)/")
        }
    }
}
