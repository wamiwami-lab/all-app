import SwiftUI

struct NowPlayingView: View {
    @EnvironmentObject var state: MusicAppState
    @State private var showQueue = false
    @State private var showEQ = false
    @State private var showRemoveConfirm = false

    /// Direct route only: is the playing track already in the
    /// persistent saved library?
    private var currentSaved: Bool {
        guard let t = state.direct.currentTrack else { return false }
        return state.direct.isSaved(t)
    }

    // 案A「ジャケットが主役」を配置から作り直した版（2026-11-23）。
    // 旧版は色と背景だけの変更で、要素の縦積み配置は従来どおりだった。
    // 今回は画面を「舞台（ジャケット＋曲名）」と「下部の操作デッキ」に分け、
    // スクロールしない1画面の構図にした。曲名は左寄せの大きな見出しにし、
    // 操作は下部デッキに集約する。
    // アクセント色は AppBackground.swift の appAccentOn を単一定義として使う。

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(spacing: 0) {
                    artwork
                        .padding(.horizontal, 20)
                        .padding(.top, 10)
                    caption
                        .padding(.horizontal, 24)
                        .padding(.top, 22)
                    Spacer(minLength: 10)
                    deck
                        .padding(.horizontal, 24)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle("MusicApp")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .sheet(isPresented: $showQueue) {
                if state.directMode {
                    DirectQueueView()
                } else {
                    QueueView()
                }
            }
            .sheet(isPresented: $showEQ) {
                NavigationStack {
                    EQView()
                }
                .environmentObject(state)
            }
            .confirmationDialog(
                "ダウンロードを削除しますか？",
                isPresented: $showRemoveConfirm,
                titleVisibility: .visible
            ) {
                Button("削除する", role: .destructive) {
                    if let t = state.direct.currentTrack {
                        state.direct.removeFromLibrary(t)
                    }
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("保存ファイルを削除します。もう一度聴くときは再ダウンロードになります。Remixのファイルも一緒に削除されます（再保存すれば戻ります）。")
            }
        }
    }

    // ジャケット：画面幅いっぱいの正方形を舞台にする。
    // PlaylistTile で実績のある「色ベース＋overlay＋clip」パターンを使う
    // （scaledToFill の画像を直接置くと固有サイズで膨らむ不具合があったため）。
    private var artwork: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let urlString = state.npImageURL, URL(string: urlString) != nil {
                    LargeArtworkImage(urlString: urlString) {
                        placeholderArt
                    }
                } else {
                    placeholderArt
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
    }

