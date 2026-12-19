import SwiftUI

struct MusicSettingsView: View {
    @EnvironmentObject var state: MusicAppState
    @State private var host = KeychainStore.load(key: SettingsKeys.maHost) ?? ""
    @State private var token = KeychainStore.load(key: SettingsKeys.maToken) ?? ""
    @State private var saved = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Music Assistant サーバー") {
                    TextField("アドレス（例: 10.39.0.50 / 100.100.226.11）", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("長期トークン", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("トークンはこの端末の Keychain にだけ保存されます。アプリに埋め込まれることはありません。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("保存して接続") {
                        KeychainStore.save(key: SettingsKeys.maHost, value: host.trimmingCharacters(in: .whitespaces))
                        KeychainStore.save(key: SettingsKeys.maToken, value: token.trimmingCharacters(in: .whitespaces))
                        saved = true
                        Task { await state.connect() }
                    }
                    if saved {
                        Text("保存しました").font(.caption).foregroundStyle(.green)
                    }
                }
                Section("再生経路") {
                    Toggle("直接再生（MAを経由しない）", isOn: $state.directMode)
                        .onChange(of: state.directMode) { _, _ in
                            Task { await state.connect() }
                        }
                    Text("直接再生では、K70の中継サーバーから音源ファイルを受け取ってこのアプリ自身が再生します（EQ内蔵）。プレイリストの表示には引き続きMAを使います。")
                        .font(.caption).foregroundStyle(.secondary)
                    LabeledContent("中継サーバーの状態", value: state.direct.statusText)
                }
                Section("Remix") {
                    Toggle("保存時に自動生成", isOn: Binding(
                        get: { state.remix.autoGenerate },
                        set: { state.remix.autoGenerate = $0 }
                    ))
                    Text("曲を保存すると、K70の中継サーバーでRemixを生成して保存済みタブの「Remix」に並べます。生成は1曲ずつ順番に行われ、再生には影響しません。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("保存済みの曲を一括生成（\(state.direct.savedTracks.count)曲）") {
                        Task { await state.remix.submitAll(state.direct.savedTracks) }
                    }
                    .disabled(state.direct.savedTracks.isEmpty)
                    Text("すでに生成済み・生成中の曲はスキップし、未生成と失敗した曲だけを投入します。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Sendspin（iPhone再生）") {
                    LabeledContent("状態", value: state.sendspin.statusText)
                    LabeledContent("プレイヤー名", value: SendspinService.clientName)
                    Button("再接続") { Task { await state.connect() } }
                }
                Section("イコライザー") {
                    NavigationLink {
                        EQView()
                    } label: {
                        HStack {
                            Text("EQを調整（スライダー）")
                            Spacer()
                            Text(state.eqSettings.isCustomized ? "カスタム" : "perfect")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if state.directMode {
                        Toggle("EQを無効化（バイパス）", isOn: Binding(
                            get: { state.direct.eqBypass },
                            set: { state.direct.eqBypass = $0 }
                        ))
                        Stepper(value: Binding(
                            get: { state.direct.gainTrimDb },
                            set: { state.direct.gainTrimDb = $0 }
                        ), in: -6...6, step: 1) {
                            Text("音量の底上げ（\(state.direct.gainTrimDb >= 0 ? "+" : "")\(Int(state.direct.gainTrimDb)) dB）")
                        }
                        Text("直接再生ではEQ（初期値は『perfect』プリセット、出力 -11dB）が常時かかっています。スライダーの調整はその場で音に反映され、自動で保存されます。バイパスで素の音と聴き比べできます。音量の底上げは、MA経由より小さく感じる場合の調整用です。上げすぎると大きな音の曲で音が割れることがあります。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("現在のEQをMAプレイヤーに適用（出力 -11dB）") {
                            Task { await state.applyEQToPlayer() }
                        }
                        Text("スライダーで調整したEQを、このアプリ自身のプレイヤーにだけ適用します。Echo やテレビの設定は変更しません。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("情報") {
                    LabeledContent("自分のプレイヤー", value: state.ownPlayer?.name ?? "未検出")
                    LabeledContent("プレイヤーID", value: state.ownPlayer?.id ?? "-")
                }
            }
            .scrollContentBackground(.hidden)
            .background { AppBackground() }
            .navigationTitle("設定")
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }
}
