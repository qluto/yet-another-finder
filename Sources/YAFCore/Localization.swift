import Foundation
import Synchronization

/// User-facing language choice (persisted).
public enum AppLanguage: String, CaseIterable, Sendable {
    case system, ja, en
}

/// The language actually used for display.
public enum Lang: Sendable, Equatable { case ja, en }

/// All UI strings, Japanese and English side by side so a missing translation can't compile.
/// Switch with `L.set(_:)`; observers of `L.didChange` refresh their views.
public enum L {
    public static let didChange = Notification.Name("YAFLanguageDidChange")
    public static let defaultsKey = "YAFLanguage"
    private static let state = Mutex<AppLanguage>(
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .system)

    public static var setting: AppLanguage { state.withLock { $0 } }
    public static var lang: Lang { resolve(setting) }

    public static func resolve(_ s: AppLanguage, preferred: [String] = Locale.preferredLanguages) -> Lang {
        switch s {
        case .ja: return .ja
        case .en: return .en
        case .system: return (preferred.first ?? "en").hasPrefix("ja") ? .ja : .en
        }
    }

    /// Changes the language, persists it, and tells the UI to refresh.
    public static func set(_ s: AppLanguage, persist: Bool = true) {
        state.withLock { $0 = s }
        if persist { UserDefaults.standard.set(s.rawValue, forKey: defaultsKey) }
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// Locale for numbers / dates in the chosen language.
    public static var locale: Locale { lang == .ja ? Locale(identifier: "ja_JP") : Locale(identifier: "en_US") }

    static func t(_ ja: String, _ en: String) -> String { lang == .ja ? ja : en }
    static func num(_ n: Int) -> String { n.formatted(.number.locale(locale)) }
    /// English plural helper ("1 item", "2 items").
    static func en(_ n: Int, _ one: String, _ many: String) -> String { "\(num(n)) \(n == 1 ? one : many)" }

    // MARK: Menus
    public static var menuAbout: String { t("YAF について", "About YAF") }
    public static var menuHide: String { t("YAF を隠す", "Hide YAF") }
    public static var menuQuit: String { t("YAF を終了", "Quit YAF") }
    public static var menuFile: String { t("ファイル", "File") }
    public static var menuNewWindow: String { t("新規ウィンドウ", "New Window") }
    public static var menuCloseWindow: String { t("ウィンドウを閉じる", "Close Window") }
    public static var menuEdit: String { t("編集", "Edit") }
    public static var menuUndo: String { t("取り消す", "Undo") }
    public static var menuCut: String { t("カット", "Cut") }
    public static var menuCopy: String { t("コピー", "Copy") }
    public static var menuPaste: String { t("ペースト", "Paste") }
    public static var menuSelectAll: String { t("すべてを選択", "Select All") }
    public static var menuView: String { t("表示", "View") }
    public static var menuZoomIn: String { t("タイルを拡大", "Zoom In Tiles") }
    public static var menuZoomOut: String { t("タイルを縮小", "Zoom Out Tiles") }
    public static var menuZoomReset: String { t("タイルを標準サイズに", "Actual Tile Size") }
    public static var menuLanguage: String { t("言語", "Language") }
    public static var menuLanguageSystem: String { t("システムに合わせる", "Match System") }
    /// Language names are always shown in their own language.
    public static let languageNameJA = "日本語"
    public static let languageNameEN = "English"

    // MARK: List
    public static var columnName: String { t("名前", "Name") }
    public static var columnSize: String { t("サイズ*", "Size*") }
    public static var columnSizeHelp: String {
        t("フォルダのサイズは索引対象のみの合計です（隠しファイル・node_modules/.git 等・パッケージ内部は含みません）",
          "Folder sizes count indexed files only (hidden files, node_modules/.git etc. and package contents are excluded)")
    }
    public static var columnModified: String { t("変更日", "Modified") }
    public static var today: String { t("今日", "Today") }

    public static func items(_ n: Int) -> String { lang == .ja ? "\(num(n)) 項目" : en(n, "item", "items") }
    public static var hiddenShown: String { t("隠しファイルを表示", "Showing hidden files") }
    public static var hiddenHidden: String { t("隠しファイルを非表示", "Hiding hidden files") }
    public static func copiedPath(_ p: String) -> String { t("パスをコピー: \(p)", "Copied path: \(p)") }
    public static func cannotRead(_ err: String) -> String { t("読み取れません: \(err)", "Can't read: \(err)") }
    public static var cannotReadFolder: String { t("このフォルダを読み取れません。", "This folder can't be read.") }
    public static var fullDiskAccessHint: String {
        t("（システム設定 › プライバシーとセキュリティ › フルディスクアクセス で許可が必要な場合があります）",
          " (You may need to allow it in System Settings › Privacy & Security › Full Disk Access.)")
    }
    public static func cloudOnly(_ name: String, _ size: String) -> String {
        t("☁️ \(name)\nクラウド上のみ（\(size)）\nプレビューはダウンロードを避けるため表示しません",
          "☁️ \(name)\nIn the cloud only (\(size))\nNot previewed to avoid downloading it")
    }

    // MARK: Search / index
    public static var searchPlaceholder: String {
        t("このフォルダ以下を検索（スペースで AND · ext:md kind:image >10mb new:7d で絞り込み）",
          "Search below this folder (spaces = AND · narrow with ext:md kind:image >10mb new:7d)")
    }
    public static var keyHints: String {
        t("で検索 · ? キー一覧 · j/k 移動 · l/⏎ 開く · h 上へ · z ジャンプ · : パス · f 絞り込み · cw 名前変更 · cp 複製 · a/A 新規 · sn/ss/sm 並べ替え · y シェルフ · p/P 貼り付け · dd ゴミ箱 · u 取り消し",
          "search · ? all keys · j/k move · l/⏎ open · h up · z jump · : path · f filter · cw rename · cp duplicate · a/A new · sn/ss/sm sort · y shelf · p/P paste · dd trash · u undo")
    }
    public static var searchHints: String {
        t("⏎ 移動 · ⌘⏎ 開く · ↑↓/⌃n⌃p 選択 · tab リストへ · esc 終了",
          "⏎ go · ⌘⏎ open · ↑↓/⌃n⌃p select · tab to list · esc close")
    }
    public static func hits(_ n: Int, _ ms: String) -> String {
        lang == .ja ? "\(num(n)) 件ヒット · \(ms)" : "\(en(n, "match", "matches")) · \(ms)"
    }
    public static func indexingProgress(_ n: Int) -> String { lang == .ja ? "索引中 \(num(n))" : "indexing \(num(n))" }
    public static func indexDone(_ n: Int, _ secs: String, _ root: String) -> String {
        lang == .ja ? "索引 \(num(n)) 件 · \(secs) · \(root)" : "Indexed \(en(n, "item", "items")) · \(secs) · \(root)"
    }
    public static func indexing(_ n: Int) -> String { lang == .ja ? "索引中… \(num(n)) 件" : "Indexing… \(en(n, "item", "items"))" }

    // MARK: Visualization
    public static func kind(_ k: FileKind) -> String {
        switch k {
        case .code: t("コード", "Code")
        case .image: t("画像", "Images")
        case .video: t("動画", "Video")
        case .audio: t("音声", "Audio")
        case .document: t("書類", "Documents")
        case .archive: t("アーカイブ", "Archives")
        case .data: t("データ", "Data")
        case .app: t("アプリ", "Apps")
        case .other: t("その他", "Other")
        }
    }
    public static var emptyFolder: String { t("空のフォルダ", "Empty folder") }
    public static var noSizedFiles: String {
        t("サイズを集計できるファイルがありません（パッケージは中身を数えません）",
          "No files to size (package contents aren't counted)")
    }
    public static func files(_ n: Int) -> String { lang == .ja ? "\(num(n)) ファイル" : en(n, "file", "files") }
    public static func folders(_ n: Int) -> String { lang == .ja ? "\(num(n)) フォルダ" : en(n, "folder", "folders") }
    public static var aggregating: String { t("集計中…", "Counting…") }
    public static var indexedOnlyNote: String {
        t("索引対象のみの集計（隠しファイル・node_modules/.git 等・パッケージ内部を除く）",
          "Indexed files only (excludes hidden files, node_modules/.git etc. and package contents)")
    }
    public static var treemapLabel: String { t("サイズのツリーマップ", "Size treemap") }
    public static var sizeAxis: String { t("サイズ", "Size") }
    public static var recentFiles: String { t("最近変更されたファイル", "Recently modified") }

    // MARK: Folder overview
    public static func badge(_ b: FolderProfile.Badge) -> String {
        switch b {
        case .git: "git"
        case .swiftPackage: t("Swift パッケージ", "Swift package")
        case .xcode: "Xcode"
        case .node: "Node.js"
        case .python: "Python"
        case .rust: "Rust"
        case .go: "Go"
        case .ruby: "Ruby"
        case .docker: "Docker"
        }
    }
    public static func overviewCounts(folders: Int, files: Int) -> String {
        lang == .ja ? "フォルダ \(num(folders)) · ファイル \(num(files))" : "\(en(folders, "folder", "folders")) · \(en(files, "file", "files"))"
    }
    public static func below(_ files: Int, _ size: String) -> String {
        lang == .ja ? "（配下 \(num(files)) ファイル · \(size)）" : "(\(en(files, "file", "files")) below · \(size))"
    }
    public static var belowCounting: String { t("（配下を集計中…）", "(counting…)") }
    /// Partial totals while the index is still being built.
    public static func belowPartial(_ files: Int) -> String {
        lang == .ja ? "（配下を集計中… \(num(files)) ファイル〜）" : "(counting… \(num(files))+ files)"
    }
    public static func andMore(_ n: Int) -> String { lang == .ja ? "… ほか \(num(n)) 件" : "… and \(num(n)) more" }
    public static func childFiles(_ n: Int) -> String { lang == .ja ? "\(num(n)) ファイル" : en(n, "file", "files") }
    public static func updated(_ when: String) -> String { t("更新: \(when)", "Updated \(when)") }
    public static var recentChanges: String { t("最近の変更", "Recent changes") }
    public static var byCount: String { t("（件数）", "(by count)") }
    public static var cloudOnlyFolder: String {
        t("クラウドのみ・未走査（ダウンロードを避けるため中身を読みません）", "Cloud only — not scanned (contents aren't read to avoid downloading)")
    }
    public static var noAccess: String { t("アクセス権がありません", "No permission to read this folder") }
    public static func sizeBreakdown(_ total: String) -> String {
        t("サイズの内訳 · \(total)（索引対象のみ）", "Size breakdown · \(total) (indexed files only)")
    }
    public static var noRecentFiles: String { t("ファイルがありません", "No files") }

    // MARK: Photo tiles
    public static func photos(_ n: Int) -> String { lang == .ja ? "\(num(n)) 枚" : en(n, "photo", "photos") }
    public static var loading: String { t("読み込み中…", "Loading…") }
    public static var video: String { t("動画", "Video") }

    // MARK: Text preview
    public static var renderAnyway: String { t("それでもレンダリング（r）", "Render anyway (r)") }
    public static var warning: String { t("注意", "Warning") }
    public static var binaryNotShown: String { t("バイナリデータのため表示しません", "Binary data — not shown") }
    public static var plainText: String { t("テキスト", "Text") }
    public static func lines(_ n: Int) -> String { lang == .ja ? "\(num(n)) 行" : en(n, "line", "lines") }
    public static var linesUnknown: String { t("行数未計測", "lines not counted") }
    public static var lossySuffix: String { t("（一部不正なバイトを置換）", " (invalid bytes replaced)") }

    public static func reason(_ r: RenderPolicy.Reason) -> String {
        switch r {
        case .tooManyLines(let total, let max):
            return lang == .ja ? "\(num(total)) 行あります（\(num(max)) 行超）" : "\(en(total, "line", "lines")) (over \(num(max)))"
        case .tooLarge(let bytes):
            let size = bytes.formatted(.byteCount(style: .file).locale(locale))
            return t("ファイルが大きいため（\(size)）", "The file is large (\(size))")
        case .longLine(let chars):
            return lang == .ja ? "とても長い行があります（\(num(chars)) 文字）" : "It has a very long line (\(en(chars, "character", "characters")))"
        }
    }

    public static func suppressedBanner(_ r: RenderPolicy.Reason, shownLines: Int) -> String {
        lang == .ja
            ? "\(reason(r))。表示を速く保つためレンダリングを止め、先頭 \(num(shownLines)) 行をプレーンテキストで表示しています。"
            : "\(reason(r)). To keep things fast, rendering is off; showing the first \(en(shownLines, "line", "lines")) as plain text."
    }

    // MARK: Shelf
    public static func shelfTitle(_ n: Int) -> String { lang == .ja ? "シェルフ \(num(n)) 項目" : "Shelf · \(en(n, "item", "items"))" }
    public static var shelfHints: String {
        t("p ここにコピー · P ここに移動 · y 下ろす · X 全部下ろす · D ゴミ箱へ · ドラッグで他のアプリへ",
          "p copy here · P move here · y unshelve · X unshelve all · D trash · drag to other apps")
    }
    public static var shelfDropHere: String { t("ドロップしてシェルフに追加", "Drop to add to the shelf") }
    public static var measuring: String { t("計測中…", "measuring…") }
    public static func shelfAdded(_ name: String, _ n: Int) -> String {
        lang == .ja ? "シェルフに追加: \(name)（\(num(n)) 項目）" : "Added to shelf: \(name) (\(en(n, "item", "items")))"
    }
    public static func shelfRemoved(_ name: String, _ n: Int) -> String {
        lang == .ja ? "シェルフから下ろしました: \(name)（ファイルはそのまま・残り \(num(n)) 項目）" : "Unshelved: \(name) (file untouched · \(en(n, "item", "items")) left)"
    }
    public static func shelfAddedMany(_ added: Int, _ total: Int) -> String {
        lang == .ja ? "\(num(added)) 項目をシェルフに追加（計 \(num(total)) 項目）" : "Added \(en(added, "item", "items")) to the shelf (\(num(total)) total)"
    }
    public static var shelfCleared: String { t("シェルフを空にしました（ファイルはそのまま）", "Shelf emptied (files untouched)") }
    public static var shelfEmpty: String { t("シェルフは空です（y で追加）", "The shelf is empty (y adds the item under the cursor)") }
    public static func nothingToPaste(_ blocked: Int) -> String {
        lang == .ja ? "貼り付けられる項目がありません（対象外 \(num(blocked)) 件）" : "Nothing to paste here (\(en(blocked, "item", "items")) not applicable)"
    }
    public static func pasteHeadline(_ mode: PasteMode, _ n: Int, _ dest: String) -> String {
        switch (lang, mode) {
        case (.ja, .copy): return "\(num(n)) 項目を「\(dest)」にコピー"
        case (.ja, .move): return "\(num(n)) 項目を「\(dest)」に移動"
        case (.en, .copy): return "Copy \(en(n, "item", "items")) to “\(dest)”"
        case (.en, .move): return "Move \(en(n, "item", "items")) to “\(dest)”"
        }
    }
    public static func spaceUse(_ need: String, _ free: String, _ pct: String) -> String {
        t("\(need)（空き \(free) の \(pct)）", "\(need) (\(pct) of \(free) free)")
    }
    public static var sameVolumeMove: String { t("同じボリューム内の移動（容量は使いません）", "same-volume move (uses no space)") }
    public static var notEnoughSpace: String { t("空き容量が足りません", "Not enough free space") }
    public static func conflicts(_ n: Int) -> String { lang == .ja ? "同名あり \(num(n)) 件" : "\(en(n, "name", "names")) already here" }
    public static func cloudDownload(_ n: Int, _ size: String) -> String {
        lang == .ja ? "クラウドのみ \(num(n)) 件（\(size) をダウンロードしてから処理）" : "\(num(n)) cloud-only (downloads \(size) first)"
    }
    public static func notApplicable(_ n: Int) -> String { lang == .ja ? "対象外 \(num(n)) 件" : "\(num(n)) skipped (missing / into itself / already here)" }
    public static var confirmKeysPlain: String { t("⏎ 実行 · esc 中止", "⏎ go · esc cancel") }
    public static var confirmKeysConflict: String {
        t("⏎ 両方残す（番号付き） · R 置き換え（元はゴミ箱へ） · S 同名をスキップ · esc 中止",
          "⏎ keep both (numbered) · R replace (old → Trash) · S skip those · esc cancel")
    }
    public static func running(_ mode: PasteMode, _ done: Int, _ total: Int) -> String {
        switch (lang, mode) {
        case (.ja, .copy): return "コピー中 \(num(done))/\(num(total))"
        case (.ja, .move): return "移動中 \(num(done))/\(num(total))"
        case (.en, .copy): return "Copying \(num(done))/\(num(total))"
        case (.en, .move): return "Moving \(num(done))/\(num(total))"
        }
    }
    public static var runningKeys: String { t("esc キャンセル", "esc cancel") }
    public static func pasted(_ mode: PasteMode, _ n: Int) -> String {
        switch (lang, mode) {
        case (.ja, .copy): return "\(num(n)) 項目をコピーしました · u で取り消し"
        case (.ja, .move): return "\(num(n)) 項目を移動しました · u で取り消し"
        case (.en, .copy): return "Copied \(en(n, "item", "items")) · u to undo"
        case (.en, .move): return "Moved \(en(n, "item", "items")) · u to undo"
        }
    }
    public static func failed(_ n: Int, _ first: String) -> String {
        lang == .ja ? " · \(num(n)) 件失敗（\(first)）" : " · \(num(n)) failed (\(first))"
    }
    public static var cancelledSuffix: String { t(" · 途中でキャンセル", " · cancelled") }
    public static var nothingToUndo: String { t("取り消せる操作はありません", "Nothing to undo") }
    public static func undone(_ mode: PasteMode, _ n: Int) -> String {
        switch (lang, mode) {
        case (.ja, .copy): return "取り消しました: コピーした \(num(n)) 項目をゴミ箱へ"
        case (.ja, .move): return "取り消しました: \(num(n)) 項目を元の場所へ"
        case (.en, .copy): return "Undone: \(en(n, "copied item", "copied items")) moved to the Trash"
        case (.en, .move): return "Undone: \(en(n, "item", "items")) moved back"
        }
    }
    public static func trashed(_ name: String) -> String {
        lang == .ja ? "ゴミ箱に入れました: \(name) · u で元に戻す" : "Moved to the Trash: \(name) · u to undo"
    }
    public static func trashFailed(_ name: String, _ why: String) -> String {
        lang == .ja ? "ゴミ箱に入れられませんでした: \(name)（\(why)）" : "Couldn't move to the Trash: \(name) (\(why))"
    }
    public static func restoredFromTrash(_ n: Int) -> String {
        lang == .ja ? "取り消しました: \(num(n)) 項目をゴミ箱から戻しました" : "Undone: \(en(n, "item", "items")) put back from the Trash"
    }
    public static var busy: String { t("ファイル操作の実行中です", "A file operation is running") }
}
