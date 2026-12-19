import SwiftUI

/// 案A「ジャケットが主役」の地を全画面で共有する背景。
/// 再生中のアートワークを強くぼかして全面に敷き、暗く沈める。
/// アートワークがないときは温かみのある黒のグラデーション。
///
/// GeometryReader で親から提案された大きさに固定する。画像を
/// scaledToFill + 無限フレームで置くと、画像の固有サイズが ZStack
/// ごと横に膨らみ、中身（グリッドやタイトル）が拡大表示される
/// 不具合があったため（2026-11-23 実機で確認）。
struct AppBackground: View {
    @EnvironmentObject var state: MusicAppState

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.13, green: 0.11, blue: 0.10),
                             Color(red: 0.05, green: 0.04, blue: 0.04)],
                    startPoint: .top, endPoint: .bottom)
                if let urlString = state.queue.currentImageURL, URL(string: urlString) != nil {
                    LargeArtworkImage(urlString: urlString) {
                        Color.clear
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .blur(radius: 60)
                    .opacity(0.85)
                } else {
                    // 再生していないときも「色に染まった地」にする。
                    // 試作Aのジャケット色（アンバー→橙→プラム）を
                    // 柔らかい色面として敷く。
                    Circle()
                        .fill(Color(red: 0.85, green: 0.38, blue: 0.12).opacity(0.50))
                        .frame(width: geo.size.width * 1.15, height: geo.size.width * 1.15)
                        .offset(x: -geo.size.width * 0.28, y: -geo.size.height * 0.30)
                        .blur(radius: 90)
                    Circle()
                        .fill(Color(red: 0.38, green: 0.17, blue: 0.48).opacity(0.50))
                        .frame(width: geo.size.width * 1.2, height: geo.size.width * 1.2)
                        .offset(x: geo.size.width * 0.32, y: geo.size.height * 0.26)
                        .blur(radius: 100)
                    Circle()
                        .fill(Color(red: 0.96, green: 0.62, blue: 0.20).opacity(0.32))
                        .frame(width: geo.size.width * 0.8, height: geo.size.width * 0.8)
                        .offset(x: geo.size.width * 0.30, y: -geo.size.height * 0.32)
                        .blur(radius: 80)
                }
                LinearGradient(
                    colors: [Color.black.opacity(0.18), Color.black.opacity(0.55)],
                    startPoint: .top, endPoint: .bottom)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }
}

/// 案Aのアクセント。操作が「効いている」状態にだけ使う、深めのアンバー。
let appAccentOn = Color(red: 1.0, green: 0.70, blue: 0.36)
let appAccentDeep = Color(red: 0.82, green: 0.44, blue: 0.08)
