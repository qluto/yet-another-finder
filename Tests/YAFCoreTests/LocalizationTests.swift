import Foundation
import Testing
@testable import YAFCore

/// Language is global state: run these serially and restore the setting afterwards.
@Suite(.serialized) struct LocalizationTests {
    func with(_ lang: AppLanguage, _ body: () -> Void) {
        let saved = L.setting
        L.set(lang, persist: false)
        body()
        L.set(saved, persist: false)
    }

    func hasJapanese(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) }
    }

    @Test func systemResolution() {
        #expect(L.resolve(.system, preferred: ["ja-JP", "en-US"]) == .ja)
        #expect(L.resolve(.system, preferred: ["en-GB"]) == .en)
        #expect(L.resolve(.system, preferred: []) == .en)
        #expect(L.resolve(.ja, preferred: ["en"]) == .ja)
    }

    @Test func englishPluralsAndNumbers() {
        with(.en) {
            #expect(L.items(1) == "1 item")
            #expect(L.items(1234) == "1,234 items")
            #expect(L.hits(1, "2.0ms") == "1 match · 2.0ms")
            #expect(L.lines(10_000) == "10,000 lines")
            #expect(L.reason(.tooManyLines(total: 12_000, max: 10_000)) == "12,000 lines (over 10,000)")
        }
        with(.ja) {
            #expect(L.items(1234) == "1,234 項目")
            #expect(L.photos(5) == "5 枚")
        }
    }

    @Test func everyStringIsTranslated() {
        // Sample every entry (properties and formatters) in both languages.
        func all() -> [String] {
            var s = [L.menuAbout, L.menuHide, L.menuQuit, L.menuFile, L.menuNewWindow, L.menuCloseWindow, L.menuEdit,
                     L.menuUndo, L.menuCut, L.menuCopy, L.menuPaste, L.menuSelectAll, L.menuView, L.menuZoomIn,
                     L.menuZoomOut, L.menuZoomReset, L.menuLanguage, L.menuLanguageSystem, L.columnName, L.columnSize,
                     L.columnSizeHelp, L.columnModified, L.today, L.items(2), L.hiddenShown, L.hiddenHidden,
                     L.copiedPath("/x"), L.cannotRead("e"), L.cannotReadFolder, L.fullDiskAccessHint, L.cloudOnly("a", "1 KB"),
                     L.searchPlaceholder, L.keyHints, L.searchHints, L.hits(3, "1ms"), L.indexingProgress(3),
                     L.indexDone(3, "1s", "~"), L.indexing(3), L.emptyFolder, L.noSizedFiles, L.files(2), L.folders(2),
                     L.aggregating, L.indexedOnlyNote, L.treemapLabel, L.sizeAxis, L.recentFiles, L.photos(2), L.loading,
                     L.video, L.renderAnyway, L.warning, L.binaryNotShown, L.plainText, L.lines(2), L.linesUnknown,
                     L.lossySuffix, L.reason(.tooLarge(bytes: 2_000_000)), L.reason(.longLine(chars: 9000)),
                     L.suppressedBanner(.tooManyLines(total: 2, max: 1), shownLines: 1)]
            s += FileKind.allCases.map(L.kind)
            s += FolderProfile.Badge.allCases.map(L.badge)
            s += [L.overviewCounts(folders: 2, files: 1), L.below(3, "1 KB"), L.belowCounting, L.belowPartial(5), L.andMore(4), L.childFiles(2),
                  L.updated("now"), L.recentChanges, L.byCount, L.cloudOnlyFolder, L.noAccess, L.noRecentFiles, L.sizeBreakdown("1 MB")]
            return s
        }
        var en: [String] = [], ja: [String] = []
        with(.en) { en = all() }
        with(.ja) { ja = all() }
        for (e, j) in zip(en, ja) {
            #expect(!e.isEmpty && !j.isEmpty)
            #expect(!hasJapanese(e), "English text contains Japanese: \(e)")
        }
        // Japanese side must actually be Japanese for prose entries (not left in English by mistake).
        // (badges like "git" / "Xcode" are proper nouns and stay as-is in Japanese)
        #expect(ja.filter(hasJapanese).count >= ja.count - 2 - 8)
    }

    @Test func changeNotifies() {
        var fired = 0
        let o = NotificationCenter.default.addObserver(forName: L.didChange, object: nil, queue: nil) { _ in fired += 1 }
        defer { NotificationCenter.default.removeObserver(o) }
        with(.en) {}
        #expect(fired == 2) // set + restore
    }
}
