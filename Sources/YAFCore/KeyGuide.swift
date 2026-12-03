/// The key guide shown by `?`: every normal-mode key, grouped. Keys are written the way they
/// are typed (`cw`, `3dd`); alternatives are separated by " / ". A test runs each plainly typed
/// key through `KeyMap`, so the guide cannot list a key that does nothing.
public struct KeyGuide: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let keys: String
        public let text: String
    }
    public struct Section: Sendable, Equatable {
        public let title: String
        public let entries: [Entry]
    }
    public let sections: [Section]

    /// Sections dealt into `count` columns in order, keeping the columns about equally tall.
    public func columns(_ count: Int) -> [[Section]] {
        let n = max(1, min(count, sections.count))
        func rows(_ s: Section) -> Int { s.entries.count + 2 } // title + gap
        let total = sections.reduce(0) { $0 + rows($1) }
        var out: [[Section]] = [[]], used = 0, done = 0
        for (i, s) in sections.enumerated() {
            let left = n - out.count, remaining = sections.count - i
            // Start the next column once this one holds its share (or the rest is needed to fill the others).
            let share = (total - done + left) / (left + 1)
            if !out[out.count - 1].isEmpty, left > 0, used + rows(s) / 2 >= share || remaining <= left {
                done += used; used = 0
                out.append([])
            }
            out[out.count - 1].append(s)
            used += rows(s)
        }
        return out
    }
}

extension L {
    public static var guideTitle: String { t("キー操作", "Keys") }
    public static var guideClose: String { t("? / esc 閉じる · j / k スクロール", "? / esc close · j / k scroll") }

    public static var keyGuide: KeyGuide {
        func s(_ title: String, _ entries: [(String, String)]) -> KeyGuide.Section {
            KeyGuide.Section(title: title, entries: entries.map { KeyGuide.Entry(keys: $0.0, text: $0.1) })
        }
        return KeyGuide(sections: [
            s(t("移動", "Move"), [
                ("j / k", t("下へ・上へ（5j で 5 行）", "down / up (5j = 5 rows)")),
                ("gg / G", t("先頭・末尾", "top / bottom")),
                ("⌃d / ⌃u", t("半ページ下・上", "half a page down / up")),
                ("l / ⏎", t("フォルダに入る・ファイルを開く", "enter folder / open file")),
                ("h", t("親フォルダへ", "parent folder")),
                ("H / L", t("戻る・進む", "back / forward")),
                ("~ / gh", t("ホームへ", "home")),
                ("⌃w n / ⌃w c", t("新規ウィンドウ・閉じる", "new window / close")),
            ]),
            s(t("探す・飛ぶ", "Find & jump"), [
                ("/", t("このフォルダ以下を検索", "search below this folder")),
                ("f", t("このフォルダの中を絞り込む", "filter this folder")),
                ("z", t("ジャンプ（ブックマーク・よく行く場所）", "jump (bookmarks, frequent folders)")),
                (":", t("パスを入力して移動", "type a path")),
                ("m a–z", t("ここをブックマークに登録", "bookmark this folder")),
                ("' a–z", t("ブックマークへ移動", "go to a bookmark")),
            ]),
            s(t("入力中", "While typing"), [
                ("⏎ / esc", t("確定・やめる", "accept / cancel")),
                ("↑ ↓ / ⌃n ⌃p", t("候補を選ぶ", "choose a row")),
                ("tab", t("一覧へ移る（パス入力では補完）", "to the list (completes a path)")),
                ("⌘⏎", t("アプリで開く", "open in its app")),
            ]),
            s(t("ファイル", "Files"), [
                ("cw", t("名前を変更", "rename")),
                ("a", t("新規ファイル（末尾 / でフォルダ）", "new file (end with / for a folder)")),
                ("A", t("新規フォルダ", "new folder")),
                ("cp", t("複製", "duplicate")),
                ("dd / 3dd", t("ゴミ箱へ（3 件）", "move to Trash (3 rows)")),
                ("u", t("直前の操作を取り消す", "undo the last operation")),
                ("o", t("既定のアプリで開く", "open in the default app")),
                ("R", t("Finder で表示", "show in Finder")),
                ("gy", t("パスをコピー", "copy the path")),
            ]),
            s(t("シェルフ", "Shelf"), [
                ("y", t("載せる・下ろす", "add / remove")),
                ("Y", t("表示中のすべてを載せる", "add every row shown")),
                ("X", t("すべて下ろす", "empty the shelf")),
                ("p / P", t("ここにコピー・移動", "copy / move here")),
                ("D", t("シェルフの中身をゴミ箱へ", "move the shelf to Trash")),
            ]),
            s(t("表示", "View"), [
                ("sn / ss / sm", t("名前・サイズ・変更日で並べ替え", "sort by name / size / date")),
                (".", t("隠しファイルを表示・隠す", "show / hide hidden files")),
                ("space", t("Quick Look", "Quick Look")),
                ("tab", t("今いるフォルダの概要", "overview of this folder")),
                ("v", t("概要 → サイズ → 写真タイル", "overview → sizes → photo tiles")),
                ("+ / - / =", t("タイルを拡大・縮小・標準", "tiles larger / smaller / standard")),
                ("J / K", t("プレビューをスクロール", "scroll the preview")),
                ("r", t("大きなテキストもレンダリング", "render a large text anyway")),
                ("?", t("このキー一覧", "this guide")),
            ]),
        ])
    }
}
