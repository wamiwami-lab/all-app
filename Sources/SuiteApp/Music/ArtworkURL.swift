import SwiftUI

/// アートワーク URL を、取得元が許す範囲で高解像度版へ書き換える。
///
/// 背景（2026-12-19、本人報告「サムネイルがガビガビ」）:
/// - YouTube Music の曲サムネイル（ytmusicapi 経由）は
///   googleusercontent の `=w60-h60-...`（60×60）が多く、そのまま
///   再生画面の大きなジャケットや行サムネイルに引き伸ばされていた。
///   googleusercontent は同じ画像を任意サイズで配信できるので、
///   サイズ指定だけを拡大に書き換える（縦横比は維持）。
/// - YouTube 動画サムネイル（i.ytimg.com）は画質がファイル名で決まる。
///   小さい表示では hqdefault（480×360）、大きい表示では
///   maxresdefault（1280×720）に上げる。
/// - 保存済みライブラリや最近の履歴には低解像度 URL が文字列で
///   永続化されているため、取得時ではなく「表示・利用時」に
///   書き換えることで過去分も救える。
extension String {
    /// large: 再生画面のジャケット等の大きな表示用。
    /// false: 一覧の小さいサムネイル用（通信量とのバランスで 540 まで）。
    func upgradedArtworkURLString(large: Bool) -> String {
        ArtworkURL.upgrade(self, large: large)
    }
}

enum ArtworkURL {
    static func upgrade(_ s: String, large: Bool) -> String {
        if s.contains("i.ytimg.com/vi/") {
            return upgradeYTimg(s, large: large)
        }
        return upgradeSizedSuffix(s, target: large ? 1080 : 540)
    }

    private static func upgradeYTimg(_ s: String, large: Bool) -> String {
        let target = large ? "maxresdefault" : "hqdefault"
        // Longer names first so "/hqdefault.jpg" is not matched by
        // the "default" check (the leading "/" already prevents it,
        // but keep the order explicit).
        for v in ["maxresdefault", "hq720", "sddefault", "hqdefault", "mqdefault", "default"] {
            if s.contains("/\(v).jpg") {
                return v == target ? s : s.replacingOccurrences(of: "/\(v).jpg", with: "/\(target).jpg")
            }
        }
        return s
    }

    /// `=w<w>-h<h><flags>` / `=s<n><flags>` 形式の末尾サイズ指定を、
    /// 縦横比を保ったまま target まで拡大する。既に十分大きい・
    /// 形式が違う URL はそのまま返す。
    private static func upgradeSizedSuffix(_ s: String, target: Int) -> String {
        if let r = try? NSRegularExpression(pattern: #"=w(\d+)-h(\d+)((?:-[^=&?]+)*)$"#),
           let m = r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let wr = Range(m.range(at: 1), in: s), let hr = Range(m.range(at: 2), in: s),
           let w = Int(s[wr]), let h = Int(s[hr]), w > 0, h > 0 {
            let biggest = max(w, h)
            if biggest >= target { return s }
            let scale = Double(target) / Double(biggest)
            let nw = Int((Double(w) * scale).rounded())
            let nh = Int((Double(h) * scale).rounded())
            let flags = Range(m.range(at: 3), in: s).map { String(s[$0]) } ?? ""
            guard let full = Range(m.range, in: s) else { return s }
            let head = String(s[..<full.lowerBound])
            return "\(head)=w\(nw)-h\(nh)\(flags)"
        }
        if let r = try? NSRegularExpression(pattern: #"=s(\d+)((?:-[^=&?]+)*)$"#),
           let m = r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let nr = Range(m.range(at: 1), in: s), let n = Int(s[nr]), n > 0 {
            if n >= target { return s }
            let flags = Range(m.range(at: 2), in: s).map { String(s[$0]) } ?? ""
            guard let full = Range(m.range, in: s) else { return s }
            let head = String(s[..<full.lowerBound])
            return "\(head)=s\(target)\(flags)"
        }
        return s
    }
}

/// 大きな表示用のアートワーク読み込み。高解像度版（maxresdefault 等）が
/// 存在しない曲では読み込みが失敗するので、その場合は通常解像度の
/// URL へ自動でフォールバックする。
struct LargeArtworkImage<Placeholder: View>: View {
    let urlString: String
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var useFallback = false

    var body: some View {
        let large = urlString.upgradedArtworkURLString(large: true)
        let standard = urlString.upgradedArtworkURLString(large: false)
        Group {
            if useFallback || large == standard {
                AsyncImage(url: URL(string: standard)) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable().scaledToFill()
                    default:
                        placeholder()
                    }
                }
            } else {
                AsyncImage(url: URL(string: large)) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable().scaledToFill()
                    case .failure:
                        placeholder()
                            .onAppear { useFallback = true }
                    default:
                        placeholder()
                    }
                }
            }
        }
        .onChange(of: urlString) { _, _ in useFallback = false }
    }
}
