// SPDX-License-Identifier: AGPL-3.0-only
// The strings seam on the real catalog: plural forms per language, select keys, positional arguments, plain text.

import XCTest
@testable import AntennaNative

final class StringsTests: XCTestCase {
    private func bundle(_ lang: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"), "no \(lang).lproj in the app")
        return try XCTUnwrap(Bundle(path: path))
    }

    private func t(_ key: String, _ args: [String: CustomStringConvertible] = [:], _ lang: String) throws -> String {
        localized(key, args, bundle: try bundle(lang), locale: Locale(identifier: lang))
    }

    func testRussianPluralForms() throws {
        // pinWaitMinutes: «через {count} минуту / минуты / минут»
        XCTAssertTrue(try t("pinWaitMinutes", ["count": 1], "ru").hasSuffix("1 минуту."))
        XCTAssertTrue(try t("pinWaitMinutes", ["count": 2], "ru").hasSuffix("2 минуты."))
        XCTAssertTrue(try t("pinWaitMinutes", ["count": 5], "ru").hasSuffix("5 минут."))
        XCTAssertTrue(try t("pinWaitMinutes", ["count": 21], "ru").hasSuffix("21 минуту."))
    }

    func testEnglishPluralAndPositional() throws {
        XCTAssertEqual(try t("navContactsCount", ["count": 1], "en"), "1 contact")
        XCTAssertEqual(try t("navContactsCount", ["count": 3], "en"), "3 contacts")
        // two leading arguments and the plural count third
        XCTAssertEqual(try t("taskDiffStat", ["insertions": 4, "deletions": 2, "files": 1], "en"), "+4 −2 · 1 file")
        XCTAssertEqual(try t("taskDiffStat", ["insertions": 4, "deletions": 2, "files": 7], "en"), "+4 −2 · 7 files")
    }

    func testSelectAndPlainStrings() throws {
        XCTAssertEqual(try t("recordAskHere", ["device": "phone"], "en"), "Recorded only on your phone, in full quality.")
        XCTAssertEqual(try t("recordAskHere", ["device": "laptop"], "en"), "Recorded only on your computer, in full quality.")
        XCTAssertNotEqual(try t("settingsLanguage", [:], "ru"), "settingsLanguage")
    }
}
