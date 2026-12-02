import Foundation

/// Strings for renaming, creating, sorting, bookmarks, jumping and filtering.
extension L {
    // MARK: Bottom field
    public static var inputRename: String { t("名前変更", "Rename") }
    public static var inputCreate: String { t("新規", "New") }
    public static var inputNewFolder: String { t("新規フォルダ", "New folder") }
    public static var inputFilter: String { t("絞り込み", "Filter") }
    public static var inputJump: String { t("ジャンプ", "Jump") }
    public static var inputPath: String { t("移動先", "Go to") }
    public static var createPlaceholder: String {
        t("名前を入力（末尾に / を付けるとフォルダ）", "Type a name (end it with / to make a folder)")
    }
    public static var filterPlaceholder: String {
        t("このフォルダの中だけを絞り込み（ext: kind: >10mb new:7d も使えます）", "Narrow this folder's own entries (ext: kind: >10mb new:7d work too)")
    }
    public static var jumpPlaceholder: String {
        t("ブックマーク・よく行くフォルダ・ボリュームへ移動", "Go to a bookmark, a frequent folder or a volume")
    }
    public static var pathPlaceholder: String { t("パスを入力（~ が使えます）", "Type a path (~ works)") }
    public static var promptKeys: String { t("⏎ 確定 · esc 中止", "⏎ confirm · esc cancel") }
    public static var untitledFolder: String { t("名称未設定フォルダ", "untitled folder") }

    // MARK: Rename / create / duplicate
    public static func nameProblem(_ p: FileOperator.NameProblem) -> String {
        switch p {
        case .empty: return t("名前を入力してください", "Type a name")
        case .containsSlash: return t("名前に / は使えません", "A name can't contain /")
        case .reserved: return t("その名前は使えません", "That name can't be used")
        }
    }
    public static func nameTaken(_ name: String) -> String {
        t("同じ名前の項目があります: \(name)", "Something is already named \(name)")
    }
    public static func editFailed(_ name: String, _ why: String) -> String {
        t("できませんでした: \(name)（\(why)）", "Couldn't do that: \(name) (\(why))")
    }
    public static func renamed(_ from: String, _ to: String) -> String {
        t("名前を変更しました: \(from) → \(to) · u で元に戻す", "Renamed \(from) → \(to) · u to undo")
    }
    public static func renameUndone(_ name: String) -> String {
        t("取り消しました: 名前を \(name) に戻しました", "Undone: renamed back to \(name)")
    }
    public static func created(_ name: String, folder: Bool) -> String {
        folder ? t("フォルダを作りました: \(name) · u で元に戻す", "Created folder \(name) · u to undo")
               : t("ファイルを作りました: \(name) · u で元に戻す", "Created file \(name) · u to undo")
    }
    public static func duplicated(_ name: String) -> String {
        t("複製しました: \(name) · u で元に戻す", "Duplicated as \(name) · u to undo")
    }
    public static func trashedMany(_ n: Int) -> String {
        lang == .ja ? "\(num(n)) 項目をゴミ箱に入れました · u で元に戻す" : "Moved \(en(n, "item", "items")) to the Trash · u to undo"
    }
    public static func trashShelfHeadline(_ n: Int) -> String {
        lang == .ja ? "シェルフの \(num(n)) 項目をゴミ箱に入れます" : "Move \(en(n, "shelved item", "shelved items")) to the Trash"
    }

    // MARK: Sorting
    public static func sortedBy(_ o: ListOrder) -> String {
        let key: String, direction: String
        switch o.key {
        case .name: key = t("名前", "name"); direction = o.reversed ? t("Z→A", "Z→A") : t("A→Z", "A→Z")
        case .size: key = t("サイズ", "size"); direction = o.reversed ? t("小さい順", "smallest first") : t("大きい順", "largest first")
        case .modified: key = t("変更日", "date modified"); direction = o.reversed ? t("古い順", "oldest first") : t("新しい順", "newest first")
        }
        return t("並べ替え: \(key)（\(direction)）", "Sorted by \(key) (\(direction))")
    }

    // MARK: Bookmarks / jump / path / filter
    public static func markSet(_ c: Character, _ path: String) -> String {
        t("ブックマーク \(c) に登録: \(path) · '\(c) で移動", "Bookmark \(c) set to \(path) · '\(c) goes there")
    }
    public static func markUnset(_ c: Character) -> String {
        t("ブックマーク \(c) は未登録です（m\(c) で今のフォルダを登録）", "Bookmark \(c) isn't set (m\(c) sets it to this folder)")
    }
    public static func markMissing(_ c: Character, _ path: String) -> String {
        t("ブックマーク \(c) のフォルダが見つかりません: \(path)", "Bookmark \(c)'s folder is gone: \(path)")
    }
    public static func jumpHints(_ n: Int) -> String {
        lang == .ja ? "\(num(n)) か所 · ⏎ 移動 · ↑↓ 選択 · esc 終了" : "\(en(n, "place", "places")) · ⏎ go · ↑↓ select · esc close"
    }
    public static func filtered(_ shown: Int, _ total: Int) -> String {
        lang == .ja ? "\(num(shown)) / \(num(total)) 項目 · tab リストへ · esc 解除" : "\(num(shown)) of \(en(total, "item", "items")) · tab to list · esc clear"
    }
    public static var pathHints: String { t("⏎ 移動 · tab 補完 · ↑↓ 選択 · esc 終了", "⏎ go · tab complete · ↑↓ select · esc close") }
    public static func pathNoFolder(_ p: String) -> String { t("フォルダがありません: \(p)", "No such folder: \(p)") }
    public static func pathNotFound(_ p: String) -> String { t("見つかりません: \(p)", "Not found: \(p)") }

    // MARK: Context menu
    public static var ctxOpen: String { t("開く", "Open") }
    public static var ctxOpenWith: String { t("このアプリケーションで開く", "Open With") }
    public static var ctxReveal: String { t("Finder で表示", "Show in Finder") }
    public static var ctxRename: String { t("名前を変更…", "Rename…") }
    public static var ctxDuplicate: String { t("複製", "Duplicate") }
    public static var ctxShelve: String { t("シェルフに入れる", "Add to Shelf") }
    public static var ctxUnshelve: String { t("シェルフから下ろす", "Remove from Shelf") }
    public static var ctxCopyPath: String { t("パスをコピー", "Copy Path") }
    public static var ctxTrash: String { t("ゴミ箱に入れる", "Move to Trash") }
    public static var ctxNewFolder: String { t("新規フォルダ…", "New Folder…") }
    public static var ctxNewFile: String { t("新規ファイル…", "New File…") }
}