    // ジャケットがないときの仮ジャケット。試作Aの色（アンバー→橙→プラム）の
    // グラデーションで、グレーの無地にしない。
    private var placeholderArt: some View {
        RoundedRectangle(cornerRadius: 20)
            .fill(LinearGradient(
                colors: [Color(red: 0.96, green: 0.66, blue: 0.24),
                         Color(red: 0.89, green: 0.34, blue: 0.18),
                         Color(red: 0.48, green: 0.18, blue: 0.55)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(Image(systemName: "music.note").font(.system(size: 72)).foregroundStyle(.white.opacity(0.85)))
    }

    // 曲名はセンタリングをやめ、レコードのクレジットのように左寄せの大見出し。
    private var caption: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(state.npTitle.isEmpty ? "再生していません" : state.npTitle)
                .font(.title.bold())
                .foregroundStyle(.white)
                .lineLimit(2)
            Text(state.npArtist)
                .font(.body)
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // 下部の操作デッキ：プログレス→トランスポート→副操作→音量→状態。
    private var deck: some View {
        VStack(spacing: 18) {
            if state.npDuration > 0 {
                progressBar
            }
            transport
            // 副操作行は幅の合計が画面幅（パディング込み）を超えないこと。
            // EQ ボタン追加（97ee65d1）で最小幅 44×6＋ラベル＋spacing 26 が
            // 画面幅を超え、HStack のはみ出しが VStack 全体を押し広げて
            // 曲名・時刻ラベルまで両端が切れた（2026-12-19 実機報告）。
            // spacing を詰め、リピート状態とキュー曲数のテキストは
            // アイコン＋アクセシビリティに寄せて幅を固定する。
            HStack(spacing: 12) {
                Button {
                    Task { await state.toggleShuffle() }
                } label: {
                    Image(systemName: "shuffle")
                        .foregroundStyle(state.npShuffle ? appAccentOn : .white.opacity(0.45))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("シャッフル")
                .accessibilityValue(state.npShuffle ? "オン" : "オフ")
                .accessibilityAddTraits(state.npShuffle ? [.isSelected] : [])
                Button {
                    Task { await state.cycleRepeat() }
                } label: {
                    Image(systemName: state.npRepeat == "one" ? "repeat.1" : "repeat")
                        .foregroundStyle(state.npRepeat == "off" ? .white.opacity(0.45) : appAccentOn)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("リピート")
                .accessibilityValue(state.npRepeat == "one" ? "1曲" : state.npRepeat == "all" ? "全曲" : "オフ")
                .accessibilityAddTraits(state.npRepeat == "off" ? [] : [.isSelected])
                Button {
                    showEQ = true
                } label: {
                    Image(systemName: "slider.vertical.3")
                        .foregroundStyle(state.eqSettings.isCustomized ? appAccentOn : .white.opacity(0.75))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("イコライザー")
                .accessibilityValue(state.eqSettings.isCustomized ? "カスタム" : "perfect")
                if state.directMode {
                    Button {
                        Task {
                            guard let t = state.direct.currentTrack else { return }
                            if state.direct.isSaved(t) {
                                // Deleting a download always asks
                                // first (2026-12-22); saving stays
                                // one tap.
                                showRemoveConfirm = true
                            } else {
                                await state.direct.saveToLibrary(t)
                            }
                        }
                    } label: {
                        Image(systemName: currentSaved ? "arrow.down.circle.fill" : "arrow.down.circle")
                            .foregroundStyle(currentSaved ? appAccentOn : .white.opacity(0.75))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(currentSaved ? "ライブラリから削除" : "ライブラリに保存")
                }
                Spacer()
                Button {
                    Task { await state.stop() }
                } label: {
                    Image(systemName: "stop.fill")
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("停止")
                Button {
                    showQueue = true
                } label: {
                    Image(systemName: "list.number")
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("キューを表示、\(state.npQueueCount)曲")
            }
            .font(.title3)
            volumeRow
            Text(state.npStatusText)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
        }
    }

    private var progressBar: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white)
                        .frame(width: geo.size.width * CGFloat(min(state.npElapsed, state.npDuration) / state.npDuration))
                }
            }
            .frame(height: 6)
            HStack {
                Text(timeText(state.npElapsed))
                Spacer()
                Text("-" + timeText(max(state.npDuration - state.npElapsed, 0)))
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.65))
        }
    }

    private func timeText(_ t: Double) -> String {
        let s = Int(t.rounded())
        return "\(s / 60):\(String(format: "%02d", s % 60))"
    }

    private var transport: some View {
        HStack(spacing: 44) {
            Button { Task { await state.previous() } } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 30))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("前の曲")
            Button { Task { await state.playPause() } } label: {
                ZStack {
                    Circle().fill(.white.opacity(0.16)).frame(width: 88, height: 88)
                    Image(systemName: state.npIsPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 38))
                }
            }
            .accessibilityLabel(state.npIsPlaying ? "一時停止" : "再生")
            Button { Task { await state.next() } } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 30))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("次の曲")
        }
        .foregroundStyle(.white)
    }

    private var volumeRow: some View {
        HStack {
            Image(systemName: "speaker.wave.1")
            Slider(value: $state.volume, in: 0...100, step: 1) { editing in
                if !editing { Task { await state.applyVolume() } }
            }
            .tint(.white)
            Image(systemName: "speaker.wave.3")
        }
        .foregroundStyle(.white.opacity(0.85))
    }
}
